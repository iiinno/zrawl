//! `zrawl` の入口。キャッシュ、取得、判定、抽出をつなぐ。

const std = @import("std");
const scan = @import("scan.zig");
const builtin = @import("builtin");
const cache = @import("cache.zig");
const chrome = @import("chrome.zig");
const chrome_process = @import("chrome_process.zig");
const cli = @import("cli.zig");
const daemon = @import("daemon.zig");
const distill = @import("distill.zig");
const extract = @import("extract.zig");
const headers = @import("headers.zig");
const http = @import("http.zig");
const idn = @import("idn.zig");
const js_dom = @import("js_dom.zig");
const judge = @import("judge.zig");
const lexbor = @import("c_lexbor.zig");
const map = @import("map.zig");
const metadata = @import("metadata.zig");
const office = @import("office.zig");
const paper = @import("paper.zig");
const pdf = @import("pdf.zig");
const proxy = @import("proxy.zig");
const query = @import("query.zig");
const rsc = @import("rsc.zig");
const sns = @import("sns.zig");
const ssrf_proxy = @import("ssrf_proxy.zig");
const state = @import("state.zig");
const sys = @import("sys.zig");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;
const isWithin = @import("url.zig").isWithin;

const Io = std.Io;
const Allocator = std.mem.Allocator;

pub fn main(init: std.process.Init) !u8 {
    heap.setUp();
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    // Chrome の起動役として呼ばれたときは、ここから戻らない。
    chrome_process.runExecTrampoline(args);
    if (daemon.workerOptions(args)) |worker| {
        try daemon.runDaemonServer(init.gpa, worker);
        return 0;
    }

    const io = init.io;
    sys.useUtf8Console();
    var stdout_buffer: [16 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &stdout_buffer);
    var stderr_buffer: [1024]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &stderr_buffer);

    var diag: cli.Diagnostic = .{};
    const command = cli.parseCommand(arena, args[@min(1, args.len)..], init.environ_map.get(cli.proxies_env), &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |usage_err| {
            var message_buf: [512]u8 = undefined;
            const report = cli.usageReport(usage_err, diag, &message_buf);
            try cli.writeReport(&stdout.interface, &stderr.interface, .{ .format = diag.format }, report);
            try stdout.interface.flush();
            try stderr.interface.flush();
            return report.exitCode();
        },
    };
    const opts = switch (command) {
        .help => {
            try stdout.interface.writeAll(cli.usage);
            try stdout.interface.flush();
            return 0;
        },
        .daemon => |action| {
            const code = try runDaemonCommand(init.gpa, action, &stdout.interface, &stderr.interface);
            try stdout.interface.flush();
            try stderr.interface.flush();
            return code;
        },
        .map => |map_opts| {
            var engine: Engine = try .init(init.gpa, io, init.environ_map, map_opts.fetch);
            defer engine.deinit();
            const report = try mapSite(arena, &engine, map_opts);
            try cli.writeMapReport(&stdout.interface, &stderr.interface, map_opts.fetch.format, report);
            try stdout.interface.flush();
            try stderr.interface.flush();
            return report.exitCode();
        },
        .auto => |parsed| opts: {
            var opts = parsed;
            if (opts.wrap_untrusted) opts.boundary = try arena.print("{x:0>16}", .{randomInt(io)});
            // 1 件も取らないうちに断る。
            const refused: ?cli.Report = if (try missingFile(arena, io, opts)) |report| report else if (opts.post) |data| refused: {
                opts.post = readPost(arena, io, data) catch |err| break :refused .{
                    .url = opts.url,
                    .error_kind = .usage,
                    .error_message = try arena.print("--data のファイルを読めません({s})", .{@errorName(err)}),
                };
                break :refused null;
            } else null;
            if (refused) |report| {
                try cli.writeReport(&stdout.interface, &stderr.interface, opts.style(), report);
                try stdout.interface.flush();
                try stderr.interface.flush();
                return report.exitCode();
            }
            break :opts opts;
        },
    };

    // 読めない Cookie のまま取ると、ログインしていないページを成功として返してしまう。
    var session: ?Session = if (opts.state_file) |path| Session.open(init.gpa, io, .cwd(), path) catch |err| {
        const report = try stateFileReport(arena, opts.url, path, err);
        try cli.writeReport(&stdout.interface, &stderr.interface, opts.style(), report);
        try stdout.interface.flush();
        try stderr.interface.flush();
        return report.exitCode();
    } else null;
    defer if (session) |*s| s.deinit();

    var store = openStore(arena, io, init.environ_map, opts);
    defer if (store) |*s| s.close();
    var engine: Engine = try .init(init.gpa, io, init.environ_map, opts);
    // 結果を渡し終えてから Chrome を片付ける。
    defer engine.deinit();

    if (session) |*s| engine.session = s;
    engine.tokens = loadTokens(arena, io, opts.token_files, &diag.argument) catch |err| {
        const report: cli.Report = .{ .url = opts.url, .error_kind = .usage, .error_message = try arena.print("--token-file を使えません: {s} のファイル({s})", .{ diag.argument, switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotPrivate => "ほかの利用者が読めます。chmod 600 で直してください",
            error.InvalidToken => "トークン 1 つか「名前: 値」の 1 行にしてください",
            else => @errorName(err),
        } }) };
        try cli.writeReport(&stdout.interface, &stderr.interface, opts.style(), report);
        try stdout.interface.flush();
        try stderr.interface.flush();
        return report.exitCode();
    };

    // `--no-cache` でも、一括取得の順番は守る。
    var turns = store orelse if (opts.isBatch()) try cache.CacheStore.open(":memory:") else null;
    defer if (store == null) if (turns) |*s| s.close();
    const run: Run = .{ .gpa = init.gpa, .io = io, .store = store, .turns = turns, .engine = &engine };
    if (opts.isBatch()) {
        var stdin_buffer: [16 * 1024]u8 = undefined;
        var stdin = Io.File.stdin().readerStreaming(io, &stdin_buffer);
        var listed: Io.Reader = .fixed(try std.mem.join(arena, "\n", opts.urls));

        var ledger: ?LedgerFile = if (opts.checkpoint) |path| LedgerFile.open(arena, io, path) catch |err| {
            try stderr.interface.print("エラー: --checkpoint を使えません({s}): {s}\n", .{ @errorName(err), path });
            try stderr.interface.flush();
            return 1;
        } else null;
        defer if (ledger) |*l| l.file.close(io);
        var ledger_buffer: [1024]u8 = undefined;
        var ledger_writer = if (ledger) |l| l.file.writerStreaming(io, &ledger_buffer) else undefined;

        // 続きから始めるときは、前の結果に書き足す。
        const continues = if (ledger) |l| l.done.count() > 0 else false;
        const file: ?Io.File = if (opts.out) |path| openToAppend(io, path, !continues) catch |err|
            return outFailed(&stderr.interface, path, err) else null;
        defer if (file) |f| f.close(io);
        var file_buffer: [16 * 1024]u8 = undefined;
        var file_writer = if (file) |f| f.writerStreaming(io, &file_buffer) else undefined;
        const out = if (file != null) &file_writer.interface else &stdout.interface;
        var places: Io.Semaphore = .{ .permits = opts.concurrency };
        engine.places = &places;
        const cpus = std.Thread.getCpuCount() catch 1;
        const workers = opts.concurrency + @min(opts.concurrency, max_spare_workers, cpus / 2);
        const summary = cli.runBatch(init.gpa, io, if (opts.stdin) &stdin.interface else &listed, out, opts, workers, if (ledger) |*l| .{ .done = &l.done, .out = &ledger_writer.interface } else null, run, Run.fetchOne) catch |err| {
            std.log.err("一括取得を続けられません: {s}", .{@errorName(err)});
            return 1;
        };
        if (summary.skipped > 0) std.log.info("済んでいる {d} 件を飛ばしました", .{summary.skipped});
        if (opts.out) |path| {
            try cli.writeBatchReceipt(&stdout.interface, path, summary.bytes, summary);
            try stdout.interface.flush();
        }
        return summary.exitCode();
    }
    const report = try cli.applyView(arena, run.fetchOne(arena, opts), opts);
    if (opts.out) |path| if (report.ok()) {
        var text: Io.Writer.Allocating = .init(arena);
        try cli.writeReport(&text.writer, &stderr.interface, opts.style(), report);
        writeFile(arena, io, path, text.written()) catch |err| return outFailed(&stderr.interface, path, err);
        try cli.writeReceipt(&stdout.interface, path, text.written().len, report);
        try stdout.interface.flush();
        try stderr.interface.flush();
        return report.exitCode();
    };
    try cli.writeReport(&stdout.interface, &stderr.interface, opts.style(), report);
    try stdout.interface.flush();
    try stderr.interface.flush();
    return report.exitCode();
}

fn outFailed(stderr: *Io.Writer, path: []const u8, err: anyerror) Io.Writer.Error!u8 {
    try stderr.print("エラー: --out に書けません({s}): {s}\n", .{ @errorName(err), path });
    try stderr.flush();
    return 1;
}

/// `--token-file` で読んだ、ホストに結び付いたヘッダ。`line` は秘密情報。
const Token = struct {
    host: []const u8,
    /// `Name: Value`。
    line: []const u8,

    /// 平文で送ってよいのは、このマシンの中だけ。
    fn covers(token: Token, url: []const u8) bool {
        const host = hostOf(url) orelse return false;
        const secure = std.ascii.startsWithIgnoreCase(url, "https://");
        if (!secure and !std.mem.eql(u8, host, "127.0.0.1") and !std.ascii.eqlIgnoreCase(host, "localhost")) return false;
        const name, const port = if (std.mem.cutScalar(u8, token.host, ':')) |pair|
            .{ pair[0], std.fmt.parseInt(u16, pair[1], 10) catch return false }
        else
            .{ token.host, if (secure) @as(u16, 443) else 80 };
        return std.ascii.eqlIgnoreCase(name, host) and http.portOf(url, host) == port;
    }

    fn value(token: Token) []const u8 {
        const header = headers.parse(token.line) catch unreachable; // `loadTokens` が確かめている。
        return if (std.mem.findScalarLast(u8, header.value, ' ')) |space| header.value[space + 1 ..] else header.value;
    }
};

const max_token_bytes = 16 * 1024;

/// 失敗したら `failed_host` に、どれを読めなかったかを入れる。
fn loadTokens(arena: Allocator, io: Io, files: []const cli.TokenFile, failed_host: *[]const u8) ![]const Token {
    const tokens = try arena.alloc(Token, files.len);
    for (tokens, files) |*token, source| {
        failed_host.* = source.host;
        const file = try Io.Dir.cwd().openFile(io, source.path, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file) return error.NotRegularFile;
        if (!isPrivate(stat)) return error.NotPrivate;
        const bytes = try arena.alloc(u8, max_token_bytes);
        const text = std.mem.trim(u8, bytes[0..try file.readPositionalAll(io, bytes, 0)], " \t\r\n");
        const line = if (scan.find(text, ": ") != null) text else try arena.print("Authorization: Bearer {s}", .{text});
        const header = headers.parse(line) catch return error.InvalidToken;
        if (text.len == 0 or header.value.len == 0) return error.InvalidToken;
        token.* = .{ .host = source.host, .line = line };
    }
    return tokens;
}

/// 本人のほかは読めないか。Windows の権限は ACL にあり、モードでは分からないので、確かめない。
fn isPrivate(stat: Io.File.Stat) bool {
    if (comptime sys.os == .windows) return true;
    return stat.permissions.toMode() & 0o077 == 0;
}

/// `--checkpoint` のファイル。1 行に 1 つ、済んだ URL が並ぶ。
const LedgerFile = struct {
    file: Io.File,
    done: std.StringHashMapUnmanaged(void),

    fn open(arena: Allocator, io: Io, path: []const u8) !LedgerFile {
        const file = try openToAppend(io, path, false);
        errdefer file.close(io);
        const text = try arena.alloc(u8, @intCast(try file.length(io)));
        const read = text[0..try file.readPositionalAll(io, text, 0)];
        var done: std.StringHashMapUnmanaged(void) = .empty;
        var lines = std.mem.splitScalar(u8, read, '\n');
        while (lines.next()) |line| {
            // 改行のない最後の行は、書いている途中で止まったもの。
            if (lines.peek() == null) {
                if (line.len > 0) try file.setLength(io, read.len - line.len);
                break;
            }
            try done.put(arena, line, {});
        }
        // Windows では、位置を指定した読み取りでも、書く位置が動く。
        if (comptime sys.os == .windows) try sys.seekToEnd(file.handle);
        return .{ .file = file, .done = done };
    }
};

/// 末尾に書き足すファイル。`clear` なら、前の中身を捨てる。
fn openToAppend(io: Io, path: []const u8, clear: bool) !Io.File {
    if (comptime sys.os == .windows) {
        const file = try Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = clear });
        errdefer file.close(io);
        try sys.seekToEnd(file.handle);
        return file;
    }
    const fd = try std.posix.openat(Io.Dir.cwd().handle, path, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .TRUNC = clear, .CLOEXEC = true }, 0o666);
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

/// 引数に書かれた手元のファイルのうち、読めないもの。URL の打ち間違いもここで分かる。
fn missingFile(arena: Allocator, io: Io, opts: cli.AutoOptions) Allocator.Error!?cli.Report {
    const targets: []const []const u8 = if (opts.urls.len > 0) opts.urls else if (opts.url.len > 0) &.{opts.url} else &.{};
    for (targets) |target| {
        if (cli.isHttpUrl(target)) continue;
        const stat = Io.Dir.cwd().statFile(io, target, .{}) catch null;
        if (stat != null and stat.?.kind == .file) continue;
        return .{
            .url = target,
            .error_kind = .invalid_url,
            .error_message = try arena.print("http か https の URL でも、手元のファイルでもありません: {s}", .{target}),
        };
    }
    return null;
}

/// `--data` の本文。`@` で始まればファイルから読む。
fn readPost(arena: Allocator, io: Io, data: []const u8) ![]const u8 {
    const path = std.mem.cutPrefix(u8, data, "@") orelse return data;
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_post_bytes));
}

const max_post_bytes = 16 * 1024 * 1024;

/// 途中まで書いたファイルを見せない。
fn writeFile(arena: Allocator, io: Io, path: []const u8, text: []const u8) !void {
    const dir = Io.Dir.cwd();
    const partial = try arena.print("{s}.{x:0>16}.part", .{ path, randomInt(io) });
    const file = try dir.createFile(io, partial, .{ .exclusive = true });
    errdefer dir.deleteFile(io, partial) catch {};
    {
        defer file.close(io);
        try file.writeStreamingAll(io, text);
    }
    try dir.rename(partial, dir, path, io);
}

/// 1 回の起動で使い回すもの。`fetchOne` は複数のスレッドから同時に呼べる。
const Run = struct {
    gpa: Allocator,
    io: Io,
    store: ?cache.CacheStore,
    turns: ?cache.CacheStore,
    engine: *Engine,

    fn fetchOne(run: Run, arena: Allocator, opts: cli.AutoOptions) cli.Report {
        defer if (opts.isBatch()) heap.release(nowMs(run.io));
        if (!cli.isHttpUrl(opts.url)) return readLocal(arena, run.gpa, run.io, opts) catch |err| .{
            .url = opts.url,
            .error_kind = .internal,
            .error_message = @errorName(err),
        };
        var own = opts;
        var store = run.store;
        // トークンで取ったものは、ほかの取得に使い回さない。ブラウザには渡さないので、段も上げない。
        if (run.engine.tokenFor(opts.url) != null) {
            store = null;
            own.no_cache = true;
            own.tier = own.tier orelse .http;
        }
        var report = runAuto(arena, run.gpa, run.io, store, run.turns, run.engine, own) catch |err| return .{
            .url = opts.url,
            .error_kind = .internal,
            .error_message = @errorName(err),
        };
        if (run.engine.session) |session| session.save() catch |err| {
            // 本文は正しいので返す。取得の失敗があれば、そちらを残す。
            if (report.error_kind == null) {
                report.error_kind = .internal;
                report.error_message = switch (err) {
                    error.AccessDenied => "Cookie を --state-file に保存できません: AccessDenied",
                    error.TooLarge => "Cookie を --state-file に保存できません: TooLarge",
                    error.WriteFailed => "Cookie を --state-file に保存できません: WriteFailed",
                    error.OutOfMemory => "Cookie を --state-file に保存できません: OutOfMemory",
                };
            }
        };
        return report;
    }
};

/// glibc の malloc の設定。何もしないと、大きなページを 1 つ読むたびに mmap を使うしきい値が上がり、後の大きな領域が
/// スレッドごとのアリーナに載る。空いてもアリーナの途中に残るので、使用中が 18 MiB でも 100 件で 100 MiB を超える。
const heap = struct {
    const is_glibc = builtin.target.isGnuLibC();
    const trim_threshold = -1;
    const mmap_threshold = -3;

    extern "c" fn mallopt(param: c_int, value: c_int) c_int;
    extern "c" fn malloc_trim(pad: usize) c_int;

    /// 値を決めると、しきい値は動かなくなる。ほかのスレッドを作る前に呼ぶ。
    fn setUp() void {
        if (!is_glibc) return;
        _ = mallopt(mmap_threshold, 4 * 1024 * 1024);
        _ = mallopt(trim_threshold, 4 * 1024 * 1024);
    }

    var released_ms: std.atomic.Value(i64) = .init(0);

    /// 空いているページを OS に返す。返したページはまた使うときに遅いので、続けて呼ばれたら何もしない。
    fn release(now_ms: i64) void {
        if (is_glibc and claim(&released_ms, now_ms)) _ = malloc_trim(0);
    }

    /// 同時に終わった取得のうち、1 つだけに番を渡す。
    fn claim(last_ms: *std.atomic.Value(i64), now_ms: i64) bool {
        const last = last_ms.load(.monotonic);
        return now_ms - last >= 200 and last_ms.cmpxchgWeak(last, now_ms, .monotonic, .monotonic) == null;
    }
};

/// `zrawl daemon` の本体。終了コードを返す。動いていないのは、`status` では失敗、`stop` では成功とする。
fn runDaemonCommand(gpa: Allocator, action: cli.DaemonCommand, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    switch (action) {
        .status => {
            const found = daemon.status(gpa) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotRunning => {
                    try stderr.writeAll("常駐している Chrome はありません\n");
                    return 1;
                },
            };
            try stdout.print(
                \\プロセス番号: {d}
                \\起動してから: {d} 秒
                \\取得: 実行中 {d} 件、終了 {d} 件
                \\Chrome: {d} 個、{d} MiB、入れ替え {d} 回
                \\
            , .{
                found.pid,      found.uptime_ms / std.time.ms_per_s, found.fetching, found.served,
                found.browsers, found.pss_bytes >> 20,               found.recycled,
            });
        },
        .stop => {
            const stopped = daemon.stop(gpa) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.StopTimeout => {
                    try stderr.writeAll("エラー: 常駐している Chrome が、時間内に終わりませんでした\n");
                    return 1;
                },
            };
            try stdout.writeAll(if (stopped) "常駐している Chrome を終わらせました\n" else "常駐している Chrome はありません\n");
        },
    }
    return 0;
}

fn stateFileReport(arena: Allocator, url: []const u8, path: []const u8, err: state.LoadError) Allocator.Error!cli.Report {
    return .{
        .url = url,
        .error_kind = .usage,
        .error_message = try std.fmt.allocPrint(arena, "--state-file を読めません({s}): {s}", .{ @errorName(err), path }),
    };
}

/// `--state-file` の Cookie。複数の取得が分け合う。中身は秘密情報なので、ログにも報告にも載せない。
const Session = struct {
    gpa: Allocator,
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    /// ここから下を守る。
    lock: Io.Mutex = .init,
    saved: state.State,
    /// まだファイルに書いていない変更がある。
    dirty: bool = false,

    /// ファイルがなければ空から始め、最初の `save` で作る。
    fn open(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8) state.LoadError!Session {
        var missing = false;
        const saved = state.loadCookies(gpa, io, dir, path, unixNow(io)) catch |err| switch (err) {
            error.FileNotFound => empty: {
                missing = true;
                break :empty try state.State.init(gpa);
            },
            else => return err,
        };
        return .{ .gpa = gpa, .io = io, .dir = dir, .path = path, .saved = saved, .dirty = missing };
    }

    fn deinit(s: *Session) void {
        s.saved.deinit();
    }

    /// 返り値は `closeJar` で返す。Cookie の文字列は、`Session` を片付けるまで残る。
    fn openJar(s: *Session, url: []const u8) Allocator.Error!state.Jar {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        const sent = try s.saved.jarCookies(s.gpa, url, unixNow(s.io));
        errdefer s.gpa.free(sent);
        return .init(s.gpa, sent);
    }

    fn closeJar(s: *Session, jar: *state.Jar) void {
        s.gpa.free(jar.sent);
        jar.deinit();
    }

    fn absorb(s: *Session, jar: state.Jar) Allocator.Error!void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        if (try s.saved.absorb(jar, unixNow(s.io))) s.dirty = true;
    }

    /// 返り値は `gpa` で解放する。文字列は `Session` と `url` を指す。
    fn cdpCookies(s: *Session, url: []const u8) Allocator.Error![]state.CdpCookie {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        return s.saved.cdpCookies(s.gpa, url, unixNow(s.io));
    }

    /// `url` を開いたブラウザの、終わったときの Cookie を取り込む。
    fn replace(s: *Session, url: []const u8, cookies: []const state.Cookie) Allocator.Error!void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        // サイトが消した Cookie を残さない。
        s.saved.dropFor(url);
        for (cookies) |cookie| s.saved.put(cookie, unixNow(s.io)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // 名前のない Cookie など、ブラウザだけが受け入れるもの。
            error.InvalidCookie => {},
        };
        s.dirty = true;
    }

    /// 変更があれば書く。失敗したら、次の `save` でもう一度試す。
    fn save(s: *Session) state.SaveError!void {
        s.lock.lockUncancelable(s.io);
        defer s.lock.unlock(s.io);
        if (!s.dirty) return;
        try state.saveCookies(s.saved, s.gpa, s.io, s.dir, s.path, unixNow(s.io));
        s.dirty = false;
    }
};

/// キャッシュは補助なので、開けなくても取得は続ける。
fn openStore(arena: Allocator, io: Io, env: *const std.process.Environ.Map, opts: cli.AutoOptions) ?cache.CacheStore {
    if (opts.no_cache) return null;
    const dir = opts.cache_dir orelse dir: {
        if (sys.os == .windows) break :dir std.fs.path.join(arena, &.{ env.get("LOCALAPPDATA") orelse return null, "zrawl" }) catch return null;
        const home = env.get("HOME") orelse return null;
        break :dir std.fs.path.join(arena, &.{ home, ".cache", "zrawl" }) catch return null;
    };
    return cache.CacheStore.openDir(arena, io, dir) catch |err| {
        std.log.warn("キャッシュを開けません({s}): {s}", .{ @errorName(err), dir });
        return null;
    };
}

/// どの出力形式も同じ Markdown から作るので、1 ページを 1 行で持つ。
const cache_format: types.OutputFormat = .md;

/// `Engine.fetch` の結果。
const Fetched = union(enum) {
    page: Page,
    failed: struct { kind: types.FailKind, detail: []const u8 },
};

const Page = struct {
    response: types.HttpResponse,
    extract: types.ExtractResult,
    /// `extract.defect` の詳しい理由。
    detail: []const u8 = "",
    /// `response.body` が HTML。
    is_html: bool = false,
    /// js 段のスクリプトが、例外も通信の失敗もなく、本文の大半を描いた。
    scripts_drew: bool = false,
    /// js 段のスクリプトが、すべて無事に終わった。`extract.defect` を後から変えたときは偽にする。
    js_clean_idle: bool = false,
    /// 前にブラウザ段が描いた短い本文と同じ。`js_clean_idle` と同じく、`extract.defect` を変えたら偽にする。
    drawn_before: bool = false,
    /// 続きを頼んだが、断られたか届かなかった。次は取れるかもしれないので保存しない。
    cut_short: bool = false,
    /// `Extracted.is_literal` と同じ。
    is_literal: bool = false,
    /// PDF と Office の文書に書いてある著者。
    author: []const u8 = "",
    /// `<frameset>` のページの中身。空でなければ、`extract` はこれらをつないだもの。
    frames: []const types.HttpResponse = &.{},
    /// ブラウザ段では `response` の文字列の持ち主。null なら `response` 自身が持つ。
    browser_result: ?chrome.FetchResult = null,
    /// 抽出時と同じ DOM から集めたメタデータ。null なら必要時に HTML から読み直す。
    meta: ?metadata.Metadata = null,

    /// Cloudflare の検査を通ったときの Cookie があるか。ほかの WAF の Cookie は、検査を受けなくても付く。
    fn passedCheck(page: Page) bool {
        const result = page.browser_result orelse return false;
        const clearance = result.clearance orelse return false;
        return scan.find(clearance.cookie_header, "cf_clearance=") != null;
    }

    /// 抽出の外で分かった理由で、本文が足りないことにする。
    fn markThin(page: *Page) void {
        page.extract.defect = .thin;
        page.js_clean_idle = false;
        page.drawn_before = false;
    }

    fn deinit(page: *Page, gpa: Allocator) void {
        extract.deinit(gpa, page.extract);
        if (page.meta) |m| m.deinit();
        gpa.free(page.author);
        freeResponses(gpa, page.frames);
        if (page.browser_result) |*r| r.deinit() else http.freeResponse(gpa, page.response);
    }
};

fn freeResponses(gpa: Allocator, responses: []const types.HttpResponse) void {
    for (responses) |response| http.freeResponse(gpa, response);
    gpa.free(responses);
}

/// 1 件の取得。返り値の文字列は `arena` か `opts` を指す。`turns` は、ホストへ要求を出す順番を取るところ。
fn runAuto(arena: Allocator, gpa: Allocator, io: Io, store: ?cache.CacheStore, turns: ?cache.CacheStore, engine: anytype, opts: cli.AutoOptions) Allocator.Error!cli.Report {
    var started = nowMs(io);
    const now = unixNow(io);
    // 保存と学習のキーを、応答の `final_url` と同じ `xn--` の形にそろえる。報告には頼まれたままの URL を載せる。
    const url: []const u8 = idn.toAsciiUrl(arena, opts.url) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHost => return .{ .url = opts.url, .error_kind = .invalid_url, .error_message = "ホスト名が正しくありません" },
    };
    // キャッシュを開く前に断る。名前の解決先が内部のものは、接続のときと、保存したページの `reach` で断る。
    if (opts.public_only and ssrf_proxy.isInternalHost(hostOf(url) orelse "")) return .{
        .url = opts.url,
        .error_kind = .invalid_url,
        .error_message = "--public-only では、内部のアドレスを開けません",
    };
    const reach: cache.Reach = if (opts.public_only) .public_only else .any;
    if (sns.refusal(url)) |refusal| return .{ .url = opts.url, .error_kind = cli.ErrorKind.fromFail(refusal.failKind()), .error_message = refusal.message() };
    if (opts.select) |selector| if (!try isSelector(gpa, selector)) return badSelector(arena, opts.url, selector);

    if (store) |s| {
        const found: cache.Lookup = s.lookup(arena, url, cache_format, opts.max_age, reach, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => miss: {
                warnCache(err);
                break :miss .miss;
            },
        };
        if (found == .cached) return cachedReport(arena, opts.url, .cached, found.cached.data, elapsedSince(io, started));
    }
    if (!opts.max_age.allowsNetwork()) return .{
        .url = opts.url,
        .elapsed_ms = elapsedSince(io, started),
        .error_kind = .cache_miss,
        .error_message = "キャッシュにありません",
    };

    // 公開 JSON から作れる URL は、同じホストのほかのページと事情が違う。学習も Cookie も使わない。
    const site = if ((try sns.route(arena, url)).kind == .none) hostOf(url) else null;
    // 段を固定した取得の結果は、ふだんの取得の参考にならない。
    const host = if (opts.tier == null) site else null;
    const learned: ?types.Tier = if (host != null and store != null)
        store.?.preferredTier(host.?, now) catch |err| none: {
            warnCache(err);
            break :none null;
        }
    else
        null;

    // 検査を通った Cookie は、受け取ったときの IP に結び付いている。プロキシからは使えない。
    var clearance = if (store != null and site != null and opts.proxies.len == 0) try loadClearance(store.?, gpa, url, site.?, now) else null;
    defer if (clearance) |*found| found.deinit(gpa);

    // HTTP 段の名乗り。断られたら、まだ試していないものに替える。
    const known_identity: ?types.Identity = if (host != null and store != null)
        store.?.preferredIdentity(host.?, now) catch |err| none: {
            warnCache(err);
            break :none null;
        }
    else
        null;
    var identity: types.Identity = if (clearance != null) .chrome else known_identity orelse .chrome;
    var untried: std.EnumSet(types.Identity) = if (mayChangeIdentity(opts)) .full else .empty;

    var attempts: std.ArrayList(types.Attempt) = .empty;
    // `attempts` のうち、頼まれた URL そのものへのもの。代替表現の結果を、段の選択と学習に混ぜない。
    var own_attempts: std.ArrayList(types.Attempt) = .empty;
    var may_try_alternate = site != null and mayUseAlternate(opts) and !isAlternateUrl(url);
    // 検査を通った Cookie があれば、ブラウザ段を学習したホストでも HTTP で取れる見込みがある。
    // 要素が現れるのを待てるのはブラウザの段だけなので、HTTP の結果では終わらせない。
    var tier: types.Tier = opts.tier orelse if (opts.wait_for != null) .browser else if (clearance != null) .http else judge.startTier(learned, true);
    // 前にブラウザ段で見つけた API があれば、ほかの段より先に試す。
    var api = if (store != null and site != null and mayUseApi(opts)) try loadApi(store.?, gpa, url, now) else null;
    defer if (api) |*found| found.deinit(gpa);
    // HTTP 段で受け取ったページ。スクリプトの段は、これを描く。
    var shell: ?Page = null;
    defer if (shell) |*page| page.deinit(gpa);
    // 失敗したときに、サイトが何と答えたかを伝える。
    var excerpt: ?[]const u8 = null;
    var rate_limited = false;
    // 上の段が断られても、前の段で読めた印を失わない。
    var paywalled = false;
    // 制限時間を数え始める時刻。ほかのページが Chrome を使い終わるのを待った分だけ、後ろへずらす。
    var live_since = started;
    var place: Place = .{ .places = engine.places };
    defer place.give(io);
    // ここから先の段が使ってよい時間。
    const tiers_ms = if (mayUseCopy(opts) and opts.tier == null) opts.timeout_ms -| @min(archive_reserve_ms, opts.timeout_ms / 4) else opts.timeout_ms;
    const failure: judge.Failure, const detail: []const u8 = while (true) {
        const waited = place.take(io);
        started += waited;
        live_since += waited;
        var remaining = tiers_ms -| elapsedSince(io, live_since);
        var attempt_started = nowMs(io);
        if (api) |*found| {
            const replay = try engine.fetchApi(found.*, url, budgetMs(.http, remaining, true));
            if (replay == .page) {
                var page = replay.page;
                defer page.deinit(gpa);
                try attempts.append(arena, .{ .tier = .http, .status = 200, .elapsed_ms = elapsedSince(io, attempt_started), .defect = .none, .waf_vendor = .none });
                const data = try pageData(arena, page, .http, .{}, reach, now);
                store.?.put(url, cache_format, data) catch |err| warnCache(err);
                var report = try cachedReport(arena, opts.url, .live, data, elapsedSince(io, started));
                report.attempts = attempts.items;
                return report;
            }
            try attempts.append(arena, .{ .tier = .http, .status = 0, .elapsed_ms = elapsedSince(io, attempt_started), .defect = replay.failed.kind, .waf_vendor = .none });
            // 届かなかっただけなら、API はまだ使えるかもしれない。
            if (replay.failed.kind == .thin) store.?.deleteDistilledApi(url) catch |err| warnCache(err);
            found.deinit(gpa);
            api = null;
            continue;
        }
        if (tier == .http) if (turns) |s| if (site) |h| {
            const wait_ms = try waitForTurn(s, io, h, opts, remaining) orelse {
                rate_limited = true;
                break .{ .{ .kind = .blocked }, "このホストは、要求を減らすよう求めています" };
            };
            if (wait_ms > 0) {
                engine.pause(wait_ms);
                remaining = tiers_ms -| elapsedSince(io, live_since);
                attempt_started = nowMs(io);
            }
        };
        const budget = budgetMs(tier, remaining, opts.tier == null);
        var queued_ms: i64 = 0;
        const as: Visitor = .{ .identity = identity, .clearance = clearance };
        if (tier == .http) untried.remove(identity);
        // 断られずに届いたページなら、次からも証しは要らない。
        const need_clearance = for (own_attempts.items) |a| {
            if (a.tier == .http and a.defect != .blocked) break false;
        } else true;
        var fetched: Fetched = if (tier == .js) try engine.runScripts(shell.?, budget, as) else try engine.fetch(tier, url, budget, .{ .as = as, .collect = need_clearance, .queued_ms = &queued_ms, .place = &place });
        var is_shell = false;
        defer if (fetched == .page and !is_shell) fetched.page.deinit(gpa);
        live_since += queued_ms;
        const elapsed = elapsedSince(io, attempt_started + queued_ms);
        if (fetched == .page) fetched.page.response.elapsed_ms = elapsed;
        if (store) |s| if (tier == .http and fetched == .page and fetched.page.extract.defect == .thin) {
            fetched.page.drawn_before = s.isShortText(url, fetched.page.extract.markdown, now) catch |err| unknown: {
                warnCache(err);
                break :unknown false;
            };
        };
        const replayed = clearance != null and !tier.atLeast(.browser);
        if ((replayed or (tier == .js and store != null)) and fetched == .page and fetched.page.extract.defect == .none and
            try lostContent(store.?, arena, url, fetched.page.extract.markdown)) fetched.page.markThin();
        const selected: ?[]const u8 = if (opts.select != null and fetched == .page) try selectFrom(arena, gpa, fetched.page, opts.select.?) else null;
        // 探す要素は、スクリプトがこれから描くのかもしれない。
        if (opts.tier == null and !tier.atLeast(.browser) and selected != null and selected.?.len == 0 and fetched.page.extract.defect == .none)
            fetched.page.markThin();

        var decision = judge.decide(.{
            .tier = tier,
            .requested_url = url,
            .outcome = switch (fetched) {
                .page => |p| .{ .page = .{ .response = p.response, .extract = p.extract, .cleared = p.passedCheck(), .scripts_drew = p.scripts_drew, .js_clean_idle = p.js_clean_idle, .drawn_before = p.drawn_before } },
                .failed => |f| .{ .failed = .{ .kind = f.kind, .elapsed_ms = elapsed } },
            },
            .attempts = own_attempts.items,
            .learned = learned,
            .scripts_runnable = opts.tier == null and !opts.no_js and fetched == .page and hasScripts(fetched.page),
            .identity_left = untried.count() > 0,
            .remaining_ms = tiers_ms -| elapsedSince(io, live_since),
        });
        var attempt = decision.attempt;
        if (!tier.atLeast(.browser)) attempt.identity = identity;
        try attempts.append(arena, attempt);
        try own_attempts.append(arena, attempt);
        if (decision.action != .accept and fetched == .page) if (try excerptOf(arena, fetched.page.extract)) |text| {
            excerpt = text;
        };
        if (fetched == .page and fetched.page.extract.paywalled) paywalled = true;
        // スクリプトを動かせば足りるかもしれないので、Cookie が役に立ったかはまだ決めない。
        if (replayed and decision.action != .escalate_js) recordReplay(store.?, site.?, decision.attempt, now);

        var is_alternate = false;
        if (may_try_alternate and tier == .http and fetched == .page and wantsAlternate(decision)) alternate: {
            may_try_alternate = false;
            const page = &fetched.page;
            const html = if (page.is_html) try utf8Html(arena, page.response) else "";
            switch (decision.attempt.defect) {
                // 断られたときは最後の手段。名乗りが残っている間は、段を上げる機会を先に残す。
                .blocked => if (untried.count() > 0) break :alternate,
                // 薄いだけなら、ページが自分で軽い表現を指しているときだけ。
                .thin, .empty => if (try ampUrl(arena, html, page.response.final_url) == null) break :alternate,
                // ログインの要求と HTTP の誤りは、名乗りを替えても直らない。
                else => {},
            }
            const candidates = try alternateUrls(arena, url, page.response.final_url, html, opts, true);
            if (candidates.len == 0) break :alternate;
            const regained = place.take(io);
            started += regained;
            live_since += regained;
            if (turns) |s| engine.pause(try waitForTurn(s, io, site.?, opts, tiers_ms -| elapsedSince(io, live_since)) orelse break :alternate);
            const asked = nowMs(io);
            const time_ms = @min(budgetMs(.http, tiers_ms -| elapsedSince(io, live_since), true), max_endpoint_ms);
            // 2 つまで。翻訳とアーカイブは当たり外れが大きく、片方だけでは届かない。
            const limit: usize = 2;
            for (candidates[0..@min(candidates.len, limit)]) |candidate| {
                var found = try engine.fetchAlternate(url, candidate, time_ms, as) orelse continue;
                defer if (found == .page) found.page.deinit(gpa);
                const alternate_ms = elapsedSince(io, asked);
                if (found == .page) found.page.response.elapsed_ms = alternate_ms;
                const judged = judge.decide(.{
                    .tier = .http,
                    .requested_url = candidate,
                    .outcome = switch (found) {
                        .page => |p| .{ .page = .{ .response = p.response, .extract = p.extract } },
                        .failed => |f| .{ .failed = .{ .kind = f.kind, .elapsed_ms = alternate_ms } },
                    },
                    .remaining_ms = 0,
                });
                try attempts.append(arena, judged.attempt);
                attempts.items[attempts.items.len - 1].identity = identity;
                if (judged.action != .accept) continue;
                const moved_to = found.page.response.final_url;
                // `/print/` を知らないサイトは、トップページへ移すことがある。
                if (!sameDocument(candidate, moved_to) and !sameUrl(moved_to, url)) continue;
                if (decision.attempt.defect != .blocked and found.page.extract.text_len <= page.extract.text_len) continue;
                if (store) |s| if (try lostContent(s, arena, url, found.page.extract.markdown)) continue;
                std.mem.swap(Page, page, &found.page);
                decision = judged;
                is_alternate = true;
                break;
            }
        }

        const reason = switch (fetched) {
            .failed => |f| f.detail,
            .page => |p| if (p.detail.len == 0 and judge.gateOf(url, p.response) == .consent) "Cookie などへの同意を求める画面が返りました" else p.detail,
        };
        switch (decision.action) {
            .accept => {
                const page = fetched.page;
                if (selected != null and selected.?.len == 0) return .{
                    .url = opts.url,
                    .tier = tier,
                    .status = statusOrNull(page.response.status),
                    .elapsed_ms = elapsedSince(io, started),
                    .attempts = attempts.items,
                    .error_kind = .select_no_match,
                    .error_message = try std.fmt.allocPrint(arena, "--select に合う要素がありません: {s}", .{opts.select.?}),
                    .paywalled = page.extract.paywalled,
                };
                const links = if (opts.view == .links or page.frames.len > 0) try linksOf(arena, page) else null;
                const facts: cli.Metadata = if (store != null or opts.format == .json or opts.format == .text) try factsOf(arena, page, links) else .{};
                const data = try pageData(arena, page, tier, facts, reach, now);
                if (store) |s| {
                    // 短いページは、HTTP で拒否されて検査を通ったから成功と分かる。何も残さず、次も同じ道筋で確かめる。
                    if (decision.cacheable and !page.cut_short) {
                        s.put(url, cache_format, data) catch |err| warnCache(err);
                        // Cookie が切れれば HTTP では取れなくなるので、段の学習には数えない。
                        // 代替表現で取れたことは、頼まれたページを HTTP で取れることを意味しない。
                        if (host) |h| if (!replayed and !is_alternate) {
                            s.recordSuccess(h, tier, now) catch |err| warnCache(err);
                            if (!tier.atLeast(.browser) and identity != (known_identity orelse .chrome)) s.recordIdentity(h, identity, now) catch |err| warnCache(err);
                        };
                        if (mayUseApi(opts)) try learnApi(s, gpa, url, page, now);
                    } else if (tier.atLeast(.browser)) s.saveShortText(url, page.extract.markdown, now) catch |err| warnCache(err);
                    // Cookie は本文の長さと関係なく使える。プロキシ越しに受け取ったものは、プロキシの IP に結び付いている。
                    if (page.browser_result) |r| if (r.waf_vendor == .none and opts.proxies.len == 0) if (r.clearance) |passed| saveClearance(s, r.final_url, passed, now);
                }
                var report = try cachedReport(arena, opts.url, .live, data, elapsedSince(io, started));
                report.metadata = facts;
                if (opts.view == .links) report.links = links;
                if (opts.format == .html and page.is_html) report.html = try arena.dupe(u8, try utf8Html(arena, page.response));
                if (selected) |markdown| {
                    report.markdown = markdown;
                    report.selected = true;
                }
                report.attempts = attempts.items;
                report.negotiated_markdown = opts.prefer_markdown and page.browser_result == null and http.isMarkdown(page.response.content_type);
                return report;
            },
            .fail => |f| {
                rate_limited = decision.rate_limit != null;
                if (decision.rate_limit) |limit| {
                    if (turns) |s| if (site) |h| s.restHost(h, unixMs(io), limit.wait_ms) catch |err| warnCache(err);
                    if (opts.tier == null and limit.retry) {
                        engine.pause(judge.withJitter(limit.wait_ms, randomInt(io)));
                        continue;
                    }
                }
                break .{ f, reason };
            },
            .change_identity => {
                var left = untried.iterator();
                identity = left.next().?;
                tier = .http;
                // 証しは、受け取った Chrome のもの。
                if (clearance) |*found| found.deinit(gpa);
                clearance = null;
                if (shell) |*page| page.deinit(gpa);
                shell = null;
            },
            .escalate_js => {
                shell = fetched.page;
                is_shell = true;
                tier = .js;
            },
            .escalate_browser, .escalate_headed => {
                const found: judge.Failure = .{ .kind = decision.attempt.defect, .vendor = decision.attempt.waf_vendor };
                if (opts.tier != null) break .{ found, reason };
                tier = if (decision.action == .escalate_browser) .browser else .headed;
            },
        }
    };

    if (store) |s| {
        if (host) |h| switch (failure.kind) {
            // ページや回線の問題で、段の選び方は間違っていない。
            .invalid_url, .network_error, .http_error, .unsupported_type, .needs_login => {},
            // 429 は混雑を表すだけで、段の選び間違いではない。
            else => for (own_attempts.items) |a| if (a.status != 429) s.recordFailure(h, a.tier) catch |err| warnCache(err),
        };
    }
    var report: cli.Report = failed: {
        const remaining = opts.timeout_ms -| elapsedSince(io, live_since);
        const has_copies = mayUseCopy(opts) and switch (failure.kind) {
            .invalid_url, .unsupported_type => false,
            else => true,
        };
        if (has_copies and remaining >= min_archive_ms) archive: {
            // 失敗の多い一括取得でも、続けて頼みすぎない。
            if (turns) |s| engine.pause(try waitForTurn(s, io, "web.archive.org", opts, remaining) orelse break :archive);
            live_since += place.take(io);
            var found = try engine.fetchCopy(arena, url, @intCast(opts.timeout_ms -| elapsedSince(io, live_since))) orelse break :archive;
            defer found.page.deinit(gpa);
            const page = found.page;
            const data = try pageData(arena, page, .http, try factsOf(arena, page, null), reach, now);
            var copy = try cachedReport(arena, opts.url, if (found.at == null) .open_copy else .archive, data, 0);
            copy.archived_at = found.at;
            copy.archive_url = found.url;
            if (opts.view == .links) copy.links = try linksOf(arena, page);
            if (opts.format == .html and page.is_html) copy.html = try arena.dupe(u8, try utf8Html(arena, page.response));
            if (opts.select) |selector| if (try selectFrom(arena, gpa, page, selector)) |markdown| {
                if (markdown.len == 0) break :archive;
                copy.markdown = markdown;
                copy.selected = true;
            };
            break :failed copy;
        }
        if (store != null and opts.max_age == .max_hours) {
            const stale = store.?.getStale(arena, url, cache_format, reach) catch |err| none: {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                warnCache(err);
                break :none null;
            };
            if (stale) |page| break :failed try cachedReport(arena, opts.url, .stale_cache, page.data, 0);
        }
        break :failed .{ .url = opts.url, .tier = tier, .status = if (own_attempts.getLastOrNull()) |last| statusOrNull(last.status) else null };
    };
    report.elapsed_ms = elapsedSince(io, started);
    report.attempts = attempts.items;
    report.error_kind = cli.ErrorKind.fromFail(failure.kind);
    report.error_message = if (detail.len == 0) describe(failure.kind) else try std.fmt.allocPrint(arena, "{s}: {s}", .{ describe(failure.kind), detail });
    report.waf_vendor = failure.vendor;
    if (!report.ok()) {
        report.rate_limited = rate_limited;
        report.body_excerpt = excerpt;
        report.paywalled = paywalled;
    }
    return report;
}

const max_excerpt_chars = 300;
/// 写しを探して読むのに、少なくとも要る時間。
const min_archive_ms = 2_000;
/// 断り続けるサイトがブラウザの段で時間を使い切らないよう、写しのために残す時間。
const archive_reserve_ms = 8_000;

/// 選ぶ要素、リンク、HTML は、頼まれたページそのもののものを返す。段を固定した取得は、その段の結果を確かめるためのもの。
fn mayUseAlternate(opts: cli.AutoOptions) bool {
    if (!opts.alternate) return false;
    return opts.tier == null and opts.post == null and opts.select == null and opts.wait_for == null and opts.view != .links and opts.format != .html;
}

/// 本文が薄いか、断られて、ほかの名乗りも残っていないか。要求を減らすよう求めるホストには、もう頼まない。
fn wantsAlternate(decision: judge.Decision) bool {
    if (decision.action == .accept or decision.action == .change_identity or decision.rate_limit != null) return false;
    return switch (decision.attempt.defect) {
        .thin, .empty, .blocked, .needs_login, .http_error => true,
        else => false,
    };
}

/// 同じ内容の軽い表現がありそうな URL を、確かな順に並べる。`url` 自身と重複は除く。`page_url` は `html` が届いた URL。
/// `wants_outside` は、手元の控えより外部の写しを先に並べるか。断られたときは、同じホストの推測より写しが当たる。
fn alternateUrls(arena: Allocator, url: []const u8, page_url: []const u8, html: []const u8, opts: cli.AutoOptions, wants_outside: bool) Allocator.Error![]const []const u8 {
    const page = std.mem.sliceTo(url, '#');
    const path_end = std.mem.findScalar(u8, page, '?') orelse page.len;
    const query_part = page[path_end..];
    const joint: []const u8 = if (query_part.len == 0) "?" else if (query_part.len == 1 or std.mem.endsWith(u8, query_part, "&")) "" else "&";
    const slash: []const u8 = if (std.mem.endsWith(u8, page[0..path_end], "/")) "" else "/";
    const amp = try ampUrl(arena, html, page_url);
    const outside = mayAskOutside(page, opts);
    const amp_only: ?[]const u8 = if (amp != null and (http.keepsSecrets(url, amp.?) or (opts.headers.len == 0 and opts.cookie == null and isWithin(hostOf(amp.?).?, siteOf(url))))) amp else null;
    const output = try std.mem.concat(arena, u8, &.{ page, joint, "output=1" });
    const print_query = try std.mem.concat(arena, u8, &.{ page, joint, "print=1" });
    const print_path = try std.mem.concat(arena, u8, &.{ page[0..path_end], slash, "print/", query_part });
    const translated: ?[]const u8 = if (outside) try translateUrl(arena, page) else null;
    const archived: ?[]const u8 = if (outside) try std.mem.concat(arena, u8, &.{ "https://archive.ph/newest/", page }) else null;
    const all: []const ?[]const u8 = if (wants_outside)
        &[_]?[]const u8{ amp_only, archived, translated, output, print_query, print_path }
    else
        &[_]?[]const u8{ amp_only, output, print_query, print_path };

    var urls: std.ArrayList([]const u8) = .empty;
    next: for (all) |candidate| {
        const found = candidate orelse continue;
        if (sameUrl(found, url)) continue;
        for (urls.items) |known| if (sameUrl(found, known)) continue :next;
        try urls.append(arena, found);
    }
    return urls.items;
}

/// 外部の写しへ URL を渡してよいか。利用者のヘッダと Cookie が要るページと、手元のネットワークのホストは渡さない。
fn mayAskOutside(url: []const u8, opts: cli.AutoOptions) bool {
    if (opts.headers.len > 0 or opts.cookie != null) return false;
    const host = hostOf(url) orelse return false;
    const start = (scan.find(url, "://") orelse return false) + "://".len;
    const end = std.mem.findAnyPos(u8, url, start, "/?") orelse url.len;
    // ポートとユーザー情報は、翻訳プロキシのホスト名に写せない。
    if (!std.ascii.eqlIgnoreCase(url[start..end], host)) return false;
    const dot = std.mem.findScalarLast(u8, host, '.') orelse return false;
    return dot + 1 < host.len and !std.ascii.isDigit(host[dot + 1]);
}

/// Google 翻訳のプロキシでの URL。ホストの `.` を `-` に、もとからある `-` を `--` に替える。`url` にフラグメントはない。
fn translateUrl(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const host = hostOf(url).?;
    const dashed = try std.mem.replaceOwned(u8, arena, host, "-", "--");
    std.mem.replaceScalar(u8, dashed, '.', '-');
    const rest = url[scan.find(url, "://").? + "://".len + host.len ..];
    const path, const query_part = std.mem.cutScalar(u8, rest, '?') orelse .{ rest, "" };
    const joint = if (query_part.len == 0 or std.mem.endsWith(u8, query_part, "&")) "" else "&";
    return arena.print("https://{s}.translate.goog{s}?{s}{s}_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja", .{ dashed, if (path.len == 0) "/" else path, query_part, joint });
}

/// `<link rel="amphtml">` が指す、http か https の絶対 URL。
fn ampUrl(arena: Allocator, html: []const u8, page_url: []const u8) Allocator.Error!?[]const u8 {
    if (scan.findIgnoreCasePos(html, 0, "amphtml") == null) return null;
    const doc = lexbor.Document.parse(html) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    defer doc.deinit();
    const links = lexbor.findSelectors(arena, doc.root(), "link[rel~=\"amphtml\" i][href]", 1) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    if (links.len == 0) return null;
    const href = std.mem.trim(u8, links[0].element().?.anyAttr("href").?, " \t\r\n");
    if (href.len == 0) return null;
    const base = std.Uri.parse(page_url) catch return null;
    var buffer = try arena.alloc(u8, href.len + page_url.len + 16);
    @memcpy(buffer[0..href.len], href);
    const uri = std.Uri.resolveInPlace(base, href.len, &buffer) catch return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    const found = try arena.print("{f}", .{uri.fmt(.{ .scheme = true, .authentication = true, .authority = true, .path = true, .query = true })});
    return if (hostOf(found) != null) found else null;
}

/// 写しのページが、頼んだ候補そのものか。アーカイブは日時つきの別ホストへ移すので、そこも同じとみなす。
fn sameDocument(candidate: []const u8, moved_to: []const u8) bool {
    if (sameUrl(candidate, moved_to)) return true;
    const from = hostOf(candidate) orelse return false;
    const to = hostOf(moved_to) orelse return false;
    return isArchiveHost(from) and isArchiveHost(to);
}

/// アーカイブのホストか。同じ写しが複数の名前を持つ。
fn isArchiveHost(host: []const u8) bool {
    for ([_][]const u8{ "archive.ph", "archive.today", "archive.is", "archive.li", "archive.md", "archive.vn" }) |name| {
        if (std.ascii.eqlIgnoreCase(host, name) or (host.len > name.len and std.ascii.endsWithIgnoreCase(host, name) and host[host.len - name.len - 1] == '.')) return true;
    }
    return false;
}

/// すでに代替表現を指している URL か。
fn isAlternateUrl(url: []const u8) bool {
    const page = std.mem.sliceTo(url, '#');
    const host = hostOf(page) orelse return false;
    if (std.ascii.startsWithIgnoreCase(host, "amp.") or isWithin(host, "translate.goog") or isArchiveHost(host)) return true;
    const path, const query_part = std.mem.cutScalar(u8, page, '?') orelse .{ page, "" };
    if (std.mem.endsWith(u8, std.mem.trimEnd(u8, path, "/"), "/print")) return true;
    const stem = std.mem.cutSuffix(u8, path, ".html") orelse path;
    if (std.mem.endsWith(u8, stem, "-amp") or std.mem.endsWith(u8, stem, ".amp")) return true;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| if (std.ascii.eqlIgnoreCase(segment, "amp")) return true;
    var pairs = std.mem.splitScalar(u8, query_part, '&');
    while (pairs.next()) |pair| {
        for ([_][]const u8{ "output=1", "print=1", "amp", "amp=1", "outputType=amp" }) |known| if (std.ascii.eqlIgnoreCase(pair, known)) return true;
    }
    return false;
}

/// スキーム、`www.`、末尾の `/`、フラグメントの違いを除いて、同じページを指すか。
fn sameUrl(a: []const u8, b: []const u8) bool {
    if (!std.ascii.eqlIgnoreCase(siteOf(a), siteOf(b))) return false;
    const a_path, const a_query = pathAndQuery(a);
    const b_path, const b_query = pathAndQuery(b);
    return std.mem.eql(u8, a_path, b_path) and std.mem.eql(u8, a_query, b_query);
}

fn pathAndQuery(url: []const u8) struct { []const u8, []const u8 } {
    const page = std.mem.sliceTo(url, '#');
    const start = if (scan.find(page, "://")) |at| at + "://".len else 0;
    const path_start = std.mem.findAnyPos(u8, page, start, "/?") orelse page.len;
    const path_end = std.mem.findScalarPos(u8, page, path_start, '?') orelse page.len;
    return .{ std.mem.trimEnd(u8, page[path_start..path_end], "/"), page[path_end..] };
}

fn mayUseCopy(opts: cli.AutoOptions) bool {
    return opts.archive_fallback and opts.post == null;
}

fn excerptOf(arena: Allocator, page: types.ExtractResult) Allocator.Error!?[]const u8 {
    const text = std.mem.trim(u8, page.markdown, " \t\r\n");
    return try arena.dupe(u8, query.truncate(if (text.len > 0) text else if (page.title.len > 0) page.title else return null, max_excerpt_chars));
}

/// 手元のファイルから本文を作る。通信もキャッシュも使わない。スクリプトは動かさないので、それが描く本文は入らない。
fn readLocal(arena: Allocator, gpa: Allocator, io: Io, opts: cli.AutoOptions) !cli.Report {
    const started = nowMs(io);
    if (opts.select) |selector| if (!try isSelector(gpa, selector)) return badSelector(arena, opts.url, selector);
    const body = Io.Dir.cwd().readFileAlloc(io, opts.url, gpa, .limited((pdf.ExtractOptions{}).max_bytes)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .url = opts.url, .error_kind = .invalid_url, .error_message = try arena.print("ファイルを読めません: {s}", .{@errorName(err)}) },
    };
    defer gpa.free(body);
    const response: types.HttpResponse = .{ .status = 0, .final_url = "", .content_type = localType(opts.url, body), .headers_raw = "", .body = body, .elapsed_ms = 0 };
    const found = extractResponse(gpa, response) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseFailed => return .{ .url = opts.url, .error_kind = .empty, .error_message = describe(.empty) },
    };
    const page = found.page(response);
    defer {
        extract.deinit(gpa, page.extract);
        if (page.meta) |m| m.deinit();
        gpa.free(page.author);
    }
    var report: cli.Report = .{ .url = opts.url, .title = try arena.dupe(u8, page.extract.title), .elapsed_ms = elapsedSince(io, started), .paywalled = page.extract.paywalled };
    const defect = page.extract.defect;
    if (page.extract.markdown.len == 0 or defect == .unsupported_type) {
        const kind: types.FailKind = if (defect == .none) .empty else defect;
        report.error_kind = cli.ErrorKind.fromFail(kind);
        report.error_message = if (page.detail.len == 0) describe(kind) else try arena.print("{s}: {s}", .{ describe(kind), page.detail });
        return report;
    }
    report.source = .live;
    report.markdown = try arena.dupe(u8, page.extract.markdown);
    // ほかの段で開き直すことはできない。短いことだけを知らせる。
    if (defect != .none) {
        report.error_kind = cli.ErrorKind.fromFail(defect);
        report.error_message = "本文がほとんどありません。スクリプトが描く部分は、ファイルからは読めません";
    }
    if (opts.view == .links) report.links = try linksOf(arena, page);
    report.metadata = try factsOf(arena, page, report.links);
    if (opts.select) |selector| if (try selectFrom(arena, gpa, page, selector)) |markdown| {
        if (markdown.len == 0) {
            report.source = null;
            report.markdown = "";
            report.error_kind = .select_no_match;
            report.error_message = try arena.print("--select に合う要素がありません: {s}", .{selector});
            return report;
        }
        report.markdown = markdown;
        report.selected = true;
    };
    if (opts.format == .html and page.is_html) report.html = try arena.dupe(u8, try utf8Html(arena, response));
    return report;
}

/// 拡張子と中身から決めた種類。PDF と Office は、中身を見て `extractResponse` が見分ける。
fn localType(path: []const u8, body: []const u8) []const u8 {
    const extension = std.fs.path.extension(path);
    for ([_][2][]const u8{
        .{ ".html", "text/html" },        .{ ".htm", "text/html" },  .{ ".xhtml", "application/xhtml+xml" },
        .{ ".md", "text/markdown" },      .{ ".txt", "text/plain" }, .{ ".markdown", "text/markdown" },
        .{ ".json", "application/json" }, .{ ".csv", "text/csv" },
    }) |known| if (std.ascii.eqlIgnoreCase(extension, known[0])) return known[1];
    const head = std.mem.trimStart(u8, body[0..@min(body.len, 1024)], " \t\r\n\u{FEFF}");
    if (std.mem.startsWith(u8, head, "<")) return "text/html";
    return if (std.unicode.utf8ValidateSlice(body)) "text/plain" else "application/octet-stream";
}

/// `cache.PageData.metadata` に `cli.Metadata` の項目と並べて保存するもの。
const Marks = struct { paywalled: bool = false };

fn pageData(arena: Allocator, page: Page, tier: types.Tier, facts: cli.Metadata, reach: cache.Reach, now: i64) Allocator.Error!cache.PageData {
    return .{
        .title = try arena.dupe(u8, page.extract.title),
        .markdown = try arena.dupe(u8, page.extract.markdown),
        .final_url = try arena.dupe(u8, page.response.final_url),
        .status = page.response.status,
        .tier = tier,
        .fetched_at = now,
        .reach = reach,
        .metadata = try savedFacts(arena, facts, .{ .paywalled = page.extract.paywalled }),
    };
}

fn savedFacts(arena: Allocator, facts: cli.Metadata, marks: Marks) Allocator.Error![]const u8 {
    const head = try std.json.Stringify.valueAlloc(arena, facts, .{});
    const tail = try std.json.Stringify.valueAlloc(arena, marks, .{});
    // 項目が 1 つも無いと `{}` になる。そのまま繋ぐと先頭に `,` が残る。
    if (std.mem.eql(u8, head, "{}")) return std.mem.concat(arena, u8, &.{ "{", tail[1..] });
    return std.mem.concat(arena, u8, &.{ head[0 .. head.len - 1], ",", tail[1..] });
}

/// 保存した JSON から `T` の項目だけを読む。読めなければ、何も分からないものとする。
fn readSaved(comptime T: type, arena: Allocator, json: []const u8) Allocator.Error!T {
    return std.json.parseFromSliceLeaky(T, arena, json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{},
    };
}

/// `host` へ要求を出すまでに待つミリ秒。時間内に番が来なければ null。
/// 一括取得は同じホストへの要求の間隔を空ける。1 件だけの取得は、429 の後の休みだけを守る。
fn waitForTurn(turns: cache.CacheStore, io: Io, host: []const u8, opts: cli.AutoOptions, remaining_ms: u64) Allocator.Error!?u64 {
    // 自分のネットワークのサーバーに遠慮は要らない。
    const interval: u32 = if (opts.isBatch() and (opts.public_only or !ssrf_proxy.isInternalHost(host))) cache.host_interval_ms else 0;
    return turns.reserveHost(host, unixMs(io), interval, remaining_ms / 2) catch |err| {
        warnCache(err);
        return 0;
    };
}

/// 送信は 1 回だけにする。利用者が決めた User-Agent は、ほかのブラウザの特徴と食い違う。
fn mayChangeIdentity(opts: cli.AutoOptions) bool {
    if (opts.post != null) return false;
    for (opts.headers) |line| if (std.ascii.startsWithIgnoreCase(line, "user-agent:")) return false;
    return true;
}

/// API の JSON には、選ぶ要素もリンクの一覧もない。段を固定した取得は、その段の結果を確かめるためのもの。
fn mayUseApi(opts: cli.AutoOptions) bool {
    return !opts.no_cache and opts.tier == null and opts.select == null and opts.wait_for == null and opts.view != .links;
}

fn loadApi(store: cache.CacheStore, gpa: Allocator, url: []const u8, now: i64) Allocator.Error!?cache.DistilledApi {
    return store.loadDistilledApi(gpa, url, now) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        warnCache(err);
        return null;
    };
}

/// ブラウザ段のページが読んだ公開の JSON に本文の大半があれば、次からそれを直接読む。
fn learnApi(store: cache.CacheStore, gpa: Allocator, url: []const u8, page: Page, now: i64) Allocator.Error!void {
    const result = page.browser_result orelse return;
    // 次は移った先を確かめないので、相対リンクの基準が変わるページは覚えない。
    if (result.observed_apis.len == 0 or !http.keepsSecrets(url, result.final_url)) return;
    const apis = try gpa.alloc(distill.ObservedApi, result.observed_apis.len);
    defer gpa.free(apis);
    for (apis, result.observed_apis) |*api, seen| api.* = .{ .url = seen.url, .content_type = seen.content_type, .body = seen.body };
    const rule = try distill.learn(gpa, url, page.extract.markdown, apis) orelse return;
    store.saveDistilledApi(url, rule.api_url, rule.min_chars, now) catch |err| warnCache(err);
}

/// Cookie は https のページで受け取ったものなので、平文の HTTP には載せない。
fn loadClearance(store: cache.CacheStore, gpa: Allocator, url: []const u8, host: []const u8, now: i64) Allocator.Error!?cache.ClearanceEntry {
    if (!std.ascii.startsWithIgnoreCase(url, "https://")) return null;
    return store.getClearance(gpa, host, now) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        warnCache(err);
        return null;
    };
}

/// 検査を通っても、スクリプトが描く部分は HTTP では届かない。前にブラウザ段で取った同じページの
/// 半分もなければ、欠けたまま成功にしない。
fn lostContent(store: cache.CacheStore, arena: Allocator, url: []const u8, markdown: []const u8) Allocator.Error!bool {
    // 長さを比べるだけで、本文は返さない。
    const found = store.getStale(arena, url, cache_format, .any) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        warnCache(err);
        return false;
    };
    const before = (found orelse return false).data;
    return before.tier.atLeast(.browser) and extract.measure(markdown).chars * 2 < extract.measure(before.markdown).chars;
}

/// 検査は通っても本文が足りないホストは、Cookie があっても HTTP では取れない。拒否と同じに数える。
/// 429 は頼みすぎを表すだけで、Cookie はまだ使える。
fn recordReplay(store: cache.CacheStore, host: []const u8, attempt: types.Attempt, now: i64) void {
    (if (attempt.status == 429) store.recordClearanceRateLimit(host, now) else switch (attempt.defect) {
        .none => store.recordClearanceSuccess(host),
        .blocked, .thin, .empty => store.recordClearanceRefusal(host, now),
        .timeout, .network_error, .http_error, .invalid_url, .unsupported_type, .needs_login => {},
    }) catch |err| warnCache(err);
}

/// Cookie は、頼まれた URL ではなく、最後に開いたページのホストのもの。
fn saveClearance(store: cache.CacheStore, final_url: []const u8, clearance: chrome.Clearance, now: i64) void {
    const host = hostOf(final_url) orelse return;
    store.putClearance(host, clearance.cookie_header, clearance.user_agent, now, clearance.ttl_secs) catch |err| warnCache(err);
}

/// 自動選択では、この段が時間切れになっても次の段を試せるだけの時間を残す。
fn budgetMs(tier: types.Tier, remaining_ms: u64, may_escalate: bool) u32 {
    const all: u32 = @intCast(@max(remaining_ms, 1));
    if (!may_escalate) return all;
    return switch (tier) {
        .http => @max(all / 5 * 2, 1),
        .js => @min(@max(all / 3, 1), 6_000),
        .browser => all - @min(8_000, all / 3),
        .headed => all,
    };
}

fn cachedReport(arena: Allocator, url: []const u8, source: types.CacheSource, data: cache.PageData, elapsed_ms: u64) Allocator.Error!cli.Report {
    return .{
        .url = url,
        .final_url = data.final_url,
        .source = source,
        .tier = data.tier,
        .status = statusOrNull(data.status),
        .elapsed_ms = elapsed_ms,
        .title = data.title,
        .markdown = data.markdown,
        .metadata = try readSaved(cli.Metadata, arena, data.metadata),
        .paywalled = (try readSaved(Marks, arena, data.metadata)).paywalled,
    };
}

/// ページの中身。文字を UTF-8 に直した HTML と、その URL。
const Document = struct { html: []const u8, url: []const u8 };

fn documentsOf(arena: Allocator, page: Page) Allocator.Error![]const Document {
    if (!page.is_html) return &.{};
    const responses = if (page.frames.len > 0) page.frames else (&page.response)[0..1];
    const documents = try arena.alloc(Document, responses.len);
    for (documents, responses) |*document, response| document.* = .{ .html = try utf8Html(arena, response), .url = response.final_url };
    return documents;
}

fn utf8Html(arena: Allocator, response: types.HttpResponse) Allocator.Error![]const u8 {
    if (!extract.needsDecoding(response.body)) return response.body;
    return lexbor.decodeToUtf8(arena, response.body, response.content_type) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ParseFailed => response.body,
    };
}

fn badSelector(arena: Allocator, url: []const u8, selector: []const u8) Allocator.Error!cli.Report {
    return .{
        .url = url,
        .error_kind = .usage,
        .error_message = try std.fmt.allocPrint(arena, "CSS セレクタとして読めません: {s}", .{selector}),
    };
}

fn isSelector(gpa: Allocator, selector: []const u8) Allocator.Error!bool {
    gpa.free(metadata.selectCss(gpa, "<p>", selector, "") catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidSelector => false,
        error.NoMatch, error.ParseFailed => true,
    });
    return true;
}

/// セレクタに合う要素の Markdown。1 つも合わなければ空で、HTML のないページなら null。
fn selectFrom(arena: Allocator, gpa: Allocator, page: Page, selector: []const u8) Allocator.Error!?[]const u8 {
    if (!page.is_html) return null;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var out: std.ArrayList(u8) = .empty;
    for (try documentsOf(scratch.allocator(), page)) |document| {
        const found = metadata.selectCss(scratch.allocator(), document.html, selector, document.url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoMatch, error.InvalidSelector, error.ParseFailed => continue,
        };
        if (out.items.len > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, found);
    }
    return out.items;
}

/// ページ内のリンク。同じ URL は 1 回だけ入る。HTML のないページなら null。
fn linksOf(arena: Allocator, page: Page) Allocator.Error!?[]const cli.Link {
    if (!page.is_html) return null;
    var links: std.array_hash_map.String([]const u8) = .empty;
    for (try documentsOf(arena, page)) |document| {
        const found = metadata.extractLinks(arena, document.html, document.url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => continue,
        };
        for (found) |link| {
            const entry = try links.getOrPut(arena, link.url);
            if (!entry.found_existing) entry.value_ptr.* = link.text;
        }
    }
    const list = try arena.alloc(cli.Link, links.count());
    for (list, links.keys(), links.values()) |*link, url, text| link.* = .{ .url = url, .text = text };
    return list;
}

/// `links` は、数えてあれば渡す。
fn dupeOpt(arena: Allocator, value: ?[]const u8) Allocator.Error!?[]const u8 {
    return if (value) |s| try arena.dupe(u8, s) else null;
}

fn factsOf(arena: Allocator, page: Page, links: ?[]const cli.Link) Allocator.Error!cli.Metadata {
    if (!page.is_html) return .{
        .author = if (page.author.len > 0) try arena.dupe(u8, page.author) else null,
        .page_type = if (page.is_literal) cli.literal_page_type else null,
    };
    if (page.meta) |found| return .{
        .description = try dupeOpt(arena, found.description),
        .author = try dupeOpt(arena, found.author),
        .published_at = try dupeOpt(arena, found.published_at),
        .modified_at = try dupeOpt(arena, found.modified_at),
        .canonical_url = try dupeOpt(arena, found.canonical_url),
        .language = try dupeOpt(arena, found.language),
        .site_name = try dupeOpt(arena, found.site_name),
        .page_type = @tagName(found.page_type),
        .links_count = if (links) |list| list.len else found.links_count,
    };
    const found = metadata.extractMetadata(arena, try utf8Html(arena, page.response), page.response.final_url) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseFailed => return .{},
    };
    return .{
        .description = found.description,
        .author = found.author,
        .published_at = found.published_at,
        .modified_at = found.modified_at,
        .canonical_url = found.canonical_url,
        .language = found.language,
        .site_name = found.site_name,
        .page_type = @tagName(found.page_type),
        .links_count = if (links) |list| list.len else found.links_count,
    };
}

/// ブラウザなしで動かしてみる価値のあるスクリプトがあるか。
fn hasScripts(page: Page) bool {
    return page.is_html and page.browser_result == null and std.ascii.findIgnoreCase(page.response.body, "<script") != null;
}

/// `zrawl map` の本体。サイトのページの URL を、ページ内のリンク、サイトマップの順に集める。Chrome は使わない。
/// 返り値の文字列は `arena` か `opts` を指す。
fn mapSite(arena: Allocator, engine: *Engine, opts: cli.MapOptions) Allocator.Error!cli.MapReport {
    const requested = opts.fetch.url;
    const url = idn.toAsciiUrl(arena, requested) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidHost => return .{ .url = requested, .error_kind = .invalid_url, .error_message = "ホスト名が正しくありません" },
    };
    const gpa = engine.gpa;
    const deadline = nowMs(engine.io) + opts.fetch.timeout_ms;
    var found: SiteUrls = .{ .arena = arena, .site = siteOf(url), .limit = opts.limit };
    var page_url: []const u8 = url;

    var as: Visitor = .{};
    var untried: std.EnumSet(types.Identity) = if (mayChangeIdentity(opts.fetch)) .full else .empty;
    var fetched: Fetched = undefined;
    const attempt = while (true) {
        const remaining: u64 = @intCast(@max(deadline - nowMs(engine.io), 1));
        fetched = try engine.fetchHttp(url, budgetMs(.http, remaining, true), .{ .as = as });
        untried.remove(as.identity);
        const decision = judge.decide(.{
            .tier = .http,
            .outcome = switch (fetched) {
                .page => |p| .{ .page = .{ .response = p.response, .extract = p.extract } },
                .failed => |f| .{ .failed = .{ .kind = f.kind, .elapsed_ms = 0 } },
            },
            .identity_left = untried.count() > 0,
            .remaining_ms = remaining,
        });
        if (decision.action != .change_identity) break decision.attempt;
        if (fetched == .page) fetched.page.deinit(gpa);
        var left = untried.iterator();
        as.identity = left.next().?;
    };
    defer if (fetched == .page) fetched.page.deinit(gpa);
    // 本文が薄くても、リンクは使える。
    const refusal: ?types.FailKind = switch (attempt.defect) {
        .none => null,
        .thin, .empty => if (fetched == .page) null else attempt.defect,
        else => attempt.defect,
    };
    if (refusal == null) {
        const page = fetched.page;
        page_url = try arena.dupe(u8, page.response.final_url);
        found.site = siteOf(page_url);
        for (try linksOf(arena, page) orelse &.{}) |link| try found.add(link.url);
        if (found.urls.count() == 0 and hasScripts(page)) {
            var drawn = try engine.runScripts(page, budgetMs(.js, @intCast(@max(deadline - nowMs(engine.io), 1)), true), as);
            defer if (drawn == .page) drawn.page.deinit(gpa);
            if (drawn == .page) for (try linksOf(arena, drawn.page) orelse &.{}) |link| try found.add(link.url);
        }
    }

    var subrequests: Subrequests = .{ .engine = engine, .page_url = page_url, .deadline = deadline, .as = as };
    const origin = page_url[0 .. std.mem.findAnyPos(u8, page_url, scan.find(page_url, "://").? + 3, "/?#") orelse page_url.len];
    var sitemaps: std.ArrayList([]const u8) = .empty;
    if (try subrequests.get(arena, try arena.print("{s}/robots.txt", .{origin}))) |robots| {
        try sitemaps.appendSlice(arena, try map.parseRobotsSitemaps(arena, robots));
    }
    if (sitemaps.items.len == 0) try sitemaps.append(arena, try arena.print("{s}/sitemap.xml", .{origin}));
    var next: usize = 0;
    while (next < sitemaps.items.len and next < max_sitemaps and !found.truncated) : (next += 1) {
        const xml = try subrequests.get(arena, sitemaps.items[next]) orelse continue;
        const urls = try map.parseSitemapUrls(arena, xml, if (map.isSitemapIndex(xml)) max_sitemaps else std.math.maxInt(usize));
        if (map.isSitemapIndex(xml)) {
            for (urls) |sitemap| for (sitemaps.items) |known| {
                if (std.mem.eql(u8, known, sitemap)) break;
            } else try sitemaps.append(arena, sitemap);
        } else for (urls) |one| try found.add(one);
    }

    if (found.urls.count() > 0) return .{ .url = requested, .urls = found.urls.keys(), .truncated = found.truncated };
    const failure = refusal orelse return .{ .url = requested, .error_kind = .empty, .error_message = "サイトの URL が見つかりません" };
    return .{
        .url = requested,
        .error_kind = cli.ErrorKind.fromFail(failure),
        .error_message = if (fetched == .failed) try std.fmt.allocPrint(arena, "{s}: {s}", .{ describe(failure), fetched.failed.detail }) else describe(failure),
    };
}

/// `zrawl map` が 1 回に読むサイトマップの数。
const max_sitemaps = 50;

/// 比べるときに `www.` の有無を問わないホスト。
fn siteOf(url: []const u8) []const u8 {
    const host = hostOf(url) orelse return "";
    return if (std.ascii.startsWithIgnoreCase(host, "www.")) host["www.".len..] else host;
}

/// 入った順を保つ、サイトの中のページの URL。
const SiteUrls = struct {
    arena: Allocator,
    site: []const u8,
    limit: usize,
    urls: std.array_hash_map.String(void) = .empty,
    truncated: bool = false,

    /// `url` は `arena` にあること。
    fn add(s: *SiteUrls, url: []const u8) Allocator.Error!void {
        if (!isWithin(hostOf(url) orelse return, s.site) or s.urls.contains(url)) return;
        if (s.urls.count() == s.limit) {
            s.truncated = true;
            return;
        }
        try s.urls.put(s.arena, url, {});
    }
};

fn statusOrNull(status: u16) ?u16 {
    return if (status == 0) null else status;
}

fn describe(kind: types.FailKind) []const u8 {
    return switch (kind) {
        .none => unreachable,
        .blocked => "サイトに拒否されました",
        .needs_login => "ログインが要るページです",
        .thin => "本文がほとんどありません",
        .empty => "本文がありません",
        .timeout => "制限時間を超えました",
        .network_error => "取得できませんでした",
        .http_error => "ページがないか、サーバーがエラーを返しました",
        .invalid_url => "ページがないか、URL かほかの指定を使えません",
        .unsupported_type => "文字として読めない種類のファイルです",
    };
}

fn warnCache(err: anyerror) void {
    std.log.warn("キャッシュを使えません: {s}", .{@errorName(err)});
}

fn unixNow(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toSeconds();
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// ほかのプロセスとも比べられる時刻。
fn unixMs(io: Io) i64 {
    return Io.Timestamp.now(io, .real).toMilliseconds();
}

fn randomInt(io: Io) u64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return @bitCast(bytes);
}

fn elapsedSince(io: Io, started: i64) u64 {
    return @intCast(@max(nowMs(io) - started, 0));
}

/// 代わりのプロキシがあるとき、プロキシの最初の応答を待つ時間。
const proxy_response_timeout_ms = 3_000;

/// サイトから見た、HTTP の相手。
const Visitor = struct {
    identity: types.Identity = .chrome,
    /// WAF の検査を通った証し。Chrome が受け取ったものなので、`identity` は `.chrome` にする。
    clearance: ?cache.ClearanceEntry = null,

    fn userAgent(as: Visitor, arena: Allocator) Allocator.Error![:0]const u8 {
        return if (as.clearance) |found| try arena.dupeSentinel(u8, found.user_agent, 0) else http.userAgentOf(as.identity);
    }
};

/// 本文を取り出している間に、次のページを取りに行く作業者の数。
const max_spare_workers = 2;

/// 1 ページが、一括取得の「同時に取得する数」の枠を持っているか。要求を出す間だけ持ち、本文を取り出す間は
/// ほかのページに譲る。相手のサイトから見た同時の要求の数は、`--concurrency` を超えない。
const Place = struct {
    places: ?*Io.Semaphore,
    held: bool = false,

    /// 枠が空くまで待ち、待ったミリ秒を返す。待った分は制限時間に数えない。
    fn take(p: *Place, io: Io) i64 {
        const places = p.places orelse return 0;
        if (p.held) return 0;
        const asked = nowMs(io);
        places.waitUncancelable(io);
        p.held = true;
        return nowMs(io) - asked;
    }

    fn give(p: *Place, io: Io) void {
        if (!p.held) return;
        p.held = false;
        p.places.?.post(io);
    }
};

/// WAF の検査を通った証しの扱い。
const Passes = struct {
    /// HTTP 段の名乗りと、送る証し。
    as: Visitor = .{},
    /// ブラウザ段で受け取った証しを読む。
    collect: bool = true,
    /// 一括取得で Chrome が空くのを待った時間を足す。その間も、制限時間は減らない。
    queued_ms: ?*i64 = null,
    place: ?*Place = null,

    /// 枠を取り直し、待ったミリ秒を返す。
    fn retake(passes: Passes, io: Io) i64 {
        const waited = if (passes.place) |place| place.take(io) else return 0;
        if (passes.queued_ms) |total| total.* += waited;
        return waited;
    }
};

/// `page` のほかは `arena` のもの。
const Copy = struct { page: Page, at: ?[]const u8, url: []const u8 };

/// 取得段の実体。Chrome と HTTP の接続は要るときに作り、`deinit` まで使い回す。`fetch` は複数のスレッドから同時に呼べる。
const Engine = struct {
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    /// `proxies` の URL、`headers`、`cookie` は秘密情報。失敗の詳細にはエラーの名前だけを載せる。
    opts: cli.AutoOptions,
    proxies: Proxies,
    browser: SharedBrowser(chrome.Browser) = .{},
    clients: HttpClients = .{},
    /// 一括取得で、要求を同時に出してよい数。`Engine` より長く生きるものを入れる。
    places: ?*Io.Semaphore = null,
    /// `--state-file` のとき、`Engine` より長く生きるものを入れる。
    session: ?*Session = null,
    tokens: []const Token = &.{},
    /// テストで偽物に替える。
    via_daemon: *const fn (Allocator, daemon.Request) daemon.ClientError!daemon.Response = daemon.fetchViaDaemon,

    /// `opts` の文字列は `Engine` より長く生きること。
    fn init(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, opts: cli.AutoOptions) (proxy.ParseError || Allocator.Error)!Engine {
        return .{ .gpa = gpa, .io = io, .env = env, .opts = opts, .proxies = .{
            .pool = if (opts.proxies.len == 0) null else try .init(gpa, opts.proxies),
        } };
    }

    fn deinit(e: *Engine) void {
        e.browser.close();
        e.clients.deinit();
        if (e.proxies.pool) |*pool| pool.deinit();
    }

    fn pause(e: *Engine, wait_ms: u64) void {
        e.io.sleep(.fromMilliseconds(@intCast(wait_ms)), .awake) catch {};
    }

    fn fetch(e: *Engine, tier: types.Tier, url: []const u8, timeout_ms: u32, passes: Passes) Allocator.Error!Fetched {
        return switch (tier) {
            .http => {
                // 公開 JSON から作る本文には、選ぶ要素もリンクもない。
                if (!e.needsHtml() and e.opts.post == null and e.tokenFor(url) == null) if (try e.fetchSns(url, timeout_ms)) |found| return found;
                return e.fetchHttp(url, timeout_ms, passes);
            },
            .js => unreachable, // 呼び出し側が `runScripts` を使う。
            .browser, .headed => e.fetchChrome(tier, url, timeout_ms, passes),
        };
    }

    fn tokenFor(e: *const Engine, url: []const u8) ?Token {
        for (e.tokens) |token| if (token.covers(url)) return token;
        return null;
    }

    fn needsHtml(e: *const Engine) bool {
        return e.opts.select != null or e.opts.view == .links or e.opts.format == .html;
    }

    /// 公開 JSON から本文を作る。手順のない URL なら null。
    fn fetchSns(e: *Engine, url: []const u8, timeout_ms: u32) Allocator.Error!?Fetched {
        var scratch: std.heap.ArenaAllocator = .init(e.gpa);
        defer scratch.deinit();
        var job = try sns.Job.init(scratch.allocator(), url) orelse return null;
        const deadline = nowMs(e.io) + timeout_ms;
        // `feed` は最後の候補で必ず結果を返す。
        const result = fetching: while (true) {
            const responses = try e.fetchEndpoints(scratch.allocator(), try job.requests(), deadline);
            defer for (responses) |response| if (response) |r| http.freeResponse(e.gpa, r);
            for (responses) |response| {
                const step = job.feed(e.gpa, response) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ParseFailed => return .{ .failed = .{ .kind = .empty, .detail = @errorName(err) } },
                };
                if (step) |result| break :fetching result;
            }
        };

        if (result.defect != .none) {
            extract.deinit(e.gpa, result);
            return .{ .failed = .{ .kind = result.defect, .detail = @tagName(job.kind()) } };
        }
        errdefer extract.deinit(e.gpa, result);
        const incomplete = if (job.coverage) |coverage| coverage.incomplete else null;
        return .{ .page = .{
            .response = try snsResponse(e.gpa, url),
            .extract = result,
            .cut_short = incomplete != null and (incomplete.? == .refused or incomplete.? == .rate_limited),
        } };
    }

    /// `endpoints` を同時に取る。応答は同じ順に並び、`http.freeResponse` で返す。届かなかったものは null。
    fn fetchEndpoints(e: *Engine, arena: Allocator, endpoints: []const sns.Endpoint, deadline: i64) Allocator.Error![]?types.HttpResponse {
        const responses = try arena.alloc(?types.HttpResponse, endpoints.len);
        const tasks = try arena.alloc(?Io.Future(Allocator.Error!?types.HttpResponse), endpoints.len);
        // 最後の 1 件と、スレッドを増やせなかった分は、このスレッドで取る。
        for (tasks, endpoints, 1..) |*task, endpoint, started|
            task.* = if (started == endpoints.len) null else e.io.concurrent(fetchEndpoint, .{ e, endpoint, deadline - nowMs(e.io) }) catch null;
        var out_of_memory = false;
        var i = endpoints.len;
        while (i > 0) {
            i -= 1;
            const outcome = if (tasks[i]) |*task| task.await(e.io) else e.fetchEndpoint(endpoints[i], deadline - nowMs(e.io));
            responses[i] = outcome catch none: {
                out_of_memory = true;
                break :none null;
            };
        }
        if (!out_of_memory) return responses;
        for (responses) |response| if (response) |r| http.freeResponse(e.gpa, r);
        return error.OutOfMemory;
    }

    /// 応答が届かなければ null。宛先は頼まれたサイトではないので、利用者のヘッダと Cookie は渡さない。
    fn fetchEndpoint(e: *Engine, endpoint: sns.Endpoint, remaining_ms: i64) Allocator.Error!?types.HttpResponse {
        if (remaining_ms <= 0) return null;
        return e.request(endpoint.url, @intCast(remaining_ms), .{ .post = if (endpoint.post_json) |json| .{ .body = json } else null, .extra_headers = endpoint.headers }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
    }

    fn fetchHttp(e: *Engine, url: []const u8, timeout_ms: u32, passes: Passes) Allocator.Error!Fetched {
        const as = passes.as;
        var deadline = nowMs(e.io) + timeout_ms;
        const response = e.requestAsUser(url, timeout_ms, as, .{
            .prefer_markdown = e.opts.prefer_markdown and !e.needsHtml(),
            .post = if (e.opts.post) |body| .{ .body = body, .content_type = if (isJsonText(e.gpa, body)) "application/json" else "application/x-www-form-urlencoded" } else null,
        }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failed = .{ .kind = http.failKind(err), .detail = @errorName(err) } };
        };
        errdefer http.freeResponse(e.gpa, response);
        if (passes.place) |place| place.give(e.io);
        const extracted = extractResponse(e.gpa, response) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => {
                http.freeResponse(e.gpa, response);
                return .{ .failed = .{ .kind = .empty, .detail = @errorName(err) } };
            },
        };
        var page = extracted.page(response);
        errdefer {
            extract.deinit(e.gpa, page.extract);
            e.gpa.free(page.author);
        }
        if (page.is_html and page.extract.text_len < max_frameset_chars and scan.findIgnoreCasePos(response.body, 0, "<frameset") != null) {
            deadline += passes.retake(e.io);
            try e.joinFrames(&page, deadline, as);
        }
        if (page.is_html and response.status == 200 and page.extract.defect != .none and !e.needsHtml()) {
            deadline += passes.retake(e.io);
            try e.readDataEndpoints(&page, deadline, as.identity);
        }
        return .{ .page = page };
    }

    /// `page_url` の代替表現を取る。開いてはいけないアドレスなら、頼まずに null を返す。
    fn fetchAlternate(e: *Engine, page_url: []const u8, url: []const u8, timeout_ms: u32, as: Visitor) Allocator.Error!?Fetched {
        const response = (if (http.keepsSecrets(page_url, url))
            e.requestAsUser(url, timeout_ms, as, .{})
        else
            e.requestPlain(page_url, url, timeout_ms, .{ .identity = as.identity })) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.BlockedAddress => null,
            else => .{ .failed = .{ .kind = http.failKind(err), .detail = @errorName(err) } },
        };
        errdefer http.freeResponse(e.gpa, response);
        const extracted = extractResponse(e.gpa, response) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => {
                http.freeResponse(e.gpa, response);
                return .{ .failed = .{ .kind = .empty, .detail = @errorName(err) } };
            },
        };
        return .{ .page = extracted.page(response) };
    }

    /// 本文の薄いページが、フレームワークのデータを同じオリジンの決まった URL から読むなら、それを取る。
    /// 候補は確かなものから 1 回ずつ試し、本文がそろうか `max_endpoint_ms` を過ぎたらやめる。
    fn readDataEndpoints(e: *Engine, page: *Page, page_deadline: i64, identity: types.Identity) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(e.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const deadline = @min(page_deadline, nowMs(e.io) + max_endpoint_ms);
        const endpoints = try rsc.discoverDataEndpoints(arena, try utf8Html(arena, page.response), page.response.final_url);
        for (endpoints) |endpoint| {
            // Next.js のものは、いま読んだページに埋め込まれているデータと同じ。
            if (endpoint.kind == .next_app) continue;
            const remaining = deadline - nowMs(e.io);
            if (remaining <= 0) return;
            try e.readDataEndpoint(arena, page, endpoint, @intCast(remaining), identity);
            if (page.extract.defect == .none) return;
        }
    }

    /// 元より長い本文になったときだけ `page` を変える。
    fn readDataEndpoint(e: *Engine, arena: Allocator, page: *Page, endpoint: rsc.DataEndpoint, timeout_ms: u32, identity: types.Identity) Allocator.Error!void {
        const page_url = page.response.final_url;
        const response = e.requestPlain(page_url, endpoint.url, timeout_ms, .{ .identity = identity, .accept_header = endpoint.kind.accept(), .extra_headers = endpoint.kind.headers() }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return;
        };
        defer http.freeResponse(e.gpa, response);
        if (response.status != 200 or !http.keepsSecrets(page_url, response.final_url)) return;
        const html = try rsc.endpointToHtml(arena, endpoint.kind, response.body) orelse return;
        var found = extract.extract(e.gpa, html, .{ .url = page_url }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => return,
        };
        if (found.text_len > page.extract.text_len) {
            // データには JSON-LD がない。
            found.paywalled = page.extract.paywalled;
            // 題名は、ページ自身のものがあればそれを使う。
            if (page.extract.title.len > 0) std.mem.swap([]const u8, &found.title, &page.extract.title);
            std.mem.swap(types.ExtractResult, &found, &page.extract);
        }
        extract.deinit(e.gpa, found);
    }

    /// `<frameset>` が並べるページを同じオリジンから取り、1 つの本文につなぐ。1 つでも届かなければ、`page` を変えない。
    fn joinFrames(e: *Engine, page: *Page, deadline: i64, as: Visitor) Allocator.Error!void {
        var scratch: std.heap.ArenaAllocator = .init(e.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        // 中のページも `<frameset>` のことがあるので、これから取る URL の列に足していく。
        var urls: std.ArrayList([]const u8) = .fromOwnedSlice(try map.extractFrameUrls(arena, try utf8Html(arena, page.response), page.response.final_url));
        var frames: std.ArrayList(types.HttpResponse) = .empty;
        defer {
            for (frames.items) |frame| http.freeResponse(e.gpa, frame);
            frames.deinit(e.gpa);
        }
        var markdown: std.ArrayList(u8) = .empty;
        var joined = page.extract;
        joined.text_len = 0;
        joined.heading_count = 0;
        joined.defect = .empty;
        var next: usize = 0;
        while (next < urls.items.len and next < map.max_frames) : (next += 1) {
            const remaining = deadline - nowMs(e.io);
            if (remaining <= 0) return;
            const frame = e.requestAsUser(urls.items[next], @intCast(remaining), as, .{}) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                return;
            };
            {
                errdefer http.freeResponse(e.gpa, frame);
                try frames.append(e.gpa, frame);
            }
            if (frame.status != 200) return;
            const html = try utf8Html(arena, frame);
            if (std.ascii.findIgnoreCase(html, "<frameset") != null) {
                add: for (try map.extractFrameUrls(arena, html, frame.final_url)) |inner| {
                    for (urls.items) |known| if (std.mem.eql(u8, known, inner)) continue :add;
                    try urls.append(arena, inner);
                }
                continue;
            }
            const part = extractResponse(e.gpa, frame) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseFailed => return,
            };
            defer {
                extract.deinit(e.gpa, part.result);
                e.gpa.free(part.author);
            }
            if (part.result.markdown.len == 0) continue;
            if (markdown.items.len > 0) try markdown.append(arena, '\n');
            try markdown.appendSlice(arena, part.result.markdown);
            joined.text_len += part.result.text_len;
            joined.heading_count += part.result.heading_count;
            if (part.result.paywalled) joined.paywalled = true;
            if (joined.defect != .none) joined.defect = part.result.defect;
        }
        if (joined.defect != .none) return;
        const owned = try e.gpa.dupe(u8, markdown.items);
        errdefer e.gpa.free(owned);
        page.frames = try frames.toOwnedSlice(e.gpa);
        e.gpa.free(page.extract.markdown);
        joined.markdown = owned;
        page.extract = joined;
    }

    /// 前にブラウザ段で見つけた API から本文を作る。前と違うものが返れば `.thin` の失敗にする。
    fn fetchApi(e: *Engine, api: cache.DistilledApi, page_url: []const u8, timeout_ms: u32) Allocator.Error!Fetched {
        const response = e.requestPlain(page_url, api.api_url, timeout_ms, .{ .accept_header = "application/json, */*" }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return .{ .failed = .{ .kind = http.failKind(err), .detail = @errorName(err) } };
        };
        defer http.freeResponse(e.gpa, response);
        const rule: distill.Rule = .{ .host = hostOf(page_url).?, .api_url = api.api_url, .min_chars = api.min_chars };
        const found = distill.replay(e.gpa, rule, response, page_url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Drifted => return .{ .failed = .{ .kind = .thin, .detail = @errorName(err) } },
        };
        errdefer distill.deinit(e.gpa, found);
        return .{ .page = .{ .response = try snsResponse(e.gpa, page_url), .extract = found } };
    }

    /// HTTP 段で受け取った `shell` のスクリプトを、ブラウザを使わずに動かす。描けなければ、`shell` と同じ理由の失敗にする。
    fn runScripts(e: *Engine, shell: Page, timeout_ms: u32, as: Visitor) Allocator.Error!Fetched {
        var scratch: std.heap.ArenaAllocator = .init(e.gpa);
        defer scratch.deinit();
        var subrequests: Subrequests = .{ .engine = e, .page_url = shell.response.final_url, .deadline = nowMs(e.io) + timeout_ms, .as = as };
        const defect = shell.extract.defect;
        const user_agent = try as.userAgent(scratch.allocator());
        var drawn = js_dom.run(e.gpa, try utf8Html(scratch.allocator(), shell.response), shell.response.final_url, .{
            .fetch_fn = Subrequests.answer,
            .fetch_ctx = &subrequests,
            .cross_origin_scripts = true,
            .user_agent = user_agent,
        }) catch |err| return .{ .failed = .{ .kind = if (err == error.Timeout) .timeout else defect, .detail = @errorName(err) } };
        defer drawn.deinit(e.gpa);
        if (try reloadCookies(scratch.allocator(), drawn, shell.response.final_url, as.clearance, unixNow(e.io))) |cookies| {
            const remaining = subrequests.deadline - nowMs(e.io);
            if (remaining > 0) return e.fetchHttp(shell.response.final_url, @intCast(remaining), .{ .as = .{ .identity = as.identity, .clearance = .{
                .cookie_header = cookies,
                .user_agent = user_agent,
                .saved_at = 0,
                .expires_at = 0,
                .buffer = &.{},
            } } });
        }
        const clean = !drawn.has_fatal_exception and drawn.subrequests_failed == 0 and drawn.scripts_skipped == subrequests.ads and !subrequests.met_check and drawn.navigation == null;
        // 無事に終わって何も足さなかったのなら、届いた本文がすべて。
        if (!drawn.rendered() and !clean) return .{ .failed = .{ .kind = defect, .detail = "スクリプトは本文を描きませんでした" } };
        // 移った先のページは、ここにはない。
        if (drawn.navigation != null) return .{ .failed = .{ .kind = defect, .detail = "スクリプトが別のページへ移りました" } };

        var extracted = extract.extract(e.gpa, drawn.html, .{ .url = shell.response.final_url }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => return .{ .failed = .{ .kind = defect, .detail = @errorName(err) } },
        };
        errdefer extract.deinit(e.gpa, extracted);
        // 通信に失敗したか検査を通していないページの短い本文は、欠けているか、それを伝えるだけのもの。
        const drew = !drawn.has_fatal_exception and drawn.subrequests_failed == 0 and drawn.text_added * 2 >= extracted.text_len;
        if ((drawn.subrequests_failed > 0 or (subrequests.met_check and !drew)) and extracted.defect == .none and extracted.text_len < min_partial_chars) extracted.defect = .thin;

        const final_url = try e.gpa.dupe(u8, shell.response.final_url);
        errdefer e.gpa.free(final_url);
        const content_type = try e.gpa.dupe(u8, "text/html; charset=utf-8");
        errdefer e.gpa.free(content_type);
        const headers_raw = try e.gpa.dupe(u8, shell.response.headers_raw);
        const html = drawn.html;
        drawn.html = &.{};
        return .{ .page = .{
            .response = .{ .status = shell.response.status, .final_url = final_url, .content_type = content_type, .headers_raw = headers_raw, .body = html, .elapsed_ms = 0 },
            .extract = extracted,
            .is_html = true,
            .scripts_drew = drew,
            .js_clean_idle = clean,
        } };
    }

    /// 消えたページの、Wayback Machine にある最後の写し。なければ null。利用者のヘッダも Cookie も送らない。
    fn fetchCopy(e: *Engine, arena: Allocator, url: []const u8, timeout_ms: u32) Allocator.Error!?Copy {
        if (ssrf_proxy.isInternalHost(hostOf(url) orelse return null)) return null;
        const deadline = nowMs(e.io) + timeout_ms;
        if (try paper.Id.of(arena, url)) |id| if (try e.fetchOpenCopy(arena, url, id, deadline)) |found| return found;
        const remaining = deadline - nowMs(e.io);
        return if (remaining > 0) e.fetchArchived(arena, url, @intCast(remaining)) else null;
    }

    /// 論文の番号から、だれでも読める場所にある全文を取る。
    fn fetchOpenCopy(e: *Engine, arena: Allocator, url: []const u8, id: paper.Id, deadline: i64) Allocator.Error!?Copy {
        const doi = switch (id) {
            .doi => |doi| doi,
            .pii => |pii| try paper.parseDoi(arena, try e.readJson(arena, try arena.print("https://api.crossref.org/works?filter=alternative-id:{s}&select=DOI&rows=1", .{pii}), deadline) orelse return null) orelse return null,
        };
        const works = try e.readJson(arena, try arena.print("https://api.openalex.org/works/doi:{s}?select=locations", .{try sns.percentEncode(arena, doi)}), deadline) orelse return null;
        for (try paper.parseCopies(arena, works, hostOf(url).?)) |copy_url| {
            const remaining = deadline - nowMs(e.io);
            if (remaining <= 0) return null;
            const response = e.requestPlain(url, copy_url, @intCast(remaining), .{}) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                continue;
            };
            // 本文の代わりに、置き場所の案内の画面が返ることもある。
            if (!pdf.isPdf(response.content_type, response.body)) {
                http.freeResponse(e.gpa, response);
                continue;
            }
            if (try e.readCopy(response)) |page| return .{ .page = page, .at = null, .url = copy_url };
        }
        return null;
    }

    /// 公開 API の返事。`arena` のもの。
    fn readJson(e: *Engine, arena: Allocator, url: []const u8, deadline: i64) Allocator.Error!?[]const u8 {
        const remaining = deadline - nowMs(e.io);
        if (remaining <= 0) return null;
        const response = e.request(url, @intCast(remaining), .{ .accept_header = "application/json" }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        defer http.freeResponse(e.gpa, response);
        return if (response.status == 200) try arena.dupe(u8, response.body) else null;
    }

    /// 本文のそろったページだけを返す。断りの画面が写しとして残っていることもある。`response` を引き取る。
    fn readCopy(e: *Engine, response: types.HttpResponse) Allocator.Error!?Page {
        errdefer http.freeResponse(e.gpa, response);
        const extracted = extractResponse(e.gpa, response) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => {
                http.freeResponse(e.gpa, response);
                return null;
            },
        };
        var page = extracted.page(response);
        const decision = judge.decide(.{ .tier = .http, .outcome = .{ .page = .{ .response = page.response, .extract = page.extract } }, .remaining_ms = 0 });
        if (decision.action == .accept) return page;
        page.deinit(e.gpa);
        return null;
    }

    fn fetchArchived(e: *Engine, arena: Allocator, url: []const u8, timeout_ms: u32) Allocator.Error!?Copy {
        const deadline = nowMs(e.io) + timeout_ms;
        const list_url = try arena.print("https://web.archive.org/cdx/search/cdx?url={s}&output=json&fl=timestamp,original&filter=statuscode:200&limit=-1&fastLatest=true", .{try sns.percentEncode(arena, url)});
        const list = try e.readJson(arena, list_url, nowMs(e.io) + timeout_ms / 2) orelse return null;
        const found = try lastSnapshot(arena, list) orelse return null;
        const remaining = deadline - nowMs(e.io);
        if (remaining <= 0) return null;
        // `id_` は、Wayback の飾りのない、保存したときのままの本文。
        const copy_url = try arena.print("https://web.archive.org/web/{s}id_/{s}", .{ found.time, found.original });
        var response = e.request(copy_url, @intCast(remaining), .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        // 相対リンクは、元のサイトのものとして直す。
        const original = e.gpa.dupe(u8, found.original) catch |err| {
            http.freeResponse(e.gpa, response);
            return err;
        };
        e.gpa.free(response.final_url);
        response.final_url = original;
        const page = try e.readCopy(response) orelse return null;
        const t = found.time;
        return .{
            .page = page,
            .at = try arena.print("{s}-{s}-{s}T{s}:{s}:{s}Z", .{ t[0..4], t[4..6], t[6..8], t[8..10], t[10..12], t[12..14] }),
            .url = try arena.print("https://web.archive.org/web/{s}/{s}", .{ t, found.original }),
        };
    }

    /// 頼まれたサイトへの取得。利用者のヘッダ、Cookie、`--state-file` を付ける。
    fn requestAsUser(e: *Engine, url: []const u8, timeout_ms: u32, as: Visitor, options: http.FetchOptions) http.Error!types.HttpResponse {
        var jar: ?state.Jar = if (e.session) |s| try s.openJar(url) else null;
        defer if (jar) |*j| e.session.?.closeJar(j);
        var own = options;
        own.identity = as.identity;
        own.cookie_header = if (as.clearance) |found| found.cookie_header else null;
        own.user_agent_override = if (as.clearance) |found| found.user_agent else null;
        own.extra_headers = e.opts.headers;
        own.extra_cookie = e.opts.cookie;
        own.jar = if (jar) |*j| j else null;
        const token = e.tokenFor(url);
        const lines = try e.gpa.alloc([]const u8, e.opts.headers.len + 1);
        defer e.gpa.free(lines);
        if (token) |t| {
            @memcpy(lines[0..e.opts.headers.len], e.opts.headers);
            lines[e.opts.headers.len] = t.line;
            own.extra_headers = lines;
        }
        const response = try e.request(url, timeout_ms, own);
        // 受け取ったヘッダをそのまま返すサーバーでも、出力に載せない。
        if (token) |t| hideSecret(@constCast(response.body), t.value());
        errdefer http.freeResponse(e.gpa, response);
        if (jar) |j| try e.session.?.absorb(j);
        return response;
    }

    /// `page_url` のページが読むものを、利用者のヘッダも Cookie も付けずに取る。ページと違うオリジンでは内部アドレスを拒む。
    fn requestPlain(e: *Engine, page_url: []const u8, url: []const u8, timeout_ms: u32, options: http.FetchOptions) http.Error!types.HttpResponse {
        if (http.keepsSecrets(page_url, url)) return e.request(url, timeout_ms, options);
        // 名前の解決先はプロキシにしか分からないので、URL だけで分かるものを断る。
        const proxied = e.opts.proxies.len > 0;
        if (proxied and ssrf_proxy.isInternalHost(hostOf(url) orelse return error.InvalidUrl)) return error.BlockedAddress;
        return e.requestWithin(!proxied, url, timeout_ms, options);
    }

    fn request(e: *Engine, url: []const u8, timeout_ms: u32, options: http.FetchOptions) http.Error!types.HttpResponse {
        return e.requestWithin(e.opts.public_only, url, timeout_ms, options);
    }

    /// プロキシを使えないか、そのプロキシから宛先につなげなければ、時間が残っている間は次のプロキシで取り直す。
    fn requestWithin(e: *Engine, public_only: bool, url: []const u8, timeout_ms: u32, options: http.FetchOptions) http.Error!types.HttpResponse {
        const deadline = nowMs(e.io) + timeout_ms;
        var route: Route = try .init(e, url);
        defer route.deinit();
        var routed = options;
        while (true) {
            const picked = try route.next();
            routed.proxy = if (picked) |p| p.url else null;
            // 遅いだけの宛先と見分けられないので、控えがなければ最後まで待つ。
            routed.proxy_response_timeout_ms = if (picked != null and picked.?.has_spare) proxy_response_timeout_ms else null;
            const remaining: u31 = @intCast(std.math.clamp(deadline - nowMs(e.io), 1, std.math.maxInt(u31)));
            return e.requestOnce(public_only, url, remaining, routed) catch |err| {
                switch (err) {
                    error.ProxyFailed => e.proxies.reportFailure(e.io, picked.?.index),
                    // プロキシは動いているので、休ませない。
                    error.ProxyTargetFailed => {},
                    else => return err,
                }
                if (!route.hasMore() or nowMs(e.io) >= deadline) return err;
                continue;
            };
        }
    }

    fn requestOnce(e: *Engine, public_only: bool, url: []const u8, timeout_ms: u31, options: http.FetchOptions) http.Error!types.HttpResponse {
        var client = e.clients.take(e.io, public_only, options.identity) orelse try http.HttpClient.init(e.gpa, .{
            .identity = options.identity,
            .public_only = public_only,
            .max_body_bytes = (pdf.ExtractOptions{}).max_bytes,
        });
        defer e.clients.put(e.io, client);
        try client.resetForReuse(url, timeout_ms);
        return client.fetch(url, options);
    }

    /// 上流のプロキシのせいで開けないか、中身が欠けたら、時間が残っている間は次のプロキシで取り直す。
    fn fetchChrome(e: *Engine, tier: types.Tier, url: []const u8, timeout_ms: u32, passes: Passes) Allocator.Error!Fetched {
        if (e.opts.by_hand and !chrome.hasScreen(e.env)) return .{ .failed = .{ .kind = .network_error, .detail = "--by-hand には、窓を出せる画面が要ります(DISPLAY か WAYLAND_DISPLAY がありません)" } };
        const asked = nowMs(e.io) + timeout_ms;
        var deadline = asked;
        defer if (passes.queued_ms) |total| {
            total.* += deadline - asked;
        };
        const open_url = try browserUrl(e.gpa, url);
        defer e.gpa.free(open_url);
        var route: Route = try .init(e, url);
        defer route.deinit();
        while (true) {
            const picked = try route.next();
            var opened = try e.openPage(tier, open_url, &deadline, if (picked) |p| p.url else null, passes.collect);
            if (!opened.proxy_failed) return opened.fetched;
            e.proxies.reportFailure(e.io, picked.?.index);
            if (!route.hasMore() or deadline - nowMs(e.io) < judge.min_browser_ms) return opened.fetched;
            if (opened.fetched == .page) opened.fetched.page.deinit(e.gpa);
        }
    }

    const Opened = struct {
        fetched: Fetched,
        /// うまくいかなかったのは、上流のプロキシのせいらしい。
        proxy_failed: bool = false,
    };

    fn openPage(e: *Engine, tier: types.Tier, url: []const u8, deadline: *i64, upstream: ?[]const u8, need_clearance: bool) Allocator.Error!Opened {
        var result = e.chromeGet(tier, url, deadline, upstream, need_clearance) catch |err| {
            const kind: types.FailKind = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ChromeNotFound, error.ChromeSpawnFailed, error.ChromeExited, error.ChromeStartTimeout, error.ProfileDirFailed => .network_error,
                else => |fetch_err| chrome.failKind(fetch_err),
            };
            return .{ .fetched = .{ .failed = .{ .kind = kind, .detail = @errorName(err) } }, .proxy_failed = err == error.ProxyFailed };
        };
        errdefer result.deinit();
        if (e.session) |s| try s.replace(url, result.cookies);
        const response = result.response();
        // Chrome が返すのは閲覧画面の HTML で、文書の中身ではない。
        if (pdf.isPdf(response.content_type, "") or office.isOffice(response.content_type, "") != null) {
            result.deinit();
            return .{ .fetched = .{ .failed = .{ .kind = .unsupported_type, .detail = "PDF と Office の文書は HTTP の段だけで読めます" } } };
        }
        const upstream_failed = result.upstream_failed;
        const extracted = extract.extract(e.gpa, response.body, .{ .url = response.final_url, .keep_title = sns.isTitlePartOfPost(response.final_url) }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseFailed => {
                result.deinit();
                return .{ .fetched = .{ .failed = .{ .kind = .empty, .detail = @errorName(err) } }, .proxy_failed = upstream_failed };
            },
        };
        return .{
            .fetched = .{ .page = .{ .response = response, .extract = extracted, .is_html = true, .browser_result = result } },
            // 欠けていないページは、失敗した通信があっても、そのまま使う。
            .proxy_failed = upstream_failed and extracted.defect != .none,
        };
    }

    fn chromeGet(e: *Engine, tier: types.Tier, url: []const u8, deadline: *i64, upstream: ?[]const u8, need_clearance: bool) chrome.LaunchError!chrome.FetchResult {
        const cookies: []const state.CdpCookie = if (e.session) |s| try s.cdpCookies(url) else &.{};
        defer e.gpa.free(cookies);
        const options: chrome.FetchOptions = .{
            .timeout_ms = @intCast(@max(deadline.* - nowMs(e.io), 1)),
            .wait_for_selector = e.opts.wait_for,
            .extra_headers = e.opts.headers,
            .extra_cookie = e.opts.cookie,
            .cookies = cookies,
            .export_cookies = e.session != null,
            .upstream_proxy = upstream,
            .need_clearance = need_clearance,
            .by_hand = e.opts.by_hand,
            .resource_filter = if (e.opts.by_hand) .off else .smart,
            .observe_apis = mayUseApi(e.opts),
        };
        const shared: daemon.Request = .{ .url = url, .tier = tier, .public_only = e.opts.public_only, .options = options };
        // 一括取得は、自分で起動した 1 つの Chrome を使い回す。
        if (!e.opts.no_daemon and !e.opts.isBatch() and daemon.canUseDaemon(shared)) {
            if (e.via_daemon(e.gpa, shared)) |result| return result else |err| switch (err) {
                error.DaemonUnavailable => {},
                else => |fetch_err| return fetch_err,
            }
        }
        return e.browser.fetch(.{ .gpa = e.gpa, .io = e.io, .env = e.env, .public_only = e.opts.public_only, .by_hand = e.opts.by_hand }, tier, url, deadline, options);
    }
};

/// 写しの一覧の JSON から、最後の 200 の写しの時刻(`YYYYMMDDhhmmss`)と URL を読む。
fn lastSnapshot(arena: Allocator, json: []const u8) Allocator.Error!?struct { time: []const u8, original: []const u8 } {
    const rows = std.json.parseFromSliceLeaky([]const []const []const u8, arena, json, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    // 1 行目は列の名前。
    if (rows.len < 2 or rows[rows.len - 1].len < 2) return null;
    const time, const original = rows[rows.len - 1][0..2].*;
    if (time.len != 14 or std.mem.findNone(u8, time, "0123456789") != null or hostOf(original) == null) return null;
    return .{ .time = time, .original = original };
}

fn hideSecret(text: []u8, secret: []const u8) void {
    var pos: usize = 0;
    while (scan.findPos(text, pos, secret)) |at| : (pos = at + secret.len) @memset(text[at..][0..secret.len], '*');
}

fn isJsonText(gpa: Allocator, text: []const u8) bool {
    const start = std.mem.trimStart(u8, text, " \t\r\n");
    if (start.len == 0 or (start[0] != '{' and start[0] != '[')) return false;
    return std.json.validate(gpa, text) catch false;
}

/// 本文が見つかるとは限らない取得なので、次の段の時間を使わせない。
const max_endpoint_ms = 2_000;

/// スクリプトが Cookie を書いて同じページを読み直そうとしたなら、そのとき送る Cookie。Cookie が使えることだけを
/// 確かめる検査は、これで越えられる。
fn reloadCookies(arena: Allocator, drawn: js_dom.JsResult, page_url: []const u8, clearance: ?cache.ClearanceEntry, now: i64) Allocator.Error!?[]const u8 {
    const target = drawn.navigation orelse return null;
    if (!std.mem.eql(u8, std.mem.sliceTo(target, '#'), std.mem.sliceTo(page_url, '#'))) return null;
    const host = hostOf(page_url) orelse return null;
    var jar: state.State = try .init(arena);
    defer jar.deinit();
    for (drawn.cookies) |line| {
        const cookie = try writtenCookie(arena, line, host, now) orelse continue;
        jar.put(cookie, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidCookie => {}, // ブラウザも受け付けない。
        };
    }
    const written = try jar.cookieHeader(arena, page_url, now) orelse return null;
    const found = clearance orelse return written;
    return try arena.print("{s}; {s}", .{ written, found.cookie_header });
}

/// `host` のページが `document.cookie` に書いた 1 行。Cookie を消すためのものなら null。
fn writtenCookie(arena: Allocator, line: []const u8, host: []const u8, now: i64) Allocator.Error!?state.Cookie {
    var parts = std.mem.splitScalar(u8, line, ';');
    const name, const value = std.mem.cutScalar(u8, parts.first(), '=') orelse return null;
    var cookie: state.Cookie = .{ .name = std.mem.trim(u8, name, " \t"), .value = std.mem.trim(u8, value, " \t"), .domain = host };
    if (cookie.value.len == 0) return null;
    var gone_by_age: ?bool = null;
    var gone_by_date = false;
    // 同じ属性が 2 つあれば後のものを、読めない値の属性はないものとして扱う(RFC 6265 の 5.2)。
    while (parts.next()) |part| {
        const key, const raw = std.mem.cutScalar(u8, part, '=') orelse .{ part, "" };
        const attribute = std.mem.trim(u8, key, " \t");
        const setting = std.mem.trim(u8, raw, " \t");
        if (std.ascii.eqlIgnoreCase(attribute, "secure")) {
            cookie.secure = true;
        } else if (std.ascii.eqlIgnoreCase(attribute, "domain")) {
            const domain = std.mem.cutPrefix(u8, setting, ".") orelse setting;
            cookie.domain = if (domain.len == 0) host else try arena.print(".{s}", .{domain});
        } else if (std.ascii.eqlIgnoreCase(attribute, "path")) {
            // 省いたときの範囲は、読み直すページをいつも含む。
            cookie.path = if (std.mem.startsWith(u8, setting, "/")) setting else "/";
        } else if (std.ascii.eqlIgnoreCase(attribute, "max-age")) {
            const digits = std.mem.cutPrefix(u8, setting, "-") orelse setting;
            if (digits.len == 0 or std.mem.findNone(u8, digits, "0123456789") != null) continue;
            gone_by_age = digits.len < setting.len or std.mem.findNone(u8, digits, "0") == null;
        } else if (std.ascii.eqlIgnoreCase(attribute, "expires")) {
            const at = curl_getdate(try arena.dupeSentinel(u8, setting, 0), null);
            if (at != -1) gone_by_date = at <= now;
        }
    }
    // 両方あれば `Max-Age` が勝つ。
    return if (gone_by_age orelse gone_by_date) null else cookie;
}

/// `01-Jan-1970` や `UTC` のような、Cookie でよく見る書き方も読む。1970 年からの秒。読めなければ -1。
extern "c" fn curl_getdate(text: [*:0]const u8, unused: ?*const anyopaque) i64;

/// これより長い本文のある `<frameset>` のページは、フレームを取らずにそのまま使う。
const max_frameset_chars = 1_000;
/// 通信の一部に失敗したスクリプトの本文を、欠けていないと認める長さ。
const min_partial_chars = 500;

/// ページが自分の一部として求める取得。スクリプトは信用できないので、ページと違うオリジンでは内部アドレスへの
/// 接続を必ず拒み、利用者のヘッダと Cookie を渡さない。
const Subrequests = struct {
    engine: *Engine,
    page_url: []const u8,
    deadline: i64,
    as: Visitor = .{},
    /// ページが WAF の検査を読み込もうとした。
    met_check: bool = false,
    /// 読まなかった広告と計測。本文を描かないので、足りないものに数えない。
    ads: u32 = 0,

    fn request(s: *const Subrequests, url: []const u8, options: http.FetchOptions) http.Error!types.HttpResponse {
        const e = s.engine;
        const remaining = s.deadline - nowMs(e.io);
        if (remaining <= 0) return error.Timeout;
        if (http.keepsSecrets(s.page_url, url)) return e.requestAsUser(url, @intCast(remaining), s.as, options);
        var plain = options;
        plain.identity = s.as.identity;
        return e.requestPlain(s.page_url, url, @intCast(remaining), plain);
    }

    /// `js_dom.FetchCallback`。
    fn answer(ctx: *anyopaque, arena: Allocator, method: []const u8, url: []const u8, body: ?[]const u8) anyerror!js_dom.SubResponse {
        const s: *Subrequests = @ptrCast(@alignCast(ctx));
        // 本文を描かないものに、通信の数を使わせない。
        if (chrome.isWafCheck(url)) {
            s.met_check = true;
            return error.Skipped;
        }
        if (chrome.isAd(url) or isWithin(hostOf(url) orelse "", "cloudflareinsights.com")) {
            s.ads += 1;
            return error.Skipped;
        }
        const posting = std.mem.eql(u8, method, "POST");
        if (!posting and !std.mem.eql(u8, method, "GET")) return error.UnsupportedMethod;
        const response = try s.request(url, .{ .accept_header = "*/*", .post = if (posting) .{ .body = body orelse "" } else null });
        defer http.freeResponse(s.engine.gpa, response);
        return .{
            .status = response.status,
            .body = try arena.dupe(u8, response.body),
            .content_type = try arena.dupe(u8, response.content_type),
            .url = try arena.dupe(u8, response.final_url),
        };
    }

    /// 200 で届いた本文。gzip のファイルは展開する。届かないか読めなければ null。
    fn get(s: *const Subrequests, arena: Allocator, url: []const u8) Allocator.Error!?[]const u8 {
        const response = s.request(url, .{ .accept_header = "*/*" }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
        defer http.freeResponse(s.engine.gpa, response);
        if (response.status != 200) return null;
        if (!std.mem.startsWith(u8, response.body, "\x1f\x8b")) return try arena.dupe(u8, response.body);
        var input: Io.Reader = .fixed(response.body);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var inflate: std.compress.flate.Decompress = .init(&input, .gzip, &window);
        return inflate.reader.allocRemaining(arena, .limited(max_sitemap_bytes)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ReadFailed, error.StreamTooLong => null,
        };
    }
};

/// 展開したサイトマップの大きさの上限。sitemaps.org が決めた値。
const max_sitemap_bytes = 50 * 1024 * 1024;

/// 1 回の取得で、プロキシを順に替えていく。同じプロキシは 2 度使わない。
const Route = struct {
    engine: *Engine,
    url: []const u8,
    /// プロキシを使わなければ空。
    tried: []bool,

    fn init(engine: *Engine, url: []const u8) Allocator.Error!Route {
        const tried = try engine.gpa.alloc(bool, engine.opts.proxies.len);
        @memset(tried, false);
        return .{ .engine = engine, .url = url, .tried = tried };
    }

    fn deinit(r: *Route) void {
        r.engine.gpa.free(r.tried);
    }

    /// プロキシを使わなければ null。
    fn next(r: *Route) Allocator.Error!?proxy.ProxyPool.Pick {
        const picked = try r.engine.proxies.pick(r.engine.io, r.url, r.tried) orelse return null;
        r.tried[picked.index] = true;
        return picked;
    }

    fn hasMore(r: Route) bool {
        return std.mem.findScalar(bool, r.tried, false) != null;
    }
};

/// 取得が分け合うプロキシの一覧。`ProxyPool` は排他をしないので、ここで守る。
const Proxies = struct {
    lock: Io.Mutex = .init,
    /// null なら直接つなぐ。
    pool: ?proxy.ProxyPool,

    /// 返した URL は `pool` を片付けるまで使える。
    fn pick(p: *Proxies, io: Io, url: []const u8, tried: []const bool) Allocator.Error!?proxy.ProxyPool.Pick {
        if (p.pool == null) return null;
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        return try p.pool.?.pick(hostOf(url) orelse "", nowMs(io), tried);
    }

    fn reportFailure(p: *Proxies, io: Io, index: usize) void {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        p.pool.?.reportFailure(index, nowMs(io));
    }
};

/// 使っていない `HttpClient`。取得の間だけ 1 つ借りるので、数は同時に動くワーカーの数を超えない。
/// 最後に返したものから貸す。続けて取るワーカーは、つないだままの接続と TLS セッションを使える。
const HttpClients = struct {
    lock: Io.Mutex = .init,
    idle: [cli.max_concurrency]http.HttpClient = undefined,
    len: usize = 0,

    fn take(s: *HttpClients, io: Io, public_only: bool, identity: types.Identity) ?http.HttpClient {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        var i = s.len;
        while (i > 0) {
            i -= 1;
            if (s.idle[i].public_only != public_only or s.idle[i].identity != identity) continue;
            const client = s.idle[i];
            s.len -= 1;
            std.mem.copyForwards(http.HttpClient, s.idle[i..s.len], s.idle[i + 1 .. s.len + 1]);
            return client;
        }
        return null;
    }

    /// 置き場所がなければ片付ける。
    fn put(s: *HttpClients, io: Io, client: http.HttpClient) void {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (s.len == s.idle.len) {
            var extra = client;
            return extra.deinit();
        }
        s.idle[s.len] = client;
        s.len += 1;
    }

    fn deinit(s: *HttpClients) void {
        for (s.idle[0..s.len]) |*client| client.deinit();
        s.len = 0;
    }
};

/// 1 つの Chrome で同時に開くページの数。1 ページで 50〜300 MiB 増え、2 ページでは 512 MiB を超える。
const browser_pages = 1;
/// 一括取得の途中で止まった Chrome を、いつまでも待たない。
const max_queue_ms = 10 * 60 * 1_000;

/// すべての取得が分け合う 1 つの Chrome。段を替えるときは、使っている取得がなくなるのを待って作り直す。
/// Chrome は起動したスレッドと一緒に終わる。`Io` のスレッドは `main` が戻るまで残るので、どの取得から起動してもよい。
/// `Browser` は `chrome.Browser`。テストでは、落ちる場面を作れる偽物に替える。
fn SharedBrowser(comptime Browser: type) type {
    return struct {
        browser: ?*Browser = null,
        tier: types.Tier = .browser,
        /// 接続が切れたと分かった Chrome。次に使う取得が作り直す。
        gone: std.atomic.Value(?*Browser) = .init(null),
        /// `browser` と `tier` を読み書きする権利。段を替えたい取得は、これを持ったまま席が空くのを待つ。
        /// その間は新しい取得が席に着けないので、いつまでも待たされることはない。
        gate: Io.Semaphore = .{ .permits = 1 },
        /// 使っている取得の数だけ減る。全部つかめば、だれも使っていない。
        seats: Io.Semaphore = .{ .permits = browser_pages },

        const Self = @This();
        const Setup = struct { gpa: Allocator, io: Io, env: *const std.process.Environ.Map, public_only: bool, by_hand: bool = false };

        /// Chrome が落ちたら、片付けて起動し直し、1 回だけやり直す。2 回目も落ちたら、ページのせいと見て諦める。
        /// 時間の上限は `options` でなく `deadline` で決める。席が空くのを待った分は、`deadline` を延ばす。
        fn fetch(s: *Self, setup: Setup, tier: types.Tier, url: []const u8, deadline: *i64, options: chrome.FetchOptions) chrome.LaunchError!chrome.FetchResult {
            return s.attempt(setup, tier, url, deadline, options) catch |err| switch (err) {
                error.BrowserGone, error.ChromeExited => {
                    std.log.info("Chrome が途中で終了したので、起動し直します: {s}", .{@errorName(err)});
                    return s.attempt(setup, tier, url, deadline, options);
                },
                else => err,
            };
        }

        fn attempt(s: *Self, setup: Setup, tier: types.Tier, url: []const u8, deadline: *i64, options: chrome.FetchOptions) chrome.LaunchError!chrome.FetchResult {
            const browser = try s.acquire(setup, tier, deadline);
            defer s.seats.post(setup.io);
            var timed = options;
            timed.timeout_ms = @intCast(@max(deadline.* - nowMs(setup.io), 1));
            return browser.fetch(setup.gpa, url, timed) catch |err| {
                // 落ちた Chrome を、残りのページに使わせない。
                if (err == error.BrowserGone) s.gone.store(browser, .release);
                return err;
            };
        }

        /// 使い終わったら `seats` に 1 つ返す。
        fn acquire(s: *Self, setup: Setup, tier: types.Tier, deadline: *i64) chrome.LaunchError!*Browser {
            const io = setup.io;
            const asked = nowMs(io);
            const until: Io.Timeout = .{ .deadline = .{ .raw = .fromNanoseconds(@as(i96, asked + max_queue_ms) * std.time.ns_per_ms), .clock = .awake } };
            try s.gate.waitTimeout(io, until);
            defer s.gate.post(io);
            if (s.browser) |b| if (s.tier == tier and s.gone.load(.acquire) != b) {
                try s.seats.waitTimeout(io, until);
                deadline.* += nowMs(io) - asked;
                return b;
            };

            var held: usize = 0;
            errdefer for (0..held) |_| s.seats.post(io);
            while (held < browser_pages) : (held += 1) try s.seats.waitTimeout(io, until);
            deadline.* += nowMs(io) - asked;
            s.close();
            const browser = try Browser.launch(setup.gpa, io, setup.env, .{
                .screen = if (tier == .browser) .headless else if (setup.by_hand) .window else .unseen,
                .max_contexts = browser_pages,
                .startup_timeout_ms = @intCast(std.math.clamp(deadline.* - nowMs(io), 1, 15_000)),
                .public_only = setup.public_only,
            });
            s.browser = browser;
            s.tier = tier;
            // 自分の席だけを残す。
            for (1..held) |_| s.seats.post(io);
            return browser;
        }

        /// 使っている取得があってはならない。
        fn close(s: *Self) void {
            if (s.browser) |b| b.deinit();
            s.browser = null;
            s.gone.store(null, .release);
        }
    };
}

/// old.reddit.com はブラウザで開くと必ずログイン画面になる。同じページが www では読める。
fn browserUrl(gpa: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const old = "https://old.reddit.com/";
    if (!std.ascii.startsWithIgnoreCase(url, old)) return gpa.dupe(u8, url);
    return std.mem.concat(gpa, u8, &.{ "https://www.reddit.com/", url[old.len..] });
}

/// 本文は抽出済みなので、応答には頼まれた URL だけを残す。
fn snsResponse(gpa: Allocator, url: []const u8) Allocator.Error!types.HttpResponse {
    const final_url = try gpa.dupe(u8, url);
    return .{ .status = 200, .final_url = final_url, .content_type = "", .headers_raw = "", .body = "", .elapsed_ms = 0 };
}

/// `page` は `extract` に任せるもの。
const BodyKind = enum { page, text, binary };

/// HTML でない本文を HTML として読むと、画像や PDF のバイト列が本文に見えてしまう。
fn bodyKind(content_type: []const u8) BodyKind {
    const essence = std.mem.trim(u8, std.mem.sliceTo(content_type, ';'), " ");
    const ends = std.ascii.endsWithIgnoreCase;
    if (essence.len == 0 or ends(essence, "html") or ends(essence, "xml")) return .page;
    if (ends(essence, "/json") or ends(essence, "+json")) return .page;
    if (std.ascii.startsWithIgnoreCase(essence, "text/")) return .text;
    for ([_][]const u8{ "json", "javascript", "yaml", "x-ndjson" }) |name| if (ends(essence, name)) return .text;
    return .binary;
}

/// `application/x-sh` や `application/octet-stream` で届くスクリプトと設定は、種類の名前では見分けられない。
/// 圧縮ファイルや実行ファイルは、UTF-8 として読めないか、文章には現れない制御文字を含む。
/// 画像や Office の文書だと名乗るものが文字なら、頼んだものとは別のページが届いている。
fn isPlainText(content_type: []const u8, body: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(content_type, "application/") or std.ascii.startsWithIgnoreCase(content_type, "application/vnd.")) return false;
    if (body.len == 0 or !std.unicode.utf8ValidateSlice(body)) return false;
    return for (body) |c| {
        if (std.ascii.isControl(c) and !std.ascii.isWhitespace(c) and c != 0x1b) break false;
    } else true;
}

const Extracted = struct {
    result: types.ExtractResult,
    /// `result.defect` の詳しい理由。
    detail: []const u8 = "",
    is_html: bool = false,
    /// 本文は Markdown ではなく、ソースコードや設定、API の応答などの、届いた文字そのもの。
    is_literal: bool = false,
    /// `result` と同じく `gpa` のもの。
    author: []const u8 = "",
    meta: ?metadata.Metadata = null,

    /// `found` と `response` の持ち主を `Page` に移す。
    fn page(found: Extracted, response: types.HttpResponse) Page {
        return .{ .response = response, .extract = found.result, .detail = found.detail, .is_html = found.is_html, .is_literal = found.is_literal, .author = found.author, .meta = found.meta };
    }
};

fn extractResponse(gpa: Allocator, response: types.HttpResponse) extract.Error!Extracted {
    // 違う種類の名前で届く PDF や Office の文書を、バイト列のまま本文にしない。
    if (try extractPdf(gpa, response)) |found| return found;
    if (try extractOffice(gpa, response)) |found| return found;
    if (std.mem.startsWith(u8, response.body, "PK\x03\x04")) return .{ .result = try plainResult(gpa, "", "", .unsupported_type), .detail = "ZIP" };
    const declared = bodyKind(response.content_type);
    const kind: BodyKind = if (declared == .binary and isPlainText(response.content_type, response.body)) .text else declared;
    if (kind == .page) {
        const is_html = !extract.isJson(response.content_type);
        var meta: ?metadata.Metadata = null;
        errdefer if (meta) |m| m.deinit();
        const result = try extract.extract(gpa, response.body, .{
            .url = response.final_url,
            .content_type = response.content_type,
            .metadata_out = if (is_html) &meta else null,
        });
        return .{ .result = result, .is_html = is_html, .meta = meta };
    }
    const decoded = if (kind == .text and extract.needsDecoding(response.body)) lexbor.decodeToUtf8(gpa, response.body, response.content_type) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseFailed => null,
    } else null;
    defer if (decoded) |text| gpa.free(text);
    const text = if (kind == .text) std.mem.trim(u8, decoded orelse response.body, " \t\r\n") else "";
    const title = if (http.isMarkdown(response.content_type)) markdownTitle(text) else "";
    return .{
        .result = try plainResult(gpa, title, text, if (kind == .binary) .unsupported_type else if (text.len == 0) .empty else .none),
        .is_literal = kind == .text and !http.isMarkdown(response.content_type) and !isMarkdownUrl(response.final_url),
    };
}

/// GitHub の raw は、`README.md` も `text/plain` で返す。
fn isMarkdownUrl(url: []const u8) bool {
    const path = url[0 .. std.mem.findAny(u8, url, "?#") orelse url.len];
    return std.ascii.endsWithIgnoreCase(path, ".md") or std.ascii.endsWithIgnoreCase(path, ".markdown");
}

fn plainResult(gpa: Allocator, title: []const u8, markdown: []const u8, defect: types.FailKind) Allocator.Error!types.ExtractResult {
    const owned_title = try gpa.dupe(u8, title);
    errdefer gpa.free(owned_title);
    return .{
        .title = owned_title,
        .markdown = try gpa.dupe(u8, markdown),
        .text_len = markdown.len,
        .heading_count = 0,
        .used_rsc = false,
        .defect = defect,
    };
}

/// PDF でなければ null。読めない PDF は `unsupported_type` にする。
fn extractPdf(gpa: Allocator, response: types.HttpResponse) Allocator.Error!?Extracted {
    if (!pdf.isPdf(response.content_type, response.body)) return null;
    var found = pdf.extract(gpa, response.body, .{}) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        // 途中に `%PDF-1` と書いてあるだけの、PDF を説明するページ。
        const starts_as_pdf = pdf.isPdf(response.content_type, "") or std.mem.startsWith(u8, std.mem.trimStart(u8, response.body, " \t\r\n"), "%PDF-");
        if (err == error.InvalidPdf and !starts_as_pdf) return null;
        return .{ .result = try plainResult(gpa, "", "", .unsupported_type), .detail = @errorName(err) };
    };
    defer found.deinit(gpa);
    const title = found.title orelse markdownTitle(found.markdown);
    const author = try gpa.dupe(u8, found.author orelse "");
    errdefer gpa.free(author);
    if (found.image_only_pages == 0) return .{ .result = try plainResult(gpa, title, found.markdown, .none), .author = author };
    // 欠けていることを、読む側に黙っていない。
    const noted = try std.fmt.allocPrint(gpa, "{s}\n\n> 注意: 全 {d} ページのうち {d} ページは画像だけなので、文字を読み取れていません。\n", .{
        std.mem.trimEnd(u8, found.markdown, "\n"), found.page_count, found.image_only_pages,
    });
    defer gpa.free(noted);
    return .{ .result = try plainResult(gpa, title, noted, .none), .author = author };
}

/// Office の文書でなければ null。読めないものは `unsupported_type` にする。
fn extractOffice(gpa: Allocator, response: types.HttpResponse) Allocator.Error!?Extracted {
    if (response.body.len == 0) return null;
    const kind = office.isOffice(response.content_type, response.body) orelse return null;
    var found = office.extract(gpa, response.body, kind) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge, error.EncryptedOffice, error.EmptyOffice, error.InvalidOffice => return .{ .result = try plainResult(gpa, "", "", .unsupported_type), .detail = @errorName(err) },
    };
    defer found.deinit(gpa);
    const author = try gpa.dupe(u8, found.author orelse "");
    errdefer gpa.free(author);
    return .{ .result = try plainResult(gpa, found.title orelse markdownTitle(found.markdown), found.markdown, .none), .author = author };
}

/// 先頭の front matter にある `title:`。なければ最初の `# ` の見出し。
fn markdownTitle(text: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var in_front_matter = std.mem.startsWith(u8, text, "---\n") or std.mem.startsWith(u8, text, "---\r\n");
    if (in_front_matter) _ = lines.next();
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (in_front_matter) {
            if (std.mem.eql(u8, line, "---")) in_front_matter = false;
            if (std.mem.cutPrefix(u8, line, "title:")) |title| return std.mem.trim(u8, title, " \t\"'");
        } else if (std.mem.cutPrefix(u8, line, "# ")) |title| return std.mem.trim(u8, title, " \t");
    }
    return "";
}

// テスト。ネットワークも Chrome も使わない。

const testing = std.testing;
const test_url = "https://example.com/a";
const article = "<title>題名</title><main><h1>見出し</h1><p>" ++
    "本文がここにあります。取得した本文は、見出しと段落と一緒に出力されます。短すぎるページだと判定されない長さにしておきます。" ++ "</p></main>";

test "at most as many pages as there are places send requests at once" {
    const Site = struct {
        places: Io.Semaphore = .{ .permits = 2 },
        asking: std.atomic.Value(u32) = .init(0),
        most: std.atomic.Value(u32) = .init(0),

        fn visit(site: *@This(), io: Io) void {
            var place: Place = .{ .places = &site.places };
            defer place.give(io);
            for (0..50) |_| {
                _ = place.take(io);
                _ = place.take(io);
                _ = site.most.fetchMax(site.asking.fetchAdd(1, .seq_cst) + 1, .seq_cst);
                std.Thread.yield() catch {};
                _ = site.asking.fetchSub(1, .seq_cst);
                place.give(io);
                place.give(io);
            }
        }
    };
    var site: Site = .{};
    var workers: [6]std.Thread = undefined;
    for (&workers) |*worker| worker.* = try .spawn(.{}, Site.visit, .{ &site, testing.io });
    for (workers) |worker| worker.join();
    try testing.expect(site.most.load(.seq_cst) <= 2);
    try testing.expectEqual(2, site.places.permits);
}

/// 段ごとに決めた応答を返す。
const FakeEngine = struct {
    /// null の段を呼ぶと失敗させる。
    http: ?Reply = null,
    /// `http` のページのスクリプトが描いたもの。
    js: ?Reply = null,
    browser: ?Reply = null,
    headed: ?Reply = null,
    /// 覚えた API が返すもの。
    api: ?Reply = null,
    /// 消えたページの写し。
    archived: ?[]const u8 = null,
    /// 代替表現が返すもの。null なら、代替表現を開けないことにする。
    alternate: ?Reply = null,
    /// 代替表現が移った先。
    alternate_moved_to: ?[]const u8 = null,
    /// 最後に頼まれた代替表現の URL。`Fixture.arena` のもの。
    alternate_url: ?[]const u8 = null,
    alternate_calls: usize = 0,
    calls: usize = 0,
    /// あれば、ほかの名乗りの HTTP 段は 403 を受け取る。
    welcome: ?types.Identity = null,
    /// 最後の HTTP 段の名乗り。
    identity: ?types.Identity = null,
    /// 最後の HTTP 段が Cookie を受け取ったか。
    replayed: bool = false,
    /// 最後のブラウザ段が、検査を通った証しを頼まれたか。
    collected: bool = false,
    paused_ms: u64 = 0,
    places: ?*Io.Semaphore = null,

    const Reply = union(enum) {
        page: struct {
            status: u16 = 200,
            body: []const u8,
            content_type: []const u8 = "text/html",
            /// ブラウザ段が Cloudflare の検査を通ったことにする。
            cleared: bool = false,
            /// ブラウザ段のページが読んだ JSON。
            observed: []const chrome.ObservedApi = &.{},
            js_clean_idle: bool = false,
        },
        failed: types.FailKind,
    };

    fn pause(e: *FakeEngine, wait_ms: u64) void {
        e.paused_ms += wait_ms;
    }

    fn fetch(e: *FakeEngine, tier: types.Tier, url: []const u8, _: u32, passes: Passes) Allocator.Error!Fetched {
        e.calls += 1;
        if (tier == .http) {
            e.replayed = passes.as.clearance != null;
            e.identity = passes.as.identity;
        }
        if (tier.atLeast(.browser)) e.collected = passes.collect;
        const gpa = testing.allocator;
        const reply = switch (tier) {
            .http => if (e.welcome != null and e.welcome != passes.as.identity) @as(?Reply, .{ .page = .{ .status = 403, .body = "denied" } }) else e.http,
            .js => e.js,
            .browser => e.browser,
            .headed => e.headed,
        } orelse return .{ .failed = .{ .kind = .network_error, .detail = "想定外の段" } };
        const page = switch (reply) {
            .failed => |kind| return .{ .failed = .{ .kind = kind, .detail = "Fake" } },
            .page => |p| p,
        };
        if (page.cleared or page.observed.len > 0) {
            var result = try fakeChromeResult(gpa, url, page.body);
            result.observed_apis = page.observed;
            if (page.cleared) result.clearance = .{ .cookie_header = "cf_clearance=dummy", .user_agent = "UA", .ttl_secs = 1800 };
            const response = result.response();
            const extracted = extractResponse(gpa, response) catch return error.OutOfMemory;
            var fetched = extracted.page(response);
            fetched.browser_result = result;
            return .{ .page = fetched };
        }
        const response: types.HttpResponse = .{
            .status = page.status,
            .final_url = try gpa.dupe(u8, url),
            .content_type = try gpa.dupe(u8, page.content_type),
            .headers_raw = try gpa.dupe(u8, ""),
            .body = try gpa.dupe(u8, page.body),
            .elapsed_ms = 0,
        };
        const extracted = extractResponse(gpa, response) catch return error.OutOfMemory;
        var fetched = extracted.page(response);
        fetched.js_clean_idle = page.js_clean_idle;
        return .{ .page = fetched };
    }

    fn fetchApi(e: *FakeEngine, api: cache.DistilledApi, page_url: []const u8, _: u32) Allocator.Error!Fetched {
        e.calls += 1;
        const reply = e.api orelse return .{ .failed = .{ .kind = .network_error, .detail = "想定外の API" } };
        const body = switch (reply) {
            .failed => |kind| return .{ .failed = .{ .kind = kind, .detail = "Fake" } },
            .page => |p| p.body,
        };
        const response: types.HttpResponse = .{ .status = 200, .final_url = api.api_url, .content_type = "", .headers_raw = "", .body = body, .elapsed_ms = 0 };
        const rule: distill.Rule = .{ .host = "", .api_url = api.api_url, .min_chars = api.min_chars };
        const found = distill.replay(testing.allocator, rule, response, page_url) catch return .{ .failed = .{ .kind = .thin, .detail = "Drifted" } };
        return .{ .page = .{ .response = try snsResponse(testing.allocator, page_url), .extract = found } };
    }

    fn fetchCopy(e: *FakeEngine, _: Allocator, url: []const u8, _: u32) Allocator.Error!?Copy {
        e.calls += 1;
        e.http = .{ .page = .{ .body = e.archived orelse return null } };
        const fetched = try e.fetch(.http, url, 0, .{});
        return .{ .page = fetched.page, .at = "2020-01-02T03:04:05Z", .url = "https://web.archive.org/web/20200102030405/" ++ test_url };
    }

    fn fetchAlternate(e: *FakeEngine, _: []const u8, url: []const u8, _: u32, as: Visitor) Allocator.Error!?Fetched {
        var alternate: FakeEngine = .{ .http = e.alternate orelse return null };
        e.alternate_url = url;
        e.alternate_calls += 1;
        return try alternate.fetch(.http, e.alternate_moved_to orelse url, 0, .{ .as = as });
    }

    fn runScripts(e: *FakeEngine, shell: Page, timeout_ms: u32, as: Visitor) Allocator.Error!Fetched {
        return e.fetch(.js, shell.response.final_url, timeout_ms, .{ .as = as });
    }
};

fn fakeChromeResult(gpa: Allocator, url: []const u8, html: []const u8) Allocator.Error!chrome.FetchResult {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const final_url = try arena.allocator().dupe(u8, url);
    return .{
        .arena = arena,
        .html = html,
        .final_url = final_url,
        .content_type = "text/html",
        .status = 200,
        .elapsed_ms = 0,
        .waf_vendor = .none,
    };
}

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    store: cache.CacheStore,
    engine: FakeEngine = .{},

    fn init() !Fixture {
        return .{ .arena = .init(testing.allocator), .store = try .open(":memory:") };
    }

    fn deinit(f: *Fixture) void {
        f.store.close();
        f.arena.deinit();
    }

    fn run(f: *Fixture, opts: cli.AutoOptions) !cli.Report {
        return f.call(f.store, opts);
    }

    fn call(f: *Fixture, store: ?cache.CacheStore, opts: cli.AutoOptions) !cli.Report {
        return runAuto(f.arena.allocator(), testing.allocator, testing.io, store, f.store, &f.engine, opts);
    }

    fn putAged(f: *Fixture, age_hours: i64) !void {
        try f.store.put(test_url, cache_format, .{
            .title = "古い題名",
            .markdown = "古い本文",
            .final_url = test_url,
            .status = 200,
            .tier = .http,
            .fetched_at = Io.Timestamp.now(testing.io, .real).toSeconds() - age_hours * 3600,
        });
    }
};

test "HTTP で取れたページは保存され、2 回目は取得しない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    const first = try f.run(.{ .url = test_url });
    try testing.expectEqual(types.CacheSource.live, first.source.?);
    try testing.expectEqualStrings("題名", first.title);
    try testing.expect(scan.find(first.markdown, "本文がここにあります。") != null);
    // 出力形式が違っても同じ 1 件を使う。
    const second = try f.run(.{ .url = test_url, .format = .json });
    try testing.expectEqual(types.CacheSource.cached, second.source.?);
    try testing.expectEqualStrings(first.markdown, second.markdown);
    try testing.expectEqual(@as(usize, 1), f.engine.calls);
}

test "空の HTTP 応答はブラウザ段へ上がり、次は最初からブラウザ段で始める" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "<script>var a = {}</script>" } };
    f.engine.js = .{ .failed = .empty };
    f.engine.browser = .{ .page = .{ .body = article } };
    const first = try f.run(.{ .url = test_url });
    try testing.expect(first.ok());
    try testing.expectEqual(types.Tier.browser, first.tier.?);
    try testing.expectEqual(@as(usize, 3), first.attempts.len);
    try testing.expectEqual(types.FailKind.empty, first.attempts[0].defect);
    const second = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expectEqual(@as(usize, 1), second.attempts.len);
    try testing.expectEqual(types.Tier.browser, second.attempts[0].tier);
}

test "代替表現の候補は、amphtml、output、print、/print/、翻訳、アーカイブの順に並び、重複しない" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opts: cli.AutoOptions = .{ .url = "" };
    const test_translated = "https://example-com.translate.goog/a?_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja";
    const test_archived = "https://archive.ph/newest/" ++ test_url;
    const Case = struct { []const u8, []const u8, []const []const u8 };
    for ([_]Case{
        .{ "https://www.example.com/a", "<link rel=\"AMPHTML\" href=\"/amp/a?x=1&amp;y=2\">", &.{ "https://www.example.com/amp/a?x=1&y=2", "https://archive.ph/newest/https://www.example.com/a", "https://www-example-com.translate.goog/a?_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja", "https://www.example.com/a?output=1", "https://www.example.com/a?print=1", "https://www.example.com/a/print/" } },
        .{ "https://www.example.com/a", "<link rel=amphtml href=//amp.example.com/a>", &.{ "https://amp.example.com/a", "https://archive.ph/newest/https://www.example.com/a", "https://www-example-com.translate.goog/a?_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja", "https://www.example.com/a?output=1", "https://www.example.com/a?print=1", "https://www.example.com/a/print/" } },
        .{ "https://example.com/a/?q=1#top", "", &.{ "https://archive.ph/newest/https://example.com/a/?q=1", "https://example-com.translate.goog/a/?q=1&_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja", "https://example.com/a/?q=1&output=1", "https://example.com/a/?q=1&print=1", "https://example.com/a/print/?q=1" } },
        .{ "https://example.com", "", &.{ "https://archive.ph/newest/https://example.com", "https://example-com.translate.goog/?_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja", "https://example.com?output=1", "https://example.com?print=1", "https://example.com/print/" } },
        // 自分自身、ほかの候補と同じもの、ほかのサイト、開けないもの。
        .{ test_url, "<link rel=amphtml href=/a>", &.{ test_archived, test_translated, test_url ++ "?output=1", test_url ++ "?print=1", test_url ++ "/print/" } },
        // amp の URL が `?print=1` そのものなので、あとの `?print=1` は重複で消える。
        .{ test_url, "<link rel=amphtml href='/a?print=1'>", &.{ test_url ++ "?print=1", test_archived, test_translated, test_url ++ "?output=1", test_url ++ "/print/" } },
        .{ test_url, "<link rel=amphtml href=https://other.test/a>", &.{ test_archived, test_translated, test_url ++ "?output=1", test_url ++ "?print=1", test_url ++ "/print/" } },
        .{ test_url, "<link rel=amphtml href=javascript:x>", &.{ test_archived, test_translated, test_url ++ "?output=1", test_url ++ "?print=1", test_url ++ "/print/" } },
    }) |case| {
        const urls = try alternateUrls(arena, case[0], case[0], case[1], opts, true);
        try testing.expectEqual(case[2].len, urls.len);
        for (case[2], urls) |expected, url| try testing.expectEqualStrings(expected, url);
    }
    // 利用者の Cookie は、別のホストへ送れない。
    var private = opts;
    private.cookie = "a=1";
    try testing.expectEqual(3, (try alternateUrls(arena, test_url, test_url, "<link rel=amphtml href=https://amp.example.com/a>", private, false)).len);

    // 断られたときは、同じホストの推測より写しを先に置く。
    const blocked_order = try alternateUrls(arena, "https://www.example.com/a", "https://www.example.com/a", "<link rel=amphtml href=/amp/a>", opts, true);
    try testing.expectEqualStrings("https://www.example.com/amp/a", blocked_order[0]);
    try testing.expect(std.ascii.startsWithIgnoreCase(blocked_order[1], "https://archive.ph/newest/"));
    try testing.expectEqualStrings("https://www-example-com.translate.goog/a?_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja", blocked_order[2]);
    try testing.expectEqualStrings("https://www.example.com/a?output=1", blocked_order[3]);

    // もとの `-` は `--` にして、`.` から替えたものと区別する。
    try testing.expectEqualStrings("https://my--news-example-com.translate.goog/a?q=1&_x_tr_sl=auto&_x_tr_tl=ja&_x_tr_hl=ja", try translateUrl(arena, "https://my-news.example.com/a?q=1"));
    // 手元のネットワークのホストと、ポートかユーザー情報の付いた URL は、外部へ渡さない。
    for ([_][]const u8{ "http://localhost/a", "http://192.168.0.1/a", "http://[::1]/a", "https://example.com:8443/a", "https://u:p@example.com/a" }) |url|
        try testing.expect(!mayAskOutside(url, opts));

    for ([_][]const u8{ "https://a.test/x?output=1", "https://a.test/x?q=1&print=1", "https://a.test/x/print/", "https://a.test/x/print?q", "https://a.test/amp/x", "https://amp.a.test/x", "https://a.test/x-amp.html", "https://a.test/x?outputType=amp", test_translated, test_archived }) |url|
        try testing.expect(isAlternateUrl(url));
    for ([_][]const u8{ test_url, "https://a.test/blueprint/", "https://a.test/lamp?print=10", "https://camp.test/", "https://translate.goog.test/a", "https://myarchive.ph/a" }) |url|
        try testing.expect(!isAlternateUrl(url));
}

test "薄いか断られたページは、代替表現を 1 回だけ試し、本文が増えたときだけ使う" {
    const amp = "<link rel=amphtml href=/amp/a>";
    const amp_url = "https://example.com/amp/a";
    const Reply = FakeEngine.Reply;
    const thin: Reply = .{ .page = .{ .body = amp ++ "<p>短い</p>" } };
    const denied: Reply = .{ .page = .{ .status = 403, .body = "denied" } };
    const full: Reply = .{ .page = .{ .body = article } };
    for ([_]struct { Reply, Reply, ?[]const u8, []const u8, bool, usize }{
        .{ thin, full, null, amp_url, true, 1 },
        // 断られたときは、用意した候補を順に試し、通った所で止める。
        .{ denied, full, null, "https://archive.ph/newest/https://example.com/a", true, 2 },
        // ログインを求められても、ページが軽い表現を指していれば写しを試す。
        .{ .{ .page = .{ .status = 401, .body = "Please log in" } }, full, null, "https://archive.ph/newest/https://example.com/a", true, 1 },
        // 増えないもの、断られたもの、届かないもの、別のページへ移ったもの。
        .{ thin, thin, null, "https://archive.ph/newest/https://example.com/a", false, 2 },
        .{ thin, denied, null, "https://archive.ph/newest/https://example.com/a", false, 2 },
        .{ thin, .{ .failed = .timeout }, null, "https://archive.ph/newest/https://example.com/a", false, 2 },
        .{ thin, full, "https://example.com/", "https://archive.ph/newest/https://example.com/a", false, 2 },
    }) |case| {
        var f: Fixture = try .init();
        defer f.deinit();
        f.engine.http = case[0];
        f.engine.alternate = case[1];
        f.engine.alternate_moved_to = case[2];
        f.engine.browser = full;
        const report = try f.run(.{ .url = test_url, .alternate = true });
        try testing.expect(report.ok());
        try testing.expect(f.engine.alternate_calls >= 1);
        try testing.expectEqualStrings(case[3], f.engine.alternate_url.?);
        try testing.expectEqual(types.CacheSource.live, report.source.?);
        try testing.expectEqual(@as(types.Tier, if (case[4]) .http else .browser), report.tier.?);
        try testing.expectEqualStrings(if (case[4]) case[3] else test_url, report.final_url.?);
        // 起点の次から、試した数だけが並ぶ。最後の 1 件が、いま試した候補。
        try testing.expectEqual(types.Tier.http, report.attempts[case[5]].tier);
        // 頼まれたページを HTTP で取れたことにはしない。
        if (case[4]) try testing.expectEqual(null, try f.store.preferredTier("example.com", unixNow(testing.io)));
    }

    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.alternate = full;
    // 足りているページ、待つよう求めるホスト、代替表現の URL、利用者が中身を決めた取得では試さない。
    f.engine.http = full;
    _ = try f.call(null, .{ .url = test_url, .alternate = true });
    f.engine.http = thin;
    f.engine.browser = full;
    _ = try f.call(null, .{ .url = test_url ++ "?output=1", .alternate = true });
    _ = try f.call(null, .{ .url = test_url, .tier = .http, .alternate = true });
    _ = try f.call(null, .{ .url = test_url, .select = "p", .alternate = true });
    // 既定では、薄いページでも断られたページでも試さない。
    _ = try f.call(null, .{ .url = test_url });
    f.engine.http = denied;
    _ = try f.call(null, .{ .url = test_url });
    f.engine.http = .{ .page = .{ .status = 429, .body = "slow down" } };
    _ = try f.call(null, .{ .url = test_url, .timeout_ms = 1_500, .alternate = true });
    try testing.expectEqual(0, f.engine.alternate_calls);
}

test "代替表現の URL を実際に取りに行き、別のホストには利用者のヘッダを渡さない" {
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{
        .{ "/a", "text/html", "<link rel=amphtml href=/amp/a><p>短い</p>" },
        .{ "/amp/a", "text/html", article },
    });
    defer web.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    engine.opts.headers = &.{"Authorization: Bearer hdr-secret"};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const url = try web.url(arena.allocator(), "/a");
    const report = try runAuto(arena.allocator(), testing.allocator, testing.io, null, null, &engine, .{ .url = url, .headers = engine.opts.headers, .alternate = true });
    try testing.expect(report.ok());
    try testing.expectEqualStrings(try web.url(arena.allocator(), "/amp/a"), report.final_url.?);
    try testing.expectEqual(2, report.attempts.len);
    try testing.expectEqual(2, std.mem.count(u8, web.log.items, "hdr-secret"));
    // 公開のページが指す内部のアドレスは開かない。
    try testing.expectEqual(null, try engine.fetchAlternate(test_url, try web.url(arena.allocator(), "/amp/a"), 2_000, .{}));
    try testing.expectEqual(2, std.mem.count(u8, web.log.items, "GET "));
}

test "ブラウザ段でも拒否されたら headed 段へ上がる" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .status = 403, .body = "denied" } };
    f.engine.browser = f.engine.http;
    f.engine.headed = .{ .page = .{ .body = article } };
    const report = try f.run(.{ .url = test_url });
    try testing.expect(report.ok());
    try testing.expectEqual(types.Tier.headed, report.tier.?);
    // 3 つの名乗りと、2 つのブラウザの段。
    try testing.expectEqual(@as(usize, 5), report.attempts.len);
}

test "検査を通ったから認めた短いページは、Cookie だけを残す" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .status = 403, .body = "denied" } };
    f.engine.browser = .{ .page = .{ .body = "<p>You passed</p>", .cleared = true } };
    const now = Io.Timestamp.now(testing.io, .real).toSeconds();
    for (1..3) |run| {
        const report = try f.run(.{ .url = test_url });
        try testing.expectEqual(types.CacheSource.live, report.source.?);
        try testing.expectEqual(types.FailKind.none, report.attempts[3].defect);
        try testing.expectEqual(run * 4, f.engine.calls);
    }
    try testing.expectEqual(null, try f.store.preferredTier("example.com", now));
    var kept = (try f.store.getClearance(testing.allocator, "example.com", now)).?;
    kept.deinit(testing.allocator);
    // ブラウザが描いたのと同じ短い本文が HTTP で届けば、Chrome は要らない。1 文字でも違えば確かめ直す。
    f.engine.http = .{ .page = .{ .body = "<p>You passed</p>" } };
    try testing.expectEqual(types.Tier.http, (try f.run(.{ .url = test_url })).tier.?);
    f.engine.http = .{ .page = .{ .body = "<p>You pass</p>" } };
    try testing.expectEqual(types.Tier.browser, (try f.run(.{ .url = test_url })).attempts[1].tier);
    f.engine.http = .{ .page = .{ .status = 403, .body = "denied" } };
    // 同じ道筋でも、本文が足りていれば残す。
    f.engine.browser = .{ .page = .{ .body = article, .cleared = true } };
    _ = try f.run(.{ .url = test_url });
    try testing.expectEqual(types.CacheSource.cached, (try f.run(.{ .url = test_url })).source.?);
}

test "段を指定するとほかの段へ上がらず、--public-only だけなら上がる" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .status = 403, .body = "denied" } };
    f.engine.browser = .{ .page = .{ .body = article } };
    const fixed = try f.run(.{ .url = test_url, .tier = .http });
    try testing.expectEqual(cli.ErrorKind.blocked, fixed.error_kind.?);
    for (fixed.attempts) |attempt| try testing.expectEqual(types.Tier.http, attempt.tier);
    for ([_]?types.Tier{ null, .browser }) |tier| {
        const report = try f.run(.{ .url = test_url, .tier = tier, .public_only = true, .max_age = .refetch });
        try testing.expect(report.ok());
        try testing.expectEqual(types.Tier.browser, report.tier.?);
    }
}

test "ブラウザ段のページが読んだ API を覚え、次は直接読む。中身が変われば元の道筋に戻る" {
    const sentence = "この本文はページが公開の API から受け取って描いたものです。二度目の取得では、同じ文章を API から直接読みます。";
    const four = sentence ++ sentence ++ sentence ++ sentence;
    const paragraph = four ++ four ++ four;
    const json = "{\"title\":\"見出し\",\"body\":\"" ++ paragraph ++ "\"}";
    const api_url = "https://api.example.com/items";
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "" } };
    f.engine.browser = .{ .page = .{ .body = "<main><h1>見出し</h1><p>" ++ paragraph ++ "</p></main>", .observed = &.{.{ .url = api_url, .content_type = "application/json", .body = json }} } };
    const opts: cli.AutoOptions = .{ .url = test_url, .max_age = .refetch };
    try testing.expectEqual(types.Tier.browser, (try f.run(opts)).tier.?);

    f.engine.api = .{ .page = .{ .body = json } };
    const direct = try f.run(opts);
    try testing.expectEqual(types.Tier.http, direct.tier.?);
    try testing.expectEqual(1, direct.attempts.len);
    try testing.expectEqualStrings(test_url, direct.final_url.?);
    try testing.expect(scan.find(direct.markdown, sentence) != null);
    // API で取れたことは、ページ自体を HTTP で取れることを意味しない。
    try testing.expectEqual(types.Tier.browser, (try f.store.preferredTier("example.com", unixNow(testing.io))).?);
    // 利用者の指定に JSON で応えられないときは使わない。
    var select = opts;
    select.select = "h1";
    try testing.expectEqual(types.Tier.browser, (try f.run(select)).tier.?);

    // 届かなかっただけなら覚えたままにし、違うものが返れば忘れる。
    f.engine.browser.?.page.observed = &.{};
    for ([_]FakeEngine.Reply{ .{ .failed = .timeout }, .{ .page = .{ .body = "{\"error\":\"gone\"}" } } }, [_]bool{ true, false }) |reply, remembered| {
        f.engine.api = reply;
        const fallen = try f.run(opts);
        try testing.expect(fallen.ok());
        try testing.expectEqual(types.Tier.browser, fallen.tier.?);
        try testing.expectEqual(2, fallen.attempts.len);
        var api = try f.store.loadDistilledApi(testing.allocator, test_url, unixNow(testing.io));
        defer if (api) |*found| found.deinit(testing.allocator);
        try testing.expectEqual(remembered, api != null);
    }
}

test "スクリプトが無事に終わった短いページは js 段で認め、前より減った本文は認めない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "<h1>Short</h1><p>But complete.</p><script></script>" } };
    f.engine.js = f.engine.http;
    f.engine.js.?.page.js_clean_idle = true;
    f.engine.browser = .{ .page = .{ .body = article ++ article ++ article } };
    try testing.expectEqual(types.Tier.js, (try f.run(.{ .url = test_url })).tier.?);
    try testing.expectEqual(types.Tier.browser, (try f.run(.{ .url = test_url, .tier = .browser, .max_age = .refetch })).tier.?);
    f.engine.http.?.page.body = "<script></script>";
    f.engine.js.?.page.body = article;
    f.engine.browser.?.page.body = article ++ "<p>" ++ drawn_text ++ drawn_text ++ "</p>";
    _ = try f.run(.{ .url = test_url, .tier = .browser, .max_age = .refetch });
    try testing.expectEqual(types.Tier.browser, (try f.run(.{ .url = test_url, .max_age = .refetch })).tier.?);
}

fn putTestClearance(f: *Fixture) !void {
    try f.store.putClearance("example.com", "cf_clearance=dummy", "UA", Io.Timestamp.now(testing.io, .real).toSeconds(), 1800);
}

test "保存した Cookie があれば、ブラウザ段を学習したホストでも HTTP から始める" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    try f.store.recordSuccess("example.com", .browser, Io.Timestamp.now(testing.io, .real).toSeconds());
    try putTestClearance(&f);
    const report = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expectEqual(types.Tier.http, report.tier.?);
    try testing.expect(f.engine.replayed);
    // Cookie が切れたら、学習したブラウザ段に戻る。
    try testing.expectEqual(types.Tier.browser, (try f.store.preferredTier("example.com", Io.Timestamp.now(testing.io, .real).toSeconds())).?);
    // 平文の HTTP と、公開 JSON から作る URL には Cookie を渡さない。
    for ([_][]const u8{ "http://example.com/a", "https://x.com/jack/status/20" }) |url| {
        try f.store.putClearance(hostOf(url).?, "cf_clearance=dummy", "UA", Io.Timestamp.now(testing.io, .real).toSeconds(), 1800);
        _ = try f.run(.{ .url = url, .tier = .http, .max_age = .refetch });
        try testing.expect(!f.engine.replayed);
    }
}

test "Cookie で取った本文が、前にブラウザ段で取った本文の半分もなければブラウザ段へ上がる" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    f.engine.browser = .{ .page = .{ .body = article ++ "<p>スクリプトが後から描いた続きの本文です。この部分は HTTP で受け取った HTML には入っていません。</p>" ++
        "<p>おすすめの商品の一覧も、画面を下まで送ったときに初めて届きます。スクリプトが後から描いた続きの本文です。この部分は HTTP で受け取った HTML には入っていません。</p>" ++
        "<p>最後の段落まで届いたかどうかは、前に取った本文の長さと比べて確かめます。</p>" } };
    _ = try f.run(.{ .url = test_url, .tier = .browser });
    try putTestClearance(&f);
    const report = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expectEqual(types.Tier.browser, report.tier.?);
    try testing.expectEqual(types.FailKind.thin, report.attempts[0].defect);
    // 比べる記録がないページでは、HTTP の結果をそのまま使う。
    try putTestClearance(&f);
    const other = try f.run(.{ .url = "https://example.com/b" });
    try testing.expectEqual(types.Tier.http, other.tier.?);
}

test "Cookie が拒否され続けるホストでは、3 回で HTTP の再送をやめる" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .status = 403, .body = "denied" } };
    f.engine.browser = .{ .page = .{ .body = article } };
    for (0..cache.max_consecutive_refusals) |_| {
        try putTestClearance(&f);
        const report = try f.run(.{ .url = test_url, .max_age = .refetch });
        // 証しを付けた Chrome、証しのないほかの名乗り、Chrome の本体。
        try testing.expectEqual(@as(usize, 4), report.attempts.len);
        try testing.expect(!f.engine.replayed);
    }
    try putTestClearance(&f);
    const rested = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expectEqual(@as(usize, 1), rested.attempts.len);
    try testing.expectEqual(types.Tier.browser, rested.tier.?);
}

test "断られたら Chrome を起動する前に名乗りを替え、次からは効いた名乗りで始める" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    f.engine.welcome = .safari_ios;
    const report = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expectEqual(types.Tier.http, report.tier.?);
    const expected = [_]types.Identity{ .chrome, .firefox, .safari_ios };
    for (expected, report.attempts) |identity, attempt| try testing.expectEqual(identity, attempt.identity.?);
    try testing.expectEqual(1, (try f.run(.{ .url = test_url, .max_age = .refetch })).attempts.len);
    // 効かなくなれば、残りの名乗りを試して覚え直す。
    f.engine.welcome = .chrome;
    try testing.expectEqual(2, (try f.run(.{ .url = test_url, .max_age = .refetch })).attempts.len);
    try testing.expectEqual(types.Identity.chrome, (try f.store.preferredIdentity("example.com", unixNow(testing.io))).?);
    // 送信はやり直さない。利用者の User-Agent は、ほかのブラウザの特徴と混ぜない。
    f.engine.welcome = .firefox;
    try testing.expectEqual(1, (try f.call(null, .{ .url = test_url, .tier = .http, .post = "a=1" })).attempts.len);
    try testing.expectEqual(1, (try f.call(null, .{ .url = test_url, .tier = .http, .headers = &.{"User-Agent: mine"} })).attempts.len);
}

test "Cookie の再送が 429 を受けても Cookie を捨てず、少し休むだけにする" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .status = 429, .body = "slow down" } };
    f.engine.browser = .{ .page = .{ .body = article } };
    try putTestClearance(&f);
    _ = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expect(f.engine.replayed);
    const now = Io.Timestamp.now(testing.io, .real).toSeconds();
    try testing.expect(try f.store.getClearance(testing.allocator, "example.com", now) == null);
    var kept = (try f.store.getClearance(testing.allocator, "example.com", now + cache.clearance_rate_limit_secs + 1)).?;
    kept.deinit(testing.allocator);
}

test "429 は同じ段で待ち直し、続いても段の学習を変えない" {
    var f: Fixture = try .init();
    defer f.deinit();
    const now = unixNow(testing.io);
    try f.store.recordSuccess("example.com", .http, now);
    f.engine.http = .{ .page = .{ .status = 429, .body = "slow down" } };
    for (0..cache.max_consecutive_failures) |i| {
        const url = try f.arena.allocator().print("https://example.com/{d}", .{i});
        const report = try f.run(.{ .url = url, .max_age = .refetch });
        try testing.expectEqual(cli.ErrorKind.blocked, report.error_kind.?);
        for (report.attempts) |a| try testing.expectEqual(types.Tier.http, a.tier);
        // 休んでいるホストには、次の取得もすぐには頼まない。
        try testing.expect(f.engine.paused_ms >= 1_000);
    }
    try testing.expectEqual(types.Tier.http, (try f.store.preferredTier("example.com", now)).?);
    // 段を固定した取得は、待たずに結果を返す。
    f.engine.paused_ms = 0;
    const fixed = try f.run(.{ .url = "https://other.example/", .tier = .http });
    try testing.expectEqual(1, fixed.attempts.len);
    try testing.expectEqual(0, f.engine.paused_ms);
}

test "一括取得だけが、同じホストへの要求の間隔を空ける" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    for ([_]struct { bool, []const u8, bool }{
        .{ false, "https://one.example/", false },
        .{ true, "https://many.example/", true },
        .{ true, "http://127.0.0.1/", false },
    }) |case| {
        f.engine.paused_ms = 0;
        for (0..2) |_| try testing.expect((try f.call(null, .{ .url = case[1], .stdin = case[0], .public_only = false })).ok());
        try testing.expectEqual(case[2], f.engine.paused_ms > 0);
    }
    // 時間内に番が来なければ、頼まずに失敗を返す。
    try f.store.restHost("resting.example", unixMs(testing.io), 60_000);
    f.engine.calls = 0;
    const resting = try f.run(.{ .url = "https://resting.example/" });
    try testing.expectEqual(cli.ErrorKind.blocked, resting.error_kind.?);
    try testing.expectEqual(0, f.engine.calls);
}

test "検査を通った証しは、HTTP 段が断られたときと、HTTP 段を飛ばしたときだけ集める" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.browser = .{ .page = .{ .body = article } };
    for ([_]struct { u16, ?types.Tier, bool }{ .{ 200, null, false }, .{ 403, null, true }, .{ 200, .browser, true } }) |case| {
        f.engine.http = .{ .page = .{ .status = case[0], .body = "" } };
        _ = try f.call(null, .{ .url = test_url, .tier = case[1] });
        try testing.expectEqual(case[2], f.engine.collected);
    }
}

test "ログインなしでは読めない URL は、どの段も試さずに断る" {
    var f: Fixture = try .init();
    defer f.deinit();
    for ([_]struct { []const u8, cli.ErrorKind }{
        .{ "https://x.com/search?q=zig", .unsupported_type },
        .{ "https://x.com/i/article/1", .blocked },
        .{ "https://www.reddit.com/r/rust/search?q=zig", .unsupported_type },
    }) |case| {
        const report = try f.run(.{ .url = case[0] });
        try testing.expectEqual(case[1], report.error_kind.?);
        try testing.expect(report.error_message.?.len > 0);
    }
    try testing.expectEqual(0, f.engine.calls);
}

test "日本語ドメインと xn-- の URL は同じキャッシュを使い、報告には頼まれた URL を載せる" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    const first = try f.run(.{ .url = "https://日本語.jp/a" });
    try testing.expectEqualStrings("https://日本語.jp/a", first.url);
    try testing.expectEqualStrings("https://xn--wgv71a119e.jp/a", first.final_url.?);
    const second = try f.run(.{ .url = "https://xn--wgv71a119e.jp/a" });
    try testing.expectEqual(types.CacheSource.cached, second.source.?);
    const broken = try f.run(.{ .url = "https://日本語..jp/a" });
    try testing.expectEqual(cli.ErrorKind.invalid_url, broken.error_kind.?);
}

test "text/markdown の応答は HTML として読まず、そのまま本文にする" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "---\ntitle: \"題名\"\n---\n\n# 見出し\n\n`<b>` は太字\n", .content_type = "text/markdown; charset=utf-8" } };
    const report = try f.call(null, .{ .url = test_url, .prefer_markdown = true });
    try testing.expect(report.negotiated_markdown);
    try testing.expectEqualStrings("題名", report.title);
    try testing.expect(std.mem.endsWith(u8, report.markdown, "# 見出し\n\n`<b>` は太字"));
    try testing.expectEqualStrings("見出し", markdownTitle("前置き\n# 見出し\n"));
    // 頼んでいないときと、頼んでも HTML が返ったときは、交渉が成り立ったとは言わない。
    try testing.expect(!(try f.call(null, .{ .url = test_url })).negotiated_markdown);
    f.engine.http = .{ .page = .{ .body = article } };
    try testing.expect(!(try f.call(null, .{ .url = test_url, .prefer_markdown = true })).negotiated_markdown);
}

test "Markdown ではない文章は、text でも届いた文字のまま出す" {
    const source = "a \\\"b\\\" `c` **d**\n# e";
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "https://example.com/a.c", "text/plain", "text" },
        .{ "https://example.com/events", "text/event-stream", "text" },
        .{ "https://example.com/README.md?raw=1", "text/plain", null },
        .{ "https://example.com/guide", "text/markdown", null },
    };
    for (cases) |case| {
        var f: Fixture = try .init();
        defer f.deinit();
        const url, const content_type, const page_type = case;
        f.engine.http = .{ .page = .{ .body = source, .content_type = content_type } };
        // 2 回目はキャッシュから返る。
        for ([_]types.CacheSource{ .live, .cached }) |from| {
            const report = try f.run(.{ .url = url, .format = .text });
            try testing.expectEqual(from, report.source.?);
            try testing.expectEqualStrings(source, report.markdown);
            try testing.expectEqualDeep(page_type, report.metadata.page_type);
        }
    }
}

test "公開 JSON から作る URL の結果は、ホストの学習に入れない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    const now = Io.Timestamp.now(testing.io, .real).toSeconds();
    try f.store.recordSuccess("x.com", .browser, now);
    const report = try f.run(.{ .url = "https://x.com/jack/status/20" });
    try testing.expectEqual(types.Tier.http, report.tier.?);
    try testing.expectEqual(types.Tier.browser, (try f.store.preferredTier("x.com", now)).?);
}

test "ブラウザ段では old.reddit.com を www に替える" {
    for ([_][2][]const u8{
        .{ "https://old.reddit.com/r/zig/", "https://www.reddit.com/r/zig/" },
        .{ "https://example.com/?u=https://old.reddit.com/", "https://example.com/?u=https://old.reddit.com/" },
    }) |case| {
        const opened = try browserUrl(testing.allocator, case[0]);
        defer testing.allocator.free(opened);
        try testing.expectEqualStrings(case[1], opened);
    }
}

test "取得に失敗したとき、期限切れのページを返すのは時間の指定があるときだけ" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .failed = .network_error };
    f.engine.browser = f.engine.http;
    try f.putAged(48);
    const stale = try f.run(.{ .url = test_url, .max_age = .{ .max_hours = 24 } });
    try testing.expectEqual(types.CacheSource.stale_cache, stale.source.?);
    try testing.expectEqualStrings("古い本文", stale.markdown);
    try testing.expectEqual(cli.ErrorKind.network_error, stale.error_kind.?);
    try testing.expectEqual(@as(u8, 0), stale.exitCode());
    const refetch = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expect(!refetch.ok());
}

test "キャッシュだけを使う指定ではネットワークに出ない" {
    var f: Fixture = try .init();
    defer f.deinit();
    for ([_]?cache.CacheStore{ f.store, null }) |store| {
        const report = try f.call(store, .{ .url = test_url, .max_age = .cache_only });
        try testing.expectEqual(cli.ErrorKind.cache_miss, report.error_kind.?);
    }
    try testing.expectEqual(@as(usize, 0), f.engine.calls);
}

test "--public-only は、前に取った内部のページをキャッシュから返さない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    const policies = [_]types.MaxAgePolicy{ .any_age, .cache_only, .{ .max_hours = 24 }, .{ .max_hours = 0 }, .refetch };

    // URL だけで内部と分かるものは、通信もせずに断る。
    for ([_][]const u8{
        "http://127.0.0.1/",       "http://user@127.0.0.1:8080/a", "http://2130706433/", "http://localhost/",
        "http://192.168.1.1/",     "http://10.0.0.1/",             "http://[::1]/",      "http://[::ffff:127.0.0.1]/",
        "http://169.254.169.254/", "http://[fe80::1]/",            "http://[fd00::1]/",
        "http://１２７.0.0.1/zen",
    }) |url| {
        f.engine.calls = 0;
        try testing.expect((try f.run(.{ .url = url })).ok());
        try testing.expectEqual(types.CacheSource.cached, (try f.run(.{ .url = url })).source.?);
        try testing.expectEqual(1, f.engine.calls);
        for (policies) |max_age| {
            const report = try f.run(.{ .url = url, .public_only = true, .max_age = max_age });
            try testing.expectEqual(cli.ErrorKind.invalid_url, report.error_kind.?);
            try testing.expectEqual(null, report.source);
            try testing.expectEqualStrings("", report.markdown);
        }
        try testing.expectEqual(1, f.engine.calls);
    }

    // 内部に解決される名前は、接続して初めて分かる。失敗の代わりに古いページを返すこともしない。
    const intranet = "http://intranet.example/";
    try testing.expect((try f.run(.{ .url = intranet })).ok());
    f.engine.http = .{ .failed = .invalid_url };
    for (policies) |max_age| {
        const report = try f.run(.{ .url = intranet, .public_only = true, .max_age = max_age });
        try testing.expectEqual(if (max_age == .cache_only) cli.ErrorKind.cache_miss else .invalid_url, report.error_kind.?);
        try testing.expectEqual(null, report.source);
        try testing.expectEqualStrings("", report.markdown);
    }
}

test "--public-only で取ったページは、次の --public-only でもキャッシュから返る" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    // 指定なしで取ったページは公開のものか分からないので、1 回だけ取り直す。
    _ = try f.run(.{ .url = test_url });
    for ([_]types.CacheSource{ .live, .cached }) |source| {
        try testing.expectEqual(source, (try f.run(.{ .url = test_url, .public_only = true })).source.?);
    }
    try testing.expectEqual(types.CacheSource.cached, (try f.run(.{ .url = test_url })).source.?);
    try testing.expectEqual(2, f.engine.calls);
}

test "失敗も JSON で stdout に出て、終了コードは 0 にならない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .status = 404, .body = article } };
    const report = try f.call(null, .{ .url = test_url, .format = .json });
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    try cli.writeReport(&out.writer, &err.writer, .{ .format = .json }, report);
    try testing.expect(std.mem.startsWith(u8, out.written(), "{\"ok\":false"));
    try testing.expectEqual(cli.ErrorKind.http_error, report.error_kind.?);
    try testing.expectEqual(404, report.status.?);
    try testing.expectEqual(@as(usize, 0), err.written().len);
    try testing.expectEqual(@as(u8, 1), report.exitCode());
}

test "失敗したら、サイトが返した文章の先頭と、やり直す価値があるかを伝える" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .status = 404, .body = article } };
    const gone = try f.call(null, .{ .url = test_url });
    try testing.expect(scan.find(gone.body_excerpt.?, "本文がここにあります。") != null);
    try testing.expect(!gone.retryable());
    // 429 の後は、同じホストへの次の要求も通信せずに断るが、時間をおけば取れる。
    f.engine.http = .{ .page = .{ .status = 429, .body = article } };
    for (0..2) |_| {
        const busy = try f.run(.{ .url = test_url, .tier = .http, .timeout_ms = 1_500 });
        try testing.expectEqual(cli.ErrorKind.blocked, busy.error_kind.?);
        try testing.expectEqual(3, busy.exitCode());
    }
    f.engine.http = .{ .page = .{ .status = 401, .body = article } };
    const locked = try f.call(null, .{ .url = "https://b.example/" });
    try testing.expectEqual(5, locked.exitCode());
    try testing.expectEqual(1, locked.attempts.len);
}

test "JSON-LD の有料の印は、成功でも失敗でも JSON に出て、代わりに読んだページではそのページのものになる" {
    const mark = "<link rel=amphtml href=/amp/a><script type='application/ld+json'>{\"@type\":\"NewsArticle\",\"isAccessibleForFree\":false}</script>";
    const Reply = FakeEngine.Reply;
    const free: Reply = .{ .page = .{ .body = article } };
    const paid: Reply = .{ .page = .{ .body = mark ++ article } };
    const teaser: Reply = .{ .page = .{ .body = mark ++ "<p>短い</p>" } };
    const denied: Reply = .{ .page = .{ .status = 403, .body = "denied" } };
    // HTTP の段、それより上の段、代替表現、写し。
    for ([_]struct { Reply, Reply, ?Reply, ?[]const u8, ?types.CacheSource, bool }{
        .{ paid, denied, null, null, .live, true },
        .{ free, denied, null, null, .live, false },
        // 上の段が断られても、HTTP の段で見つけた印を伝える。
        .{ teaser, denied, null, null, null, true },
        .{ denied, denied, null, null, null, false },
        .{ teaser, denied, free, null, .live, false },
        .{ teaser, denied, paid, null, .live, true },
        .{ teaser, denied, null, article, .archive, false },
        .{ denied, denied, null, mark ++ article, .archive, true },
    }) |case| {
        var f: Fixture = try .init();
        defer f.deinit();
        f.engine = .{ .http = case[0], .js = case[1], .browser = case[1], .headed = case[1], .alternate = case[2], .archived = case[3] };
        const opts: cli.AutoOptions = .{ .url = test_url, .format = .json, .alternate = case[2] != null, .archive_fallback = case[3] != null };
        const first = try f.run(opts);
        try testing.expectEqual(case[4], first.source);
        try expectPaywalled(case[5], first);
        // キャッシュから返すときも同じ。
        if (first.source == .live) {
            const second = try f.run(opts);
            try testing.expectEqual(types.CacheSource.cached, second.source.?);
            try expectPaywalled(case[5], second);
        }
    }
}

fn expectPaywalled(expected: bool, report: cli.Report) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try cli.writeJsonLine(&out.writer, .{ .format = .json }, report);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, out.written(), .{});
    defer parsed.deinit();
    try testing.expectEqual(expected, parsed.value.object.get("paywalled").?.bool);
}

test "--archive-fallback は、消えたページの写しを日付付きで返し、保存しない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.archived = article;
    const opts: cli.AutoOptions = .{ .url = test_url, .archive_fallback = true };
    const missing: FakeEngine.Reply = .{ .page = .{ .status = 404, .body = article } };
    f.engine.http = missing;
    try testing.expect(!(try f.run(.{ .url = test_url })).ok());
    for (0..2) |_| {
        f.engine.http = missing;
        const report = try f.run(opts);
        try testing.expectEqual(types.CacheSource.archive, report.source.?);
        try testing.expectEqual(cli.ErrorKind.http_error, report.error_kind.?);
        try testing.expectEqual(0, report.exitCode());
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: Io.Writer.Allocating = .init(testing.allocator);
        defer err.deinit();
        try cli.writeReport(&out.writer, &err.writer, .{}, report);
        try testing.expect(std.mem.startsWith(u8, out.written(), "> 注意: 元のページは取得できません。2020-01-02T03:04:05Z"));
    }
    // 断られたページや届かなかったページも、写しから読む。
    for ([_]FakeEngine.Reply{ .{ .page = .{ .status = 403, .body = "denied" } }, .{ .failed = .timeout } }) |reply| {
        f.engine.http = reply;
        f.engine.browser = reply;
        f.engine.headed = reply;
        try testing.expectEqual(types.CacheSource.archive, (try f.run(opts)).source.?);
    }
    f.engine.http = missing;
    f.engine.archived = null;
    try testing.expectEqual(cli.ErrorKind.http_error, (try f.run(opts)).error_kind.?);

    const arena = f.arena.allocator();
    const listed = (try lastSnapshot(arena, "[[\"timestamp\",\"original\"],[\"20110721030543\",\"http://a.test/\"]]")).?;
    try testing.expectEqualStrings("20110721030543", listed.time);
    for ([_][]const u8{ "", "[]", "[[\"timestamp\",\"original\"]]", "[[],[\"2011\",\"http://a.test/\"]]", "[[],[\"20110721030543\",\"../x\"]]", "<html>" }) |bad|
        try testing.expect(try lastSnapshot(arena, bad) == null);
}

test "JSON は囲んでそのまま返す" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "{\"a\": \"<b>\"}\n", .content_type = "application/json; charset=utf-8" } };
    const json = try f.call(null, .{ .url = test_url });
    try testing.expectEqualStrings("```json\n{\"a\": \"<b>\"}\n```\n", json.markdown);
}

/// `count` ページのうち、文字があるのは最初だけで、残りは画像だけの PDF。
fn testPdf(comptime count: usize, comptime trailer: []const u8) []const u8 {
    const words = "BT /F1 12 Tf 72 700 Td (Hello from a PDF) Tj ET";
    const picture = "q 500 0 0 700 50 50 cm /I1 Do Q";
    comptime var kids: []const u8 = "3 0 R";
    comptime var more: []const u8 = "";
    inline for (1..count) |i| {
        kids = kids ++ std.fmt.comptimePrint(" {d} 0 R", .{10 + i});
        more = more ++ std.fmt.comptimePrint("{d} 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Resources<</XObject<</I1 6 0 R>>>>/Contents 7 0 R>> endobj\n", .{10 + i});
    }
    return "%PDF-1.7\n1 0 obj <</Type/Catalog/Pages 2 0 R>> endobj\n" ++
        std.fmt.comptimePrint("2 0 obj <</Type/Pages/Count {d}/Kids[{s}]>> endobj\n", .{ count, kids }) ++
        "3 0 obj <</Type/Page/Parent 2 0 R/MediaBox[0 0 612 792]/Resources<</Font<</F1 4 0 R>>>>/Contents 5 0 R>> endobj\n" ++
        "4 0 obj <</Type/Font/Subtype/Type1/BaseFont/Helvetica>> endobj\n" ++
        std.fmt.comptimePrint("5 0 obj <</Length {d}>> stream\n{s}\nendstream endobj\n", .{ words.len, words }) ++
        "6 0 obj <</Type/XObject/Subtype/Image/Width 1/Height 1/ColorSpace/DeviceGray/BitsPerComponent 8/Length 1>> stream\nA\nendstream endobj\n" ++
        std.fmt.comptimePrint("7 0 obj <</Length {d}>> stream\n{s}\nendstream endobj\n", .{ picture.len, picture }) ++
        more ++ "trailer <</Root 1 0 R" ++ trailer ++ ">>\n%%EOF\n";
}

test "PDF は、届いた種類の名前にかかわらず本文にする" {
    var f: Fixture = try .init();
    defer f.deinit();
    for ([_][]const u8{ "application/pdf", "application/octet-stream", "text/plain", "" }) |content_type| {
        f.engine.http = .{ .page = .{ .body = testPdf(1, ""), .content_type = content_type } };
        const report = try f.call(null, .{ .url = test_url });
        try testing.expect(report.ok());
        try testing.expectEqualStrings("Hello from a PDF", std.mem.trim(u8, report.markdown, "\n"));
    }
    f.engine.http = .{ .page = .{ .body = testPdf(3, ""), .content_type = "application/pdf" } };
    const partial = try f.call(null, .{ .url = test_url });
    try testing.expect(scan.find(partial.markdown, "全 3 ページのうち 2 ページは画像だけ") != null);
}

test "文字のファイルは、届いた種類の名前にかかわらず本文にする" {
    var f: Fixture = try .init();
    defer f.deinit();
    const script = "#!/bin/sh\n# 取り込み\nprintf '\\033[1mok\\033[0m\\n'\n";
    for ([_]struct { []const u8, []const u8, ?cli.ErrorKind }{
        .{ "application/x-sh", script, null },
        .{ "application/octet-stream", script, null },
        .{ "application/toml", "[package]\nname = \"a\"", null },
        .{ "application/octet-stream", "\x7fELF\x02\x01\x01\x00\x00", .unsupported_type },
        .{ "image/png", "\x89PNG\r\n\x1a\n", .unsupported_type },
        .{ "image/png", "Not found", .unsupported_type },
        .{ "application/octet-stream", "", .unsupported_type },
    }) |case| {
        const content_type, const body, const failure = case;
        f.engine.http = .{ .page = .{ .body = body, .content_type = content_type } };
        const report = try f.call(null, .{ .url = test_url });
        try testing.expectEqual(failure, report.error_kind);
        if (failure == null) try testing.expectEqualStrings(std.mem.trim(u8, body, "\n"), std.mem.trim(u8, report.markdown, "\n"));
    }
}

test "読めない PDF は型付きの失敗にし、ブラウザ段へ上げない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.browser = .{ .page = .{ .body = article } };
    for ([_][3][]const u8{
        .{ "EncryptedPdf", "application/pdf", testPdf(1, "/Encrypt 9 0 R/ID[(a)(a)]") },
        .{ "InvalidPdf", "application/pdf", "%PDF-1.7 " ++ article },
        .{ "InvalidPdf", "text/plain", "%PDF-1.7 " ++ article },
        .{ "InvalidPdf", "application/pdf", article },
    }) |case| {
        const reason, const content_type, const body = case;
        f.engine.http = .{ .page = .{ .body = body, .content_type = content_type } };
        const report = try f.call(null, .{ .url = test_url });
        try testing.expectEqual(cli.ErrorKind.unsupported_type, report.error_kind.?);
        try testing.expect(std.mem.endsWith(u8, report.error_message.?, reason));
        try testing.expectEqual(1, report.attempts.len);
    }
}

test "PDF を説明する HTML は、PDF と取り違えない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "<title>%PDF-1.7 とは</title>" ++ article } };
    const report = try f.call(null, .{ .url = test_url });
    try testing.expect(scan.find(report.markdown, "本文がここにあります。") != null);
}

test "自動選択では次の段の時間を残す" {
    try testing.expectEqual(@as(u32, 12_000), budgetMs(.http, 30_000, true));
    try testing.expectEqual(@as(u32, 30_000), budgetMs(.http, 30_000, false));
    try testing.expectEqual(@as(u32, 22_000), budgetMs(.browser, 30_000, true));
    try testing.expectEqual(@as(u32, 1), budgetMs(.headed, 0, true));
}

/// 決めた回数だけ落ちる Chrome。`launch` のたびに番号が増える。
const FakeChrome = struct {
    gpa: Allocator,
    io: Io,
    number: usize,

    /// この番号までは、起動の途中で終わる。
    var exits_at_start: usize = 0;
    /// この番号までは、ページを開いている途中で落ちる。
    var dies_in_fetch: usize = 0;
    /// 落ちるまでに待つ、同じ Chrome を使う取得の数。
    var crowd: usize = 1;
    var launched: usize = 0;
    var alive: usize = 0;
    var inside: std.atomic.Value(usize) = .init(0);

    fn reset() void {
        exits_at_start = 0;
        dies_in_fetch = 0;
        crowd = 1;
        launched = 0;
        inside = .init(0);
    }

    fn launch(gpa: Allocator, io: Io, _: *const std.process.Environ.Map, _: chrome.LaunchOptions) chrome.LaunchError!*FakeChrome {
        // 古い Chrome を片付ける前に、次を起動しない。
        std.debug.assert(alive == 0);
        launched += 1;
        if (launched <= exits_at_start) return error.ChromeExited;
        const b = try gpa.create(FakeChrome);
        b.* = .{ .gpa = gpa, .io = io, .number = launched };
        alive += 1;
        return b;
    }

    fn fetch(b: *FakeChrome, gpa: Allocator, url: []const u8, options: chrome.FetchOptions) chrome.FetchError!chrome.FetchResult {
        // 起動し直した後も、頼まれた指定を落とさない。
        std.debug.assert(std.mem.eql(u8, options.wait_for_selector.?, "main") and options.timeout_ms <= 10_000);
        if (b.number > dies_in_fetch) return fakeChromeResult(gpa, url, "");
        _ = inside.fetchAdd(1, .acq_rel);
        while (inside.load(.acquire) < crowd) try b.io.sleep(.fromMilliseconds(1), .awake);
        return error.BrowserGone;
    }

    fn deinit(b: *FakeChrome) void {
        alive -= 1;
        b.gpa.destroy(b);
    }
};

const BrowserFixture = struct {
    env: std.process.Environ.Map = .init(testing.allocator),
    shared: SharedBrowser(FakeChrome) = .{},

    fn fetch(f: *BrowserFixture) chrome.LaunchError!void {
        var deadline = nowMs(testing.io) + 10_000;
        var result = try f.shared.fetch(.{ .gpa = testing.allocator, .io = testing.io, .env = &f.env, .public_only = true }, .browser, test_url, &deadline, .{ .wait_for_selector = "main" });
        result.deinit();
    }

    fn deinit(f: *BrowserFixture) void {
        f.shared.close();
        f.env.deinit();
    }
};

test "Chrome が起動中か取得中に落ちたら、片付けて 1 回だけ起動し直す" {
    for ([_][2]usize{ .{ 1, 0 }, .{ 0, 1 } }) |case| {
        FakeChrome.reset();
        FakeChrome.exits_at_start, FakeChrome.dies_in_fetch = case;
        var f: BrowserFixture = .{};
        defer f.deinit();
        try f.fetch();
        // 起動し直した Chrome は、次の取得でも使う。
        try f.fetch();
        try testing.expectEqual(2, FakeChrome.launched);
    }
    try testing.expectEqual(0, FakeChrome.alive);
}

test "起動し直しても落ちるなら失敗にし、次の取得は新しい Chrome で始める" {
    FakeChrome.reset();
    FakeChrome.dies_in_fetch = 2;
    var f: BrowserFixture = .{};
    defer f.deinit();
    try testing.expectError(error.BrowserGone, f.fetch());
    try testing.expectEqual(2, FakeChrome.launched);
    try f.fetch();
    try testing.expectEqual(3, FakeChrome.launched);
}

test "同じ Chrome を使っていた取得がまとめて落ちても、起動し直すのは 1 回だけ" {
    FakeChrome.reset();
    FakeChrome.dies_in_fetch = 1;
    FakeChrome.crowd = browser_pages;
    var f: BrowserFixture = .{};
    defer f.deinit();
    // 1 件は、席が空くのを待っている間に Chrome が落ちる。
    var tasks: [browser_pages + 1]Io.Future(chrome.LaunchError!void) = undefined;
    for (&tasks) |*task| task.* = try testing.io.concurrent(BrowserFixture.fetch, .{&f});
    var results: [tasks.len]chrome.LaunchError!void = undefined;
    for (&tasks, &results) |*task, *result| result.* = task.await(testing.io);
    for (results) |result| try result;
    try testing.expectEqual(2, FakeChrome.launched);
}

test "Chrome が空くのを待った時間は、ページの制限時間から引かない" {
    FakeChrome.reset();
    var f: BrowserFixture = .{};
    defer f.deinit();
    try f.fetch();
    try f.shared.seats.wait(testing.io);
    var deadline = nowMs(testing.io) + 20;
    const before = deadline;
    const Wait = struct {
        fn run(fixture: *BrowserFixture, until: *i64) chrome.LaunchError!void {
            const setup: SharedBrowser(FakeChrome).Setup = .{ .gpa = testing.allocator, .io = testing.io, .env = &fixture.env, .public_only = true };
            var result = try fixture.shared.fetch(setup, .browser, test_url, until, .{ .wait_for_selector = "main" });
            result.deinit();
        }
    };
    var waiting = try testing.io.concurrent(Wait.run, .{ &f, &deadline });
    try testing.io.sleep(.fromMilliseconds(60), .awake);
    f.shared.seats.post(testing.io);
    try waiting.await(testing.io);
    try testing.expect(deadline - before >= 30);
}

/// 1 本の接続だけを受け、用意した応答を順に返す。接続を作り直した取得は、応答がなく時間切れになる。
const OneConnection = struct {
    server: Io.net.Server,
    responses: []const []const u8,
    task: Io.Future(void) = undefined,
    buffer: [4096]u8 = undefined,
    /// 最後に受け取ったリクエスト。
    request: []const u8 = "",

    fn start(self: *OneConnection, host: []const u8, responses: []const []const u8) !void {
        const address: Io.net.IpAddress = try .parse(host, 0);
        self.* = .{ .server = try address.listen(testing.io, .{}), .responses = responses };
        errdefer self.server.deinit(testing.io);
        self.task = try testing.io.concurrent(serve, .{self});
    }

    fn stop(self: *OneConnection) void {
        self.task.cancel(testing.io);
        self.server.deinit(testing.io);
    }

    fn serve(self: *OneConnection) void {
        self.answer() catch {};
    }

    fn answer(self: *OneConnection) !void {
        const io = testing.io;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &.{});
        for (self.responses) |response| {
            var len: usize = 0;
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                @memcpy(self.buffer[len..][0..line.len], line);
                len += line.len;
                if (std.mem.eql(u8, line, "\r\n")) break;
            }
            self.request = self.buffer[0..len];
            try writer.interface.writeAll(response);
        }
        // クライアントが切るまで接続を保つ。
        _ = try reader.interface.discardRemaining();
    }

    fn url(self: *const OneConnection, buffer: []u8) []const u8 {
        return std.fmt.bufPrint(buffer, "http://{f}/", .{self.server.socket.address}) catch unreachable;
    }
};

fn testEngine(env: *const std.process.Environ.Map) Engine {
    return Engine.init(testing.allocator, testing.io, env, .{ .url = "" }) catch unreachable; // プロキシがなければ失敗しない。
}

test "Engine は HttpClient を返して使い回す" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    for (0..2) |_| {
        try testing.expectError(error.InvalidUrl, engine.request("ftp://example.com/", 2_000, .{}));
        try testing.expectEqual(1, engine.clients.len);
    }
}

test "前に開いた内部アドレスの接続が残っていても、そこへのリダイレクトは拒否する" {
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var inner: OneConnection = undefined;
    try inner.start("127.0.0.2", &.{ ok, ok });
    defer inner.stop();
    var inner_url: [64]u8 = undefined;
    var redirect: [128]u8 = undefined;
    var outer: OneConnection = undefined;
    try outer.start("127.0.0.1", &.{try std.fmt.bufPrint(&redirect, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{inner.url(&inner_url)})});
    defer outer.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    http.freeResponse(testing.allocator, try engine.request(inner.url(&inner_url), 2_000, .{}));
    var outer_url: [64]u8 = undefined;
    const redirected = engine.request(outer.url(&outer_url), 2_000, .{});
    defer if (redirected) |response| http.freeResponse(testing.allocator, response) else |_| {};
    try testing.expectError(error.BlockedAddress, redirected);
}

test "HttpClients は置き場所が足りなければ、余りを片付ける" {
    var clients: HttpClients = .{};
    defer clients.deinit();
    for (0..cli.max_concurrency + 1) |_| clients.put(testing.io, try .init(testing.allocator, .{}));
    try testing.expectEqual(cli.max_concurrency, clients.len);
}

test "--wait-for はブラウザ段から始め、現れなければ timeout で失敗する" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    f.engine.browser = f.engine.http;
    const opts: cli.AutoOptions = .{ .url = test_url, .wait_for = "main" };
    const found = try f.call(null, opts);
    try testing.expectEqual(types.Tier.browser, found.tier.?);
    try testing.expectEqual(1, found.attempts.len);

    f.engine.browser = .{ .failed = chrome.failKind(error.SelectorNotFound) };
    const missing = try f.call(null, opts);
    try testing.expect(!missing.ok());
    try testing.expectEqual(cli.ErrorKind.timeout, missing.error_kind.?);
    // HTTP で取れる本文に、黙って切り替えない。
    try testing.expectEqual(1, missing.attempts.len);
    try testing.expectEqual(types.Tier.headed, (try f.call(null, .{ .url = test_url, .wait_for = "main", .tier = .headed })).attempts[0].tier);
}

test "プロキシを使う取得には、前に直接の接続で受け取った検査の Cookie を送らない" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = article } };
    try putTestClearance(&f);
    _ = try f.run(.{ .url = test_url, .max_age = .refetch, .proxies = &.{"http://127.0.0.1:1"} });
    try testing.expect(!f.engine.replayed);
    _ = try f.run(.{ .url = test_url, .max_age = .refetch });
    try testing.expect(f.engine.replayed);
}

/// コマンドの引数から取得までを、`main` と同じ順でつなぐ。
const CommandFixture = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    env: std.process.Environ.Map = .init(testing.allocator),

    fn deinit(f: *CommandFixture) void {
        f.env.deinit();
        f.arena.deinit();
    }

    fn parse(f: *CommandFixture, args: []const [:0]const u8, env_proxies: ?[]const u8) !cli.AutoOptions {
        var diag: cli.Diagnostic = .{};
        return (try cli.parseCommand(f.arena.allocator(), args, env_proxies, &diag)).auto;
    }

    /// すべての形式の stdout と stderr をつないだもの。
    fn run(f: *CommandFixture, opts: cli.AutoOptions) !struct { cli.Report, []const u8 } {
        const arena = f.arena.allocator();
        var engine: Engine = try .init(testing.allocator, testing.io, &f.env, opts);
        defer engine.deinit();
        const store = openStore(arena, testing.io, &f.env, opts);
        const report = try runAuto(arena, testing.allocator, testing.io, store, store, &engine, opts);
        var out: Io.Writer.Allocating = .init(arena);
        for ([_]types.OutputFormat{ .json, .md, .text }) |format| try cli.writeReport(&out.writer, &out.writer, .{ .format = format }, report);
        return .{ report, out.written() };
    }
};

const secret_args = [_][:0]const u8{ "--header", "Authorization: Bearer hdr-secret", "--cookie", "sid=ck-secret" };

fn expectNoSecrets(text: []const u8) !void {
    for ([_][]const u8{ "hdr-secret", "ck-secret", "px-secret" }) |secret| try testing.expectEqual(null, scan.find(text, secret));
}

test "プロキシ、ヘッダ、Cookie は引数から要求まで届き、出力には出ない" {
    const body = article;
    const response = std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body });
    var server: OneConnection = undefined;
    try server.start("127.0.0.1", &.{response});
    defer server.stop();
    var buffer: [128]u8 = undefined;
    const proxy_url = try std.fmt.bufPrintSentinel(&buffer, "http://user:px-secret@{f}", .{server.server.socket.address}, 0);

    var f: CommandFixture = .{};
    defer f.deinit();
    const opts = try f.parse(&(.{ "auto", "http://site.test/a", "--tier", "http", "--proxy", proxy_url } ++ secret_args), null);
    const report, const output = try f.run(opts);
    try testing.expect(report.ok());
    try testing.expectEqualStrings("題名", report.title);
    try testing.expect(std.mem.startsWith(u8, server.request, "GET http://site.test/a HTTP/1.1\r\n"));
    for ([_][]const u8{ "Authorization: Bearer hdr-secret\r\n", "Cookie: sid=ck-secret\r\n", "Proxy-Authorization: Basic " }) |line| {
        try testing.expect(std.ascii.findIgnoreCase(server.request, line) != null);
    }
    try expectNoSecrets(output);
}

test "プロキシの失敗は型付きの失敗になり、認証情報を出さない" {
    var server: OneConnection = undefined;
    try server.start("127.0.0.1", &.{"HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n"});
    defer server.stop();
    var buffer: [128]u8 = undefined;
    const env_proxies = try std.fmt.bufPrint(&buffer, "http://user:px-secret@{f}", .{server.server.socket.address});

    var f: CommandFixture = .{};
    defer f.deinit();
    const opts = try f.parse(&(.{ "auto", "http://site.test/a", "--tier", "http" } ++ secret_args), env_proxies);
    const report, const output = try f.run(opts);
    try testing.expectEqual(cli.ErrorKind.network_error, report.error_kind.?);
    try testing.expect(std.mem.endsWith(u8, report.error_message.?, "ProxyFailed"));
    try expectNoSecrets(output);
}

test "つながらないプロキシを休ませ、次のプロキシで取り直す" {
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var dead: OneConnection = undefined;
    try dead.start("127.0.0.1", &.{"HTTP/1.1 407 No\r\nContent-Length: 0\r\n\r\n"});
    defer dead.stop();
    var alive: OneConnection = undefined;
    try alive.start("127.0.0.1", &.{ ok, ok });
    defer alive.stop();
    var buffers: [2][64]u8 = undefined;
    const urls = [_][]const u8{ dead.url(&buffers[0]), alive.url(&buffers[1]) };
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine: Engine = try .init(testing.allocator, testing.io, &env, .{ .url = "", .proxies = &urls });
    defer engine.deinit();
    // 2 件目は、休ませたプロキシを試さずに取れる。
    for (0..2) |_| {
        const response = try engine.request("http://site.test/", 3_000, .{});
        defer http.freeResponse(testing.allocator, response);
        try testing.expectEqualStrings("ok", response.body);
    }
}

test "公開 JSON の取得はプロキシを通し、利用者のヘッダと Cookie を渡さない" {
    var server: OneConnection = undefined;
    try server.start("127.0.0.1", &.{"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}"});
    defer server.stop();
    var buffer: [64]u8 = undefined;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine: Engine = try .init(testing.allocator, testing.io, &env, .{
        .url = "",
        .proxies = &.{server.url(&buffer)},
        .headers = &.{"Authorization: Bearer hdr-secret"},
        .cookie = "sid=ck-secret",
    });
    defer engine.deinit();
    const response = (try engine.fetchEndpoint(.{ .format = .fxtwitter, .url = "http://api.test/x" }, 2_000)).?;
    defer http.freeResponse(testing.allocator, response);
    try testing.expect(std.mem.startsWith(u8, server.request, "GET http://api.test/x "));
    try expectNoSecrets(server.request);
}

test "ヘッダ、Cookie、待つ要素を付けた取得は、キャッシュを開かない" {
    var f: CommandFixture = .{};
    defer f.deinit();
    for ([_][2][:0]const u8{ .{ "--header", "A: b" }, .{ "--cookie", "a=1" }, .{ "--wait-for", "main" } }) |case| {
        const opts = try f.parse(&.{ "auto", test_url, "--cache-dir", "/nonexistent/zrawl", case[0], case[1] }, null);
        try testing.expect(opts.no_cache);
        try testing.expect(openStore(f.arena.allocator(), testing.io, &f.env, opts) == null);
    }
}

test "応答しないプロキシを期限で見切り、次のプロキシで取り直す" {
    var silent: OneConnection = undefined;
    try silent.start("127.0.0.1", &.{});
    defer silent.stop();
    var alive: OneConnection = undefined;
    try alive.start("127.0.0.1", &.{"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"});
    defer alive.stop();
    var buffers: [2][64]u8 = undefined;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine: Engine = try .init(testing.allocator, testing.io, &env, .{ .url = "", .proxies = &.{ silent.url(&buffers[0]), alive.url(&buffers[1]) } });
    defer engine.deinit();
    const response = try engine.request("http://site.test/", 20_000, .{});
    defer http.freeResponse(testing.allocator, response);
    try testing.expectEqualStrings("ok", response.body);
    // 応答しなかったものは休ませ、控えに数えない。
    const picked = (try engine.proxies.pick(testing.io, "http://other.test/", &.{})).?;
    try testing.expectEqual(1, picked.index);
    try testing.expect(!picked.has_spare);
}

test "宛先につなげなかったプロキシは、休ませずに次へ替える" {
    const refused = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n";
    var servers: [2]OneConnection = undefined;
    try servers[0].start("127.0.0.1", &.{refused});
    defer servers[0].stop();
    try servers[1].start("127.0.0.1", &.{refused});
    defer servers[1].stop();
    var buffers: [2][64]u8 = undefined;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine: Engine = try .init(testing.allocator, testing.io, &env, .{ .url = "", .proxies = &.{ servers[0].url(&buffers[0]), servers[1].url(&buffers[1]) } });
    defer engine.deinit();
    try testing.expectError(error.ProxyTargetFailed, engine.request("https://site.test/", 5_000, .{}));
    for (servers) |server| try testing.expect(std.mem.startsWith(u8, server.request, "CONNECT site.test:443 "));
    try testing.expect((try engine.proxies.pick(testing.io, "https://other.test/", &.{})).?.has_spare);
}

/// 常駐の代わり。プロキシの名前が場面を選ぶ。
const FakeDaemon = struct {
    var calls: usize = 0;
    var cookies: []const state.Cookie = &.{};
    var received: [64]u8 = undefined;
    var received_len: usize = 0;

    fn fetch(gpa: Allocator, req: daemon.Request) daemon.ClientError!daemon.Response {
        calls += 1;
        const upstream = req.options.upstream_proxy orelse "";
        if (std.mem.eql(u8, upstream, "http://dead:1")) return error.ProxyFailed;
        const partial = std.mem.eql(u8, upstream, "http://partial:1");
        received_len = 0;
        for (req.options.cookies) |param| {
            const text = std.mem.print(received[received_len..], "{s}={s};", .{ param.cookie.name, param.cookie.value }) catch unreachable;
            received_len += text.len;
        }
        var result = try fakeChromeResult(gpa, req.url, if (partial) "" else article);
        result.upstream_failed = partial;
        if (req.options.export_cookies) result.cookies = cookies;
        return result;
    }

    fn unavailable(_: Allocator, _: daemon.Request) daemon.ClientError!daemon.Response {
        calls += 1;
        return error.DaemonUnavailable;
    }
};

test "ブラウザ段も、つながらないプロキシと中身が欠けるプロキシを替えて取り直す" {
    if (comptime !daemon.supported) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine: Engine = try .init(testing.allocator, testing.io, &env, .{ .url = "", .proxies = &.{ "http://dead:1", "http://partial:1", "http://alive:1" } });
    defer engine.deinit();
    engine.via_daemon = FakeDaemon.fetch;
    // 2 件目は、休ませたプロキシを試さない。
    for ([_]usize{ 3, 1 }) |expected| {
        FakeDaemon.calls = 0;
        var fetched = try engine.fetch(.browser, test_url, 10_000, .{});
        defer fetched.page.deinit(testing.allocator);
        try testing.expectEqual(types.FailKind.none, fetched.page.extract.defect);
        try testing.expectEqual(expected, FakeDaemon.calls);
    }

    var alone: Engine = try .init(testing.allocator, testing.io, &env, .{ .url = "", .proxies = &.{"http://dead:1"} });
    defer alone.deinit();
    alone.via_daemon = FakeDaemon.fetch;
    try testing.expectEqualStrings("ProxyFailed", (try alone.fetch(.browser, test_url, 10_000, .{})).failed.detail);
}

test "常駐を使えなければ自分で起動し、頼まれていなければ常駐に触れない" {
    if (comptime !daemon.supported) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("ZRAWL_CHROME_PATH", "/nonexistent/chrome");
    for ([_]struct { cli.AutoOptions, types.Tier, usize }{
        .{ .{ .url = "" }, .browser, 1 },
        .{ .{ .url = "", .no_daemon = true }, .browser, 0 },
        .{ .{ .url = "", .stdin = true }, .browser, 0 },
        .{ .{ .url = "" }, .headed, 0 },
    }) |case| {
        const opts, const tier, const expected = case;
        var engine: Engine = try .init(testing.allocator, testing.io, &env, opts);
        defer engine.deinit();
        engine.via_daemon = FakeDaemon.unavailable;
        FakeDaemon.calls = 0;
        // 自分で起動しようとしたことは、Chrome が見つからない失敗で分かる。
        try testing.expectEqualStrings("ChromeNotFound", (try engine.fetch(tier, test_url, 5_000, .{})).failed.detail);
        try testing.expectEqual(expected, FakeDaemon.calls);
    }
}

test "--state-file の Cookie を HTTP 段とブラウザ段で送り、取得の後に書き戻す" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = article;
    var server: OneConnection = undefined;
    try server.start("127.0.0.1", &.{std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nSet-Cookie: sid=fresh; Path=/; HttpOnly; Max-Age=3600\r\nContent-Length: {d}\r\n\r\n{s}", .{ body.len, body })});
    defer server.stop();
    var buffer: [64]u8 = undefined;
    const url = server.url(&buffer);
    var f: CommandFixture = .{};
    defer f.deinit();
    const arena = f.arena.allocator();

    // ファイルがなければ作る。
    var session: Session = try .open(testing.allocator, testing.io, tmp.dir, "state.json");
    {
        defer session.deinit();
        var engine: Engine = try .init(testing.allocator, testing.io, &f.env, .{ .url = url, .tier = .http });
        defer engine.deinit();
        engine.session = &session;
        const run: Run = .{ .gpa = testing.allocator, .io = testing.io, .store = null, .turns = null, .engine = &engine };
        const report = run.fetchOne(arena, engine.opts);
        try testing.expect(report.ok());
        try testing.expectEqual(null, report.error_kind);
    }
    try testing.expect(isPrivate(try tmp.dir.statFile(testing.io, "state.json", .{})));

    var again: Session = try .open(testing.allocator, testing.io, tmp.dir, "state.json");
    defer again.deinit();
    try testing.expectEqualStrings("fresh", again.saved.cookies.items[0].value);
    try testing.expect(again.saved.cookies.items[0].http_only);
    // ブラウザ段は常駐の代役で確かめるので、常駐のない OS ではここまで。
    if (comptime !daemon.supported) return error.SkipZigTest;
    var engine: Engine = try .init(testing.allocator, testing.io, &f.env, .{ .url = url, .tier = .browser });
    defer engine.deinit();
    engine.session = &again;
    engine.via_daemon = FakeDaemon.fetch;
    // ブラウザで `sid` が消え、別の Cookie が付いた。
    FakeDaemon.cookies = &.{.{ .name = "theme", .value = "dark", .domain = "127.0.0.1" }};
    const run: Run = .{ .gpa = testing.allocator, .io = testing.io, .store = null, .turns = null, .engine = &engine };
    try testing.expect(run.fetchOne(arena, engine.opts).ok());
    try testing.expectEqualStrings("sid=fresh;", FakeDaemon.received[0..FakeDaemon.received_len]);
    var after = try state.loadCookies(testing.allocator, testing.io, tmp.dir, "state.json", 0);
    defer after.deinit();
    try testing.expectEqual(1, after.cookies.items.len);
    try testing.expectEqualStrings("theme", after.cookies.items[0].name);

    // 保存できなくても本文は返し、できなかったことを知らせる。
    again.path = "missing/state.json";
    const unsaved = run.fetchOne(arena, engine.opts);
    try testing.expect(unsaved.ok());
    try testing.expectEqual(cli.ErrorKind.internal, unsaved.error_kind.?);
    var out: Io.Writer.Allocating = .init(arena);
    var notes: Io.Writer.Allocating = .init(arena);
    try cli.writeReport(&out.writer, &notes.writer, .{}, unsaved);
    try testing.expectEqualStrings("注意: Cookie を --state-file に保存できません: WriteFailed\n", notes.written());
}

test "読めない --state-file は中身を出さずに断る" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "broken.json", .data = "{\"cookies\": \"ck-secret\"}" });
    try testing.expectError(error.InvalidState, Session.open(testing.allocator, testing.io, tmp.dir, "broken.json"));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const report = try stateFileReport(arena.allocator(), test_url, "broken.json", error.InvalidState);
    try testing.expectEqual(2, report.exitCode());
    try expectNoSecrets(report.error_message.?);
}

test "手元の HTML、Markdown、JSON から本文を作る" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try arena.print(".zig-cache/tmp/{s}", .{tmp.sub_path});
    for ([_]struct { []const u8, []const u8, []const u8, ?cli.ErrorKind }{
        .{ "a.html", article, "本文がここにあります。", null },
        // 拡張子がなくても、中身で見分ける。
        .{ "saved", "\n<!doctype html>" ++ article, "本文がここにあります。", null },
        .{ "b.md", "# 見出し\n\n<b>そのまま</b>", "<b>そのまま</b>", null },
        .{ "c.json", "{\"a\":1}", "```json", null },
        .{ "short.html", "<p>短い文</p>", "短い文", .thin },
        .{ "sjis.txt", "\x93\xfa\x96\x7b\x8c\xea", "日本語", null },
        .{ "euc.txt", "\xc6\xfc\xcb\xdc\xb8\xec", "日本語", null },
        .{ "latin.txt", "caf\xe9", "café", null },
        .{ "damaged.txt", "日本語の文章\xff です", "日本語の文章", null },
        .{ "bytes", "\x00\xff\xfe", "", .unsupported_type },
        .{ "empty.html", "", "", .empty },
    }) |case| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = case[0], .data = case[1] });
        const path = try std.fs.path.join(arena, &.{ dir, case[0] });
        const report = try readLocal(arena, testing.allocator, testing.io, .{ .url = path });
        try testing.expectEqual(case[3], report.error_kind);
        try testing.expect(scan.find(report.markdown, case[2]) != null);
        try testing.expectEqual(null, report.tier);
    }
    const page = try std.fs.path.join(arena, &.{ dir, "a.html" });
    const picked = try readLocal(arena, testing.allocator, testing.io, .{ .url = page, .select = "h1" });
    try testing.expect(picked.selected);
    try testing.expectEqualStrings("# 見出し", std.mem.trim(u8, picked.markdown, "\n"));
    try testing.expectEqual(null, try missingFile(arena, testing.io, .{ .url = page }));
    // 1 件でも読めなければ、取りに行く前に分かる。
    const typo = (try missingFile(arena, testing.io, .{ .url = "", .urls = &.{ test_url, page, "example.com" } })).?;
    try testing.expectEqualStrings("example.com", typo.url);
    try testing.expectEqual(2, typo.exitCode());
    try testing.expect((try missingFile(arena, testing.io, .{ .url = dir })) != null);
}

test "済んだ URL の一覧は、書きかけの行を捨てて続きから書く" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try arena.print(".zig-cache/tmp/{s}/done", .{tmp.sub_path});
    for ([_][2][]const u8{ .{ "", "https://a.test/1\nhttps://a.te" }, .{ "https://a.test/1", "https://a.test/2\n" }, .{ "https://a.test/2", "" } }) |step| {
        var ledger: LedgerFile = try .open(arena, testing.io, path);
        defer ledger.file.close(testing.io);
        if (step[0].len > 0) try testing.expect(ledger.done.contains(step[0]));
        try testing.expect(!ledger.done.contains("https://a.te"));
        try ledger.file.writeStreamingAll(testing.io, step[1]);
    }
    try testing.expectEqualStrings("https://a.test/1\nhttps://a.test/2\n", try tmp.dir.readFileAlloc(testing.io, "done", arena, .limited(100)));
}

test "--data は、JSON とフォームを見分けて送る" {
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{.{ "/search", "application/json", "{\"hits\":[\"見つけたもの\"]}" }});
    defer web.stop();
    var f: CommandFixture = .{};
    defer f.deinit();
    const url = try web.url(f.arena.allocator(), "/search");
    for ([_][]const u8{ "{\"q\":1}", "q=1" }) |data| {
        const report, _ = try f.run(.{ .url = url, .no_cache = true, .tier = .http, .post = data });
        try testing.expect(scan.find(report.markdown, "見つけたもの") != null);
    }
    try testing.expectEqual(2, std.mem.count(u8, web.log.items, "POST /search"));
    try testing.expectEqual(1, std.mem.count(u8, web.log.items, "Content-Type: application/json\r\n"));
    try testing.expectEqual(1, std.mem.count(u8, web.log.items, "Content-Type: application/x-www-form-urlencoded\r\n"));
}

test "トークンは結び付けたホストにだけ送り、出力にも保存にも残さない" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{.{ "/echo", "application/json", "{\"sent\":\"Bearer tok-secret\",\"text\":\"鍵の要る本文\"}" }});
    defer web.stop();
    var other: FakeWeb = undefined;
    try other.start("127.0.0.1", &.{.{ "/echo", "application/json", "{\"text\":\"公開の本文\"}" }});
    defer other.stop();
    var f: CommandFixture = .{};
    defer f.deinit();
    const arena = f.arena.allocator();
    const path = try arena.print(".zig-cache/tmp/{s}/token", .{tmp.sub_path});
    const host = try arena.print("{f}", .{web.server.socket.address});
    var failed: []const u8 = "";
    const files: []const cli.TokenFile = &.{.{ .host = host, .path = path }};

    if (comptime sys.os != .windows) {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "tok-secret\n", .flags = .{ .permissions = .fromMode(0o644) } });
        try testing.expectError(error.NotPrivate, loadTokens(arena, testing.io, files, &failed));
        try testing.expectEqualStrings(host, failed);
        try tmp.dir.deleteFile(testing.io, "token");
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "a\nb", .flags = .{ .permissions = sys.private_file } });
    try testing.expectError(error.InvalidToken, loadTokens(arena, testing.io, files, &failed));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "token", .data = "tok-secret\n", .flags = .{ .permissions = sys.private_file } });
    const tokens = try loadTokens(arena, testing.io, files, &failed);

    var engine = testEngine(&f.env);
    engine.opts.tier = .http;
    defer engine.deinit();
    engine.tokens = tokens;
    var store = try cache.CacheStore.open(":memory:");
    defer store.close();
    const run: Run = .{ .gpa = testing.allocator, .io = testing.io, .store = store, .turns = null, .engine = &engine };
    const url = try web.url(arena, "/echo");
    const report = run.fetchOne(arena, .{ .url = url });
    try testing.expect(scan.find(report.markdown, "鍵の要る本文") != null);
    try testing.expectEqual(null, scan.find(report.markdown, "tok-secret"));
    try testing.expectEqual(1, std.mem.count(u8, web.log.items, "Authorization: Bearer tok-secret\r\n"));
    try testing.expectEqual(null, try store.getStale(arena, url, cache_format, .any));
    try testing.expect(run.fetchOne(arena, .{ .url = try other.url(arena, "/echo") }).ok());
    try testing.expectEqual(null, scan.find(other.log.items, "Authorization"));

    const token: Token = .{ .host = "api.test", .line = "X-Key: v" };
    for ([_]struct { []const u8, bool }{
        .{ "https://api.test/a", true },      .{ "https://API.test:443/", true }, .{ "http://api.test/", false },
        .{ "https://api.test:8443/", false }, .{ "https://b.api.test/", false },  .{ "https://api.test@evil.test/", false },
    }) |case| try testing.expectEqual(case[1], token.covers(case[0]));
}

/// パスごとに決めた応答を返すサイト。1 回の接続で 1 つだけ答える。
const FakeWeb = struct {
    server: Io.net.Server,
    pages: []const [3][]const u8,
    task: Io.Future(void) = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    /// 受け取ったリクエストをつないだもの。
    log: std.ArrayList(u8) = .empty,

    fn start(self: *FakeWeb, host: []const u8, pages: []const [3][]const u8) !void {
        const address: Io.net.IpAddress = try .parse(host, 0);
        self.* = .{ .server = try address.listen(testing.io, .{}), .pages = pages };
        errdefer self.server.deinit(testing.io);
        self.task = try testing.io.concurrent(serve, .{self});
    }

    fn stop(self: *FakeWeb) void {
        self.stopping.store(true, .release);
        self.task.cancel(testing.io);
        self.server.deinit(testing.io);
        self.log.deinit(testing.allocator);
    }

    fn serve(self: *FakeWeb) void {
        // 中止の合図は 1 度しか届かない。読み書きの途中で受けると別の失敗に見えるので、旗でも確かめる。
        while (!self.stopping.load(.acquire)) self.answer() catch |err| if (err == error.Canceled) return;
    }

    fn answer(self: *FakeWeb) !void {
        const io = testing.io;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var writer = stream.writer(io, &.{});
        const first = self.log.items.len;
        // 要求を書き留め終えてから答える。先に答えると、試験が途中の記録を読むことがある。
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            try self.log.appendSlice(testing.allocator, line);
            if (std.mem.eql(u8, line, "\r\n")) break;
        }
        var words = std.mem.tokenizeScalar(u8, self.log.items[first..], ' ');
        _ = words.next();
        const wanted = words.next() orelse return;
        for (self.pages) |page| if (std.mem.eql(u8, page[0], wanted)) {
            return writer.interface.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ page[1], page[2].len, page[2] });
        };
        try writer.interface.writeAll("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }

    fn url(self: *const FakeWeb, arena: Allocator, path: []const u8) ![]const u8 {
        return arena.print("http://{f}{s}", .{ self.server.socket.address, path });
    }
};

const drawn_text = drawn_sentence ++ drawn_sentence ++ drawn_sentence ++ drawn_sentence;
const drawn_sentence = "この段落はスクリプトが描いたものです。HTTP で受け取った HTML には入っていません。取得した本文は、見出しと段落と一緒に出力されます。";

test "スクリプトが描くページを、ブラウザを使わずに取る" {
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{
        .{ "/", "text/html", "<title>題名</title><div id=app></div><script src=/app.js></script>" },
        .{ "/app.js", "text/javascript", "fetch('/data').then(r => r.json()).then(d => { document.getElementById('app').innerHTML = '<h1>' + d.h + '</h1><p>' + d.p + '</p>'; });" },
        .{ "/data", "application/json", "{\"h\":\"見出し\",\"p\":\"" ++ drawn_text ++ "\"}" },
    });
    defer web.stop();
    var f: CommandFixture = .{};
    defer f.deinit();
    const url = try web.url(f.arena.allocator(), "/");
    const opts: cli.AutoOptions = .{ .url = url, .no_cache = true, .no_daemon = true, .format = .json, .headers = &.{"Authorization: Bearer hdr-secret"} };
    const report, _ = try f.run(opts);
    try testing.expectEqual(types.Tier.js, report.tier.?);
    // HTTP、スクリプトの順。軽い表現を指していないので、代替は試さない。
    try testing.expectEqual(2, report.attempts.len);
    try testing.expect(scan.find(report.markdown, "スクリプトが描いた") != null);
    try testing.expectEqualStrings("題名", report.title);
    try testing.expectEqual(0, report.metadata.links_count.?);
    // 同じサイトへの通信には、利用者のヘッダも付く。
    try testing.expectEqual(3, std.mem.count(u8, web.log.items, "Bearer hdr-secret"));
    // 段を飛ばす指定では、ブラウザへ進む。
    try f.env.put("ZRAWL_CHROME_PATH", "/nonexistent/chrome");
    var plain = opts;
    plain.no_js = true;
    const skipped, _ = try f.run(plain);
    try testing.expect(!skipped.ok());
    try testing.expectEqual(types.Tier.browser, skipped.attempts[skipped.attempts.len - 1].tier);
}

test "本文の薄いページは、フレームワークのデータを 1 回だけ読む" {
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{
        .{ "/a", "text/html", "<title>題名</title><div data-sveltekit-preload-data=hover></div><script>__sveltekit_x = {}</script>" },
        .{ "/a/__data.json", "application/json", "{\"type\":\"data\",\"nodes\":[{\"type\":\"data\",\"data\":[{\"body\":1},\"<h1>見出し</h1><p>" ++ drawn_text ++ "</p>\"]}]}" },
    });
    defer web.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    engine.opts.headers = &.{"Authorization: Bearer hdr-secret"};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const url = try web.url(arena.allocator(), "/a");
    var fetched = try engine.fetch(.http, url, 5_000, .{});
    defer fetched.page.deinit(testing.allocator);
    try testing.expectEqual(types.FailKind.none, fetched.page.extract.defect);
    try testing.expect(scan.find(fetched.page.extract.markdown, "スクリプトが描いた") != null);
    try testing.expectEqualStrings("題名", fetched.page.extract.title);
    try testing.expectEqual(2, std.mem.count(u8, web.log.items, "GET "));
    // データには利用者のヘッダを渡さない。
    try testing.expectEqual(1, std.mem.count(u8, web.log.items, "hdr-secret"));
    // JSON には、選ぶ要素もリンクもない。
    engine.opts.view = .links;
    var linked = try engine.fetch(.http, url, 5_000, .{});
    defer linked.page.deinit(testing.allocator);
    try testing.expectEqual(3, std.mem.count(u8, web.log.items, "GET "));
}

test "先に試したデータの URL が使えなければ、次のフィードから本文を読む" {
    const feed = "<feed xmlns=\"http://www.w3.org/2005/Atom\"><title>題名</title><entry><title>見出し</title><link href=\"/a/1\"/><content>" ++ drawn_text ++ "</content></entry></feed>";
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{
        .{ "/a", "text/html", "<title>題名</title><link rel=alternate type=application/atom+xml href=/a.atom><div data-sveltekit-preload-data=hover></div><script>__sveltekit_x = {}</script>" },
        .{ "/a.atom", "application/atom+xml", feed },
    });
    defer web.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fetched = try engine.fetch(.http, try web.url(arena.allocator(), "/a"), 5_000, .{});
    defer fetched.page.deinit(testing.allocator);
    try testing.expectEqual(types.FailKind.none, fetched.page.extract.defect);
    try testing.expect(scan.find(fetched.page.extract.markdown, "スクリプトが描いた") != null);
    try testing.expectEqual(1, std.mem.count(u8, web.log.items, "GET /a/__data.json "));
    try testing.expectEqual(3, std.mem.count(u8, web.log.items, "GET "));
}

test "公開 JSON の続きは同時に取り、応答を頼んだ順に並べる" {
    // どちらのサーバーも、もう一方へ要求が届くまで答えない。1 件ずつ取ると、期限まで進まない。
    const Pair = struct {
        servers: [2]Io.net.Server,
        arrived: [2]Io.Event = .{ .unset, .unset },

        fn serve(p: *@This(), index: usize) void {
            p.answer(index) catch {};
        }

        fn answer(p: *@This(), index: usize) !void {
            const stream = try p.servers[index].accept(testing.io);
            defer stream.close(testing.io);
            var read_buffer: [4096]u8 = undefined;
            var reader = stream.reader(testing.io, &read_buffer);
            while (!std.mem.eql(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
            p.arrived[index].set(testing.io);
            try p.arrived[1 - index].wait(testing.io);
            var writer = stream.writer(testing.io, &.{});
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: close\r\n\r\n{d}", .{index});
        }
    };
    const any: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var pair: Pair = .{ .servers = undefined };
    pair.servers[0] = try any.listen(testing.io, .{});
    defer pair.servers[0].deinit(testing.io);
    pair.servers[1] = try any.listen(testing.io, .{});
    defer pair.servers[1].deinit(testing.io);
    var tasks: [2]Io.Future(void) = undefined;
    for (&tasks, 0..) |*task, i| task.* = try testing.io.concurrent(Pair.serve, .{ &pair, i });
    defer for (&tasks) |*task| task.cancel(testing.io);

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var endpoints: [3]sns.Endpoint = @splat(.{ .format = .reddit_more, .url = "http://127.0.0.1:1/" });
    for (&pair.servers, [_]usize{ 0, 2 }) |*server, at| endpoints[at].url = try arena.allocator().print("http://{f}/", .{server.socket.address});
    const responses = try engine.fetchEndpoints(arena.allocator(), &endpoints, nowMs(testing.io) + 5_000);
    defer for (responses) |response| if (response) |r| http.freeResponse(testing.allocator, r);
    try testing.expectEqualStrings("0", responses[0].?.body);
    try testing.expectEqual(null, responses[1]);
    try testing.expectEqualStrings("1", responses[2].?.body);
}

test "空きを返す番は、同時に終わった取得の 1 つだけに渡す" {
    var last_ms: std.atomic.Value(i64) = .init(0);
    try testing.expect(!heap.claim(&last_ms, 199));
    const Racer = struct {
        fn run(last: *std.atomic.Value(i64), wins: *std.atomic.Value(u32)) void {
            if (heap.claim(last, 1_000)) _ = wins.fetchAdd(1, .monotonic);
        }
    };
    var wins: std.atomic.Value(u32) = .init(0);
    var threads: [8]std.Thread = undefined;
    for (&threads) |*thread| thread.* = try .spawn(.{}, Racer.run, .{ &last_ms, &wins });
    for (threads) |thread| thread.join();
    try testing.expectEqual(1, wins.load(.monotonic));
}

test "Cookie を書いて読み直すだけの検査は、Chrome なしで越える" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const gpa = testing.allocator;
    var drawn = try js_dom.run(gpa, "<script>document.cookie = 'pass=' + (6 * 7) + '; path=/'; document.cookie = 'old=; Max-Age=0'; document.cookie = 'other=1; Domain=other.test'; location.reload()</script>", test_url, .{});
    defer drawn.deinit(gpa);
    try testing.expectEqualStrings("pass=42", (try reloadCookies(arena.allocator(), drawn, test_url, null, 0)).?);
    // 別のページへ移るだけなら、そのページは頼まれたものではない。
    try testing.expectEqual(null, try reloadCookies(arena.allocator(), drawn, "https://example.com/b", null, 0));

    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{.{ "/", "text/html", "<script>if (!document.cookie) { document.cookie = 'pass=42'; location.reload() }</script>" }});
    defer web.stop();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    var shell = try engine.fetch(.http, try web.url(arena.allocator(), "/"), 5_000, .{});
    defer shell.page.deinit(gpa);
    var again = try engine.runScripts(shell.page, 5_000, .{});
    defer if (again == .page) again.page.deinit(gpa);
    // 読み直しは 1 回だけで、そのページのスクリプトはもう動かさない。
    try testing.expectEqual(2, std.mem.count(u8, web.log.items, "GET / "));
    try testing.expectEqual(1, std.mem.count(u8, web.log.items, "Cookie: pass=42\r\n"));
}

test "読み直しに付ける Cookie は、ブラウザがそのページへ送るものだけにする" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const page = "https://www.example.com/a/b?q=1";
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ page, "a=1", "a=1" },
        .{ page, " a = 1 ; Path=/; Secure; SameSite=Lax", "a=1" },
        // 消すための行。
        .{ page, "a=", null },
        .{ page, "a=1; Max-Age=0", null },
        .{ page, "a=1; max-age = -1", null },
        .{ page, "a=1; Expires=Thu, 01 Jan 1970 00:00:00 GMT", null },
        .{ page, "a=1; expires=Thu, 01-Jan-1970 00:00:01 UTC", null },
        // `Max-Age` が勝つ。読めない値はないものとする。
        .{ page, "a=1; Max-Age=60; Expires=Thu, 01 Jan 1970 00:00:00 GMT", "a=1" },
        .{ page, "a=1; Max-Age=0; Expires=Fri, 01 Jan 2100 00:00:00 GMT", null },
        .{ page, "a=1; Max-Age=soon; Expires=never", "a=1" },
        .{ page, "a=1; Expires=Fri, 01 Jan 2100 00:00:00 GMT", "a=1" },
        // 範囲。
        .{ page, "a=1; Path=/a", "a=1" },
        .{ page, "a=1; Path=/a/b", "a=1" },
        .{ page, "a=1; Path=/a/", "a=1" },
        .{ page, "a=1; Path=/a/bc", null },
        .{ page, "a=1; Path=/other", null },
        .{ page, "a=1; Path=", "a=1" },
        .{ page, "a=1; Domain=.example.com", "a=1" },
        .{ page, "a=1; Domain=ample.com", null },
        .{ page, "a=1; Domain=sub.www.example.com", null },
        .{ "http://www.example.com/", "a=1; Secure", null },
        .{ "http://www.example.com/", "a=1", "a=1" },
        .{ "http://127.0.0.1:8080/", "a=1; Domain=127.0.0.1", "a=1" },
    }) |case| {
        const url, const line, const expected = case;
        const written = [_][]u8{try arena.allocator().dupe(u8, line)};
        var drawn: js_dom.JsResult = undefined;
        drawn.navigation = try arena.allocator().dupe(u8, url);
        drawn.cookies = @constCast(&written);
        errdefer std.debug.print("{s} に {s}\n", .{ url, line });
        const got = try reloadCookies(arena.allocator(), drawn, url, null, 1_800_000_000);
        if (expected) |header| try testing.expectEqualStrings(header, got.?) else try testing.expectEqual(null, got);
    }
}

test "描くものがない短いページは、スクリプトがすべて無事に終わったときだけ Chrome なしで認める" {
    const short = "<title>Short</title><h2>Short page</h2><h3>by its author</h3>";
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{
        .{ "/clean", "text/html", short ++ "<script>document.title += '!'</script>" },
        .{ "/tracked", "text/html", short ++ "<script src=https://www.googletagmanager.com/gtag/js></script>" },
        .{ "/checked", "text/html", short ++ "<script src=https://challenges.cloudflare.com/turnstile/v0/api.js></script>" },
        .{ "/throws", "text/html", short ++ "<script>missing()</script>" },
        .{ "/fails", "text/html", short ++ "<script src=/gone.js></script>" },
        .{ "/leaves", "text/html", short ++ "<script>location.href = '/next'</script>" },
    });
    defer web.stop();
    var f: CommandFixture = .{};
    defer f.deinit();
    try f.env.put("ZRAWL_CHROME_PATH", "/nonexistent/chrome");
    for ([_][]const u8{ "/clean", "/tracked", "/checked", "/throws", "/fails", "/leaves" }, 0..) |path, i| {
        const report, _ = try f.run(.{ .url = try web.url(f.arena.allocator(), path), .no_cache = true, .no_daemon = true });
        try testing.expectEqual(i < 2, report.ok());
        try testing.expectEqual(@as(types.Tier, if (i < 2) .js else .browser), report.attempts[report.attempts.len - 1].tier);
    }
}

test "ページのスクリプトは、ほかのホストの内部アドレスに触れず、利用者のヘッダも渡せない" {
    var inner: FakeWeb = undefined;
    try inner.start("127.0.0.2", &.{.{ "/secret", "text/plain", "secret" }});
    defer inner.stop();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    engine.opts.headers = &.{"Authorization: Bearer hdr-secret"};
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const url = try inner.url(arena.allocator(), "/secret");
    var subrequests: Subrequests = .{ .engine = &engine, .page_url = "https://example.com/", .deadline = nowMs(testing.io) + 5_000 };
    try testing.expectError(error.BlockedAddress, Subrequests.answer(&subrequests, arena.allocator(), "GET", url, null));
    // `--allow-private` のプロキシでも、URL で分かる内部アドレスは断る。
    engine.opts.proxies = &.{"http://127.0.0.1:1"};
    try testing.expectError(error.BlockedAddress, Subrequests.answer(&subrequests, arena.allocator(), "GET", url, null));
    engine.opts.proxies = &.{};
    try testing.expectEqualStrings("", inner.log.items);
    // 内部のページ自身のオリジンには届く。
    subrequests.page_url = try inner.url(arena.allocator(), "/");
    const got = try Subrequests.answer(&subrequests, arena.allocator(), "GET", url, null);
    try testing.expectEqualStrings("secret", got.body);
    try testing.expectError(error.UnsupportedMethod, Subrequests.answer(&subrequests, arena.allocator(), "DELETE", url, null));

    try testing.expectError(error.Skipped, Subrequests.answer(&subrequests, arena.allocator(), "GET", "https://www.googletagmanager.com/gtag/js", null));
    try testing.expect(!subrequests.met_check);
    try testing.expectError(error.Skipped, Subrequests.answer(&subrequests, arena.allocator(), "GET", "https://challenges.cloudflare.com/turnstile/v0/api.js", null));
    try testing.expect(subrequests.met_check);
}

test "<frameset> のページは、中のページをつないで本文にする" {
    const sentence = "フレームの中の本文です。古いサイトでは、目次と本文が別のページに分かれています。";
    const part = "<p>" ++ sentence ++ sentence ++ sentence ++ "</p>";
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{
        .{ "/", "text/html", "<title>古いサイト</title><frameset cols='20%,*'><frame src=menu.html><frame src=/doc/inner.html></frameset>" },
        .{ "/menu.html", "text/html", "<a href=a.html>目次の項目</a>" },
        .{ "/doc/inner.html", "text/html", "<frameset><frame src=body.html></frameset>" },
        .{ "/doc/body.html", "text/html", "<h1 class=x>中の見出し</h1>" ++ part ++ "<a href=next.html>次へ</a>" },
    });
    defer web.stop();
    var f: CommandFixture = .{};
    defer f.deinit();
    const arena = f.arena.allocator();
    const opts: cli.AutoOptions = .{ .url = try web.url(arena, "/"), .no_cache = true, .tier = .http, .view = .links, .select = ".x" };
    const report, _ = try f.run(opts);
    try testing.expect(report.ok());
    try testing.expectEqualStrings("古いサイト", report.title);
    try testing.expectEqual(2, report.links.?.len);
    try testing.expectEqualStrings(try web.url(arena, "/a.html"), report.links.?[0].url);
    try testing.expectEqualStrings(try web.url(arena, "/doc/next.html"), report.links.?[1].url);
    try testing.expectEqualStrings("# 中の見出し", std.mem.trim(u8, report.markdown, "\n"));
    var whole = opts;
    whole.select = null;
    whole.view = .full;
    const joined, _ = try f.run(whole);
    try testing.expect(scan.find(joined.markdown, "フレームの中の本文です。") != null);
}

test "--select、--links、構造化した情報を報告に入れる" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "<html lang=ja><meta name=author content=著者><meta property='article:published_time' content=2026-12-01>" ++ article ++ "<div class=price>100 円</div><a href=/b>次</a>" } };
    const opts: cli.AutoOptions = .{ .url = test_url, .no_cache = true, .format = .json };
    var select = opts;
    select.select = ".price";
    const price = try cli.applyView(f.arena.allocator(), try f.call(null, select), select);
    try testing.expectEqualStrings("100 円", std.mem.trim(u8, price.markdown, "\n"));
    try testing.expectEqualStrings("著者", price.metadata.author.?);
    try testing.expectEqualStrings("2026-12-01", price.metadata.published_at.?);
    try testing.expectEqualStrings("ja", price.metadata.language.?);
    try testing.expectEqual(1, price.metadata.links_count.?);
    try testing.expect(price.metadata.page_type != null);

    var links = opts;
    links.view = .links;
    const listed = try f.call(null, links);
    try testing.expectEqualStrings("https://example.com/b", listed.links.?[0].url);

    // 要素がなければ、ブラウザ段でも確かめてから失敗にする。
    f.engine.browser = f.engine.http;
    select.select = ".missing";
    const missing = try f.call(null, select);
    try testing.expectEqual(cli.ErrorKind.select_no_match, missing.error_kind.?);
    try testing.expectEqual(types.Tier.browser, missing.tier.?);
    select.select = "p[";
    try testing.expectEqual(2, (try f.call(null, select)).exitCode());

    // HTML のない本文では、頼まれたものを作れない。
    f.engine.http = .{ .page = .{ .body = testPdf(1, ""), .content_type = "application/pdf" } };
    select.select = ".price";
    for ([_]cli.AutoOptions{ select, links }) |o| {
        const refused = try cli.applyView(f.arena.allocator(), try f.call(null, o), o);
        try testing.expectEqual(cli.ErrorKind.unsupported_type, refused.error_kind.?);
    }
}

test "キャッシュから返すページにも、構造化した情報が付く" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.http = .{ .page = .{ .body = "<meta name=author content=著者>" ++ article } };
    _ = try f.run(.{ .url = test_url });
    const second = try f.run(.{ .url = test_url, .format = .json });
    try testing.expectEqual(types.CacheSource.cached, second.source.?);
    try testing.expectEqualStrings("著者", second.metadata.author.?);
}

test "Office の文書でない ZIP と、壊れた Office の文書は型付きの失敗にする" {
    var f: Fixture = try .init();
    defer f.deinit();
    f.engine.browser = .{ .page = .{ .body = article } };
    const docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
    for ([_][2][]const u8{ .{ docx, "PK\x03\x04broken" }, .{ "text/html", "PK\x03\x04" ++ article }, .{ docx, article } }) |case| {
        f.engine.http = .{ .page = .{ .content_type = case[0], .body = case[1] } };
        const report = try f.call(null, .{ .url = test_url });
        try testing.expectEqual(cli.ErrorKind.unsupported_type, report.error_kind.?);
        try testing.expectEqual(1, report.attempts.len);
    }
}

test "map はページ内のリンクとサイトマップから、同じサイトの URL を集める" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var web: FakeWeb = undefined;
    try web.start("127.0.0.1", &.{});
    defer web.stop();
    const origin = try web.url(arena, "");
    web.pages = &.{
        .{ "/", "text/html", "<a href=/a>A</a><a href=/b#x>B</a><a href=https://other.example/>外</a>" },
        .{ "/robots.txt", "text/plain", try arena.print("User-agent: *\nSitemap: {s}/index.xml\n", .{origin}) },
        .{ "/index.xml", "application/xml", try arena.print("<sitemapindex><sitemap><loc>{s}/pages.xml</loc></sitemap><sitemap><loc>{s}/index.xml</loc></sitemap></sitemapindex>", .{ origin, origin }) },
        .{ "/pages.xml", "application/xml", try arena.print("<urlset><url><loc>{s}/b</loc></url><url><loc>{s}/c</loc></url></urlset>", .{ origin, origin }) },
    };
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var engine = testEngine(&env);
    defer engine.deinit();
    const url = try web.url(arena, "/");
    const all = try mapSite(arena, &engine, .{ .fetch = .{ .url = url } });
    try testing.expectEqual(null, all.error_kind);
    try testing.expectEqual(3, all.urls.len);
    for (all.urls, [_][]const u8{ "/a", "/b", "/c" }) |got, path| try testing.expectEqualStrings(try web.url(arena, path), got);
    try testing.expect(!all.truncated);
    const some = try mapSite(arena, &engine, .{ .limit = 2, .fetch = .{ .url = url } });
    try testing.expect(some.truncated and some.urls.len == 2);

    // 何も見つからなければ、ページを取れなかった理由を返す。
    web.pages = &.{};
    try testing.expectEqual(cli.ErrorKind.http_error, (try mapSite(arena, &engine, .{ .fetch = .{ .url = url } })).error_kind.?);
    engine.opts.public_only = true;
    try testing.expectEqual(cli.ErrorKind.invalid_url, (try mapSite(arena, &engine, .{ .fetch = .{ .url = url } })).error_kind.?);
}
