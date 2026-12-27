//! 続けて呼ばれる `zrawl` が分け合う Chrome。要るときに裏で起動し、しばらく使われなければ自分で終わる。
//!
//! 常駐の寿命は、ロックファイルの `flock` 1 つで決まる。つながらなかったクライアントがロックを取り、
//! そのロックごと常駐プロセスへ引き継ぐ。だから、ロックが取れれば常駐はいない。残ったソケットは
//! 安全に捨てられ、同時に 2 つ起動することもない。強制終了されても、ロックはカーネルが外す。
//!
//! 常駐はブラウザ段の近道でしかない。使えないときは `error.DaemonUnavailable` を返すので、
//! 呼び出し側は自分で Chrome を起動する。
const std = @import("std");
const chrome = @import("chrome.zig");
const proxy = @import("proxy.zig");
const state = @import("state.zig");
const types = @import("types.zig");

const c = std.c;
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;

/// 常駐は、Linux のロックの引き継ぎ、`/proc`、Unix ソケットの権限に頼る。ほかの OS では、取得のたびに Chrome を起動する。
pub const supported = @import("builtin").os.tag == .linux;

pub const Request = struct {
    url: []const u8,
    tier: types.Tier = .browser,
    public_only: bool = true,
    /// `timeout_ms` は、常駐の起動を待つ時間も含む。ヘッダ、Cookie、プロキシの URL は秘密情報。
    options: chrome.FetchOptions = .{},
};

/// `deinit` で解放する。
pub const Response = chrome.FetchResult;

pub const ClientError = chrome.FetchError || error{
    /// 常駐を使えない。取得の失敗ではないので、呼び出し側が自分で Chrome を起動すること。
    DaemonUnavailable,
};

pub const Status = struct {
    pid: i32,
    uptime_ms: u64,
    /// 今の取得の数。
    fetching: u32,
    /// 終えた取得の数。
    served: u64,
    /// メモリが増えて入れ替えた回数。
    recycled: u64,
    /// 起動している Chrome の数。
    browsers: u32,
    /// 先に用意して待機させている空ページの数。
    prewarmed: u32 = 0,
    /// 最後に測った、Chrome 全体の PSS。
    pss_bytes: u64,
};

pub const ServerOptions = struct {
    /// null なら既定の場所。
    socket_path: ?[:0]const u8 = null,
    /// 起動したクライアントから引き継いだロック。null なら自分で取る。
    lock_fd: ?c.fd_t = null,
    /// 取得がこの間なければ終わる。`status` は寿命を延ばさない。
    idle_ms: u32 = 60_000,
    /// 1 つの Chrome のプロセス全体の PSS。超えたら、取得の合間に入れ替える。
    max_pss_bytes: u64 = 384 * 1024 * 1024,
    /// 同時の取得の上限。超えた分は待たせずに断る。待たせると、クライアントの時間を使い切ってしまう。
    max_fetches: u32 = 8,
    /// 同時に開くページの上限。1 ページで 50〜300 MiB 増える。空きは残り時間の 3 分の 1 まで待ち、空かなければ断る。
    max_pages: u32 = 2,
};

/// `argv[1]` に置く合言葉。
pub const worker_arg = "--daemon-worker";

/// 常駐として起動されたなら、`runDaemonServer` に渡す指定。違えば null。
pub fn workerOptions(args: []const [:0]const u8) ?ServerOptions {
    if (!supported or args.len < 2 or !std.mem.eql(u8, args[1], worker_arg)) return null;
    if (args.len < 4) return .{};
    return .{ .socket_path = args[2], .lock_fd = std.fmt.parseInt(c.fd_t, args[3], 10) catch null };
}

/// 画面なしのブラウザ段だけを引き受ける。`https://` のプロキシは、Chrome へ渡す中継が扱えない。
pub fn canUseDaemon(req: Request) bool {
    if (!supported or req.tier != .browser) return false;
    const upstream = req.options.upstream_proxy orelse return true;
    const parsed = proxy.parse(upstream) catch return false;
    return parsed.scheme != .https;
}

// クライアント

/// 常駐の Chrome で開く。いなければ起動する。
pub fn fetchViaDaemon(gpa: Allocator, req: Request) ClientError!Response {
    if (comptime !supported) return error.DaemonUnavailable;
    if (!canUseDaemon(req)) return error.DaemonUnavailable;
    var buf: PathBuffer = undefined;
    const socket = defaultSocketPath(&buf) orelse return error.DaemonUnavailable;
    return fetchAt(gpa, socket, req, startWorker);
}

/// 動いている常駐の様子。いなければ `error.NotRunning`。起動はしない。
pub fn status(gpa: Allocator) (error{NotRunning} || Allocator.Error)!Status {
    if (comptime !supported) return error.NotRunning;
    var buf: PathBuffer = undefined;
    return statusAt(gpa, defaultSocketPath(&buf) orelse return error.NotRunning);
}

/// 進行中の取得を待って終わらせ、プロセスが片付くまで戻らない。いなければ false。
pub fn stop(gpa: Allocator) (error{StopTimeout} || Allocator.Error)!bool {
    if (comptime !supported) return false;
    var buf: PathBuffer = undefined;
    return stopAt(gpa, defaultSocketPath(&buf) orelse return false);
}

/// 接続と起動にかけてよい時間。これを超えるなら、自分で Chrome を起動するほうが早い。
const connect_budget_ms = 3_000;
const control_timeout_ms = 20_000;
/// 取得 1 件の既定の上限より長く待つ。
const stop_timeout_ms = 40_000;
/// 保存したセッションの Cookie も載る。
const max_request = 8 * 1024 * 1024;
/// CDP の 1 通の上限(64 MiB)の HTML が、JSON の符号化で膨らむ分を見込む。
const max_reply = 256 * 1024 * 1024;

const Call = union(enum) {
    fetch: Fetch,
    status,
    stop,

    const Fetch = struct {
        identity: u64,
        request: Request,
        /// `request.options.cookies` の中身。`CdpCookie` は Chrome へ渡す形で書き出され、読み戻せないので、分けて運ぶ。
        cookies: []const SavedCookie,
    };

    const SavedCookie = struct { cookie: state.Cookie, url: []const u8 };

    fn fetching(arena: Allocator, req: Request) Allocator.Error!Call {
        const cookies = try arena.alloc(SavedCookie, req.options.cookies.len);
        for (cookies, req.options.cookies) |*to, from| to.* = .{ .cookie = from.cookie, .url = from.url };
        var bare = req;
        bare.options.cookies = &.{};
        return .{ .fetch = .{ .identity = identity(), .request = bare, .cookies = cookies } };
    }

    fn restore(call: Fetch, arena: Allocator) Allocator.Error!Request {
        const cookies = try arena.alloc(state.CdpCookie, call.cookies.len);
        for (cookies, call.cookies) |*to, from| to.* = .{ .cookie = from.cookie, .url = from.url };
        var req = call.request;
        req.options.cookies = cookies;
        return req;
    }
};

const Reply = union(enum) {
    page: Page,
    /// `chrome.FetchError` の名前。
    failed: []const u8,
    /// 引き受けられない。クライアントが自分で取る。
    declined,
    status: Status,
    stopping,
};

/// `chrome.FetchResult` から `arena` を除いたもの。
const Page = struct {
    html: []const u8,
    final_url: []const u8,
    content_type: []const u8,
    status: u16,
    elapsed_ms: u64,
    waf_vendor: types.WafVendor,
    clearance: ?chrome.Clearance,
    cookies: []const state.Cookie,
    upstream_failed: bool,
    observed_apis: []const chrome.ObservedApi,

    const names = @typeInfo(Page).@"struct".field_names;

    comptime {
        // `FetchResult` に足した項目を、黙って落とさない。
        std.debug.assert(names.len + 1 == @typeInfo(Response).@"struct".field_names.len);
    }

    fn from(result: *const Response) Page {
        var page: Page = undefined;
        inline for (names) |name| @field(page, name) = @field(result, name);
        return page;
    }

    fn into(page: Page, arena: std.heap.ArenaAllocator) Response {
        var result: Response = undefined;
        result.arena = arena;
        inline for (names) |name| @field(result, name) = @field(page, name);
        return result;
    }
};

/// ロックを渡して常駐を起動する。起動の成否だけを返し、準備が終わるのは待たない。
const StartFn = fn (socket: [:0]const u8, lock: c.fd_t) bool;

fn fetchAt(gpa: Allocator, socket: [:0]const u8, req: Request, start: *const StartFn) ClientError!Response {
    const deadline = nowMs() + req.options.timeout_ms;
    const connect_deadline = @min(deadline, nowMs() + connect_budget_ms);
    var starts: u32 = 0;
    var backoff_ms: isize = 2;
    while (true) {
        if (connect(socket)) |fd| {
            defer _ = c.close(fd);
            var timed = req;
            timed.options.timeout_ms = @intCast(@max(deadline - nowMs(), 1));
            // 返事の前に切れたら、相手はちょうど終わるところだった。取得は何度しても同じなので、やり直す。
            if (try fetchOn(gpa, fd, timed, deadline + 2_000)) |response| return response;
        } else if (takeLock(socket)) |lock| {
            defer _ = c.close(lock);
            // 2 回起動しても居着かないなら、この環境では動かない。
            if (starts == 2 or !start(socket, lock)) return error.DaemonUnavailable;
            starts += 1;
        }
        if (nowMs() >= connect_deadline) return error.DaemonUnavailable;
        pause(backoff_ms);
        backoff_ms = @min(backoff_ms * 2, 50);
    }
}

/// 返事の前に接続が切れたら null。
fn fetchOn(gpa: Allocator, fd: c.fd_t, req: Request, deadline: i64) ClientError!?Response {
    var req_arena: std.heap.ArenaAllocator = .init(Zeroing.wrap(&gpa));
    defer req_arena.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const reply = roundTrip(gpa, arena.allocator(), fd, try .fetching(req_arena.allocator(), req), deadline) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return error.Timeout,
        error.Malformed, error.TooBig => return error.DaemonUnavailable,
        error.Closed => {
            arena.deinit();
            return null;
        },
    };
    switch (reply) {
        .page => |page| return page.into(arena),
        .failed => |name| {
            inline for (@typeInfo(chrome.FetchError).error_set.error_names.?) |known| {
                if (std.mem.eql(u8, name, known)) return @field(chrome.FetchError, known);
            }
            return error.DaemonUnavailable;
        },
        .declined, .status, .stopping => return error.DaemonUnavailable,
    }
}

fn statusAt(gpa: Allocator, socket: [:0]const u8) (error{NotRunning} || Allocator.Error)!Status {
    return switch (try control(gpa, socket, .status) orelse return error.NotRunning) {
        .status => |found| found,
        else => error.NotRunning,
    };
}

fn stopAt(gpa: Allocator, socket: [:0]const u8) (error{StopTimeout} || Allocator.Error)!bool {
    const deadline = nowMs() + stop_timeout_ms;
    if (try control(gpa, socket, .stop) == null) return false;
    while (nowMs() < deadline) : (pause(5)) {
        const lock = takeLock(socket) orelse continue;
        _ = c.close(lock);
        return true;
    }
    return error.StopTimeout;
}

/// 文字列を含まない返事だけに使う。常駐がいなければ null。
fn control(gpa: Allocator, socket: [:0]const u8, call: Call) Allocator.Error!?Reply {
    const fd = connect(socket) orelse return null;
    defer _ = c.close(fd);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    return roundTrip(gpa, arena.allocator(), fd, call, nowMs() + control_timeout_ms) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// 常駐と同じ実行ファイル、同じ Chrome の指定かを確かめる値。更新前の常駐や、別の Chrome を使う常駐に任せない。
fn identity() u64 {
    var hash: std.hash.Wyhash = .init(1);
    if (statPath("/proc/self/exe", 0)) |exe| {
        hash.update(std.mem.asBytes(&[_]u64{ exe.dev_major, exe.dev_minor, exe.ino, exe.size, @bitCast(exe.mtime.sec) }));
    }
    if (c.getenv("ZRAWL_CHROME_PATH")) |path| hash.update(std.mem.span(path));
    return hash.final();
}

/// 子に渡すロックの番号。
const worker_lock_fd = 3;

fn startWorker(socket: [:0]const u8, lock: c.fd_t) bool {
    const argv = [_:null]?[*:0]const u8{ "zrawl", worker_arg, socket.ptr, std.fmt.comptimePrint("{d}", .{worker_lock_fd}) };
    return spawnDetached("/proc/self/exe", &argv, lock);
}

/// 呼び出し側の端末、標準入出力、開いているファイルから切り離して起動する。2 回 fork するので、ゾンビも残らない。
/// ほかのスレッドがロックを持ったまま fork することがあるので、子では exec までシステムコールしか使わない。
fn spawnDetached(exe: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, lock: c.fd_t) bool {
    const devnull = c.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true });
    if (devnull < 0) return false;
    defer _ = c.close(devnull);
    const envp: [*:null]const ?[*:0]const u8 = @ptrCast(c.environ);

    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) return false;
    if (forked == 0) {
        _ = linux.setsid();
        const again = linux.fork();
        if (again != 0) linux.exit_group(if (linux.errno(again) == .SUCCESS) 0 else 1);
        // 受け取った番号が、これから上書きする 0〜3 と重なっても壊れないように、先に上へ逃がす。
        const high_null: c.fd_t = @intCast(linux.fcntl(devnull, linux.F.DUPFD, 10));
        const high_lock: c.fd_t = @intCast(linux.fcntl(lock, linux.F.DUPFD, 10));
        for (0..3) |fd| _ = linux.dup2(high_null, @intCast(fd));
        _ = linux.dup2(high_lock, worker_lock_fd);
        const rest = worker_lock_fd + 1;
        if (linux.errno(linux.close_range(rest, std.math.maxInt(c.fd_t), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) {
            for (rest..1024) |fd| _ = linux.close(@intCast(fd));
        }
        _ = linux.chdir("/");
        _ = linux.execve(exe, argv, envp);
        linux.exit_group(127);
    }
    var code: i32 = 0;
    while (linux.errno(linux.waitpid(@intCast(forked), &code, 0)) == .INTR) {}
    return code == 0;
}

// ソケットとロック

/// `sockaddr_un.sun_path` の長さ。終端の 0 を含む。
const PathBuffer = [108]u8;

/// 使える場所がなければ null。
fn defaultSocketPath(buf: *PathBuffer) ?[:0]const u8 {
    const uid = c.geteuid();
    if (c.getenv("XDG_RUNTIME_DIR")) |dir| {
        if (isPrivateDir(dir, uid)) if (std.mem.printSentinel(buf, "{s}/zrawl.sock", .{dir}, 0)) |path| return path else |_| {};
    }
    return fallbackSocketPath(buf, "/tmp", uid);
}

/// 先に他人が作っていた名前は使わない。
fn fallbackSocketPath(buf: *PathBuffer, parent: []const u8, uid: c.uid_t) ?[:0]const u8 {
    var dir_buf: PathBuffer = undefined;
    const dir = std.mem.printSentinel(&dir_buf, "{s}/zrawl-{d}", .{ parent, uid }, 0) catch return null;
    _ = c.mkdir(dir, 0o700);
    if (!isPrivateDir(dir, uid)) return null;
    return std.mem.printSentinel(buf, "{s}/zrawl.sock", .{dir}, 0) catch null;
}

/// 本人だけが読み書きできる、シンボリックリンクでないディレクトリか。
fn isPrivateDir(path: [*:0]const u8, uid: c.uid_t) bool {
    const found = statPath(path, linux.AT.SYMLINK_NOFOLLOW) orelse return false;
    return found.mode == linux.S.IFDIR | 0o700 and found.uid == uid;
}

fn statPath(path: [*:0]const u8, flags: u32) ?linux.Statx {
    var found: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path, flags, linux.STATX.BASIC_STATS, &found);
    return if (linux.errno(rc) == .SUCCESS) found else null;
}

/// 取れたら、常駐はいない。持ち主が閉じるか終わるまで、ほかの者は取れない。
fn takeLock(socket: []const u8) ?c.fd_t {
    var buf: [@sizeOf(PathBuffer) + ".lock".len]u8 = undefined;
    const path = std.mem.printSentinel(&buf, "{s}.lock", .{socket}, 0) catch return null;
    const fd = c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return null;
    if (c.flock(fd, c.LOCK.EX | c.LOCK.NB) == 0) return fd;
    _ = c.close(fd);
    return null;
}

fn unixAddress(path: []const u8) ?c.sockaddr.un {
    var address: c.sockaddr.un = .{ .path = @splat(0) };
    if (path.len >= address.path.len) return null;
    @memcpy(address.path[0..path.len], path);
    return address;
}

fn unixSocket() ?c.fd_t {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC | c.SOCK.NONBLOCK, 0);
    return if (fd < 0) null else fd;
}

/// 秘密情報を送る前に、相手も同じ利用者であることを確かめる。
fn connect(socket: []const u8) ?c.fd_t {
    const address = unixAddress(socket) orelse return null;
    const fd = unixSocket() orelse return null;
    if (c.connect(fd, @ptrCast(&address), @sizeOf(c.sockaddr.un)) == 0 and peerUid(fd) == c.geteuid()) return fd;
    _ = c.close(fd);
    return null;
}

const ListenError = error{ListenFailed};

/// ロックを持って呼ぶこと。残っているソケットは、死んだ常駐のものなので捨てる。
fn listen(socket: [:0]const u8) ListenError!c.fd_t {
    const address = unixAddress(socket) orelse return error.ListenFailed;
    const fd = unixSocket() orelse return error.ListenFailed;
    errdefer _ = c.close(fd);
    _ = c.unlink(socket);
    // Linux は、bind で作るファイルの権限をソケット自身から写す。後から絞る隙間ができない。
    if (c.fchmod(fd, 0o600) != 0) return error.ListenFailed;
    if (c.bind(fd, @ptrCast(&address), @sizeOf(c.sockaddr.un)) != 0) return error.ListenFailed;
    errdefer _ = c.unlink(socket);
    const made = statPath(socket, linux.AT.SYMLINK_NOFOLLOW) orelse return error.ListenFailed;
    if (made.mode & 0o777 != 0o600) return error.ListenFailed;
    if (c.listen(fd, 128) != 0) return error.ListenFailed;
    return fd;
}

/// 分からなければ null。
fn peerUid(fd: c.fd_t) ?c.uid_t {
    const Ucred = extern struct { pid: c.pid_t, uid: c.uid_t, gid: c.gid_t };
    var peer: Ucred = undefined;
    var len: c.socklen_t = @sizeOf(Ucred);
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&peer), &len);
    return if (linux.errno(rc) == .SUCCESS and len == @sizeOf(Ucred)) peer.uid else null;
}

// 通信。長さ(4 バイト、リトルエンディアン)と JSON を 1 往復する。

const TransferError = error{ Closed, Timeout };
const FrameError = TransferError || error{ TooBig, Malformed } || Allocator.Error;

fn roundTrip(gpa: Allocator, arena: Allocator, fd: c.fd_t, call: Call, deadline: i64) FrameError!Reply {
    // 送り終える前に断られても、返事は届いていることがある。
    sendFrame(gpa, fd, call, deadline) catch |err| if (err != error.Closed) return err;
    return receiveFrame(Reply, gpa, arena, fd, max_reply, deadline);
}

fn sendFrame(gpa: Allocator, fd: c.fd_t, message: anytype, deadline: i64) (TransferError || Allocator.Error)!void {
    const body = try std.json.Stringify.valueAlloc(gpa, message, .{});
    defer freeSecret(gpa, body);
    var head: [4]u8 = undefined;
    std.mem.writeInt(u32, &head, std.math.cast(u32, body.len) orelse return error.Closed, .little);
    try transfer(.send, fd, &head, deadline);
    try transfer(.send, fd, body, deadline);
}

/// 戻り値の文字列は `arena` が持つ。
fn receiveFrame(comptime T: type, gpa: Allocator, arena: Allocator, fd: c.fd_t, max: u32, deadline: i64) FrameError!T {
    var head: [4]u8 = undefined;
    try transfer(.receive, fd, &head, deadline);
    const len = std.mem.readInt(u32, &head, .little);
    if (len > max) return error.TooBig;
    const body = try gpa.alloc(u8, len);
    defer freeSecret(gpa, body);
    try transfer(.receive, fd, body, deadline);
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

fn freeSecret(gpa: Allocator, secret: []u8) void {
    std.crypto.secureZero(u8, secret);
    gpa.free(secret);
}

/// 返すメモリを必ずゼロ化するアロケータ。Cookie や認証情報を含む JSON の写しをヒープに残さない。
const Zeroing = struct {
    fn wrap(gpa: *const Allocator) Allocator {
        return .{ .ptr = @constCast(gpa), .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const gpa: *const Allocator = @ptrCast(@alignCast(context));
        return gpa.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const gpa: *const Allocator = @ptrCast(@alignCast(context));
        // 縮めると、手放した後ろの部分を消せない。
        return new_len >= memory.len and gpa.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const gpa: *const Allocator = @ptrCast(@alignCast(context));
        std.crypto.secureZero(u8, memory);
        gpa.rawFree(memory, alignment, ret_addr);
    }
};

fn transfer(comptime way: enum { send, receive }, fd: c.fd_t, bytes: []u8, deadline: i64) TransferError!void {
    var done: usize = 0;
    while (done < bytes.len) {
        const rest = bytes[done..];
        const rc = switch (way) {
            .send => c.send(fd, rest.ptr, rest.len, c.MSG.NOSIGNAL),
            .receive => c.recv(fd, rest.ptr, rest.len, 0),
        };
        if (rc > 0) {
            done += @intCast(rc);
            continue;
        }
        if (rc == 0) return error.Closed;
        switch (c.errno(rc)) {
            .INTR => continue,
            .AGAIN => {},
            else => return error.Closed,
        }
        const left = deadline - nowMs();
        if (left <= 0) return error.Timeout;
        var polls = [_]c.pollfd{.{ .fd = fd, .events = if (way == .send) c.POLL.OUT else c.POLL.IN, .revents = 0 }};
        _ = c.poll(&polls, polls.len, std.math.lossyCast(c_int, left));
    }
}

fn nowMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
}

/// `nowMs` の時計での時刻。
fn awakeAt(ms: i64) Io.Timeout {
    return .{ .deadline = .{ .raw = .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .clock = .awake } };
}

fn pause(ms: isize) void {
    const ts: c.timespec = .{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
    _ = c.nanosleep(&ts, null);
}

// 常駐

pub const ServeError = error{
    /// ほかの常駐が動いている。
    AlreadyRunning,
    /// 本人だけが使える置き場所がない。
    NoSocketDir,
    WakeFailed,
} || ListenError || Allocator.Error;

/// 使われなくなるか、`stop` を受けるまで戻らない。戻る前に Chrome とソケットを片付ける。
/// `main` のスレッドで呼ぶこと。Chrome は、起動したスレッドが終わると道連れになる。
/// `gpa` はスレッドセーフであること。`main` が先に `chrome_process.runExecTrampoline` を呼んでいること。
pub fn runDaemonServer(gpa: Allocator, opts: ServerOptions) ServeError!void {
    if (comptime !supported) return;
    _ = linux.prctl(@backingInt(linux.PR.SET_NAME), @intFromPtr("zrawl-daemon"), 0, 0, 0);
    const environ: Environ = .{ .block = .{ .slice = std.mem.span(@as([*:null]const ?[*:0]const u8, @ptrCast(c.environ))) } };
    var env = environ.createMap(gpa) catch return error.OutOfMemory;
    defer env.deinit();
    var threaded: Io.Threaded = .init(gpa, .{ .environ = environ });
    defer threaded.deinit();
    try serve(chrome.Browser, chromePss, gpa, threaded.io(), &env, opts);
}

/// PSS を測るのは、続けて `measure_every` 回取得したときと、取得が `measure_quiet_ms` 途絶えたとき。
/// `/proc` をすべて読むので、測る間は次の取得を受けられない。
const measure_every = 5;
const measure_quiet_ms = 300;

/// 次の空ページは、いまの取得が描き終わるのを待つ間に作る。終わってから作ると続けて来た取得を待たせ、
/// 始まってすぐ作ると読み込みと CPU を取り合う。
const prewarm_delay_ms = 80;

/// 空ページを先に作るときの待ち上限。
const prewarm_timeout_ms = 3_000;

/// 常駐が動いている間だけ `SIGTERM` を受け止め、`wake` を起こして通常の終了手順へ導く。
const SignalGuard = struct {
    old: linux.Sigaction,
    installed: bool,

    var stopped: std.atomic.Value(bool) = .init(false);
    var wake_fd: std.atomic.Value(c.fd_t) = .init(-1);

    fn install(wake: c.fd_t) SignalGuard {
        stopped.store(false, .release);
        wake_fd.store(wake, .release);
        const action: linux.Sigaction = .{
            .handler = .{ .handler = handleTerm },
            .mask = linux.sigemptyset(),
            .flags = linux.SA.RESTART,
        };
        var old: linux.Sigaction = undefined;
        const ok = linux.errno(linux.sigaction(.TERM, &action, &old)) == .SUCCESS;
        if (!ok) wake_fd.store(-1, .release);
        return .{ .old = old, .installed = ok };
    }

    fn deinit(g: *SignalGuard) void {
        if (g.installed) _ = linux.sigaction(.TERM, &g.old, null);
        wake_fd.store(-1, .release);
    }

    fn handleTerm(_: linux.SIG) callconv(.c) void {
        stopped.store(true, .release);
        const fd = wake_fd.load(.acquire);
        if (fd >= 0) {
            const one: u64 = 1;
            _ = linux.write(fd, std.mem.asBytes(&one), @sizeOf(u64));
        }
    }
};

fn serve(comptime Browser: type, comptime pssOf: fn (Io, *Browser) u64, gpa: Allocator, io: Io, env: *const Environ.Map, opts: ServerOptions) ServeError!void {
    var buf: PathBuffer = undefined;
    const socket = opts.socket_path orelse defaultSocketPath(&buf) orelse return error.NoSocketDir;
    const lock = opts.lock_fd orelse takeLock(socket) orelse return error.AlreadyRunning;
    // Chrome がロックを持ったまま残ると、次の常駐が起動できない。
    _ = c.fcntl(lock, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    // 最後に外す。外れたときには、ソケットも Chrome も残っていない。
    defer _ = c.close(lock);

    const wake = c.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (wake < 0) return error.WakeFailed;
    defer _ = c.close(wake);
    var term: SignalGuard = .install(wake);
    defer term.deinit();
    var server: Server(Browser, pssOf) = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .opts = opts,
        .socket = socket,
        .listener = try listen(socket),
        .wake = wake,
        .started = nowMs(),
        .last_fetch = nowMs(),
        .uid = c.geteuid(),
        .pages = .{ .permits = opts.max_pages },
        .sigterm = &SignalGuard.stopped,
    };
    server.run();
}

/// `Browser` は `chrome.Browser`。テストでは、落ちる場面や太る場面を作れる偽物に替える。
///
/// Chrome の起動と終了は `run` のスレッドだけが行う。取得のスレッドは `Slot` に印を付けて頼む。
fn Server(comptime Browser: type, comptime pssOf: fn (Io, *Browser) u64) type {
    const WarmPage = if (Browser == chrome.Browser) chrome.PrewarmedPage else Browser.PrewarmedPage;
    return struct {
        gpa: Allocator,
        io: Io,
        env: *const Environ.Map,
        opts: ServerOptions,
        socket: [:0]const u8,
        listener: c.fd_t,
        /// `run` を起こす合図。
        wake: c.fd_t,
        started: i64,
        /// この利用者の接続だけを受ける。
        uid: c.uid_t,
        /// `SIGTERM` を受けたら真になる。null なら監視しない。
        sigterm: ?*const std.atomic.Value(bool) = null,
        tasks: Io.Group = .init,
        /// 開けるページの空き。
        pages: Io.Semaphore,

        /// ここから下を守る。
        lock: Io.Mutex = .init,
        /// `Slot` か `closing` が変わった。
        changed: Io.Condition = .init,
        /// `public_only` は Chrome の起動時に決まるので、有無で別の Chrome を使う。
        slots: [2]Slot = @splat(.{}),
        fetching: u32 = 0,
        last_fetch: i64,
        served: u64 = 0,
        recycled: u64 = 0,
        closing: bool = false,

        const Self = @This();

        const Slot = struct {
            browser: ?*Browser = null,
            /// 次の取得のために先に作っておく 1 枠の隔離コンテキストと `about:blank` ページ。
            warm: ?WarmPage = null,
            /// 使っている取得の数。0 でなければ片付けない。
            active: u32 = 0,
            /// 起動や入れ替えを待っている取得の数。
            waiters: u32 = 0,
            /// 片付ける理由。null でない間は、新しい取得に使わせない。
            retire: ?enum { gone, heavy } = null,
            wanted: bool = false,
            /// 次の 1 枠を作ってよくなる時刻。作る予定がなければ null。
            prewarm_at: ?i64 = null,
            /// PSS を測っていない取得の数。
            unmeasured: u32 = 0,
            /// 起動を試した回数と、最後の結果。
            launches: u64 = 0,
            launch_failed: bool = false,
            pss_bytes: u64 = 0,

            fn warmTime(slot: *const Slot) ?i64 {
                return if (slot.browser == null or slot.retire != null or slot.active > 1 or slot.warm != null) null else slot.prewarm_at;
            }
        };

        const Acquired = struct {
            browser: *Browser,
            warm: ?WarmPage = null,
        };

        fn run(s: *Self) void {
            while (true) {
                for (&s.slots, 0..) |*slot, i| s.tend(slot, i == 1);
                const wait_ms = s.idleLeft() orelse break;
                var polls = [_]c.pollfd{
                    .{ .fd = s.listener, .events = c.POLL.IN, .revents = 0 },
                    .{ .fd = s.wake, .events = c.POLL.IN, .revents = 0 },
                };
                _ = c.poll(&polls, polls.len, wait_ms);
                var count: u64 = undefined;
                _ = c.read(s.wake, std.mem.asBytes(&count), @sizeOf(u64));
                if (polls[0].revents != 0) s.accept();
            }
            // 待ち行列に残った接続は切れる。クライアントはロックが外れるのを待ち、起動し直す。
            _ = c.unlink(s.socket);
            _ = c.close(s.listener);
            const old = s.io.swapCancelProtection(.blocked);
            defer _ = s.io.swapCancelProtection(old);
            s.tasks.await(s.io) catch unreachable;
            for (&s.slots) |*slot| {
                // `PrewarmedPage.deinit` は必ず `Browser.deinit` より先に呼ぶ。
                if (slot.warm) |*page| page.deinit();
                slot.warm = null;
                if (slot.browser) |b| b.deinit();
                slot.browser = null;
            }
        }

        fn termRequested(s: *const Self) bool {
            return if (s.sigterm) |flag| flag.load(.acquire) else false;
        }

        /// 次に起きるまでの長さ。-1 は無期限。終わるときは null で、以後の取得は引き受けない。
        fn idleLeft(s: *Self) ?c_int {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (s.termRequested() and !s.closing) s.close();
            if (s.closing) return null;
            const now = nowMs();
            const left = s.last_fetch + s.opts.idle_ms - now;
            if (s.fetching > 0 or left > 0) {
                const forever = std.math.maxInt(i64);
                var wait: i64 = if (s.fetching > 0) forever else left;
                for (&s.slots) |*slot| {
                    if (slot.warmTime()) |at| wait = @min(wait, @max(at - now, 0));
                    if (s.fetching == 0 and slot.unmeasured > 0) wait = @min(wait, @max(s.last_fetch + measure_quiet_ms - now, 0));
                }
                return if (wait == forever) -1 else std.math.lossyCast(c_int, wait);
            }
            s.close();
            return null;
        }

        /// `lock` を持って呼ぶ。
        fn close(s: *Self) void {
            s.closing = true;
            s.changed.broadcast(s.io);
            s.wakeUp();
        }

        fn wakeUp(s: *Self) void {
            _ = c.write(s.wake, std.mem.asBytes(&@as(u64, 1)), @sizeOf(u64));
        }

        /// 頼まれた片付け、起動、1 枠のプリウォーム、計測をする。
        /// 続けて呼ばれたときに次の取得が空ページを使えるように、時間のかかる計測は後に回す。
        fn tend(s: *Self, slot: *Slot, public_only: bool) void {
            const io = s.io;
            s.lock.lockUncancelable(io);
            defer s.lock.unlock(io);
            if (s.closing or s.termRequested()) return;
            if (slot.retire != null and slot.active == 0) {
                const warm = slot.warm;
                slot.warm = null;
                const maybe_browser = slot.browser;
                slot.browser = null;
                const heavy = slot.retire == .heavy;
                if (heavy and slot.waiters == 0) slot.wanted = false;
                s.lock.unlock(io);
                if (warm) |page| {
                    var copy = page;
                    copy.deinit();
                }
                if (maybe_browser) |browser| browser.deinit();
                s.lock.lockUncancelable(io);
                slot.retire = null;
                slot.pss_bytes = 0;
                slot.prewarm_at = null;
                // `.heavy` 退役時は、待っている取得がなければ次の取得まで起動を遅らせる。
                if (heavy and slot.waiters == 0) slot.wanted = false;
                if (s.closing or s.termRequested()) return;
            }
            if (slot.browser == null) {
                slot.unmeasured = 0;
                if (!slot.wanted) return;
                s.lock.unlock(io);
                const launched = Browser.launch(s.gpa, io, s.env, .{ .max_contexts = s.opts.max_fetches, .public_only = public_only });
                s.lock.lockUncancelable(io);
                slot.browser = launched catch null;
                slot.launch_failed = slot.browser == null;
                slot.launches += 1;
                slot.wanted = false;
                s.changed.broadcast(io);
                return;
            }
            s.warmUp(slot);
            s.measure(slot);
        }

        /// `lock` を持って呼ぶ。測る間は放す。
        fn measure(s: *Self, slot: *Slot) void {
            const quiet = s.fetching == 0 and nowMs() - s.last_fetch >= measure_quiet_ms;
            if (slot.unmeasured == 0 or (slot.unmeasured < measure_every and !quiet)) return;
            slot.unmeasured = 0;
            const browser = slot.browser orelse return;
            s.lock.unlock(s.io);
            const pss = pssOf(s.io, browser);
            s.lock.lockUncancelable(s.io);
            slot.pss_bytes = pss;
            if (pss <= s.opts.max_pss_bytes or slot.retire != null) return;
            slot.retire = .heavy;
            s.recycled += 1;
            s.wakeUp();
        }

        /// `lock` を持って呼ぶ。作る間は放す。
        fn warmUp(s: *Self, slot: *Slot) void {
            const io = s.io;
            if (nowMs() < slot.warmTime() orelse return) return;
            if (s.fetching == 0 and nowMs() - s.last_fetch >= s.opts.idle_ms) return;
            slot.prewarm_at = null;
            const browser = slot.browser.?;
            s.lock.unlock(io);
            const warmed = browser.prewarm(Zeroing.wrap(&s.gpa), prewarm_timeout_ms);
            s.lock.lockUncancelable(io);
            if (warmed) |page| {
                if (s.closing or s.termRequested() or slot.retire != null or slot.warm != null) {
                    s.lock.unlock(io);
                    var copy = page;
                    copy.deinit();
                    s.lock.lockUncancelable(io);
                } else {
                    slot.warm = page;
                }
            } else |err| {
                if (err == error.BrowserGone and slot.retire == null) {
                    slot.retire = .gone;
                    s.wakeUp();
                }
            }
        }

        fn accept(s: *Self) void {
            while (true) {
                const fd = c.accept4(s.listener, null, null, c.SOCK.CLOEXEC | c.SOCK.NONBLOCK);
                if (fd < 0) {
                    // 記述子が足りないと、待たずに失敗し続ける。
                    if (c.errno(fd) != .AGAIN) pause(20);
                    return;
                }
                if (peerUid(fd) == s.uid) {
                    if (s.tasks.concurrent(s.io, answer, .{ s, fd })) |_| continue else |_| {}
                }
                _ = c.close(fd);
            }
        }

        /// 1 本の接続で 1 つの頼みに答える。読めない頼みには答えずに切る。
        fn answer(s: *Self, fd: c.fd_t) void {
            defer _ = c.close(fd);
            var arena: std.heap.ArenaAllocator = .init(Zeroing.wrap(&s.gpa));
            defer arena.deinit();
            const call = receiveFrame(Call, s.gpa, arena.allocator(), fd, max_request, nowMs() + 5_000) catch return;
            switch (call) {
                .fetch => |f| s.answerFetch(fd, f.identity, Call.restore(f, arena.allocator()) catch return),
                .status => s.send(fd, .{ .status = s.report() }),
                .stop => {
                    s.send(fd, .stopping);
                    s.lock.lockUncancelable(s.io);
                    defer s.lock.unlock(s.io);
                    s.close();
                },
            }
        }

        fn send(s: *Self, fd: c.fd_t, reply: Reply) void {
            // 相手がいなくなっていても、することはない。
            sendFrame(s.gpa, fd, reply, nowMs() + 10_000) catch {};
        }

        fn report(s: *Self) Status {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            var found: Status = .{
                .pid = c.getpid(),
                .uptime_ms = @intCast(nowMs() - s.started),
                .fetching = s.fetching,
                .served = s.served,
                .recycled = s.recycled,
                .browsers = 0,
                .prewarmed = 0,
                .pss_bytes = 0,
            };
            for (s.slots) |slot| {
                found.browsers += @intFromBool(slot.browser != null);
                found.prewarmed += @intFromBool(slot.warm != null);
                found.pss_bytes += slot.pss_bytes;
            }
            return found;
        }

        fn answerFetch(s: *Self, fd: c.fd_t, client: u64, req: Request) void {
            const deadline = nowMs() + req.options.timeout_ms;
            if (client != identity() or !canUseDaemon(req)) return s.send(fd, .declined);
            switch (s.enter()) {
                .ok => {},
                .full => return s.send(fd, .declined),
                .closing => return,
            }
            var used = false;
            defer s.leave(used);
            var result = s.fetch(req, deadline) catch |err| return switch (err) {
                // 答えずに切ると、クライアントは次の常駐でやり直す。
                error.Closing => {},
                error.Busy, error.LaunchFailed, error.OutOfMemory, error.Canceled => s.send(fd, .declined),
                else => {
                    used = true;
                    s.send(fd, .{ .failed = @errorName(err) });
                },
            };
            defer result.deinit();
            used = true;
            s.send(fd, .{ .page = .from(&result) });
        }

        fn enter(s: *Self) enum { ok, full, closing } {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            if (s.closing or s.termRequested()) return .closing;
            if (s.fetching >= s.opts.max_fetches) return .full;
            s.fetching += 1;
            return .ok;
        }

        /// 引き受けられなかった頼みは、寿命を延ばさない。使えない常駐は早く消える。
        fn leave(s: *Self, used: bool) void {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            s.fetching -= 1;
            if (used) {
                s.served += 1;
                s.last_fetch = nowMs();
            }
            s.wakeUp();
        }

        const SlotError = error{
            Closing,
            /// 入れ替えを待っているか、ページの空きがない。
            Busy,
            LaunchFailed,
        };

        /// Chrome が落ちたら、起動し直して 1 回だけやり直す。
        fn fetch(s: *Self, req: Request, deadline: i64) (chrome.FetchError || SlotError)!Response {
            return s.attempt(req, deadline) catch |err| switch (err) {
                error.BrowserGone => s.attempt(req, deadline),
                else => err,
            };
        }

        fn attempt(s: *Self, req: Request, deadline: i64) (chrome.FetchError || SlotError)!Response {
            const patience = @divTrunc(deadline - nowMs(), 3);
            s.pages.waitTimeout(s.io, awakeAt(nowMs() + patience)) catch |err| return if (err == error.Timeout) error.Busy else err;
            defer s.pages.post(s.io);
            const slot = &s.slots[@intFromBool(req.public_only)];
            var timed = req.options;
            timed.timeout_ms = @intCast(@max(deadline - nowMs(), 1));
            const got = try s.acquire(slot, Browser.canUsePrewarmed(timed), deadline);
            var gone = false;
            defer s.release(slot, gone);
            timed.timeout_ms = @intCast(@max(deadline - nowMs(), 1));
            return got.browser.fetchWith(Zeroing.wrap(&s.gpa), req.url, timed, got.warm) catch |err| {
                gone = err == error.BrowserGone;
                return err;
            };
        }

        fn acquire(s: *Self, slot: *Slot, can_warm: bool, deadline: i64) (SlotError || error{ Timeout, Canceled })!Acquired {
            const until = awakeAt(deadline);
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            slot.waiters += 1;
            defer slot.waiters -= 1;
            const seen = slot.launches;
            while (true) {
                if (slot.retire == null) if (slot.browser) |b| {
                    slot.active += 1;
                    slot.prewarm_at = nowMs() + prewarm_delay_ms;
                    s.wakeUp();
                    const warm = if (can_warm) blk: {
                        const taken = slot.warm;
                        slot.warm = null;
                        break :blk taken;
                    } else null;
                    return .{ .browser = b, .warm = warm };
                };
                if (s.closing or s.termRequested()) return error.Closing;
                // 長い取得が終わるのを待つと、時間を使い切ってしまう。落ちた Chrome の取得はすぐ終わる。
                if (slot.retire == .heavy and slot.active > 0) return error.Busy;
                if (slot.launches != seen and slot.launch_failed) return error.LaunchFailed;
                slot.wanted = true;
                s.wakeUp();
                try s.changed.waitTimeout(s.io, &s.lock, until);
            }
        }

        fn release(s: *Self, slot: *Slot, gone: bool) void {
            s.lock.lockUncancelable(s.io);
            defer s.lock.unlock(s.io);
            slot.active -= 1;
            if (gone and slot.retire == null) slot.retire = .gone;
            if (!gone) slot.unmeasured += 1;
            if (slot.prewarm_at != null) slot.prewarm_at = nowMs();
            s.wakeUp();
        }
    };
}

// メモリ

fn chromePss(io: Io, browser: *chrome.Browser) u64 {
    return groupPss(io, browser.process.child.id orelse return 0);
}

/// プロセスグループ全体の PSS。Chrome は子孫を 1 つのグループに置く。RSS の合計は、共有するページを何度も数えてしまう。
fn groupPss(io: Io, group: c.pid_t) u64 {
    var proc = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return 0;
    defer proc.close(io);
    var total: u64 = 0;
    var it = proc.iterate();
    while (it.next(io) catch null) |entry| {
        _ = std.fmt.parseInt(c.pid_t, entry.name, 10) catch continue;
        var stat_buf: [1024]u8 = undefined;
        const stat = readProc(io, proc, entry.name, "stat", &stat_buf) orelse continue;
        if (parseGroup(stat) != group) continue;
        var buf: [4096]u8 = undefined;
        total += parsePss(readProc(io, proc, entry.name, "smaps_rollup", &buf) orelse continue) orelse 0;
    }
    return total;
}

fn readProc(io: Io, proc: Io.Dir, pid: []const u8, name: []const u8, buf: []u8) ?[]const u8 {
    var path_buf: [64]u8 = undefined;
    const path = std.mem.print(&path_buf, "{s}/{s}", .{ pid, name }) catch return null;
    const text = proc.readFile(io, path, buf) catch return null;
    return if (text.len == 0) null else text;
}

/// `/proc/<pid>/stat` の pgrp。名前には空白も括弧も入りうるので、最後の `)` から数える。
fn parseGroup(stat: []const u8) ?c.pid_t {
    const end = std.mem.findScalarLast(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    _ = fields.next(); // 状態
    _ = fields.next(); // 親
    return std.fmt.parseInt(c.pid_t, fields.next() orelse return null, 10) catch null;
}

/// `/proc/<pid>/smaps_rollup` の `Pss:`。
fn parsePss(text: []const u8) ?u64 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const rest = std.mem.cutPrefix(u8, line, "Pss:") orelse continue;
        const number = std.mem.cutSuffix(u8, rest, "kB") orelse return null;
        const kib = std.fmt.parseInt(u64, std.mem.trim(u8, number, " \t"), 10) catch return null;
        return kib * 1024;
    }
    return null;
}

// テスト

const testing = std.testing;

/// `url` が場面を選ぶ。
const FakeBrowser = struct {
    gpa: Allocator,
    number: u32,
    public_only: bool,
    destroyed: bool = false,

    const PrewarmedPage = struct {
        gpa: Allocator,
        browser: *FakeBrowser,
        marker: []u8,

        fn deinit(p: *PrewarmedPage) void {
            // `PrewarmedPage.deinit` は必ず `Browser.deinit` より先に呼ばれる。
            std.debug.assert(!p.browser.destroyed);
            _ = warm_alive.fetchSub(1, .acq_rel);
            p.gpa.free(p.marker);
            p.* = undefined;
        }
    };

    var launched: std.atomic.Value(u32) = .init(0);
    var alive: std.atomic.Value(u32) = .init(0);
    var inside: std.atomic.Value(u32) = .init(0);
    var pss: std.atomic.Value(u64) = .init(0);
    var fail_launch: std.atomic.Value(bool) = .init(false);
    var warm_created: std.atomic.Value(u32) = .init(0);
    var warm_alive: std.atomic.Value(u32) = .init(0);
    var warm_used: std.atomic.Value(u32) = .init(0);
    var fail_prewarm: std.atomic.Value(bool) = .init(false);

    fn reset() void {
        launched.store(0, .release);
        inside.store(0, .release);
        pss.store(0, .release);
        fail_launch.store(false, .release);
        warm_created.store(0, .release);
        warm_alive.store(0, .release);
        warm_used.store(0, .release);
        fail_prewarm.store(false, .release);
    }

    fn launch(gpa: Allocator, _: Io, _: *const Environ.Map, options: chrome.LaunchOptions) chrome.LaunchError!*FakeBrowser {
        const number = launched.fetchAdd(1, .acq_rel) + 1;
        if (fail_launch.load(.acquire)) return error.ChromeNotFound;
        const b = try gpa.create(FakeBrowser);
        b.* = .{ .gpa = gpa, .number = number, .public_only = options.public_only };
        _ = alive.fetchAdd(1, .acq_rel);
        return b;
    }

    fn prewarm(b: *FakeBrowser, gpa: Allocator, _: u32) chrome.FetchError!PrewarmedPage {
        if (fail_prewarm.load(.acquire)) return error.Timeout;
        const marker = try gpa.dupe(u8, "warm");
        _ = warm_created.fetchAdd(1, .acq_rel);
        _ = warm_alive.fetchAdd(1, .acq_rel);
        return .{ .gpa = gpa, .browser = b, .marker = marker };
    }

    fn canUsePrewarmed(options: chrome.FetchOptions) bool {
        return chrome.Browser.canUsePrewarmed(options);
    }

    fn fetchWith(b: *FakeBrowser, gpa: Allocator, url: []const u8, options: chrome.FetchOptions, warm: ?PrewarmedPage) chrome.FetchError!Response {
        var ready = warm;
        defer if (ready) |*page| page.deinit();
        if (ready) |page| {
            std.debug.assert(page.browser == b);
            std.debug.assert(canUsePrewarmed(options));
            _ = warm_used.fetchAdd(1, .acq_rel);
        }
        return b.fetch(gpa, url, options);
    }

    fn fetch(b: *FakeBrowser, gpa: Allocator, url: []const u8, options: chrome.FetchOptions) chrome.FetchError!Response {
        _ = inside.fetchAdd(1, .acq_rel);
        defer _ = inside.fetchSub(1, .acq_rel);
        if (std.mem.endsWith(u8, url, "/slow")) pause(150);
        if (std.mem.endsWith(u8, url, "/missing")) return error.NameNotResolved;
        if (std.mem.endsWith(u8, url, "/crash") or (std.mem.endsWith(u8, url, "/crash-once") and b.number == 1)) return error.BrowserGone;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const html = try std.fmt.allocPrint(a, "{d} {} {s} {s} \"日本語\"\x00", .{ b.number, b.public_only, options.extra_cookie orelse "-", options.upstream_proxy orelse "-" });
        return .{
            .arena = arena,
            .html = html,
            .final_url = try a.dupe(u8, url),
            .content_type = "text/html",
            .status = 200,
            .elapsed_ms = 7,
            .waf_vendor = .cloudflare,
            .clearance = .{ .cookie_header = "cf_clearance=x", .user_agent = "UA", .ttl_secs = 60 },
            .cookies = if (options.export_cookies) try exported(a, options.cookies) else &.{},
            .upstream_failed = options.upstream_proxy != null,
            .observed_apis = if (options.observe_apis) try a.dupe(chrome.ObservedApi, &.{.{ .url = "https://a.example/api", .content_type = "application/json", .body = "{\"a\":\"本文\"}" }}) else &.{},
        };
    }

    /// 受け取った Cookie と URL を、文字列も写してそのまま返す。
    fn exported(a: Allocator, given: []const state.CdpCookie) Allocator.Error![]const state.Cookie {
        const cookies = try a.alloc(state.Cookie, given.len);
        for (cookies, given) |*to, from| {
            to.* = from.cookie;
            inline for (.{ "name", "value", "domain" }) |name| @field(to, name) = try a.dupe(u8, @field(from.cookie, name));
            to.path = try a.dupe(u8, from.url);
        }
        return cookies;
    }

    fn deinit(b: *FakeBrowser) void {
        b.destroyed = true;
        _ = alive.fetchSub(1, .acq_rel);
        b.gpa.destroy(b);
    }

    fn pssOf(_: Io, _: *FakeBrowser) u64 {
        return pss.load(.acquire);
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    env: Environ.Map = .init(testing.allocator),
    buf: PathBuffer = undefined,
    socket: [:0]const u8 = "",
    thread: ?std.Thread = null,
    result: ServeError!void = {},

    /// `StartFn` は文脈を受け取れないので、起動する相手をここに置く。
    var current: *Fixture = undefined;
    var starts: std.atomic.Value(u32) = .init(0);

    fn init(f: *Fixture) !void {
        FakeBrowser.reset();
        starts.store(0, .release);
        f.* = .{ .tmp = testing.tmpDir(.{}) };
        f.socket = try std.mem.printSentinel(&f.buf, ".zig-cache/tmp/{s}/d.sock", .{f.tmp.sub_path}, 0);
        current = f;
    }

    fn deinit(f: *Fixture) void {
        _ = stopAt(testing.allocator, f.socket) catch {};
        f.join() catch {};
        f.env.deinit();
        f.tmp.cleanup();
    }

    fn serveWith(f: *Fixture, opts: ServerOptions) void {
        f.result = serve(FakeBrowser, FakeBrowser.pssOf, testing.allocator, testing.io, &f.env, opts);
    }

    fn start(f: *Fixture, opts: ServerOptions) !void {
        var mine = opts;
        mine.socket_path = f.socket;
        f.thread = try std.Thread.spawn(.{}, serveWith, .{ f, mine });
        try waitUntil(f, isUp);
    }

    fn isUp(f: *Fixture) bool {
        const fd = connect(f.socket) orelse return false;
        _ = c.close(fd);
        return true;
    }

    /// 常駐が終わるのを待つ。
    fn join(f: *Fixture) ServeError!void {
        const thread = f.thread orelse return;
        thread.join();
        f.thread = null;
        return f.result;
    }

    /// `startWorker` の代わり。プロセスでなくスレッドで動かす。
    fn startThread(_: [:0]const u8, lock: c.fd_t) bool {
        _ = starts.fetchAdd(1, .acq_rel);
        const f = current;
        f.join() catch return false;
        f.thread = std.Thread.spawn(.{}, serveWith, .{ f, ServerOptions{ .socket_path = f.socket, .lock_fd = c.dup(lock), .idle_ms = 200 } }) catch return false;
        return true;
    }

    fn startNothing(_: [:0]const u8, _: c.fd_t) bool {
        _ = starts.fetchAdd(1, .acq_rel);
        return true;
    }

    fn fetch(f: *Fixture, path: []const u8) ClientError!Response {
        return f.fetchReq(.{ .url = path });
    }

    fn fetchReq(f: *Fixture, req: Request) ClientError!Response {
        return fetchAt(testing.allocator, f.socket, req, startThread);
    }

    fn expectBrowser(f: *Fixture, path: []const u8, number: u8) !void {
        var page = try f.fetch(path);
        defer page.deinit();
        try testing.expectEqual('0' + number, page.html[0]);
    }

    fn expectClean(f: *Fixture) !void {
        try testing.expectEqual(0, FakeBrowser.alive.load(.acquire));
        try testing.expectEqual(0, FakeBrowser.warm_alive.load(.acquire));
        try testing.expect(statPath(f.socket, 0) == null);
        const lock = takeLock(f.socket) orelse return error.StillLocked;
        _ = c.close(lock);
    }
};

fn waitUntil(context: anytype, ready: fn (@TypeOf(context)) bool) !void {
    const deadline = nowMs() + 5_000;
    while (!ready(context)) : (pause(1)) if (nowMs() > deadline) return error.TestTimeout;
}

test "取得の結果を欠けなく運び、同じ Chrome を使い回す" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    for (0..2) |_| {
        var page = try f.fetchReq(.{ .url = "https://example.com/a", .options = .{ .extra_cookie = "a=\"b\"", .upstream_proxy = "http://u:p@127.0.0.1:9" } });
        defer page.deinit();
        try testing.expectEqualStrings("1 true a=\"b\" http://u:p@127.0.0.1:9 \"日本語\"\x00", page.html);
        try testing.expectEqualStrings("https://example.com/a", page.final_url);
        try testing.expectEqualStrings("text/html", page.content_type);
        try testing.expectEqual(200, page.status);
        try testing.expectEqual(7, page.elapsed_ms);
        try testing.expectEqual(.cloudflare, page.waf_vendor);
        try testing.expectEqualStrings("cf_clearance=x", page.clearance.?.cookie_header);
        try testing.expectEqual(60, page.clearance.?.ttl_secs);
        try testing.expect(page.upstream_failed);
        try testing.expectEqual(0, page.cookies.len);
    }
    // 前の取得の Cookie とプロキシは残らない。
    var page = try f.fetch("https://example.com/b");
    defer page.deinit();
    try testing.expectEqualStrings("1 true - - \"日本語\"\x00", page.html);
}

test "保存したセッションの Cookie を往復させる" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    const cookie: state.Cookie = .{ .name = "sid", .value = "\"v\"", .domain = "a.example", .expires = 4_000_000_000, .http_only = true, .secure = true, .same_site = .None };
    var page = try f.fetchReq(.{ .url = "http://a/", .options = .{ .export_cookies = true, .cookies = &.{.{ .cookie = cookie, .url = "/sent" }} } });
    defer page.deinit();
    var expected = cookie;
    expected.path = "/sent";
    try testing.expectEqualDeep(@as([]const state.Cookie, &.{expected}), page.cookies);
}

test "ページが読んだ JSON を往復させる" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    var page = try f.fetchReq(.{ .url = "http://a/", .options = .{ .observe_apis = true } });
    defer page.deinit();
    try testing.expectEqualDeep(@as([]const chrome.ObservedApi, &.{.{ .url = "https://a.example/api", .content_type = "application/json", .body = "{\"a\":\"本文\"}" }}), page.observed_apis);
}

test "public_only の有無で Chrome を分ける" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    try f.expectBrowser("http://a/", 1);
    var open = try f.fetchReq(.{ .url = "http://a/", .public_only = false });
    defer open.deinit();
    try testing.expect(std.mem.startsWith(u8, open.html, "2 false"));
    try f.expectBrowser("http://a/", 1);
}

test "取得の失敗は種類を保ち、起動の失敗は呼び出し側に任せる" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    try testing.expectError(error.NameNotResolved, f.fetch("http://a/missing"));
    // 起動し直しても落ちるなら、ページのせいと見る。
    try testing.expectError(error.BrowserGone, f.fetch("http://a/crash"));
    FakeBrowser.fail_launch.store(true, .release);
    try testing.expectError(error.DaemonUnavailable, f.fetchReq(.{ .url = "http://a/", .public_only = false }));
}

test "Chrome が落ちたら、起動し直して 1 回だけやり直す" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    try f.expectBrowser("http://a/crash-once", 2);
    try testing.expectEqual(2, FakeBrowser.launched.load(.acquire));
}

test "常駐に任せるのは、画面なしのブラウザ段と、中継できるプロキシだけ" {
    if (comptime !supported) return error.SkipZigTest;
    try testing.expect(canUseDaemon(.{ .url = "http://a/" }));
    try testing.expect(!canUseDaemon(.{ .url = "http://a/", .tier = .http }));
    try testing.expect(!canUseDaemon(.{ .url = "http://a/", .tier = .headed }));
    for ([_]struct { []const u8, bool }{
        .{ "http://u:p@h:1", true }, .{ "socks5h://h:1", true }, .{ "https://h:1", false }, .{ "ftp://h:1", false }, .{ "h", false },
    }) |case| try testing.expectEqual(case[1], canUseDaemon(.{ .url = "http://a/", .options = .{ .upstream_proxy = case[0] } }));
}

test "別の実行ファイルや別の Chrome を使うクライアントは断る" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    const fd = connect(f.socket).?;
    defer _ = c.close(fd);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const call: Call = .{ .fetch = .{ .identity = identity() +% 1, .request = .{ .url = "http://a/" }, .cookies = &.{} } };
    try testing.expectEqual(.declined, std.meta.activeTag(try roundTrip(testing.allocator, arena.allocator(), fd, call, nowMs() + 5_000)));
    try testing.expectEqual(0, FakeBrowser.launched.load(.acquire));
}

test "ソケットは 0600 で、別の利用者の接続は読まずに切る" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const lock = takeLock(f.socket).?;
    defer _ = c.close(lock);
    const old_mask = std.os.linux.syscall1(.umask, 0);
    defer _ = std.os.linux.syscall1(.umask, old_mask);
    const listener = try listen(f.socket);
    try testing.expectEqual(linux.S.IFSOCK | 0o600, statPath(f.socket, linux.AT.SYMLINK_NOFOLLOW).?.mode);

    const wake = c.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    defer _ = c.close(wake);
    var server: Server(FakeBrowser, FakeBrowser.pssOf) = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .env = &f.env,
        .opts = .{ .idle_ms = 300 },
        .socket = f.socket,
        .listener = listener,
        .wake = wake,
        .started = nowMs(),
        .last_fetch = nowMs(),
        // 相手から見れば、常駐の持ち主は別の利用者になる。
        .uid = c.geteuid() + 1,
        .pages = .{ .permits = 1 },
    };
    const thread = try std.Thread.spawn(.{}, Server(FakeBrowser, FakeBrowser.pssOf).run, .{&server});
    defer thread.join();
    const fd = connect(f.socket).?;
    defer _ = c.close(fd);
    try testing.expectEqual(c.geteuid(), peerUid(fd).?);
    var byte: [1]u8 = undefined;
    try testing.expectError(error.Closed, transfer(.receive, fd, &byte, nowMs() + 2_000));
}

test "読めない頼みは切り、次の頼みには答える" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    for ([_][]const u8{ "\xff\xff\xff\xff", "\x02\x00\x00\x00{]", "\x0c\x00\x00\x00{\"other\":{}}" }) |raw| {
        const fd = connect(f.socket).?;
        defer _ = c.close(fd);
        try testing.expectEqual(@as(isize, @intCast(raw.len)), c.send(fd, raw.ptr, raw.len, c.MSG.NOSIGNAL));
        var byte: [1]u8 = undefined;
        try testing.expectError(error.Closed, transfer(.receive, fd, &byte, nowMs() + 2_000));
    }
    try f.expectBrowser("http://a/", 1);
}

test "status は様子を返し、stop は片付くまで待つ" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectError(error.NotRunning, statusAt(testing.allocator, f.socket));
    try testing.expect(!try stopAt(testing.allocator, f.socket));

    try f.start(.{});
    FakeBrowser.pss.store(1234, .release);
    try f.expectBrowser("http://a/", 1);
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            const found = statusAt(testing.allocator, x.socket) catch return false;
            return found.pss_bytes == 1234 and found.served == 1;
        }
    }.ready);
    const found = try statusAt(testing.allocator, f.socket);
    try testing.expectEqual(c.getpid(), found.pid);
    try testing.expectEqual(1, found.browsers);
    try testing.expectEqual(0, found.fetching);

    try testing.expect(try stopAt(testing.allocator, f.socket));
    try f.join();
    try f.expectClean();
}

test "使われなければ終わり、status は寿命を延ばさない" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const started = nowMs();
    try f.start(.{ .idle_ms = 200 });
    try f.expectBrowser("http://a/", 1);
    const fetched = nowMs();
    while (statusAt(testing.allocator, f.socket)) |_| pause(10) else |_| {}
    try f.join();
    try testing.expect(nowMs() - started >= 200);
    try testing.expect(nowMs() - fetched < 2_000);
    try f.expectClean();
}

test "取得の途中では終わらない" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{ .idle_ms = 50 });
    try f.expectBrowser("http://a/slow", 1);
    try f.join();
    try f.expectClean();
}

test "いなければ 1 つだけ起動し、死んだ常駐のソケットは捨てる" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // 強制終了された常駐は、つながらないソケットを残す。
    const stale = try listen(f.socket);
    _ = c.close(stale);
    try testing.expect(connect(f.socket) == null);

    var clients: [6]std.Thread = undefined;
    var failures: std.atomic.Value(u32) = .init(0);
    for (&clients) |*client| client.* = try std.Thread.spawn(.{}, struct {
        fn run(x: *Fixture, failed: *std.atomic.Value(u32)) void {
            x.expectBrowser("http://a/slow", 1) catch {
                _ = failed.fetchAdd(1, .acq_rel);
            };
        }
    }.run, .{ &f, &failures });
    for (clients) |client| client.join();
    try testing.expectEqual(0, failures.load(.acquire));
    try testing.expectEqual(1, Fixture.starts.load(.acquire));
    try testing.expectEqual(1, FakeBrowser.launched.load(.acquire));

    // 終わった後の取得は、また起動する。
    try f.join();
    try f.expectBrowser("http://a/", 2);
    try testing.expectEqual(2, Fixture.starts.load(.acquire));
}

test "起動しても居着かなければ、早く諦める" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const started = nowMs();
    try testing.expectError(error.DaemonUnavailable, fetchAt(testing.allocator, f.socket, .{ .url = "http://a/" }, Fixture.startNothing));
    try testing.expectEqual(2, Fixture.starts.load(.acquire));
    try testing.expect(nowMs() - started < 1_000);
}

const Batch = struct {
    f: *Fixture,
    pages: std.atomic.Value(u32) = .init(0),
    declined: std.atomic.Value(u32) = .init(0),

    fn one(b: *Batch) void {
        if (b.f.fetch("http://a/slow")) |page| {
            var mine = page;
            mine.deinit();
            _ = b.pages.fetchAdd(1, .acq_rel);
        } else |err| if (err == error.DaemonUnavailable) {
            _ = b.declined.fetchAdd(1, .acq_rel);
        }
    }
};

test "同時の取得を並べて動かし、上限を超えた分は待たせずに断る" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{ .max_fetches = 4, .max_pages = 4 });
    try f.expectBrowser("http://a/", 1);
    var batch: Batch = .{ .f = &f };
    const started = nowMs();
    var clients: [4]std.Thread = undefined;
    for (&clients) |*client| client.* = try std.Thread.spawn(.{}, Batch.one, .{&batch});
    try waitUntil(&batch, struct {
        fn ready(_: *Batch) bool {
            return FakeBrowser.inside.load(.acquire) == 4;
        }
    }.ready);
    try testing.expectError(error.DaemonUnavailable, f.fetch("http://a/"));
    for (clients) |client| client.join();
    try testing.expectEqual(4, batch.pages.load(.acquire));
    try testing.expect(nowMs() - started < 4 * 150);
}

test "ページの空きを待たせ、残り時間の 3 分の 1 で空かなければ断る" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{ .max_pages = 1 });
    try f.expectBrowser("http://a/", 1);
    var batch: Batch = .{ .f = &f };
    const slow = try std.Thread.spawn(.{}, Batch.one, .{&batch});
    try waitUntil(&batch, struct {
        fn ready(_: *Batch) bool {
            return FakeBrowser.inside.load(.acquire) == 1;
        }
    }.ready);
    try testing.expectError(error.DaemonUnavailable, f.fetchReq(.{ .url = "http://a/", .options = .{ .timeout_ms = 150 } }));
    try f.expectBrowser("http://a/", 1);
    try testing.expectEqual(0, FakeBrowser.inside.load(.acquire));
    slow.join();
    try testing.expectEqual(1, batch.pages.load(.acquire));
}

test "メモリが上限を超えた Chrome は、取得が終わってから入れ替える" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{ .max_pss_bytes = 1000 });
    FakeBrowser.pss.store(1000, .release);
    try f.expectBrowser("http://a/", 1);
    try f.expectBrowser("http://a/", 1);

    var batch: Batch = .{ .f = &f };
    const slow = try std.Thread.spawn(.{}, Batch.one, .{&batch});
    try waitUntil(&batch, struct {
        fn ready(_: *Batch) bool {
            return FakeBrowser.inside.load(.acquire) == 1;
        }
    }.ready);
    FakeBrowser.pss.store(1001, .release);
    // 取得が途絶えない間も、`measure_every` 回目には測る。
    for (0..measure_every) |_| {
        var page = f.fetch("http://a/") catch break;
        page.deinit();
    }
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            return (statusAt(testing.allocator, x.socket) catch return false).recycled == 1;
        }
    }.ready);
    FakeBrowser.pss.store(0, .release);
    // 残りの取得を待つ間は、新しい取得を待たせずに断る。
    try testing.expectError(error.DaemonUnavailable, f.fetch("http://a/"));
    slow.join();
    try testing.expectEqual(1, batch.pages.load(.acquire));
    try f.expectBrowser("http://a/", 2);
    try testing.expectEqual(1, FakeBrowser.alive.load(.acquire));
}

test "stop は進行中の取得を終わらせてから片付ける" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    var batch: Batch = .{ .f = &f };
    const slow = try std.Thread.spawn(.{}, Batch.one, .{&batch});
    try waitUntil(&batch, struct {
        fn ready(_: *Batch) bool {
            return FakeBrowser.inside.load(.acquire) == 1;
        }
    }.ready);
    try testing.expect(try stopAt(testing.allocator, f.socket));
    slow.join();
    try testing.expectEqual(1, batch.pages.load(.acquire));
    try f.join();
    try f.expectClean();
}

test "2 つ目の常駐は起動しない" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    try testing.expectError(error.AlreadyRunning, serve(FakeBrowser, FakeBrowser.pssOf, testing.allocator, testing.io, &f.env, .{ .socket_path = f.socket }));
    try f.expectBrowser("http://a/", 1);
}

test "置き場所は、本人だけが使えるディレクトリに限る" {
    if (comptime !supported) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var parent_buf: PathBuffer = undefined;
    const parent = try std.mem.printSentinel(&parent_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path}, 0);
    const uid = c.geteuid();
    var buf: PathBuffer = undefined;
    const socket = fallbackSocketPath(&buf, parent, uid).?;
    var dir_buf: PathBuffer = undefined;
    const dir = try std.mem.printSentinel(&dir_buf, "{s}", .{std.fs.path.dirname(socket).?}, 0);
    try testing.expect(isPrivateDir(dir, uid));
    try testing.expect(!isPrivateDir(dir, uid + 1));
    try testing.expectEqual(0, c.chmod(dir, 0o755));
    try testing.expect(fallbackSocketPath(&buf, parent, uid) == null);
    try testing.expectEqual(0, c.chmod(dir, 0o700));

    var link_buf: PathBuffer = undefined;
    const link = try std.mem.printSentinel(&link_buf, "{s}/link", .{parent}, 0);
    try testing.expectEqual(0, c.symlink(dir[parent.len + 1 ..], link));
    try testing.expect(!isPrivateDir(link, uid));
    // `sun_path` に入らない場所は使わない。
    try testing.expect(fallbackSocketPath(&buf, &@as([100]u8, @splat('x')), uid) == null);
}

test "常駐の引数を読み、ふつうの引数は無視する" {
    if (comptime !supported) return error.SkipZigTest;
    try testing.expect(workerOptions(&.{ "zrawl", "auto", "http://a/" }) == null);
    try testing.expect(workerOptions(&.{"zrawl"}) == null);
    const bare = workerOptions(&.{ "zrawl", worker_arg }).?;
    try testing.expect(bare.socket_path == null and bare.lock_fd == null);
    try testing.expectEqual(60_000, bare.idle_ms);
    const full = workerOptions(&.{ "zrawl", worker_arg, "/run/x.sock", "3" }).?;
    try testing.expectEqualStrings("/run/x.sock", full.socket_path.?);
    try testing.expectEqual(3, full.lock_fd.?);
}

test "切り離した子は、別のセッションでロックだけを引き継ぐ" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const io = testing.io;
    var dir_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const dir = dir_buf[0..try f.tmp.dir.realPath(io, &dir_buf)];
    // 開いている記述子の一覧は、`ls` 自身が開く 1 つを含まないように sh の組み込みだけで調べる。
    const script = try std.fmt.allocPrintSentinel(testing.allocator,
        \\cd '{s}' || exit 1
        \\for n in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19; do
        \\  [ -e /proc/$$/fd/$n ] && printf '%s ' $n
        \\done > fds
        \\read -r pid comm state ppid pgrp session rest < /proc/$$/stat
        \\echo "$session" > session.tmp
        \\mv session.tmp session
        \\while [ ! -e go ]; do sleep 0.01; done
    , .{dir}, 0);
    defer testing.allocator.free(script);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", script.ptr };
    const lock = takeLock(f.socket).?;
    try testing.expect(spawnDetached("/bin/sh", &argv, lock));
    _ = c.close(lock);
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            x.tmp.dir.access(testing.io, "session", .{}) catch return false;
            return true;
        }
    }.ready);
    var buf: [128]u8 = undefined;
    const fds = try f.tmp.dir.readFile(io, "fds", &buf);
    // 1 は、書き出し先のファイルとして必ずある。
    try testing.expect(std.mem.startsWith(u8, fds, "0 1 2 3 "));
    try testing.expect(std.mem.find(u8, fds, " 4 ") == null);
    const session = try std.fmt.parseInt(usize, std.mem.trim(u8, try f.tmp.dir.readFile(io, "session", &buf), "\n"), 10);
    try testing.expect(session != linux.getsid(0));
    // 親が閉じても、子が生きている間はロックが残る。
    try testing.expect(takeLock(f.socket) == null);
    try f.tmp.dir.writeFile(io, .{ .sub_path = "go", .data = "" });
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            const again = takeLock(x.socket) orelse return false;
            _ = c.close(again);
            return true;
        }
    }.ready);
}

test "プロセスグループの PSS を読む" {
    if (comptime !supported) return error.SkipZigTest;
    try testing.expectEqual(123 * 1024, parsePss("00400000-7ffd rollup\nRss:  900 kB\nPss:                 123 kB\nPss_Dirty:  5 kB\n").?);
    try testing.expect(parsePss("Rss: 900 kB\n") == null);
    try testing.expect(parsePss("Pss: x kB\n") == null);
    try testing.expectEqual(4321, parseGroup("77 (a) b (c)) S 1 4321 4321 0").?);
    try testing.expect(parseGroup("77 (a") == null);
    // 自分のグループには、少なくとも自分がいる。
    try testing.expect(groupPss(testing.io, @intCast(linux.getpgid(0))) > 0);
}

test "1 枠だけプリウォームし、適格な取得で使い切って作り直す" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});

    // 1 回目は起動直後のためコールド取得。その間に 1 枠用意される。
    try f.expectBrowser("http://a/", 1);
    try testing.expectEqual(0, FakeBrowser.warm_used.load(.acquire));
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            const found = statusAt(testing.allocator, x.socket) catch return false;
            return found.prewarmed == 1 and FakeBrowser.warm_alive.load(.acquire) == 1;
        }
    }.ready);
    try testing.expectEqual(1, FakeBrowser.warm_created.load(.acquire));

    // プロキシ付きや追加ヘッダ付きの取得ではプリウォーム枠を消費しない。
    var proxied = try f.fetchReq(.{ .url = "http://a/", .options = .{ .upstream_proxy = "http://127.0.0.1:9" } });
    defer proxied.deinit();
    try testing.expectEqual(0, FakeBrowser.warm_used.load(.acquire));
    try testing.expectEqual(1, FakeBrowser.warm_alive.load(.acquire));
    try testing.expectEqual(1, FakeBrowser.warm_created.load(.acquire));

    // 通常の取得ではプリウォーム枠を 1 回使い切り、新しく 1 枠作り直す。
    try f.expectBrowser("http://a/", 1);
    try testing.expectEqual(1, FakeBrowser.warm_used.load(.acquire));
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            const found = statusAt(testing.allocator, x.socket) catch return false;
            return found.prewarmed == 1 and FakeBrowser.warm_created.load(.acquire) == 2;
        }
    }.ready);
    try testing.expectEqual(1, FakeBrowser.warm_alive.load(.acquire));

    try testing.expect(try stopAt(testing.allocator, f.socket));
    try f.join();
    try f.expectClean();
}

test "PSS 超過で退役した Chrome は、次の取得が来るまで再起動しない" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{ .max_pss_bytes = 1000 });

    FakeBrowser.pss.store(1001, .release);
    try f.expectBrowser("http://a/", 1);
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            const found = statusAt(testing.allocator, x.socket) catch return false;
            return found.recycled == 1 and found.browsers == 0 and found.prewarmed == 0;
        }
    }.ready);
    // アイドル中に先回り起動していない。
    try testing.expectEqual(0, FakeBrowser.alive.load(.acquire));
    try testing.expectEqual(0, FakeBrowser.warm_alive.load(.acquire));
    try testing.expectEqual(1, FakeBrowser.launched.load(.acquire));

    FakeBrowser.pss.store(0, .release);
    try f.expectBrowser("http://a/", 2);
    try testing.expectEqual(2, FakeBrowser.launched.load(.acquire));
    try testing.expectEqual(1, FakeBrowser.alive.load(.acquire));
}

test "SIGTERM を受けたら進行中の取得を待って Chrome とソケットを片付ける" {
    if (comptime !supported) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.start(.{});
    try f.expectBrowser("http://a/", 1);
    try waitUntil(&f, struct {
        fn ready(x: *Fixture) bool {
            const found = statusAt(testing.allocator, x.socket) catch return false;
            return found.prewarmed == 1;
        }
    }.ready);

    var batch: Batch = .{ .f = &f };
    const slow = try std.Thread.spawn(.{}, Batch.one, .{&batch});
    try waitUntil(&batch, struct {
        fn ready(_: *Batch) bool {
            return FakeBrowser.inside.load(.acquire) == 1;
        }
    }.ready);

    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(c.getpid(), .TERM)));
    slow.join();
    try testing.expectEqual(1, batch.pages.load(.acquire));
    try f.join();
    try f.expectClean();
}

test "秘密情報を含む取得バッファは解放前にゼロ化される" {
    if (comptime !supported) return error.SkipZigTest;
    const Spy = struct {
        backing: Allocator,
        leaked: std.atomic.Value(bool) = .init(false),
        freed_bytes: std.atomic.Value(usize) = .init(0),

        fn allocator(self: *@This()) Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.freed_bytes.fetchAdd(memory.len, .acq_rel);
            for (memory) |byte| if (byte != 0) {
                self.leaked.store(true, .release);
                break;
            };
            self.backing.rawFree(memory, alignment, ret_addr);
        }
    };

    var spy: Spy = .{ .backing = testing.allocator };
    const spy_gpa = spy.allocator();
    {
        var arena: std.heap.ArenaAllocator = .init(Zeroing.wrap(&spy_gpa));
        defer arena.deinit();
        const a = arena.allocator();
        const raw =
            \\{"fetch":{"identity":1,"request":{"url":"https://a.example/","options":{"extra_headers":["Authorization: Bearer TOPSECRET_TOKEN"],"extra_cookie":"sid=TOPSECRET_COOKIE","upstream_proxy":"http://user:TOPSECRET_PASS@127.0.0.1:9"}},"cookies":[{"cookie":{"name":"sid","value":"TOPSECRET_SESSION","domain":"a.example"},"url":"https://a.example/"}]}}
        ;
        const parsed = try std.json.parseFromSliceLeaky(Call, a, raw, .{ .allocate = .alloc_always });
        const restored = try Call.restore(parsed.fetch, a);
        try testing.expectEqualStrings("sid=TOPSECRET_COOKIE", restored.options.extra_cookie.?);
        try testing.expectEqualStrings("TOPSECRET_SESSION", restored.options.cookies[0].cookie.value);
    }
    try testing.expect(spy.freed_bytes.load(.acquire) > 0);
    try testing.expect(!spy.leaked.load(.acquire));
}
