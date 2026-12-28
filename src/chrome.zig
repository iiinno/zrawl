//! 共有 Chrome 1 つと、取得ごとに作って捨てる BrowserContext。CDP を WebSocket で直接話す。
//!
//! 並行する取得は互いに状態を持たない。1 取得が 1 本の WebSocket 接続を張り、その接続に
//! 属する BrowserContext を作る。`disposeOnDetach` を付けるので、接続を切れば Chrome 側が
//! コンテキストを破棄する。結果を返すのに、破棄が終わるのを待たない。
const std = @import("std");
const headers = @import("headers.zig");
const Process = @import("chrome_process.zig").Process;
const ssrf_proxy = @import("ssrf_proxy.zig");
const state = @import("state.zig");
const sys = @import("sys.zig");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;
const isWithin = @import("url.zig").isWithin;
const waf = @import("waf.zig");
const ws = @import("ws.zig");

const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const Value = std.json.Value;

/// Chrome が描く先。
pub const Screen = enum {
    headless,
    /// `--headless` を付けないが、利用者の画面に窓は出さない。
    unseen,
    /// 利用者の画面に窓を出し、本人が確認を済ませられるようにする。
    window,
};

pub const LaunchOptions = struct {
    /// 指定があれば自動検出をしない。
    chrome_path: ?[]const u8 = null,
    screen: Screen = .headless,
    /// 同時に開くページ数の上限。超えた取得は空きを待つ。
    max_contexts: u32 = 4,
    startup_timeout_ms: u32 = 15_000,
    /// 内部アドレスへの接続を、遷移・リダイレクト・サブリソース・WebRTC のすべてで断る。
    public_only: bool = true,
};

pub const LaunchError = error{ ChromeNotFound, ChromeSpawnFailed, ChromeExited, ChromeStartTimeout, ProfileDirFailed } || FetchError;

pub const ResourceFilter = enum {
    /// 画像・動画・フォントを止める。WAF の検査に要るものは通す。
    smart,
    off,
};

pub const FetchOptions = struct {
    /// 空き待ちから HTML の取り出しまでの全体の上限。
    timeout_ms: u32 = 30_000,
    /// 本文が増え続けるページを待つ上限。
    content_wait_max_ms: u32 = 18_000,
    resource_filter: ResourceFilter = .smart,
    /// この CSS セレクタに合う要素が現れるまで待つ。現れなければ `error.SelectorNotFound`。
    wait_for_selector: ?[]const u8 = null,
    /// `Name: Value`。使える名前は `headers.isForbidden` で決まる。`url` と同じ origin への要求だけに付ける。
    /// 値は秘密情報として扱う。
    extra_headers: []const []const u8 = &.{},
    /// `名前=値; 名前=値`。`url` のホストだけに送る。値は秘密情報として扱う。
    extra_cookie: ?[]const u8 = null,
    /// 保存しておいたセッション。ページを開く前にコンテキストへ入れる。同じ Cookie は `extra_cookie` を優先する。
    /// `state.State.cdpCookies` で作る。
    cookies: []const state.CdpCookie = &.{},
    /// 終わったときのコンテキストの Cookie を `FetchResult.cookies` に入れる。
    export_cookies: bool = false,
    /// この取得の通信をすべて通す上流プロキシ。資格情報を含むことがある。
    upstream_proxy: ?[]const u8 = null,
    /// 偽なら `FetchResult.clearance` を読まない。HTTP 段が WAF に断られていないときは要らない。
    need_clearance: bool = true,
    /// 利用者が窓で確認を済ませるまで、`timeout_ms` いっぱい待つ。`LaunchOptions.screen` を `.window` にして使う。
    by_hand: bool = false,
    /// ページが読んだ公開の JSON を `FetchResult.observed_apis` に入れる。`false` なら本文を写さない。
    observe_apis: bool = false,
};

pub const FetchError = error{
    InvalidUrl,
    /// `public_only` で、内部のアドレスを開こうとした。
    BlockedAddress,
    Timeout,
    NameNotResolved,
    NavigationFailed,
    /// `wait_for_selector` に合う要素が、期限までに現れなかった。
    SelectorNotFound,
    /// `wait_for_selector` が CSS セレクタとして読めない。
    InvalidSelector,
    /// `extra_headers`、`extra_cookie`、`cookies` のどれかを送れる形に読めない。
    InvalidHeader,
    /// `upstream_proxy` を読めないか、使えない種類である。
    InvalidUpstreamProxy,
    /// 上流プロキシにつながらない、応答がない、または断られたために、ページを開けなかった。
    ProxyFailed,
    /// 取得専用の中継を始められない。
    ProxyStartFailed,
    PageCrashed,
    PageTooBig,
    /// Chrome が命令を断った。
    CommandRejected,
    /// Chrome との接続が切れた、または応答を読めない。
    BrowserGone,
} || Allocator.Error || Io.Cancelable;

/// 判定側が `Attempt.defect` に使う分類。
pub fn failKind(err: FetchError) types.FailKind {
    return switch (err) {
        // 指定の誤りは、段を上げても直らない。
        error.InvalidUrl, error.BlockedAddress, error.InvalidSelector, error.InvalidHeader, error.InvalidUpstreamProxy => .invalid_url,
        error.Timeout, error.SelectorNotFound => .timeout,
        else => .network_error,
    };
}

/// WAF を通過した証しの Cookie。HTTP 段が `user_agent` と一緒に送れば、次からブラウザが要らない。
/// 値は秘密情報。ログや出力に出さないこと。
pub const Clearance = struct {
    /// `名前=値; 名前=値`。
    cookie_header: []const u8,
    /// Cookie を受け取ったブラウザが名乗った `navigator.userAgent`。
    user_agent: []const u8,
    /// 最も早く切れる Cookie に合わせた残り秒数。
    ttl_secs: i64,
};

/// ページのスクリプトが読んだ JSON の応答。同じ URL を資格情報なしで GET すれば、また取れる見込みがある。
pub const ObservedApi = struct { url: []const u8, content_type: []const u8, body: []const u8 };

pub const FetchResult = struct {
    arena: std.heap.ArenaAllocator,
    html: []const u8,
    final_url: []const u8,
    content_type: []const u8,
    /// 最後に表示した文書の状態コード。分からなければ 0。
    status: u16,
    elapsed_ms: u64,
    /// 検査ページのまま終わったときだけ `.none` 以外になる。
    waf_vendor: types.WafVendor,
    /// `final_url` のホストだけに送ってよい。検査を通過していなければ null。
    clearance: ?Clearance = null,
    /// `export_cookies` のときだけ入る。値は秘密情報。
    cookies: []const state.Cookie = &.{},
    /// ページは開けたが、上流プロキシのせいで失敗した通信がある。中身が欠けているかもしれない。
    upstream_failed: bool = false,
    /// `observe_apis` のときだけ入る。呼び出し側の資格情報を使った取得では、個人の情報を含みうるので空にする。
    observed_apis: []const ObservedApi = &.{},

    pub fn deinit(r: *FetchResult) void {
        r.arena.deinit();
        r.* = undefined;
    }

    /// `judge` と `waf` へ渡す形。`r` が生きている間だけ有効。
    pub fn response(r: *const FetchResult) types.HttpResponse {
        return .{
            .status = r.status,
            .final_url = r.final_url,
            .content_type = r.content_type,
            .headers_raw = "",
            .body = r.html,
            .elapsed_ms = r.elapsed_ms,
        };
    }
};

// ブラウザ

/// 複数の URL で使い回す Chrome。1 度 `launch` し、`max_contexts` 本までのスレッドから `fetch` を
/// 呼び、すべて戻ってから `deinit` する。取得どうしは Cookie も時計も共有しない。
/// `fetch` が `error.BrowserGone` を返し続けるときは Chrome が落ちている。作り直すこと。
pub const Browser = struct {
    gpa: Allocator,
    io: Io,
    process: Process,
    /// 起動ごとの一時プロファイル。`deinit` で消す。
    profile: Profile,
    /// `public_only` のとき、Chrome の通信がすべて通る。
    proxy: ?*ssrf_proxy.Proxy,
    port: u16,
    ws_path: []const u8,
    /// ページに見せる User-Agent。`HeadlessChrome` とは名乗らない。
    user_agent: []const u8,
    /// Chrome 自身の名乗りを `user_agent` で置き換えるか。
    override_user_agent: bool,
    slots: Io.Semaphore,

    /// `env` は親プロセスの環境変数。`gpa` はスレッドセーフであること。
    /// `main` が先に `chrome_process.runExecTrampoline` を呼んでいること。
    /// Chrome は、これを呼んだスレッドが終わると道連れになる。
    pub fn launch(gpa: Allocator, io: Io, env: *const Environ.Map, options: LaunchOptions) LaunchError!*Browser {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();

        const exe = try findChrome(arena, io, env, options.chrome_path);
        const b = try gpa.create(Browser);
        errdefer gpa.destroy(b);
        const proxy: ?*ssrf_proxy.Proxy = if (options.public_only) ssrf_proxy.Proxy.start(gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ProxyStartFailed => return error.ChromeSpawnFailed,
        } else null;
        errdefer if (proxy) |p| p.deinit();

        const tmp = Profile.parentDir(env);
        Profile.sweepOrphans(arena, io, tmp);
        var profile: Profile = try .create(gpa, io, tmp);
        errdefer profile.delete(gpa, io);

        var child_env = try childEnv(arena, env, profile.path, options.screen);
        const argv = try launchArgs(arena, exe, profile.path, options.screen, hasRenderNode(io), if (proxy) |p| p.port else null);
        var process = Process.spawn(arena, io, argv, &child_env) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return error.ChromeSpawnFailed,
        };
        errdefer process.kill(io);

        const deadline = nowMs(io) + options.startup_timeout_ms;
        const endpoint = try waitForEndpoint(arena, io, &process, profile.path, deadline);
        const ws_path = try gpa.dupe(u8, endpoint.path);
        errdefer gpa.free(ws_path);

        b.* = .{
            .gpa = gpa,
            .io = io,
            .process = process,
            .profile = profile,
            .proxy = proxy,
            .port = endpoint.port,
            .ws_path = ws_path,
            .user_agent = "",
            .override_user_agent = isHeadless(options.screen),
            .slots = .{ .permits = @max(options.max_contexts, 1) },
        };
        var s = try Session.connect(b, gpa, deadline);
        defer s.deinit();
        const version = try s.call(null, "Browser.getVersion", .{});
        b.user_agent = try headfulUserAgent(gpa, stringAt(version, "userAgent") orelse return error.BrowserGone);
        return b;
    }

    /// Chrome を終わらせ、プロファイルを消す。進行中の `fetch` があってはならない。
    /// プロファイルは捨てるので、Chrome に終了処理をさせない。
    pub fn deinit(b: *Browser) void {
        b.process.kill(b.io);
        if (b.proxy) |p| p.deinit();
        b.profile.delete(b.gpa, b.io);
        b.gpa.free(b.ws_path);
        b.gpa.free(b.user_agent);
        b.gpa.destroy(b);
    }

    /// 複数のスレッドから同時に呼べる。返り値は `FetchResult.deinit` で解放する。
    pub fn fetch(b: *Browser, gpa: Allocator, url: []const u8, options: FetchOptions) FetchError!FetchResult {
        return b.fetchWith(gpa, url, options, null);
    }

    /// `fetch` と同じ。`warm` があれば、それを開いて使い切る。失敗しても `warm` は残らない。
    /// `warm` は、この `Browser` の `prewarm` が返し、`options` が `canUsePrewarmed` を満たすものに限る。
    pub fn fetchWith(b: *Browser, gpa: Allocator, url: []const u8, options: FetchOptions, warm: ?PrewarmedPage) FetchError!FetchResult {
        var ready = warm;
        defer if (ready) |*page| page.deinit();
        std.debug.assert(warm == null or canUsePrewarmed(options));
        if (!isFetchableUrl(url)) return error.InvalidUrl;
        const started = nowMs(b.io);
        const deadline = started + options.timeout_ms;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const credentials: Credentials = try .parse(scratch.allocator(), options);
        try b.slots.waitTimeout(b.io, timeoutAt(deadline));
        defer b.slots.post(b.io);

        // Chrome は SOCKS の認証を送れない。取得ごとの中継が認証を付け、Chrome には中継だけを見せる。
        // 応答しない上流でも、別のプロキシで取り直す時間を残す。
        const left: u31 = @intCast(std.math.clamp(deadline - nowMs(b.io), 2, std.math.maxInt(u31)));
        const relay: ?*ssrf_proxy.Proxy = if (options.upstream_proxy) |upstream| ssrf_proxy.Proxy.startWithOptions(b.gpa, .{
            .upstream_proxy = upstream,
            .upstream_timeout_ms = @min(ssrf_proxy.default_upstream_timeout_ms, left / 2),
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ProxyStartFailed => return error.ProxyStartFailed,
            else => return error.InvalidUpstreamProxy,
        } else null;
        defer if (relay) |p| p.deinit();

        var result = b.visit(gpa, url, options, credentials, relay, &ready, started, deadline) catch |err| {
            const failed = if (relay) |p| p.upstreamFailed() else false;
            return if (failed and mayComeFromUpstream(err)) error.ProxyFailed else err;
        };
        if (relay) |p| result.upstream_failed = p.upstreamFailed();
        return result;
    }

    fn mayComeFromUpstream(err: FetchError) bool {
        return switch (err) {
            error.NavigationFailed, error.Timeout, error.SelectorNotFound => true,
            else => false,
        };
    }

    /// 空のコンテキストと `about:blank` のページを先に作る。1 回の `fetchWith` で使い切るので、
    /// ほかの取得とは何も共有しない。使わなければ `PrewarmedPage.deinit` で捨てる。
    /// `gpa` は、これを使う `fetchWith` に渡すものと同じであること。
    pub fn prewarm(b: *Browser, gpa: Allocator, timeout_ms: u32) FetchError!PrewarmedPage {
        return b.openBlank(gpa, .{}, &.{}, null, nowMs(b.io) + timeout_ms);
    }

    /// 先に作ったページは、既定の遮断だけを設定してある。プロキシはコンテキストを作るときにしか決められない。
    pub fn canUsePrewarmed(options: FetchOptions) bool {
        return options.upstream_proxy == null and options.extra_headers.len == 0 and options.resource_filter == (FetchOptions{}).resource_filter;
    }

    fn openBlank(b: *Browser, gpa: Allocator, options: FetchOptions, extra_headers: []const Pair, relay: ?*ssrf_proxy.Proxy, deadline: i64) FetchError!PrewarmedPage {
        var s = try Session.connect(b, gpa, deadline);
        errdefer s.deinit();
        s.filter = options.resource_filter;
        s.proxy = relay orelse b.proxy;
        if (b.override_user_agent) s.user_agent = b.user_agent;
        s.extra_headers = extra_headers;
        const context_id = try s.createContext(if (relay) |p| p.port else null);
        try s.openPage(context_id);
        return .{ .session = s, .context_id = context_id };
    }

    fn visit(b: *Browser, gpa: Allocator, url: []const u8, options: FetchOptions, credentials: Credentials, relay: ?*ssrf_proxy.Proxy, warm: *?PrewarmedPage, started: i64, deadline: i64) FetchError!FetchResult {
        // 呼び出し側の認証情報で得た証しや、上流の IP に結び付いた証しは、ほかの取得へ渡さない。
        const reusable = credentials.headers.len == 0 and credentials.cookies.len == 0 and options.cookies.len == 0 and options.upstream_proxy == null;
        var opened = try b.openUrl(gpa, url, options, credentials, relay, warm, reusable, deadline);
        defer opened.deinit();
        const s = &opened.session;
        // 取り出しに使う時間を残して待つ。
        const limit = deadline - @min(2_000, options.timeout_ms / 5);
        const challenge = if (options.wait_for_selector) |selector| try s.waitForSelector(selector, limit) else null;
        const settled = challenge orelse try s.settle(limit, options.content_wait_max_ms, options.by_hand);
        var result = try s.extract(settled, started);
        errdefer result.deinit();
        if (options.export_cookies) result.cookies = try s.exportCookies(result.arena.allocator(), opened.context_id);
        if (reusable and options.need_clearance and result.waf_vendor == .none) result.clearance = try s.readClearance(result.arena.allocator(), opened.context_id, result.final_url, b.user_agent);
        return result;
    }

    /// 先に作ったページが待つ間に落ちていたら、新しく作って開き直す。生きているかを先に確かめる往復は省く。
    fn openUrl(b: *Browser, gpa: Allocator, url: []const u8, options: FetchOptions, credentials: Credentials, relay: ?*ssrf_proxy.Proxy, warm: *?PrewarmedPage, reusable: bool, deadline: i64) FetchError!PrewarmedPage {
        if (warm.*) |ready| {
            warm.* = null;
            var page = ready;
            page.session.deadline = deadline;
            page.session.network_idle = false;
            if (page.open(url, options, credentials, reusable)) |_| return page else |err| {
                page.deinit();
                switch (err) {
                    error.CommandRejected, error.PageCrashed, error.BrowserGone => {},
                    else => return err,
                }
            }
        }
        var page = try b.openBlank(gpa, options, credentials.headers, relay, deadline);
        errdefer page.deinit();
        try page.open(url, options, credentials, reusable);
        return page;
    }
};

/// 遷移するだけで使える、空の `BrowserContext` とそのページ。
pub const PrewarmedPage = struct {
    session: Session,
    /// `session` が持つ。
    context_id: []const u8,

    fn open(p: *PrewarmedPage, url: []const u8, options: FetchOptions, credentials: Credentials, reusable: bool) FetchError!void {
        const s = &p.session;
        s.observes = options.observe_apis and reusable;
        // セレクタを待つ取得は、静止を見ないので、描けなくなっても気づけない。
        if (options.resource_filter == .smart and options.wait_for_selector == null) s.bulk_guard = .ready;
        if (options.cookies.len > 0) try s.importCookies(p.context_id, options.cookies);
        for (credentials.cookies) |cookie| try s.setCookie(url, cookie);
        try s.navigate(url);
    }

    /// 接続を切るだけで、Chrome がコンテキストごと捨てる。`Browser.deinit` より先に呼ぶこと。
    pub fn deinit(p: *PrewarmedPage) void {
        p.session.deinit();
        p.* = undefined;
    }
};

const Pair = struct { name: []const u8, value: []const u8 };

/// 呼び出し側が渡したヘッダと Cookie。文字列は `FetchOptions` を指す。
const Credentials = struct {
    headers: []const Pair,
    cookies: []const Pair,

    /// Chrome が後から断ると、止めた要求が進まないまま期限まで待つので、送る前に確かめる。
    fn parse(arena: Allocator, options: FetchOptions) (error{InvalidHeader} || Allocator.Error)!Credentials {
        var pairs: std.ArrayList(Pair) = .empty;
        var cookies: std.ArrayList(Pair) = .empty;
        for (options.extra_headers) |line| {
            const header = try headers.parse(line);
            // JSON で送るので、UTF-8 でなければならない。
            if (!std.unicode.utf8ValidateSlice(header.value)) return error.InvalidHeader;
            try pairs.append(arena, .{ .name = header.name, .value = header.value });
        }
        if (options.extra_cookie) |text| try appendCookies(arena, &cookies, text);
        return .{ .headers = pairs.items, .cookies = cookies.items };
    }

    fn appendCookies(arena: Allocator, out: *std.ArrayList(Pair), text: []const u8) (error{InvalidHeader} || Allocator.Error)!void {
        if (!isPlain(text)) return error.InvalidHeader;
        var parts = std.mem.tokenizeScalar(u8, text, ';');
        while (parts.next()) |part| {
            const pair = std.mem.trim(u8, part, " \t");
            if (pair.len == 0) continue;
            const name, const value = std.mem.cutScalar(u8, pair, '=') orelse return error.InvalidHeader;
            if (name.len == 0) return error.InvalidHeader;
            try out.append(arena, .{ .name = name, .value = value });
        }
    }

    fn isPlain(value: []const u8) bool {
        for (value) |c| if ((c < ' ' and c != '\t') or c == 0x7f) return false;
        return std.unicode.utf8ValidateSlice(value);
    }
};

const Endpoint = struct { port: u16, path: []const u8 };

/// Chrome がプロファイルに書く `DevToolsActivePort`(1 行目がポート、2 行目がパス)。
fn parseEndpoint(text: []const u8) ?Endpoint {
    const port_text, const rest = std.mem.cutScalar(u8, text, '\n') orelse return null;
    const path = std.mem.trim(u8, rest, "\r\n");
    if (!std.mem.startsWith(u8, path, "/devtools/browser/")) return null;
    return .{ .port = std.fmt.parseInt(u16, port_text, 10) catch return null, .path = path };
}

fn waitForEndpoint(arena: Allocator, io: Io, process: *const Process, profile_dir: []const u8, deadline: i64) LaunchError!Endpoint {
    const file = try std.fs.path.join(arena, &.{ profile_dir, "DevToolsActivePort" });
    const buffer = try arena.alloc(u8, 512);
    while (true) {
        if (Io.Dir.cwd().readFile(io, file, buffer)) |text| {
            if (parseEndpoint(text)) |endpoint| return endpoint;
        } else |err| if (err == error.Canceled) return error.Canceled;
        if (process.hasExited()) return error.ChromeExited;
        if (nowMs(io) >= deadline) return error.ChromeStartTimeout;
        try sleepMs(io, 10);
    }
}

/// Chrome の一時プロファイル。使っている間はディレクトリを `flock` でつかむ。Windows では、中のファイルをつかむ。
/// ロックは持ち主が死ねば外れるので、つかめるものは持ち主がいない。
const Profile = struct {
    path: []const u8,
    dir: Io.Dir,
    lock_file: if (sys.os == .windows) ?Io.File else void = if (sys.os == .windows) null else {},

    const prefix = "zrawl-profile-";
    const nonce_len = 4;

    /// Chrome はプロファイルの中(`childEnv` の `TMPDIR`)に Unix ソケットを作る。そのパスは
    /// 107 バイト(macOS は 103 バイト)までで、超えると起動しないので、長すぎる `TMPDIR` は使わない。
    fn parentDir(env: *const Environ.Map) []const u8 {
        if (sys.os == .windows) return env.get("TEMP") orelse "C:\\Windows\\Temp";
        const tmp = env.get("TMPDIR") orelse return "/tmp";
        const longest = "/" ++ prefix ++ "/org.chromium.Chromium.XXXXXX/SingletonSocket";
        return if (tmp.len > 0 and tmp.len + longest.len + 2 * nonce_len <= (if (sys.os == .linux) 107 else 103)) tmp else "/tmp";
    }

    fn create(gpa: Allocator, io: Io, tmp: []const u8) (error{ProfileDirFailed} || Allocator.Error || Io.Cancelable)!Profile {
        // 作ってからつかむまでの間に、ほかのプロセスの `sweepOrphans` に消されたら作り直す。
        for (0..8) |_| {
            var nonce: [nonce_len]u8 = undefined;
            io.random(&nonce);
            const path = try std.fmt.allocPrint(gpa, "{s}" ++ std.fs.path.sep_str ++ prefix ++ "{x}", .{ tmp, &nonce });
            errdefer gpa.free(path);
            Io.Dir.cwd().createDir(io, path, sys.private_dir) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.PathAlreadyExists => {
                    gpa.free(path);
                    continue;
                },
                else => return error.ProfileDirFailed,
            };
            if (Io.Dir.cwd().openDir(io, path, .{ .iterate = true })) |dir| {
                var profile: Profile = .{ .path = path, .dir = dir };
                if (profile.lock(io) != .busy) {
                    if (Io.Dir.cwd().access(io, path, .{})) |_| return profile else |_| {}
                }
                profile.release(io);
            } else |_| {}
            gpa.free(path);
        }
        return error.ProfileDirFailed;
    }

    /// 終了直後は Chrome の子プロセスがまだ書いていることがあるので、少し待って繰り返す。
    fn delete(p: *Profile, gpa: Allocator, io: Io) void {
        defer gpa.free(p.path);
        // Windows では、つかんだままのファイルやディレクトリを消せない。
        if (sys.os == .windows) p.release(io);
        defer if (sys.os != .windows) p.release(io);
        for (0..100) |_| {
            if (Io.Dir.cwd().deleteTree(io, p.path)) |_| {
                Io.Dir.cwd().access(io, p.path, .{}) catch return;
            } else |_| {}
            sleepMs(io, 10) catch {};
        }
        std.log.warn("Chrome の一時プロファイルを消せませんでした: {s}", .{p.path});
    }

    /// 強制終了された過去の実行が残したものを消す。消せなくても起動は続ける。
    fn sweepOrphans(arena: Allocator, io: Io, tmp: []const u8) void {
        var parent = Io.Dir.cwd().openDir(io, tmp, .{ .iterate = true }) catch return;
        defer parent.close(io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = parent.iterate();
        while (it.next(io) catch null) |entry| {
            if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
            names.append(arena, arena.dupe(u8, entry.name) catch return) catch return;
        }
        for (names.items) |name| {
            const dir = parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false }) catch continue;
            var orphan: Profile = .{ .path = name, .dir = dir };
            const found = orphan.lock(io);
            if (sys.os == .windows) orphan.release(io);
            defer if (sys.os != .windows) orphan.release(io);
            if (found == .held) parent.deleteTree(io, name) catch {};
        }
    }

    fn release(p: *Profile, io: Io) void {
        if (sys.os == .windows) if (p.lock_file) |file| file.close(io);
        p.dir.close(io);
    }

    fn lock(p: *Profile, io: Io) enum { held, busy, unsupported } {
        if (sys.os == .windows) {
            p.lock_file = p.dir.createFile(io, "zrawl.lock", .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| return switch (err) {
                error.WouldBlock => .busy,
                else => .unsupported,
            };
            return .held;
        }
        return switch (std.c.errno(std.c.flock(p.dir.handle, std.c.LOCK.EX | std.c.LOCK.NB))) {
            .SUCCESS => .held,
            .AGAIN => .busy,
            else => .unsupported,
        };
    }
};

fn isExecutable(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// それぞれの OS の、決まった置き場所にあるもの。
fn findInstalled(arena: Allocator, io: Io, env: *const Environ.Map) Allocator.Error!?[]const u8 {
    const parents: []const ?[]const u8, const programs: []const []const u8 = switch (sys.os) {
        .windows => .{ &.{ env.get("ProgramFiles"), env.get("ProgramFiles(x86)"), env.get("LOCALAPPDATA") }, &.{
            "BraveSoftware\\Brave-Browser\\Application\\brave.exe",
            "Google\\Chrome\\Application\\chrome.exe",
            "Chromium\\Application\\chrome.exe",
            "Microsoft\\Edge\\Application\\msedge.exe",
        } },
        .macos => .{ &.{ "/", env.get("HOME") }, &.{
            "Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            "Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "Applications/Chromium.app/Contents/MacOS/Chromium",
            "Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        } },
        else => .{ &.{"/"}, &.{"usr/bin/brave"} },
    };
    for (programs) |program| for (parents) |parent| {
        const path = try std.fs.path.join(arena, &.{ parent orelse continue, program });
        if (isExecutable(io, path)) return path;
    };
    return null;
}

/// 明示された場所が使えないときは、黙って別の Chrome を選ばずに失敗させる。
fn findChrome(arena: Allocator, io: Io, env: *const Environ.Map, explicit: ?[]const u8) (error{ChromeNotFound} || Allocator.Error)![]const u8 {
    for ([_]?[]const u8{ explicit, env.get("ZRAWL_CHROME_PATH") }) |given| {
        const path = given orelse continue;
        if (path.len == 0) continue;
        return if (isExecutable(io, path)) path else error.ChromeNotFound;
    }
    if (try findInstalled(arena, io, env)) |path| return path;
    if (sys.os == .windows) return error.ChromeNotFound;
    for ([_][]const u8{ "chromium", "chromium-browser", "google-chrome", "google-chrome-stable" }) |name| {
        var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
        while (dirs.next()) |dir| {
            const path = try std.fs.path.join(arena, &.{ dir, name });
            if (isExecutable(io, path)) return path;
        }
    }
    return error.ChromeNotFound;
}

/// 利用者の画面の場所を表す環境変数。
const screen_names = [_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY" };

pub fn hasScreen(env: *const Environ.Map) bool {
    if (sys.os != .linux) return true;
    for ([_][]const u8{ "DISPLAY", "WAYLAND_DISPLAY" }) |name| if (env.get(name)) |value| if (value.len > 0) return true;
    return false;
}

fn childEnv(arena: Allocator, env: *const Environ.Map, profile_dir: []const u8, screen: Screen) Allocator.Error!Environ.Map {
    var map = try env.clone(arena);
    _ = map.swapRemove("LD_PRELOAD");
    if (screen != .window) for (screen_names) |name| {
        _ = map.swapRemove(name);
    };
    // セッションバスがあると Chrome は自分用の systemd scope へ移り、呼び出し側のメモリ上限から外れる。
    try map.put("DBUS_SESSION_BUS_ADDRESS", "disabled:");
    // Chrome が一時ファイルを置く場所。プロファイルと一緒に消える。
    for (if (sys.os == .windows) &[_][]const u8{ "TEMP", "TMP" } else &[_][]const u8{"TMPDIR"}) |name| try map.put(name, profile_dir);
    return map;
}

/// 3 つの層で同じ言語を名乗る。`HeaderLines.accept_language` と `js_dom.zig` も同じ値。
/// CDP の `acceptLanguage` は、Brave が自前の `;q=` を足すので品質を書かない。
const accept_language_cdp = "en-US,en,ja";

const base_flags = [_][]const u8{
    "--remote-debugging-port=0",
    "--no-first-run",
    "--no-default-browser-check",
    "--no-startup-window",
    "--disable-background-networking",
    "--disable-component-update",
    "--disable-default-apps",
    "--disable-domain-reliability",
    "--disable-sync",
    "--disable-extensions",
    "--disable-client-side-phishing-detection",
    "--disable-hang-monitor",
    "--disable-popup-blocking",
    "--disable-prompt-on-repost",
    "--metrics-recording-only",
    "--mute-audio",
    "--password-store=basic",
    "--use-mock-keychain",
    "--renderer-process-limit=2",
    "--disable-blink-features=AutomationControlled",
    // 予備のレンダラと、音声・通信・カメラの別プロセスを作らない。1 つで 20〜30 MiB を使う。
    "--disable-features=AudioServiceOutOfProcess,BackForwardCache,MediaRouter,OptimizationHints,SpareRendererForSitePerProcess,Translate",
    "--enable-features=NetworkServiceInProcess2,RunVideoCaptureServiceInBrowserProcess",
    // こまめに回収させる。古い世代の上限は、暴走したページを止めるためだけにある。192 MiB まで下げても
    // ふつうのページのメモリは減らず、JavaScript で 300 MiB 使うページが落ちて取れなくなる。
    "--js-flags=--optimize-for-size,--max-semi-space-size=1,--max-old-space-size=512",
    // コンテナの小さな /dev/shm があふれると、レンダラが落ちる。
    "--disable-dev-shm-usage",
    "--window-size=1920,1080",
    "--force-device-scale-factor=1",
    "--lang=en-US",
    // 起動フラグだけでは、UA を上書きしたときに消える。`userAgentParams` も同じ値を渡す。
    "--accept-lang=en-US,en;q=0.9,ja;q=0.8",
    // WebRTC の UDP はプロキシの対象外なので止める。プロキシは取得ごとにも付くので、常に要る。
    // 古い Chromium では後者の名前だった。
    "--webrtc-ip-handling-policy=disable_non_proxied_udp",
    "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
};

/// Chrome の通信をすべてプロキシへ通す。
const proxy_flags = [_][]const u8{
    // これがないと、loopback とリンクローカルだけはプロキシを通らずに直接つながる。
    "--proxy-bypass-list=<-loopback>",
    "--disable-quic",
};

/// Chrome が自分から headless と名乗る起動のしかたか。
fn isHeadless(screen: Screen) bool {
    return screen == .headless or (screen == .unseen and sys.os != .linux);
}

/// 画面なしの Linux で、GPU に描かせられるか。
fn hasRenderNode(io: Io) bool {
    if (sys.os != .linux) return false;
    Io.Dir.cwd().access(io, "/dev/dri/renderD128", .{ .read = true, .write = true }) catch return false;
    return true;
}

fn launchArgs(arena: Allocator, exe: []const u8, profile_dir: []const u8, screen: Screen, render_node: bool, proxy_port: ?u16) Allocator.Error![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{
        exe,
        try std.fmt.allocPrint(arena, "--user-data-dir={s}", .{profile_dir}),
    });
    try args.appendSlice(arena, &base_flags);
    // 本人の確認を待つとき以外は、headed 段も利用者の画面に窓を出さない。`--headless` を付けず、描画先だけをなくす。
    // 描画先がないと GPU を使えず、WebGL がなくなる。`--headless` は自分で SwiftShader に替えるが、
    // こちらは許可が要る。描画先をなくせるのは Linux だけなので、ほかの OS では `--headless` のまま GPU を使わせる。
    try args.appendSlice(arena, switch (screen) {
        .headless => &.{ "--headless=new", "--disable-gpu" },
        .unseen => if (sys.os == .linux) &.{ "--ozone-platform=headless", "--enable-unsafe-swiftshader" } else &.{"--headless=new"},
        .window => if (sys.os == .linux) &.{"--ozone-platform-hint=auto"} else &.{},
    });
    // 既定の `gl` は X を要し、SwiftShader に落ちる。`gl-egl` は画面がなくても GPU で描く。
    // GPU がないときに付けると、Mesa のソフトウェア描画になり、Chrome がそれを断って WebGL がなくなる。
    // ノードがあっても同じことが起きうるので、断らせない。
    if (sys.os == .linux and screen == .unseen and render_node) {
        try args.appendSlice(arena, &.{ "--use-angle=gl-egl", "--ignore-gpu-blocklist" });
    }
    if (proxy_port) |port| {
        try args.append(arena, try std.fmt.allocPrint(arena, "--proxy-server=http://127.0.0.1:{d}", .{port}));
        try args.appendSlice(arena, &proxy_flags);
    }
    return args.items;
}

fn headfulUserAgent(gpa: Allocator, own: []const u8) Allocator.Error![]const u8 {
    const chrome = try std.mem.replaceOwned(u8, gpa, own, "HeadlessChrome/", "Chrome/");
    defer gpa.free(chrome);
    return std.mem.replaceOwned(u8, gpa, chrome, "HeadlessEdg/", "Edg/");
}

/// `file:` や `chrome:` を開かせない。Chrome は http(s) からそれらへの遷移を自分で断る。
fn isFetchableUrl(url: []const u8) bool {
    const rest = for ([_][]const u8{ "http://", "https://" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(url, scheme)) break url[scheme.len..];
    } else return false;
    if (rest.len == 0 or rest[0] == '/') return false;
    for (url) |c| if (c <= ' ' or c == 0x7F) return false;
    return std.unicode.utf8ValidateSlice(url);
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn timeoutAt(ms: i64) Io.Timeout {
    return .{ .deadline = .{ .raw = .fromNanoseconds(@as(i96, ms) * std.time.ns_per_ms), .clock = .awake } };
}

fn sleepMs(io: Io, ms: i64) Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(ms), .awake);
}

fn navigationError(text: []const u8) FetchError {
    const known = [_]struct { []const u8, FetchError }{
        .{ "net::ERR_NAME_NOT_RESOLVED", error.NameNotResolved },
        .{ "net::ERR_CONNECTION_TIMED_OUT", error.Timeout },
        .{ "net::ERR_TIMED_OUT", error.Timeout },
        .{ "net::ERR_INVALID_URL", error.InvalidUrl },
    };
    for (known) |k| if (std.mem.eql(u8, text, k[0])) return k[1];
    return error.NavigationFailed;
}

// 読み込みを終える判断

/// ページの中で数えた値。何度も読むので、レイアウトの計算を起こさないものだけを使う。
const Snapshot = struct {
    ready: enum { loading, interactive, complete },
    /// 主要部(`main`、なければ `body`)の、空白とスクリプトを除いた文字数。隠れた文字も含む。
    /// 1024 で数えるのをやめる。
    text: u32,
    /// 主要部の `textContent` の長さ。上限なし。
    length: u32,
    nodes: u32,
    /// 読み終えたリソースの数。
    resources: u32,
    /// 受け取った HTML に収まらない文字数。HTML のバイト数を超えた分は、スクリプトが描いたとしか考えられない。
    drawn: u32 = 0,

    const main_part = "(document.querySelector('main, [role=main]') || document.body)";

    const script =
        \\(() => {
        \\  const m =
    ++ " " ++ main_part ++
        \\;
        \\  let text = 0;
        \\  const walker = m && document.createTreeWalker(m, NodeFilter.SHOW_TEXT);
        \\  while (walker && text < 1024 && walker.nextNode()) {
        \\    const node = walker.currentNode;
        \\    if (!/^(SCRIPT|STYLE|NOSCRIPT)$/.test(node.parentNode.nodeName)) text += node.data.replace(/\s+/g, '').length;
        \\  }
        \\  const length = m ? m.textContent.length : 0;
        \\  const nav = performance.getEntriesByType('navigation')[0];
        \\  let drawn = nav && nav.decodedBodySize > 0 ? length - nav.decodedBodySize : 0;
        \\  if (drawn > 0) for (const e of m.querySelectorAll('script, style, noscript')) drawn -= e.textContent.length;
        \\  return [['loading', 'interactive', 'complete'].indexOf(document.readyState), Math.min(text, 1024),
        \\    length, document.getElementsByTagName('*').length,
        \\    performance.getEntriesByType('resource').length, Math.max(drawn, 0)];
        \\})()
    ;

    /// 画面に見えている文字数。レイアウトの計算が要るので、静止してから読む。
    const visible_script =
        \\(() => {
        \\  const m =
    ++ " " ++ main_part ++
        \\;
        \\  const t = (m && m.innerText) || '';
        \\  let text = 0;
        \\  for (let i = 0; i < t.length && text < 1024; i++) {
        \\    const c = t.charCodeAt(i);
        \\    if (c > 32 && c !== 160 && c !== 12288) text++;
        \\  }
        \\  return text;
        \\})()
    ;

    fn parse(value: Value) ?Snapshot {
        const items = switch (value) {
            .array => |a| a.items,
            else => return null,
        };
        if (items.len != 6) return null;
        var n: [6]u32 = undefined;
        for (items, &n) |item, *out| out.* = asU32(item) orelse return null;
        return .{
            .ready = switch (n[0]) {
                0 => .loading,
                1 => .interactive,
                2 => .complete,
                else => return null,
            },
            .text = n[1],
            .length = n[2],
            .nodes = n[3],
            .resources = n[4],
            .drawn = n[5],
        };
    }
};

/// IndexedDB への大量の書き込みをやめさせる。ページと同じ世界で動かす。
///
/// マスタデータの写しを 1 件ずつ書くページがある。コンテキストは使い捨てなので、次に読む人はいない。それでも 5 万件なら
/// メモリを 200 MiB 使い、1 秒以上レンダラをふさいで本文の計測を待たせる。
///
/// 1 つの処理の中で同じ置き場所へ続けて書いたら、容量が足りないときと同じように、トランザクションを中止する。
/// 書いたものを読み直して描くページは、これで描けなくなる。だから静止したときに `bulk_lost_script` で確かめる。
const bulk_write_script =
    \\(() => {
    \\  const textUpTo = (limit) => {
    \\    let text = 0;
    \\    const m =
++ " " ++ Snapshot.main_part ++
    \\;
    \\    const walker = m && document.createTreeWalker(m, NodeFilter.SHOW_TEXT);
    \\    while (walker && text < limit && walker.nextNode()) {
    \\      const node = walker.currentNode;
    \\      if (!/^(SCRIPT|STYLE|NOSCRIPT)$/.test(node.parentNode.nodeName)) text += node.data.replace(/\s+/g, '').length;
    \\    }
    \\    return text;
    \\  };
    \\  const enough = textUpTo(Infinity) + 400;
    \\  let stopped = false;
    \\  for (const name of ['put', 'add']) {
    \\    let last, run = 0;
    \\    IDBObjectStore.prototype[name] = new Proxy(IDBObjectStore.prototype[name], {
    \\      apply(write, store, args) {
    \\        if (store === null) return stopped && textUpTo(enough) < enough;
    \\        run = last && last.readyState === 'pending' && last.source === store ? run + 1 : 0;
    \\        if (run === 1000) {
    \\          stopped = true;
    \\          store.transaction.abort();
    \\        }
    \\        return last = Reflect.apply(write, store, args);
    \\      },
    \\    });
    \\  }
    \\})()
;

/// 書き込みをやめさせ、それから本文が増えていなければ真。
const bulk_lost_script = "IDBObjectStore.prototype.put.call(null)";

/// いつ読み込みを終えるか。本文が増えている間は上限まで待ち、止まったら短い静止で抜ける。
/// 静止とみなす長さは、本文の量と通信の有無で変える。固定の 900 ms では、枠だけ描いて
/// 1 秒以上黙ってからデータを描くページを取りこぼす。
///
/// 通信の静止(`networkIdle`)は最後の通信から 500 ms たたないと届かず、通信の続くページでは
/// 届かない。スクリプトが十分な本文を描いたページは、これを待たずに本文の静止だけで決める。
/// 描き終わるのが最初の計測より早いと、初めから本文のあるページと見分けがつかない。HTML に収まらない量の
/// 文字があり、`fetch` も `XMLHttpRequest` も残っていなければ、同じように決める。
/// 初めから本文のあるページは、通信がなくても、タイマーの後で続きを読み込むことがあるので待つ。
///
/// `isQuiet` が真になるたびに、見えている文字数を測って `isDone` に渡す。
const ContentWait = struct {
    const Traffic = enum {
        /// `fetch` か `XMLHttpRequest` が残っている。数えていないときも、残っているとみなす。
        busy,
        /// 残っていないが、`networkIdle` はまだ届いていない。
        no_api,
        /// `networkIdle` が届いた。
        idle,
    };

    max_ms: i64,
    started: i64,
    /// 最後に「変わった」とみなしたときの値。少しずつの増加もここからの差で拾う。
    anchor: ?Snapshot = null,
    changed_at: i64 = 0,
    /// HTML を読み終えた直後の文字数。
    initial_text: ?u32 = null,
    /// `anchor` の後に測った、見えている文字数。
    visible: ?u32 = null,

    /// これ以上の本文があれば、記事として読める量とみなす。
    const rich_text = 400;
    /// HTML を読み終えた後にスクリプトがこれだけ描いたら、データを描いたとみなす。
    const rendered_text = 200;
    /// これ未満は「読み込み中…」だけの画面とみなす。
    const empty_text = 20;
    const noise = 32;
    /// これ未満で静止した画面は、まだ描いていないタイマーがあるとみなして早送りする。
    const bare_text = 100;
    const min_quiet_ms = 300;
    /// スクリプトが十分な本文を描いた後の静止。
    const drawn_quiet_ms = 120;
    /// 初めから本文のあるページが、読み込みの途中か、`fetch` の応答を待っているときの静止。
    /// Reddit の一覧は、3 件だけの HTML を描いた後、`load` を過ぎてから残りを読む。その間の静止は 1 秒を超えることがある。
    const unfinished_quiet_ms = 2_500;
    /// 標本の間隔。描き終わるのが早いページのために、初めだけ細かく見る。
    const early_ms = 1_000;

    fn sampleGap(w: *const ContentWait, now: i64) i64 {
        return if (now - w.started < early_ms) 40 else 80;
    }

    fn expired(w: *const ContentWait, now: i64) bool {
        return now - w.started >= w.max_ms;
    }

    fn isQuiet(w: *ContentWait, now: i64, snap: Snapshot) bool {
        if (snap.ready != .loading and w.initial_text == null) w.initial_text = snap.text;
        if (if (w.anchor) |a| w.isChange(a, snap) else true) {
            w.anchor = snap;
            w.changed_at = now;
            w.visible = null;
        }
        return snap.ready != .loading and now - w.changed_at >= drawn_quiet_ms;
    }

    fn isChange(w: *const ContentWait, a: Snapshot, b: Snapshot) bool {
        if (a.ready != b.ready) return true;
        // 本文が十分あるページでは、時計や再生数ほどの揺れを無視する。
        if ((w.visible orelse b.text) >= rich_text) return differs(a.length, b.length);
        return a.length != b.length or a.nodes != b.nodes or a.resources != b.resources;
    }

    fn differs(a: u32, b: u32) bool {
        return @max(a, b) - @min(a, b) > noise;
    }

    fn isDone(w: *ContentWait, now: i64, visible: u32, traffic: Traffic) bool {
        // 隠れていた本文が現れた。文書の中身は変わらないので、ここでしか分からない。
        if (w.visible) |before| if (differs(before, visible)) {
            w.changed_at = now;
        };
        w.visible = visible;
        return now - w.changed_at >= w.quietNeeded(visible, traffic);
    }

    fn quietNeeded(w: *const ContentWait, visible: u32, traffic: Traffic) i64 {
        const network_idle = traffic == .idle;
        const complete = w.anchor.?.ready == .complete;
        if (visible >= rich_text) {
            // 初めから本文のあるページは、上半分だけで十分な量に見えても続きを読み込んでいることがある。
            if (w.initial_text.? < rich_text) return drawn_quiet_ms;
            if (complete and traffic != .busy and w.anchor.?.drawn >= rich_text) return drawn_quiet_ms;
            if (!complete or traffic == .busy) return unfinished_quiet_ms;
            return if (network_idle) min_quiet_ms else 800;
        }
        const rendered = complete and visible >= w.initial_text.? + rendered_text;
        if (rendered) return if (network_idle) min_quiet_ms else 800;
        if (visible >= empty_text) return if (network_idle) 900 else 4_000;
        return if (network_idle) 2_500 else 5_000;
    }

    fn isBare(w: *const ContentWait) bool {
        return if (w.visible) |visible| visible < bare_text else false;
    }
};

/// 検査ページが自力で通過するのを待つ長さ。人の操作が要るものは、自動で変わる分だけ見る。
fn challengeBudgetMs(verdict: waf.Verdict) i64 {
    return switch (verdict.challenge) {
        .unsolvable => 0,
        .interactive => 3_000,
        .automatic => switch (verdict.vendor) {
            .cloudflare => 30_000,
            .datadome, .perimeterx, .aws_waf => 15_000,
            .akamai, .incapsula, .vercel, .anubis => 12_000,
            .google, .none => 0,
        },
    };
}

/// 本文のないページにある Turnstile の部品。人が押すのを待つか、自力で通れば続きを描く。
/// `waf.detect` は、ふつうのページの入力欄にもある部品を、検査ページとは数えない。
fn hasWidget(html: []const u8) bool {
    return std.mem.find(u8, html, "challenges.cloudflare.com/turnstile/") != null;
}

/// 部品が自力で通るのを、文書を開いてから待つ長さ。
const widget_budget_ms = challengeBudgetMs(.{ .vendor = .cloudflare, .challenge = .interactive });

/// これより短い文書は、静止を待たずに 1 度だけ検査ページかどうかを見る。`waf.detect` は、長い文書をふつうの状態コードなら疑わない。
const max_challenge_text = 600;

/// Cloudflare か DataDome の検査がこの間まったく動かなければ、自力では通らない。通る回は、検査の部品(iframe と worker)の
/// 起動、枠の消滅、文書の入れ替わりが続き、2026-12-26 の 10 回では長くても 2 秒しか空かなかった。
/// 通らない回は、部品を起動し終えると期限まで黙っていた。
const challenge_stall_ms = 5_000;

fn hasStalled(verdict: waf.Verdict, now: i64, last_activity: i64) bool {
    return (verdict.vendor == .cloudflare or verdict.vendor == .datadome) and now - last_activity >= challenge_stall_ms;
}

// リソースの遮断

/// 広告、計測、ログインの勧誘。本文を描かず、レンダラのメモリと通信だけを使う。サブドメインも含む。
/// `/` があれば、そのパスより下だけ。ログインの勧誘は、枠を 1 つ開くたびにレンダラが 1 つ増える。
const ad_places = [_][]const u8{
    "2mdn.net",              "33across.com",           "accounts.google.com/gsi/", "ad-delivery.net",
    "ad-stir.com",           "adform.net",             "adingo.jp",                "aditude.io",
    "adnxs.com",             "ads-twitter.com",        "adsrvr.org",               "adtrafficquality.google",
    "agkn.com",              "amazon-adsystem.com",    "analytics.tiktok.com",     "appleid.cdn-apple.com",
    "apps.rokt-api.com",     "bat.bing.com",           "bidswitch.net",            "bluekai.com",
    "btloader.com",          "casalemedia.com",        "cdn.onesignal.com",        "chartbeat.com",
    "clarity.ms",            "connect.facebook.net",   "criteo.com",               "criteo.net",
    "demdex.net",            "doubleclick.net",        "fout.jp",                  "fullstory.com",
    "google-analytics.com",  "googleadservices.com",   "googlesyndication.com",    "googletagmanager.com",
    "googletagservices.com", "h.accesstrade.net",      "hotjar.com",               "htlbid.com",
    "i-mobile.co.jp",        "id5-sync.com",           "im-apps.net",              "ingest.sentry.io",
    "krxd.net",              "mc.yandex.ru",           "media.net",                "microad.jp",
    "moatads.com",           "nr-data.net",            "openx.net",                "outbrain.com",
    "pub.doubleverify.com",  "pubmatic.com",           "quantserve.com",           "rlcdn.com",
    "rubiconproject.com",    "scorecardresearch.com",  "snap.licdn.com",           "socdm.com",
    "statics.a8.net",        "syndicatedsearch.goog",  "taboola.com",              "teads.tv",
    "yads.c.yimg.jp",        "yads.yjtag.yahoo.co.jp",
};

/// 枠(iframe)の中身として開かれた画像。中身は出力に入らないのに、別のサイトのものならレンダラが 1 つ増える。
const image_extensions = [_][]const u8{ "png", "jpg", "jpeg", "webp", "gif", "avif", "ico" };
/// `fetch` で少しずつ読む動画と音声。
const media_extensions = [_][]const u8{ "mp4", "webm", "m3u8", "mp3" };

const FetchPattern = struct { resourceType: ?[]const u8 = null, urlPattern: ?[]const u8 = null, requestStage: ?[]const u8 = null };

/// `Fetch.enable` に渡す条件。合わない要求は Chrome の中を素通りし、往復が増えない。
/// 広告を `Network.setBlockedURLs` で止めるには `Network.enable` が要り、すべての通信の
/// イベントが届いて CDP の量が 10 倍ほどに増える。
const filtered_requests = patterns: {
    @setEvalBranchQuota(10_000);
    var list: []const FetchPattern = &.{ .{ .resourceType = "Image" }, .{ .resourceType = "Media" }, .{ .resourceType = "Font" } };
    for (image_extensions) |extension| list = list ++ .{FetchPattern{ .resourceType = "Document", .urlPattern = "*." ++ extension ++ "*" }};
    for (ad_places) |place| {
        const under = if (std.mem.endsWith(u8, place, "/")) place ++ "*" else place ++ "/*";
        list = list ++ .{ FetchPattern{ .urlPattern = "*://" ++ under }, FetchPattern{ .urlPattern = "*://*." ++ under } };
    }
    break :patterns list[0..list.len].*;
};

/// 残っている通信を数えるために、始まりと応答の 2 回だけ止める。描く文字を運ばないものは数えない。
const api_requests = [_]FetchPattern{
    .{ .resourceType = "XHR" },                             .{ .resourceType = "Fetch" },
    .{ .resourceType = "XHR", .requestStage = "Response" }, .{ .resourceType = "Fetch", .requestStage = "Response" },
};
const page_requests = filtered_requests ++ api_requests;

/// ヘッダを足すときの条件。足す相手は、Chrome が正規化した URL を見て決める。
const all_requests = [_]FetchPattern{.{ .urlPattern = "*" }} ++ api_requests;

/// `scheme://host:port`。`url` は Chrome が正規化したもの。
fn originOf(url: []const u8) ?struct { scheme: []const u8, authority: []const u8 } {
    const scheme, const rest = std.mem.cut(u8, url, "://") orelse return null;
    return .{ .scheme = scheme, .authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len] };
}

/// `first` 向けのヘッダを `url` にも送ってよいか。同じホストの https への格上げだけは許す。
fn sharesOrigin(first: []const u8, url: []const u8) bool {
    const a = originOf(first) orelse return false;
    const b = originOf(url) orelse return false;
    if (!std.mem.eql(u8, a.authority, b.authority)) return false;
    return std.mem.eql(u8, a.scheme, b.scheme) or (std.mem.eql(u8, a.scheme, "http") and std.mem.eql(u8, b.scheme, "https"));
}

/// 透明な 1x1 の GIF。
const blank_image = "R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7";

/// 画像も検査に使う WAF のホスト。
const waf_hosts = [_][]const u8{
    "challenges.cloudflare.com", "captcha-delivery.com", "datadome.co",    "arkoselabs.com",
    "px-cdn.net",                "px-cloud.net",         "perimeterx.net", "hcaptcha.com",
    "recaptcha.net",             "awswaf.com",           "imperva.com",    "incapsula.com",
};
const waf_paths = [_][]const u8{ "/cdn-cgi/", "/_Incapsula_Resource", "/recaptcha/", "/_sec/", "/.well-known/vercel/security/" };

const Handling = enum {
    pass,
    refuse,
    /// 中身のない画像を返す。失敗させると、`onerror` で代わりの画像を求めるページが、
    /// その画像の失敗でまた `onerror` を起こし、毎秒 1000 回も要求し続ける。
    blank,
};

pub fn isAd(url: []const u8) bool {
    const host = hostOf(url) orelse return false;
    const path = pathOf(url);
    for (ad_places) |place| {
        const ad_host = place[0 .. std.mem.findScalar(u8, place, '/') orelse place.len];
        if (isWithin(host, ad_host) and std.mem.startsWith(u8, path, place[ad_host.len..])) return true;
    }
    return false;
}

/// `/` から。クエリも含む。なければ空。
fn pathOf(url: []const u8) []const u8 {
    const after_scheme = (std.mem.cut(u8, url, "://") orelse return "")[1];
    return after_scheme[std.mem.findAny(u8, after_scheme, "/?#") orelse after_scheme.len ..];
}

fn hasExtension(url: []const u8, extensions: []const []const u8) bool {
    const path = pathOf(url);
    const file = path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len];
    const dot = std.mem.findScalarLast(u8, file, '.') orelse return false;
    for (extensions) |extension| if (std.ascii.eqlIgnoreCase(file[dot + 1 ..], extension)) return true;
    return false;
}

/// 本物のブラウザでなければ終わらない検査。
pub fn isWafCheck(url: []const u8) bool {
    const host = hostOf(url) orelse return false;
    for (waf_hosts) |waf_host| if (isWithin(host, waf_host)) return true;
    const path = pathOf(url);
    for (waf_paths) |prefix| if (std.mem.startsWith(u8, path, prefix)) return true;
    return false;
}

/// 開いたページ自身の文書には使わない。
fn handlingOf(kind: []const u8, url: []const u8) Handling {
    const Kind = enum { Image, Media, Font, Document, XHR, Fetch };
    const known = std.meta.stringToEnum(Kind, kind);
    if (isAd(url)) return if (known == .Image) .blank else .refuse;

    const refused: Handling = switch (known orelse return .pass) {
        .Image => .blank,
        .Media, .Font => .refuse,
        .Document => if (hasExtension(url, &image_extensions)) .refuse else return .pass,
        .XHR, .Fetch => if (hasExtension(url, &media_extensions)) .refuse else return .pass,
    };
    return if (isWafCheck(url)) .pass else refused;
}

// ページが読む JSON

const max_observed = 4;
const observed_size = struct {
    const min = 1024;
    const max = 512 * 1024;
};

/// 本文を写してよい応答なら、その `Content-Type`。`params` は、応答で止まった `Fetch.requestPaused`。
fn observableType(params: Value) ?[]const u8 {
    if (asU32(fieldOf(params, "responseStatusCode")) != 200) return null;
    const request = fieldOf(params, "request");
    if (!std.mem.eql(u8, stringAt(request, "method") orelse "", "GET")) return null;
    const url = stringAt(request, "url") orelse return null;
    if (!isFetchableUrl(url) or isWafCheck(url)) return null;
    switch (fieldOf(request, "headers")) {
        .object => |own| for (own.keys()) |name| if (carriesSecret(name)) return null,
        else => {},
    }
    const content_type = jsonType(params) orelse return null;
    // 本文を読み終えるまでページには渡らない。終わりの分からない応答(長いポーリング)を待つと、ページが止まる。
    const encoded = responseHeader(params, "content-encoding") != null;
    const length = responseHeader(params, "content-length") orelse return if (encoded) content_type else null;
    const size = std.fmt.parseInt(u64, length, 10) catch return null;
    return if (size <= observed_size.max and (encoded or size >= observed_size.min)) content_type else null;
}

/// 応答が JSON なら、その `Content-Type`。
fn jsonType(params: Value) ?[]const u8 {
    const content_type = responseHeader(params, "content-type") orelse return null;
    const mime = std.mem.trim(u8, content_type[0 .. std.mem.findScalar(u8, content_type, ';') orelse content_type.len], " ");
    return if (std.ascii.eqlIgnoreCase(mime, "application/json") or std.ascii.endsWithIgnoreCase(mime, "+json")) content_type else null;
}

/// 大量の行を運んでいるかもしれない JSON か。大きさの分からないものも含む。`params` は、応答で止まった `Fetch.requestPaused`。
fn mayCarryBulk(params: Value) bool {
    const url = stringAt(fieldOf(params, "request"), "url") orelse return false;
    if (jsonType(params) == null or isWafCheck(url)) return false;
    const length = responseHeader(params, "content-length") orelse return true;
    return (std.fmt.parseInt(u64, length, 10) catch return false) >= 64 * 1024;
}

fn responseHeader(params: Value, name: []const u8) ?[]const u8 {
    const list = switch (fieldOf(params, "responseHeaders")) {
        .array => |a| a.items,
        else => return null,
    };
    for (list) |header| if (std.ascii.eqlIgnoreCase(stringAt(header, "name") orelse "", name)) return stringAt(header, "value");
    return null;
}

/// 資格情報を運ぶヘッダの名前か。これが要る API は、資格情報なしでは取り直せない。
fn carriesSecret(name: []const u8) bool {
    for ([_][]const u8{ "auth", "token", "api-key", "apikey", "csrf", "xsrf", "session", "cookie" }) |part| {
        if (std.ascii.findIgnoreCase(name, part) != null) return true;
    }
    return false;
}

// 通過の証し

const ClearanceCookie = struct {
    name: []const u8,
    match: enum { exact, prefix } = .exact,
    /// これだけでは通過の証しにならず、証しと一緒に送る。
    companion: bool = false,
    /// 名前がありふれているので、この証しがあるときだけ選ぶ。
    only_with: ?[]const u8 = null,
};

/// ここにない Cookie は決して外へ出さない(ログインや追跡のものを巻き込まない)。
const clearance_cookies = [_]ClearanceCookie{
    .{ .name = "cf_clearance" },
    .{ .name = "__cf_bm", .companion = true },
    .{ .name = "_abck" },
    .{ .name = "bm_sz" },
    .{ .name = "ak_bmsc" },
    .{ .name = "bm_sv" },
    .{ .name = "datadome" },
    .{ .name = "_px3" },
    .{ .name = "_pxvid" },
    .{ .name = "_pxhd" },
    .{ .name = "aws-waf-token" },
    // Amazon は、匿名の訪問の番号がないと、トークンがあっても断る。利用者に結び付く `session-token` と
    // `ubid-*` は要らないので、加えないこと。
    .{ .name = "session-id", .companion = true, .only_with = "aws-waf-token" },
    .{ .name = "session-id-time", .companion = true, .only_with = "aws-waf-token" },
    .{ .name = "reese84" },
    .{ .name = "incap_ses_", .match = .prefix },
    .{ .name = "visid_incap_", .match = .prefix },
    .{ .name = "_vc_rcs" },
};

fn clearanceCookie(name: []const u8) ?ClearanceCookie {
    for (clearance_cookies) |known| if (switch (known.match) {
        .exact => std.mem.eql(u8, name, known.name),
        .prefix => std.mem.startsWith(u8, name, known.name),
    }) return known;
    return null;
}

/// `clearance_cookies` にあり、`host` のどのページにも送られる Cookie。
const UsableCookie = struct {
    known: ClearanceCookie,
    name: []const u8,
    value: []const u8,
    /// 期限がなければ null。
    ttl_secs: ?i64,

    fn from(cookie: Value, host: []const u8, now_sec: i64) ?UsableCookie {
        const name = stringAt(cookie, "name") orelse return null;
        const known = clearanceCookie(name) orelse return null;
        const value = stringAt(cookie, "value") orelse return null;
        const domain = stringAt(cookie, "domain") orelse return null;
        if (value.len == 0 or !std.mem.eql(u8, stringAt(cookie, "path") orelse "", "/")) return null;
        for (value) |c| if (c < ' ' or c == ';' or c >= 0x7f) return null;
        const sent = if (std.mem.cutPrefix(u8, domain, ".")) |parent| isWithin(host, parent) else std.ascii.eqlIgnoreCase(host, domain);
        if (!sent) return null;
        // ほかのサイトに埋め込まれたときの Cookie は、このサイトを直接開くときには送られない。
        const partition = fieldOf(cookie, "partitionKey");
        if (partition != .null) {
            const site = stringAt(partition, "topLevelSite") orelse return null;
            const top = hostOf(site) orelse return null;
            if (!std.ascii.startsWithIgnoreCase(site, "https://") or !isWithin(host, top)) return null;
        }
        const expires: i64 = switch (fieldOf(cookie, "expires")) {
            .integer => |i| i,
            .float => |f| std.math.lossyCast(i64, f),
            else => -1,
        };
        if (expires > 0 and expires <= now_sec) return null;
        return .{ .known = known, .name = name, .value = value, .ttl_secs = if (expires > 0) expires - now_sec else null };
    }
};

/// `Storage.getCookies` の返事から、`page_url` のホスト全体に送る証しだけを組み立てる。
fn clearanceFrom(arena: Allocator, reply: Value, page_url: []const u8, user_agent: []const u8, now_sec: i64) Allocator.Error!?Clearance {
    if (!std.ascii.startsWithIgnoreCase(page_url, "https://")) return null;
    const host = hostOf(page_url) orelse return null;
    const cookies = switch (fieldOf(reply, "cookies")) {
        .array => |a| a.items,
        else => return null,
    };
    var usable: std.ArrayList(UsableCookie) = .empty;
    for (cookies) |cookie| if (UsableCookie.from(cookie, host, now_sec)) |found| try usable.append(arena, found);

    // 期限のない Cookie に与える長さ。
    var ttl: i64 = 30 * 60;
    var proven = false;
    var header: std.ArrayList(u8) = .empty;
    each: for (usable.items) |cookie| {
        if (cookie.known.only_with) |proof| {
            for (usable.items) |other| {
                if (std.mem.eql(u8, other.name, proof)) break;
            } else continue :each;
        }
        if (cookie.ttl_secs) |left| ttl = @min(ttl, left);
        proven = proven or !cookie.known.companion;
        try header.print(arena, "{s}{s}={s}", .{ if (header.items.len == 0) "" else "; ", cookie.name, cookie.value });
    }
    if (!proven) return null;
    return .{ .cookie_header = header.items, .user_agent = try arena.dupe(u8, user_agent), .ttl_secs = ttl };
}

// CDP

/// CDP の 1 通。応答なら `id`、イベントなら `method` がある。
const Message = struct {
    id: ?u64 = null,
    method: ?[]const u8 = null,
    sessionId: ?[]const u8 = null,
    params: Value = .null,
    result: Value = .null,
    @"error": ?struct { code: i64 = 0, message: []const u8 = "" } = null,

    /// 文字列は `text` を指すことがある。
    fn parse(arena: Allocator, text: []const u8) (error{BrowserGone} || Allocator.Error)!Message {
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        return std.json.parseFromSliceLeaky(Message, arena, text, options) catch |first| {
            if (first == error.OutOfMemory) return error.OutOfMemory;
            return std.json.parseFromSliceLeaky(Message, arena, try pairedSurrogates(arena, text), options) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.BrowserGone,
            };
        };
    }

    /// 対になっていないサロゲートの `\uXXXX` を U+FFFD に替える。`std.json` は 1 つでもあると全体を断る。
    /// Cloudflare の検査が送る本文(`postData`)に入っていて、そのまま断ると、生きている Chrome を捨ててしまう。
    fn pairedSurrogates(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
        const out = try arena.dupe(u8, text);
        var i: usize = 0;
        while (std.mem.findScalarPos(u8, out, i, '\\')) |at| {
            const code = escapedUnit(out[at..]) orelse {
                i = at + 2;
                continue;
            };
            i = at + 6;
            if (!std.unicode.isSurrogateCodepoint(code)) continue;
            const next = escapedUnit(out[i..]) orelse 0;
            if (std.unicode.utf16IsHighSurrogate(code) and std.unicode.utf16IsLowSurrogate(next)) i += 6 else out[at + 2 ..][0..4].* = "fffd".*;
        }
        return out;
    }

    /// `text` の先頭が `\uXXXX` なら、その値。
    fn escapedUnit(text: []const u8) ?u16 {
        if (text.len < 6 or text[0] != '\\' or text[1] != 'u') return null;
        return std.fmt.parseInt(u16, text[2..6], 16) catch null;
    }
};

fn encodeCommand(gpa: Allocator, id: u64, session: ?[]const u8, method: []const u8, params: anytype) Allocator.Error![]u8 {
    // 空のタプルは `[]` と書かれてしまうので、引数がなければ `params` ごと省く。
    const no_params = @typeInfo(@TypeOf(params)).@"struct".field_names.len == 0;
    return std.json.Stringify.valueAlloc(gpa, .{
        .id = id,
        .sessionId = session,
        .method = method,
        .params = if (no_params) @as(?struct {}, null) else params,
    }, .{ .emit_null_optional_fields = false });
}

fn fieldOf(value: Value, name: []const u8) Value {
    return switch (value) {
        .object => |o| o.get(name) orelse .null,
        else => .null,
    };
}

fn stringAt(value: Value, name: []const u8) ?[]const u8 {
    return switch (fieldOf(value, name)) {
        .string => |s| s,
        else => null,
    };
}

fn isTrue(value: Value, name: []const u8) bool {
    const field = fieldOf(value, name);
    return field == .bool and field.bool;
}

fn asU32(value: Value) ?u32 {
    return switch (value) {
        .integer => |i| std.math.cast(u32, i),
        .float => |f| if (f >= 0 and f <= std.math.maxInt(u32)) @trunc(f) else null,
        else => null,
    };
}

/// Chrome への 1 本の接続と、その上で開く 1 ページ。
const Session = struct {
    gpa: Allocator,
    io: Io,
    client: ws.Client,
    /// 受信した 1 通の置き場。次の受信で消える。
    message_arena: std.heap.ArenaAllocator,
    /// 接続の間ずっと使う ID と、`FetchResult` に渡す値。
    result_arena: std.heap.ArenaAllocator,
    next_id: u64 = 1,
    deadline: i64,

    filter: ResourceFilter = .off,
    proxy: ?*const ssrf_proxy.Proxy = null,
    /// 上書きしないなら null。
    user_agent: ?[]const u8 = null,
    /// ページのセッションとメインフレーム(ページの targetId と同じ値)。
    page: []const u8 = "",
    main_frame: []const u8 = "",
    crashed: bool = false,
    /// いまの文書で通信が一度止まったか。
    network_idle: bool = false,
    /// メインフレームの文書が入れ替わるたびに増える。
    documents: u32 = 0,
    /// 最後に文書が入れ替わったか、iframe か worker が起動した時刻。
    activity_at: i64 = 0,
    /// いまの文書を読むための分離ワールド。文書と一緒に消える。
    world: ?i64 = null,
    timers: enum { real, running_ahead, stopped } = .real,
    /// `bulk_write_script` を入れるか。入れるのは 1 回の取得で 1 度だけ。
    bulk_guard: enum { off, ready, placed } = .off,
    extra_headers: []const Pair = &.{},
    /// 最初に開いた文書の URL。`extra_headers` はこれと同じ origin だけに送る。
    first_url: ?[]const u8 = null,

    /// 始まりを見た `fetch` と `XMLHttpRequest` のうち、応答がまだのもの。数えていなければ null。
    /// 途中で取り消されたものは残り続けるが、`networkIdle` を待つだけで済む。
    pending_apis: ?u32 = null,
    observes: bool = false,
    observed: [max_observed]Observation = undefined,
    observed_len: usize = 0,

    /// 文字列は `result_arena` が持つ。
    const Observation = struct {
        /// `Fetch.getResponseBody` の番号。返事が来たら null。
        command: ?u64,
        request_id: []const u8,
        api: ObservedApi,
    };

    fn connect(b: *const Browser, gpa: Allocator, deadline: i64) FetchError!Session {
        return .{
            .gpa = gpa,
            .io = b.io,
            .client = ws.Client.connect(gpa, b.io, b.port, b.ws_path, timeoutAt(deadline)) catch |err| return wsError(err),
            .message_arena = .init(gpa),
            .result_arena = .init(gpa),
            .deadline = deadline,
        };
    }

    fn deinit(s: *Session) void {
        s.client.close();
        s.client.deinit();
        s.message_arena.deinit();
        s.result_arena.deinit();
        s.* = undefined;
    }

    fn wsError(err: ws.Client.ConnectError) FetchError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.Timeout => error.Timeout,
            error.MessageTooBig => error.PageTooBig,
            error.ConnectionClosed, error.InvalidFrame, error.HandshakeRejected, error.ConnectFailed => error.BrowserGone,
        };
    }

    /// 応答を待たずに送る。
    fn post(s: *Session, session: ?[]const u8, method: []const u8, params: anytype) FetchError!u64 {
        const id = s.next_id;
        s.next_id += 1;
        const text = try encodeCommand(s.gpa, id, session, method, params);
        defer s.gpa.free(text);
        s.client.sendText(text) catch |err| return wsError(err);
        return id;
    }

    /// 送って応答を待つ。返り値は次の受信まで有効。
    fn call(s: *Session, session: ?[]const u8, method: []const u8, params: anytype) FetchError!Value {
        const id = try s.post(session, method, params);
        while (true) {
            const message = try s.receive(s.deadline);
            if (message.id != id) continue;
            if (message.@"error") |e| {
                std.log.debug("CDP {s}: {d} {s}", .{ method, e.code, e.message });
                return error.CommandRejected;
            }
            return message.result;
        }
    }

    /// `until` まで、届くイベントを処理しながら待つ。
    fn pump(s: *Session, until: i64) FetchError!void {
        while (true) _ = s.receive(until) catch |err| return if (err == error.Timeout) {} else err;
    }

    fn receive(s: *Session, until: i64) FetchError!Message {
        const text = s.client.receive(timeoutAt(until)) catch |err| return wsError(err);
        _ = s.message_arena.reset(.{ .retain_with_limit = 256 * 1024 });
        const message: Message = try .parse(s.message_arena.allocator(), text);
        if (message.id) |id| try s.onBody(id, message.result);
        if (message.method) |method| try s.onEvent(method, message.sessionId orelse return message, message.params);
        if (s.crashed) return error.PageCrashed;
        return message;
    }

    const Event = enum {
        @"Fetch.requestPaused",
        @"Page.lifecycleEvent",
        @"Page.javascriptDialogOpening",
        @"Target.attachedToTarget",
        @"Inspector.targetCrashed",
        @"Emulation.virtualTimeBudgetExpired",
    };

    /// `Fetch.getResponseBody` の返事なら、本文を写し、止めておいた応答をページへ渡す。
    fn onBody(s: *Session, id: u64, reply: Value) FetchError!void {
        const found = for (s.observed[0..s.observed_len]) |*o| {
            if (o.command == id) break o;
        } else return;
        // 読めなかった応答も、ページには必ず渡す。
        try s.passResponse(s.page, found.request_id);
        if (try decodeBody(s.result_arena.allocator(), reply)) |body| {
            found.command = null;
            found.api.body = body;
        } else {
            // 使えない応答に枠を占めさせない。
            s.observed_len -= 1;
            found.* = s.observed[s.observed_len];
        }
    }

    /// 大きさか文字コードが合わなければ null。
    fn decodeBody(arena: Allocator, reply: Value) Allocator.Error!?[]const u8 {
        const text = stringAt(reply, "body") orelse return null;
        const encoded = isTrue(reply, "base64Encoded");
        const decoder = std.base64.standard.Decoder;
        const size = if (encoded) decoder.calcSizeForSlice(text) catch return null else text.len;
        if (size < observed_size.min or size > observed_size.max) return null;
        const body = try arena.alloc(u8, size);
        if (encoded) decoder.decode(body, text) catch return null else @memcpy(body, text);
        return if (std.unicode.utf8ValidateSlice(body)) body else null;
    }

    fn passResponse(s: *Session, session: []const u8, request_id: []const u8) FetchError!void {
        _ = try s.post(session, "Fetch.continueRequest", .{ .requestId = request_id });
        s.pending_apis = (s.pending_apis orelse return) -| 1;
    }

    /// 応答で止まった要求。写すなら、本文が届くまで止めておく。
    fn onResponse(s: *Session, session: []const u8, request_id: []const u8, params: Value) FetchError!void {
        // 検査ページやふつうのページの組み込み関数は書き換えない。
        if (s.bulk_guard == .ready and mayCarryBulk(params)) {
            s.bulk_guard = .placed;
            _ = try s.post(s.page, "Runtime.evaluate", .{ .expression = bulk_write_script });
        }
        const content_type = if (s.observes and s.observed_len < max_observed) observableType(params) else null;
        if (content_type == null) return s.passResponse(session, request_id);
        const id = try s.keep(request_id);
        const api: ObservedApi = .{ .url = try s.keep(stringAt(fieldOf(params, "request"), "url")), .content_type = try s.keep(content_type), .body = "" };
        const command = try s.post(session, "Fetch.getResponseBody", .{ .requestId = id });
        s.observed[s.observed_len] = .{ .command = command, .request_id = id, .api = api };
        s.observed_len += 1;
    }

    fn traffic(s: *const Session) ContentWait.Traffic {
        if (s.network_idle) return .idle;
        return if (s.pending_apis == 0) .no_api else .busy;
    }

    fn onEvent(s: *Session, method: []const u8, session: []const u8, params: Value) FetchError!void {
        const event = std.meta.stringToEnum(Event, method) orelse return;
        switch (event) {
            .@"Fetch.requestPaused" => {
                const id = stringAt(params, "requestId") orelse return;
                if (fieldOf(params, "responseStatusCode") != .null or fieldOf(params, "responseErrorReason") != .null) return s.onResponse(session, id, params);
                const request = fieldOf(params, "request");
                const url = stringAt(request, "url") orelse "";
                const kind = stringAt(params, "resourceType") orelse "";
                const is_page = std.mem.eql(u8, kind, "Document") and std.mem.eql(u8, stringAt(params, "frameId") orelse "", s.main_frame);
                const handling = if (s.filter == .smart and !is_page) handlingOf(kind, url) else .pass;
                if (handling == .pass and std.mem.eql(u8, session, s.page) and (std.mem.eql(u8, kind, "XHR") or std.mem.eql(u8, kind, "Fetch"))) {
                    if (s.pending_apis) |*pending| pending.* += 1;
                }
                switch (handling) {
                    .pass => _ = try s.post(session, "Fetch.continueRequest", .{ .requestId = id, .headers = try s.headersFor(session, request, url) }),
                    .refuse => _ = try s.post(session, "Fetch.failRequest", .{ .requestId = id, .errorReason = "BlockedByClient" }),
                    .blank => _ = try s.post(session, "Fetch.fulfillRequest", .{
                        .requestId = id,
                        .responseCode = 200,
                        .responseHeaders = .{.{ .name = "Content-Type", .value = "image/gif" }},
                        .body = blank_image,
                    }),
                }
            },
            .@"Page.lifecycleEvent" => {
                if (!std.mem.eql(u8, stringAt(params, "frameId") orelse "", s.main_frame)) return;
                const name = stringAt(params, "name") orelse return;
                if (std.mem.eql(u8, name, "init")) {
                    s.documents += 1;
                    s.activity_at = nowMs(s.io);
                    s.world = null;
                    s.network_idle = false;
                } else if (std.mem.eql(u8, name, "networkIdle")) {
                    s.network_idle = true;
                }
            },
            // 開いたままのダイアログはページの実行を止める。
            .@"Page.javascriptDialogOpening" => _ = try s.post(session, "Page.handleJavaScriptDialog", .{ .accept = true }),
            .@"Target.attachedToTarget" => {
                const child = stringAt(params, "sessionId") orelse return;
                s.activity_at = nowMs(s.io);
                // 別プロセスの iframe。ページと同じ設定にしてから動かす。
                if (std.mem.eql(u8, stringAt(fieldOf(params, "targetInfo"), "type") orelse "", "iframe")) {
                    if (s.user_agent) |ua| _ = try s.post(child, "Emulation.setUserAgentOverride", userAgentParams(ua));
                    if (s.filter == .smart) _ = try s.post(child, "Fetch.enable", .{ .patterns = &filtered_requests });
                    _ = try s.post(child, "Target.setAutoAttach", auto_attach);
                }
                _ = try s.post(child, "Runtime.runIfWaitingForDebugger", .{});
            },
            .@"Inspector.targetCrashed" => s.crashed = s.crashed or std.mem.eql(u8, session, s.page),
            .@"Emulation.virtualTimeBudgetExpired" => s.timers = .stopped,
        }
    }

    /// 書き換えないなら null。ページのセッションでは、最初に止まるのが開く文書の要求である。
    ///
    /// `Network.setExtraHTTPHeaders` は、ページが読むほかのサイトにもリダイレクト先にも送る。
    /// ここでの書き換えは 1 回の要求だけに効き、リダイレクトのたびに選び直せる。
    fn headersFor(s: *Session, session: []const u8, request: Value, url: []const u8) FetchError!?[]const Pair {
        if (s.extra_headers.len == 0 or !std.mem.eql(u8, session, s.page)) return null;
        if (s.first_url == null) s.first_url = try s.keep(url);
        if (!sharesOrigin(s.first_url.?, url)) return null;
        const arena = s.message_arena.allocator();
        var merged: std.ArrayList(Pair) = .empty;
        switch (fieldOf(request, "headers")) {
            .object => |own| own: for (own.keys(), own.values()) |name, value| {
                if (value != .string) continue;
                for (s.extra_headers) |extra| if (std.ascii.eqlIgnoreCase(extra.name, name)) continue :own;
                try merged.append(arena, .{ .name = name, .value = value.string });
            },
            else => {},
        }
        try merged.appendSlice(arena, s.extra_headers);
        return merged.items;
    }

    /// コンテキストごと捨てるので、ほかの取得には残らない。
    fn setCookie(s: *Session, url: []const u8, cookie: Pair) FetchError!void {
        const reply = try s.call(s.page, "Network.setCookie", .{
            .name = cookie.name,
            .value = cookie.value,
            .url = url,
            .path = "/",
            .secure = std.ascii.startsWithIgnoreCase(url, "https://"),
        });
        if (!isTrue(reply, "success")) return error.InvalidHeader;
    }

    fn importCookies(s: *Session, context_id: []const u8, cookies: []const state.CdpCookie) FetchError!void {
        _ = s.call(null, "Storage.setCookies", .{ .cookies = cookies, .browserContextId = context_id }) catch |err| {
            return if (err == error.CommandRejected) error.InvalidHeader else err;
        };
    }

    /// 読めなければ失敗にする。空の一覧を返すと、保存済みのセッションが消えてしまう。
    fn exportCookies(s: *Session, arena: Allocator, context_id: []const u8) FetchError![]const state.Cookie {
        const reply = try s.call(null, "Storage.getCookies", .{ .browserContextId = context_id });
        const found = switch (fieldOf(reply, "cookies")) {
            .array => |a| a.items,
            else => return error.CommandRejected,
        };
        var cookies: std.ArrayList(state.Cookie) = .empty;
        for (found) |cookie| {
            // 分ける先を書き表せないので、戻せない。
            if (isTrue(cookie, "partitionKeyOpaque")) continue;
            const partition = fieldOf(cookie, "partitionKey");
            try cookies.append(arena, .{
                .name = try arena.dupe(u8, stringAt(cookie, "name") orelse return error.CommandRejected),
                .value = try arena.dupe(u8, stringAt(cookie, "value") orelse return error.CommandRejected),
                .domain = try arena.dupe(u8, stringAt(cookie, "domain") orelse return error.CommandRejected),
                .path = try arena.dupe(u8, stringAt(cookie, "path") orelse return error.CommandRejected),
                .expires = switch (fieldOf(cookie, "expires")) {
                    .integer => |at| if (at > 0) at else null,
                    .float => |at| if (at > 0 and at < std.math.maxInt(i53)) @trunc(at) else null,
                    else => null,
                },
                .http_only = isTrue(cookie, "httpOnly"),
                .secure = isTrue(cookie, "secure"),
                .same_site = std.meta.stringToEnum(state.SameSite, stringAt(cookie, "sameSite") orelse "") orelse .Lax,
                .partition_site = if (partition == .null) null else try arena.dupe(u8, stringAt(partition, "topLevelSite") orelse return error.CommandRejected),
                .cross_site_ancestor = isTrue(partition, "hasCrossSiteAncestor"),
            });
        }
        return cookies.items;
    }

    const auto_attach = .{ .autoAttach = true, .waitForDebuggerOnStart = true, .flatten = true };

    /// ブランド名を省くと、Chrome が自分の本当の値を入れる。`userAgentMetadata` ごと省くと
    /// `navigator.userAgentData` が空になり、User-Agent と食い違う。
    fn userAgentParams(user_agent: []const u8) struct {
        userAgent: []const u8,
        /// `--accept-lang` は起動フラグなので、ここで上書きすると消える。Brave はこの値に自前の
        /// `;q=0.9` を足すので、ここでは品質を書かない。
        acceptLanguage: []const u8 = accept_language_cdp,
        userAgentMetadata: struct {
            platform: []const u8 = "Linux",
            platformVersion: []const u8 = "",
            architecture: []const u8 = if (@import("builtin").cpu.arch.isX86()) "x86" else "arm",
            bitness: []const u8 = "64",
            model: []const u8 = "",
            mobile: bool = false,
        } = .{},
    } {
        return .{ .userAgent = user_agent };
    }

    /// `--window-size` と `--force-device-scale-factor` に合わせる。フラグだけでは、`screen` が実行環境の値になる。
    const device_metrics = .{
        .width = 1920,
        .height = 1080,
        .deviceScaleFactor = 1,
        .mobile = false,
        .screenWidth = 2560,
        .screenHeight = 1440,
        .screenOrientation = .{ .type = "landscapePrimary", .angle = 0 },
    };

    /// `proxy_port` があれば、このコンテキストだけ起動時のプロキシの代わりにそこへ通す。
    fn createContext(s: *Session, proxy_port: ?u16) FetchError![]const u8 {
        var buf: [32]u8 = undefined;
        const server = if (proxy_port) |port| std.mem.print(&buf, "http://127.0.0.1:{d}", .{port}) catch unreachable else null;
        const created = try s.call(null, "Target.createBrowserContext", .{
            .disposeOnDetach = true,
            .proxyServer = server,
            .proxyBypassList = @as(?[]const u8, if (server == null) null else "<-loopback>"),
        });
        return s.keep(stringAt(created, "browserContextId"));
    }

    fn openPage(s: *Session, context_id: []const u8) FetchError!void {
        _ = try s.call(null, "Browser.setDownloadBehavior", .{ .behavior = "deny", .browserContextId = context_id });
        const target = try s.call(null, "Target.createTarget", .{ .url = "about:blank", .browserContextId = context_id });
        s.main_frame = try s.keep(stringAt(target, "targetId"));
        const attached = try s.call(null, "Target.attachToTarget", .{ .targetId = s.main_frame, .flatten = true });
        s.page = try s.keep(stringAt(attached, "sessionId"));

        _ = try s.call(s.page, "Page.enable", .{});
        _ = try s.call(s.page, "Page.setLifecycleEventsEnabled", .{ .enabled = true });
        _ = try s.call(s.page, "Inspector.enable", .{});
        _ = try s.call(s.page, "Emulation.setDeviceMetricsOverride", device_metrics);
        if (s.user_agent) |ua| _ = try s.call(s.page, "Emulation.setUserAgentOverride", userAgentParams(ua));
        _ = try s.call(s.page, "Target.setAutoAttach", auto_attach);
        const patterns: []const FetchPattern = if (s.extra_headers.len > 0) &all_requests else if (s.filter == .smart) &page_requests else return;
        _ = try s.call(s.page, "Fetch.enable", .{ .patterns = patterns });
        s.pending_apis = 0;
    }

    fn keep(s: *Session, id: ?[]const u8) FetchError![]const u8 {
        return s.result_arena.allocator().dupe(u8, id orelse return error.BrowserGone);
    }

    fn navigate(s: *Session, url: []const u8) FetchError!void {
        const result = try s.call(s.page, "Page.navigate", .{ .url = url });
        if (stringAt(result, "errorText")) |text| return s.navigationFailure(navigationError(text));
    }

    /// プロキシが断った理由は Chrome のエラーに残らないので、開けなかった URL をプロキシに照会する。
    fn navigationFailure(s: *Session, err: FetchError) FetchError {
        const proxy = s.proxy orelse return err;
        const tree = s.call(s.page, "Page.getFrameTree", .{}) catch return err;
        const url = stringAt(fieldOf(fieldOf(tree, "frameTree"), "frame"), "unreachableUrl") orelse return err;
        const host = hostOf(url) orelse return err;
        return if (proxy.wasRefused(host)) error.BlockedAddress else err;
    }

    /// ページのスクリプトから見えない分離ワールドで計算する。ページが書き換えた組み込み関数にも
    /// 影響されない。ワールドに名前を付けると、それ自体が照合の手がかりになるので付けない。
    fn evaluate(s: *Session, expression: []const u8) FetchError!Value {
        // 文書が入れ替わった知らせより先に命令が断られることがある。次は作り直す。
        errdefer s.world = null;
        const world = s.world orelse created: {
            const reply = try s.call(s.page, "Page.createIsolatedWorld", .{ .frameId = s.main_frame });
            const id = switch (fieldOf(reply, "executionContextId")) {
                .integer => |i| i,
                else => return error.CommandRejected,
            };
            s.world = id;
            break :created id;
        };
        const reply = try s.call(s.page, "Runtime.evaluate", .{ .expression = expression, .returnByValue = true, .contextId = world });
        if (fieldOf(reply, "exceptionDetails") != .null) return error.CommandRejected;
        return fieldOf(fieldOf(reply, "result"), "value");
    }

    /// ページの時計を進め、先の予定(`setTimeout`)をすぐに実行させる。通信の間は進まない。
    /// 進め終わると時計は止まる。別の BrowserContext のページには影響しない。
    fn runTimersAhead(s: *Session) FetchError!void {
        s.timers = .running_ahead;
        _ = try s.call(s.page, "Emulation.setVirtualTimePolicy", .{
            .policy = "pauseIfNetworkFetchesPending",
            .budget = 15_000,
            .maxVirtualTimeTaskStarvationCount = 1_000,
        });
    }

    /// 枠しか描かずに静止したページの、遅れて描く予定を先に済ませる。検査ページには使わない。
    fn hurry(s: *Session, limit: i64) FetchError!void {
        const scripts = asU32(try s.evaluate("document.scripts.length")) orelse 0;
        if (scripts == 0) return;
        try s.runTimersAhead();
        const until = @min(limit, nowMs(s.io) + 4_000);
        while (s.timers == .running_ahead) _ = s.receive(until) catch |err| return if (err == error.Timeout) {} else err;
    }

    /// 要素が現れるまで待つ。文書が入れ替わっても待ち続ける。
    /// 検査ページのまま `limit` になったら、その文書を返す。次の受信まで有効。
    fn waitForSelector(s: *Session, selector: []const u8, limit: i64) FetchError!?Document {
        const expression = try selectorScript(s.gpa, selector);
        defer s.gpa.free(expression);
        const deadline = s.deadline;
        defer s.deadline = deadline;
        s.deadline = limit;
        while (nowMs(s.io) < limit) {
            if (s.evaluate(expression)) |found| switch (found) {
                .bool => |is_there| if (is_there) return null,
                else => return error.InvalidSelector,
            } else |err| switch (err) {
                // 遷移の途中では実行環境が消えている。
                error.CommandRejected => {},
                error.Timeout => break,
                else => return err,
            }
            try s.pump(@min(limit, nowMs(s.io) + 50));
        }
        s.deadline = deadline;
        const document = s.readDocument() catch |err| switch (err) {
            error.CommandRejected, error.Timeout => return error.SelectorNotFound,
            else => return err,
        };
        return if (challengeIn(document).blocked()) document else error.SelectorNotFound;
    }

    /// セレクタは JSON の文字列として埋め込むので、式としては読まれない。
    fn selectorScript(gpa: Allocator, selector: []const u8) (error{InvalidSelector} || Allocator.Error)![]u8 {
        // UTF-8 でないと、文字列でなく数の配列として書かれる。
        if (!std.unicode.utf8ValidateSlice(selector)) return error.InvalidSelector;
        const literal = try std.json.Stringify.valueAlloc(gpa, selector, .{});
        defer gpa.free(literal);
        return std.mem.concat(gpa, u8, &.{ "(() => { try { return document.querySelector(", literal, ") !== null; } catch { return 'invalid'; } })()" });
    }

    /// 本文が落ち着くか、検査ページを通過するまで待つ。`limit` で必ず戻る。
    /// 判定のために読んだ文書があれば返す。次の受信まで有効。
    fn settle(s: *Session, limit: i64, content_wait_max_ms: u32, by_hand: bool) FetchError!?Document {
        const deadline = s.deadline;
        s.deadline = limit;
        defer s.deadline = deadline;

        var document = s.documents;
        var wait: ContentWait = .{ .max_ms = content_wait_max_ms, .started = nowMs(s.io) };
        var challenged_at: ?i64 = null;
        var hurried = false;
        var peeked = false;
        while (true) {
            const now = nowMs(s.io);
            if (now >= limit) return null;
            if (document != s.documents) {
                document = s.documents;
                wait = .{ .max_ms = content_wait_max_ms, .started = now };
                peeked = false;
                // 止まった時計のままでは、次の文書が描き終わらない。
                if (s.timers == .stopped) try s.runTimersAhead();
            }
            var pause = wait.sampleGap(now);
            if (s.settled(&wait)) |finished| {
                if (!finished and !peeked) if (wait.initial_text) |text| {
                    peeked = true;
                    if (text < max_challenge_text) if (s.readDocument()) |found| {
                        const verdict = challengeIn(found);
                        if (!by_hand and verdict.blocked() and verdict.challenge == .unsolvable) return found;
                    } else |err| switch (err) {
                        error.CommandRejected => {},
                        error.Timeout => return null,
                        else => return err,
                    };
                };
                if (finished) {
                    if (s.bulk_guard == .placed) {
                        s.bulk_guard = .off;
                        const lost = s.reopenIfBulkLost(limit) catch |err| switch (err) {
                            error.CommandRejected => false,
                            error.Timeout => return null,
                            else => return err,
                        };
                        if (lost) continue;
                    }
                    const found = s.readDocument() catch |err| switch (err) {
                        error.CommandRejected, error.Timeout => return null,
                        else => return err,
                    };
                    const verdict = challengeIn(found);
                    if (by_hand and (verdict.blocked() or found.status >= 400 or hasWidget(found.html))) {
                        try s.pump(@min(limit, now + 400));
                        continue;
                    }
                    if (!verdict.blocked()) {
                        if (hurried or !wait.isBare()) return found;
                        // 時計を進めると、部品の通信と食い違って通らなくなる。
                        if (hasWidget(found.html)) {
                            if (now - wait.started >= widget_budget_ms) return found;
                            try s.pump(@min(limit, now + 400));
                            continue;
                        }
                        hurried = true;
                        s.hurry(limit) catch |err| switch (err) {
                            error.CommandRejected => {},
                            error.Timeout => return null,
                            else => return err,
                        };
                        continue;
                    }
                    const since = challenged_at orelse now;
                    challenged_at = since;
                    if (now - since >= challengeBudgetMs(verdict)) return found;
                    if (hasStalled(verdict, now, @max(s.activity_at, wait.changed_at))) return found;
                    pause = 400;
                }
            } else |err| switch (err) {
                // 遷移の途中では実行環境が消えている。次の文書で読み直す。
                error.CommandRejected => {},
                error.Timeout => return null,
                else => return err,
            }
            // 大きなページの計測で Chrome を占有しない。返事の遅れはページ自身の処理を待った時間の
            // ことが多いので、長くは休まない。
            pause = @max(pause, @min(2 * (nowMs(s.io) - now), 250));
            try s.pump(@min(limit, nowMs(s.io) + pause));
        }
    }

    /// 書き込みをやめさせたせいで本文が出ていなければ、`bulk_write_script` なしで開き直し、次の文書を待つ。
    fn reopenIfBulkLost(s: *Session, limit: i64) FetchError!bool {
        const reply = try s.call(s.page, "Runtime.evaluate", .{ .expression = bulk_lost_script, .returnByValue = true });
        if (!isTrue(fieldOf(reply, "result"), "value")) return false;
        const document = s.documents;
        _ = try s.call(s.page, "Page.reload", .{});
        while (s.documents == document) _ = try s.receive(limit);
        return true;
    }

    fn settled(s: *Session, wait: *ContentWait) FetchError!bool {
        const snap = Snapshot.parse(try s.evaluate(Snapshot.script)) orelse return error.CommandRejected;
        const now = nowMs(s.io);
        if (wait.expired(now)) return true;
        if (!wait.isQuiet(now, snap)) return false;
        const visible = asU32(try s.evaluate(Snapshot.visible_script)) orelse return error.CommandRejected;
        return wait.isDone(now, visible, s.traffic());
    }

    const Document = struct { html: []const u8, url: []const u8, content_type: []const u8, status: u16 };

    const document_script =
        \\(() => {
        \\  const nav = performance.getEntriesByType('navigation')[0];
        \\  const root = document.documentElement;
        \\  return [root ? root.outerHTML.toWellFormed() : '', window.location.href, document.contentType, (nav && nav.responseStatus) || 0];
        \\})()
    ;

    /// 返り値は次の受信まで有効。
    fn readDocument(s: *Session) FetchError!Document {
        const items = switch (try s.evaluate(document_script)) {
            .array => |a| a.items,
            else => return error.CommandRejected,
        };
        if (items.len != 4 or items[0] != .string or items[1] != .string or items[2] != .string) return error.CommandRejected;
        // 遷移先を開けなかったときに Chrome が出す自前のページ。
        if (std.mem.startsWith(u8, items[1].string, "chrome-error:")) return s.navigationFailure(error.NavigationFailed);
        return .{
            .html = items[0].string,
            .url = items[1].string,
            .content_type = items[2].string,
            .status = std.math.cast(u16, asU32(items[3]) orelse 0) orelse 0,
        };
    }

    fn challengeIn(document: Document) waf.Verdict {
        return waf.detect(.{
            .status = document.status,
            .final_url = document.url,
            .content_type = document.content_type,
            .headers_raw = "",
            .body = document.html,
            .elapsed_ms = 0,
        });
    }

    /// `settled` は `settle` が返した文書。なければここで読む。
    fn extract(s: *Session, settled_document: ?Document, started: i64) FetchError!FetchResult {
        const document = settled_document orelse while (true) {
            break s.readDocument() catch |err| {
                if (err != error.CommandRejected) return err;
                try s.pump(@min(s.deadline, nowMs(s.io) + 80));
                if (nowMs(s.io) >= s.deadline) return error.Timeout;
                continue;
            };
        };
        const arena = s.result_arena.allocator();
        const html = try arena.dupe(u8, document.html);
        const final_url = try arena.dupe(u8, document.url);
        const content_type = try arena.dupe(u8, document.content_type);
        const verdict = challengeIn(document);
        var apis: std.ArrayList(ObservedApi) = .empty;
        for (s.observed[0..s.observed_len]) |o| if (o.api.body.len > 0) try apis.append(arena, o.api);
        const result: FetchResult = .{
            .arena = s.result_arena,
            .html = html,
            .final_url = final_url,
            .content_type = content_type,
            .status = document.status,
            .elapsed_ms = @intCast(nowMs(s.io) - started),
            .waf_vendor = verdict.vendor,
            .observed_apis = apis.items,
        };
        s.observed_len = 0;
        // 持ち主が結果へ移った。後始末の間に届くイベントから触らせない。
        s.result_arena = .init(s.gpa);
        return result;
    }

    /// コンテキストを捨てる前に呼ぶ。読めなくても本文は取れているので、失敗にはしない。
    fn readClearance(s: *Session, arena: Allocator, context_id: []const u8, page_url: []const u8, user_agent: []const u8) Allocator.Error!?Clearance {
        // 平文のページの証しは使わない。
        if (!std.ascii.startsWithIgnoreCase(page_url, "https://")) return null;
        const deadline = s.deadline;
        defer s.deadline = deadline;
        s.deadline = @min(deadline, nowMs(s.io) + 1_000);
        const reply = s.call(null, "Storage.getCookies", .{ .browserContextId = context_id }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return clearanceFrom(arena, reply, page_url, user_agent, Io.Timestamp.now(s.io, .real).toSeconds());
    }
};

// テスト。実 Chrome も実サイトも使わない。

const testing = std.testing;

test {
    _ = headers;
    _ = ssrf_proxy;
}

fn snapshotOf(ready: @FieldType(Snapshot, "ready"), text: u32, length: u32) Snapshot {
    return .{ .ready = ready, .text = text, .length = length, .nodes = 10, .resources = 1 };
}

/// `Session.settled` と同じ順で 1 回分を進める。見えている文字数は `snap.text` と同じとする。
fn pollOnce(wait: *ContentWait, now: i64, snap: Snapshot, network_idle: bool) bool {
    return wait.expired(now) or (wait.isQuiet(now, snap) and wait.isDone(now, snap.text, if (network_idle) .idle else .busy));
}

test "本文が増える間は待ち、止まったらすぐ抜ける" {
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    var now: i64 = 0;
    var length: u32 = 1_000;
    while (now < 10_000) : (now += 100) {
        try testing.expect(!pollOnce(&wait, now, snapshotOf(.complete, 1024, length), true));
        length += 100;
    }
    const last = snapshotOf(.complete, 1024, length);
    try testing.expect(!pollOnce(&wait, now, last, true));
    try testing.expect(!pollOnce(&wait, now + 200, last, true));
    try testing.expect(pollOnce(&wait, now + 300, last, true));
}

test "増え続ける本文でも上限で抜ける" {
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 500 };
    try testing.expect(!pollOnce(&wait, 18_400, snapshotOf(.complete, 1024, 5_000), false));
    try testing.expect(pollOnce(&wait, 18_500, snapshotOf(.complete, 1024, 9_000), false));
}

test "上半分が十分な量でも、通信が残っていれば続きを待つ" {
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    const top = snapshotOf(.complete, 1024, 8_000);
    try testing.expect(!pollOnce(&wait, 0, top, false));
    try testing.expect(!pollOnce(&wait, 700, top, false));
    // 下半分が届く。
    const whole = snapshotOf(.complete, 1024, 33_000);
    try testing.expect(!pollOnce(&wait, 750, whole, false));
    try testing.expect(pollOnce(&wait, 1_050, whole, true));
    // 通信が止まらないページも、本文が静止すれば抜ける。
    var noisy: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    try testing.expect(!pollOnce(&noisy, 0, top, false));
    try testing.expect(!pollOnce(&noisy, 2_400, top, false));
    try testing.expect(pollOnce(&noisy, 2_500, top, false));
}

test "読み込みの途中で 1 秒静止しても、load の後に届く続きを待つ" {
    // 2026-12-26 の Reddit の一覧。891 ms の静止で確定し、本文の 79% を落とした。
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    const top = snapshotOf(.interactive, 1024, 26_750);
    try testing.expect(!pollOnce(&wait, 98, top, false));
    try testing.expect(!pollOnce(&wait, 989, top, false));
    try testing.expect(!pollOnce(&wait, 1_231, snapshotOf(.complete, 1024, 26_750), false));
    const whole = snapshotOf(.complete, 1024, 71_202);
    try testing.expect(!pollOnce(&wait, 1_584, whole, false));
    try testing.expect(pollOnce(&wait, 2_415, whole, true));
}

test "スクリプトが描いた十分な本文は、通信の静止を待たずに 2 回続けて同じなら抜ける" {
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    try testing.expect(!pollOnce(&wait, 0, snapshotOf(.interactive, 0, 0), false));
    try testing.expect(!pollOnce(&wait, 80, snapshotOf(.complete, 1024, 9_000), false));
    // まだ描いている。
    const drawn = snapshotOf(.complete, 1024, 21_000);
    try testing.expect(!pollOnce(&wait, 160, drawn, false));
    try testing.expect(!pollOnce(&wait, 240, drawn, false));
    try testing.expect(pollOnce(&wait, 320, drawn, false));
    try testing.expect(!wait.isBare());
}

test "最初の計測より早く描き終わったページも、HTML に収まらない量の本文があれば早く抜ける" {
    const done = struct {
        fn at(drawn: u32, ready: @FieldType(Snapshot, "ready"), traffic: ContentWait.Traffic) ?i64 {
            var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
            var snap = snapshotOf(ready, 1024, 21_000);
            snap.drawn = drawn;
            var now: i64 = 0;
            while (now <= 3_000) : (now += 40) if (wait.isQuiet(now, snap) and wait.isDone(now, 1024, traffic)) return now;
            return null;
        }
    }.at;
    try testing.expectEqual(120, done(20_000, .complete, .no_api));
    try testing.expectEqual(120, done(20_000, .complete, .idle));
    // 続きの通信が残っている。
    try testing.expectEqual(2_520, done(20_000, .complete, .busy));
    try testing.expectEqual(2_520, done(20_000, .interactive, .no_api));
    // 初めから本文のあるページは、通信がなくても、タイマーの後で続きを読むことがある。
    try testing.expectEqual(800, done(0, .complete, .no_api));
    try testing.expectEqual(320, done(0, .complete, .idle));
}

test "枠だけの画面は 900 ms 静止しても抜けない" {
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    const shell = snapshotOf(.complete, 5, 5);
    for ([_]i64{ 0, 900, 1_200, 2_400 }) |now| try testing.expect(!pollOnce(&wait, now, shell, true));
    // ここでデータが届く。
    try testing.expect(!pollOnce(&wait, 2_450, snapshotOf(.complete, 800, 900), true));
    try testing.expect(pollOnce(&wait, 2_750, snapshotOf(.complete, 800, 900), true));
}

test "通信が残る短いページは、静止より長く待つ" {
    const short = snapshotOf(.complete, 250, 300);
    var busy: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    try testing.expect(!pollOnce(&busy, 0, short, false));
    try testing.expect(!pollOnce(&busy, 3_900, short, false));
    try testing.expect(pollOnce(&busy, 4_000, short, false));
    var idle: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    try testing.expect(!pollOnce(&idle, 0, short, true));
    try testing.expect(pollOnce(&idle, 900, short, true));
}

test "読み終えた HTML にスクリプトが本文を描いたら、短い本文でも早く抜ける" {
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    try testing.expect(!pollOnce(&wait, 0, snapshotOf(.loading, 0, 0), false));
    try testing.expect(!pollOnce(&wait, 100, snapshotOf(.interactive, 49, 60), false));
    const rendered = snapshotOf(.complete, 313, 400);
    try testing.expect(!pollOnce(&wait, 500, rendered, false));
    try testing.expect(!pollOnce(&wait, 1_200, rendered, false));
    try testing.expect(pollOnce(&wait, 1_300, rendered, false));
}

test "読み込み前の文書では抜けず、時計のような小さな揺れでは待ち直さない" {
    var loading: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    try testing.expect(!pollOnce(&loading, 0, snapshotOf(.loading, 1024, 5_000), false));
    try testing.expect(!pollOnce(&loading, 5_000, snapshotOf(.loading, 1024, 5_000), false));
    var ticking: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    try testing.expect(!pollOnce(&ticking, 0, snapshotOf(.complete, 1024, 5_000), true));
    try testing.expect(!pollOnce(&ticking, 150, snapshotOf(.complete, 1024, 5_001), true));
    try testing.expect(pollOnce(&ticking, 300, snapshotOf(.complete, 1024, 4_999), true));
}

test "文書に隠れている文字は本文に数えず、現れたら静止を待ち直す" {
    var wait: ContentWait = .{ .max_ms = 18_000, .started = 0 };
    const hidden = snapshotOf(.complete, 1024, 9_000);
    try testing.expect(!wait.isQuiet(0, hidden));
    try testing.expect(wait.isQuiet(1_000, hidden));
    try testing.expect(!wait.isDone(1_000, 0, .idle));
    try testing.expect(wait.isQuiet(2_000, hidden));
    try testing.expect(!wait.isDone(2_000, 1024, .idle));
    try testing.expect(!wait.isQuiet(2_100, hidden));
    try testing.expect(wait.isQuiet(2_300, hidden) and wait.isDone(2_300, 1024, .idle));
}

test "画像・動画・フォント・広告だけを止め、WAF の検査に要るものは通す" {
    for ([_][]const u8{ "Image", "Media", "Font" }) |kind| {
        const stopped: Handling = if (std.mem.eql(u8, kind, "Image")) .blank else .refuse;
        try testing.expectEqual(stopped, handlingOf(kind, "https://cdn.example.com:8443/a.bin?x=/cdn-cgi/"));
        try testing.expectEqual(.pass, handlingOf(kind, "https://challenges.cloudflare.com/x.png"));
        try testing.expectEqual(.pass, handlingOf(kind, "https://geo.captcha-delivery.com/x.png"));
        try testing.expectEqual(.pass, handlingOf(kind, "https://shop.example/cdn-cgi/challenge-platform/h/b.png"));
    }
    // 名前の後ろだけが似た別のホスト。
    try testing.expectEqual(.blank, handlingOf("Image", "https://notawswaf.com/x.png"));
    for ([_][]const u8{ "Document", "Script", "Stylesheet", "XHR", "Fetch" }) |kind| {
        try testing.expectEqual(.pass, handlingOf(kind, "https://example.com/a"));
        try testing.expectEqual(.pass, handlingOf(kind, "https://example.com/go?to=https://x.doubleclick.net/a"));
        try testing.expectEqual(.refuse, handlingOf(kind, "https://securepubads.g.doubleclick.net/tag/js/gpt.js"));
        // ログインの勧誘だけを止め、ログインの画面は通す。
        try testing.expectEqual(.refuse, handlingOf(kind, "https://accounts.google.com/gsi/client"));
        try testing.expectEqual(.pass, handlingOf(kind, "https://accounts.google.com/o/oauth2/iframe"));
        try testing.expectEqual(.refuse, handlingOf(kind, "https://ep2.adtrafficquality.google/sodar/sodar2/runner.html"));
        try testing.expectEqual(.refuse, handlingOf(kind, "https://cdn.onesignal.com/sdks/web/v16/OneSignalSDK.page.js"));
        // 自分のサイトを描く部品は止めない。
        try testing.expectEqual(.pass, handlingOf(kind, "https://onesignal.com/app.js"));
    }
    try testing.expectEqual(.refuse, handlingOf("Document", "https://cdn.example/a.GIF?x=1"));
    try testing.expectEqual(.pass, handlingOf("Document", "https://cdn.example/a.gif.html"));
    try testing.expectEqual(.pass, handlingOf("Document", "https://geo.captcha-delivery.com/captcha/a.png"));
    try testing.expectEqual(.refuse, handlingOf("Fetch", "https://cdn.example/live/index.m3u8"));
    // `fetch` で読む画像を失敗させると、描くのをやめるページがある。
    try testing.expectEqual(.pass, handlingOf("Fetch", "https://cdn.example/a.png"));
}

test "許可した名前の、このホストに送られる Cookie だけを渡す" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const parse = struct {
        fn f(a: Allocator, text: []const u8) !Value {
            return std.json.parseFromSliceLeaky(Value, a, text, .{});
        }
    }.f;
    const reply = try parse(arena,
        \\{"cookies":[
        \\ {"name":"cf_clearance","value":"dummy1","domain":".shop.example","path":"/","expires":9000.5,
        \\  "partitionKey":{"topLevelSite":"https://shop.example","hasCrossSiteAncestor":false}},
        \\ {"name":"__cf_bm","value":"dummy2","domain":"www.shop.example","path":"/","expires":1500},
        \\ {"name":"incap_ses_12","value":"dummy3","domain":".shop.example","path":"/","expires":-1},
        \\ {"name":"sessionid","value":"secret","domain":"www.shop.example","path":"/","expires":-1},
        \\ {"name":"__Secure-login","value":"secret","domain":".shop.example","path":"/","expires":-1},
        \\ {"name":"datadome","value":"other","domain":".tracker.example","path":"/","expires":-1},
        \\ {"name":"_abck","value":"other","domain":"shop.example","path":"/","expires":-1},
        \\ {"name":"bm_sz","value":"old","domain":".shop.example","path":"/","expires":900},
        \\ {"name":"_px3","value":"embedded","domain":".shop.example","path":"/","expires":-1,
        \\  "partitionKey":{"topLevelSite":"https://portal.example"}},
        \\ {"name":"reese84","value":"a; admin=1","domain":".shop.example","path":"/","expires":-1}
        \\]}
    );
    const got = (try clearanceFrom(arena, reply, "https://www.shop.example/p", "UA", 1_000)).?;
    try testing.expectEqualStrings("cf_clearance=dummy1; __cf_bm=dummy2; incap_ses_12=dummy3", got.cookie_header);
    try testing.expectEqualStrings("UA", got.user_agent);
    try testing.expectEqual(@as(i64, 500), got.ttl_secs);
    // 平文の接続には送らせない。
    try testing.expectEqual(null, try clearanceFrom(arena, reply, "http://www.shop.example/p", "UA", 1_000));
    const weak = try parse(arena, "{\"cookies\":[{\"name\":\"__cf_bm\",\"value\":\"x\",\"domain\":\"a.example\",\"path\":\"/\",\"expires\":-1}]}");
    try testing.expectEqual(null, try clearanceFrom(arena, weak, "https://a.example/", "UA", 1_000));
    try testing.expectEqual(null, try clearanceFrom(arena, .null, "https://a.example/", "UA", 1_000));
}

test "Amazon の匿名の訪問番号は AWS WAF のトークンと一緒のときだけ渡し、個人に結び付くものは渡さない" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const visit =
        \\{"name":"session-id","value":"355-1","domain":".shop.example","path":"/","expires":99999},
        \\{"name":"session-id-time","value":"2082l","domain":".shop.example","path":"/","expires":99999},
        \\{"name":"session-token","value":"secret","domain":".shop.example","path":"/","expires":99999},
        \\{"name":"ubid-acbjp","value":"secret","domain":".shop.example","path":"/","expires":99999}
    ;
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ ",{\"name\":\"aws-waf-token\",\"value\":\"t\",\"domain\":\".www.shop.example\",\"path\":\"/\",\"expires\":1300}", "session-id=355-1; session-id-time=2082l; aws-waf-token=t" },
        .{ ",{\"name\":\"cf_clearance\",\"value\":\"c\",\"domain\":\".shop.example\",\"path\":\"/\",\"expires\":1300}", "cf_clearance=c" },
        // 切れたトークンは、証しにも、訪問番号を渡す理由にもならない。
        .{ ",{\"name\":\"aws-waf-token\",\"value\":\"t\",\"domain\":\".shop.example\",\"path\":\"/\",\"expires\":999}", null },
        .{ "", null },
    }) |case| {
        const text = try std.mem.concat(arena, u8, &.{ "{\"cookies\":[", visit, case[0], "]}" });
        const reply = try std.json.parseFromSliceLeaky(Value, arena, text, .{});
        const got = try clearanceFrom(arena, reply, "https://www.shop.example/", "UA", 1_000);
        if (case[1]) |header| {
            try testing.expectEqualStrings(header, got.?.cookie_header);
            try testing.expectEqual(@as(i64, 300), got.?.ttl_secs);
        } else try testing.expectEqual(null, got);
    }
}

test "動かなくなった Cloudflare と DataDome の検査を早く見切る" {
    const cloudflare: waf.Verdict = .{ .vendor = .cloudflare };
    try testing.expect(!hasStalled(cloudflare, 10_000, 5_001));
    try testing.expect(hasStalled(cloudflare, 10_000, 5_000));
    try testing.expect(hasStalled(.{ .vendor = .datadome }, 10_000, 5_000));
    try testing.expect(!hasStalled(.{ .vendor = .aws_waf }, 10_000, 0));
}

test "開ける URL は http と https だけ" {
    for ([_][]const u8{ "http://a.example/", "HTTPS://a.example/日本語?q=1" }) |url| try testing.expect(isFetchableUrl(url));
    for ([_][]const u8{ "", "file:///etc/passwd", "chrome://version", "javascript:1", "https://", "http:///x", "http://a b/", "http://a/\n", "http://a/\xff" }) |url| {
        try testing.expect(!isFetchableUrl(url));
    }
}

test "CDP の命令は特殊文字を逃がし、セッションがなければ省く" {
    const gpa = testing.allocator;
    const plain = try encodeCommand(gpa, 1, null, "Browser.getVersion", .{});
    defer gpa.free(plain);
    try testing.expectEqualStrings("{\"id\":1,\"method\":\"Browser.getVersion\"}", plain);
    const nav = try encodeCommand(gpa, 2, "S", "Page.navigate", .{ .url = "https://a.example/\"\\" });
    defer gpa.free(nav);
    try testing.expectEqualStrings("{\"id\":2,\"sessionId\":\"S\",\"method\":\"Page.navigate\",\"params\":{\"url\":\"https://a.example/\\\"\\\\\"}}", nav);
}

test "CDP の応答・イベント・エラーを読み分ける" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reply: Message = try .parse(a, "{\"id\":7,\"result\":{\"value\":[2,1024.0,9,8,7,0]},\"sessionId\":\"S\"}");
    try testing.expectEqual(@as(?u64, 7), reply.id);
    const snap = Snapshot.parse(fieldOf(reply.result, "value")).?;
    try testing.expectEqual(Snapshot{ .ready = .complete, .text = 1024, .length = 9, .nodes = 8, .resources = 7 }, snap);
    const event: Message = try .parse(a, "{\"method\":\"Page.lifecycleEvent\",\"params\":{\"name\":\"init\"},\"sessionId\":\"S\"}");
    try testing.expectEqual(@as(?u64, null), event.id);
    try testing.expectEqualStrings("init", stringAt(event.params, "name").?);
    const failure: Message = try .parse(a, "{\"id\":8,\"error\":{\"code\":-32000,\"message\":\"gone\"}}");
    try testing.expectEqualStrings("gone", failure.@"error".?.message);
    try testing.expectError(error.BrowserGone, Message.parse(a, "{\"id\":"));
    // 検査ページの `postData` には、対になっていないサロゲートが入る。正しい対と、逃がした `\\` は変えない。
    const odd: Message = try .parse(a, "{\"method\":\"m\",\"params\":{\"b\":\"\\ud800x\\udc00\\ud83d\\ude00\\\\ud800\\ud800\\ud83d\\ude00\"}}");
    try testing.expectEqualStrings("\u{fffd}x\u{fffd}😀\\ud800\u{fffd}😀", stringAt(odd.params, "b").?);
    for ([_]Value{ .null, .{ .integer = 1 } }) |bad| try testing.expectEqual(@as(?Snapshot, null), Snapshot.parse(bad));
}

test "DevToolsActivePort は書きかけなら読まない" {
    const endpoint = parseEndpoint("41234\n/devtools/browser/ab-cd").?;
    try testing.expectEqual(@as(u16, 41234), endpoint.port);
    try testing.expectEqualStrings("/devtools/browser/ab-cd", endpoint.path);
    for ([_][]const u8{ "", "41234", "41234\n", "x\n/devtools/browser/a" }) |text| {
        try testing.expectEqual(@as(?Endpoint, null), parseEndpoint(text));
    }
}

test "子プロセスへ画面・LD_PRELOAD・セッションバスを渡さない" {
    const gpa = testing.allocator;
    var env: Environ.Map = .init(gpa);
    defer env.deinit();
    const stripped = [_][]const u8{ "LD_PRELOAD", "DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY" };
    for (stripped) |name| try env.put(name, "x");
    try env.put("HOME", "/home/u");
    var child = try childEnv(gpa, &env, "/tmp/p", .unseen);
    defer child.deinit();
    for (stripped) |name| try testing.expect(!child.contains(name));
    try testing.expectEqualStrings("/home/u", child.get("HOME").?);
    try testing.expectEqualStrings("disabled:", child.get("DBUS_SESSION_BUS_ADDRESS").?);
    try testing.expectEqualStrings("/tmp/p", child.get(if (sys.os == .windows) "TEMP" else "TMPDIR").?);
}

test "プロキシを使うときだけ、迂回を塞ぐフラグを付ける" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const guarded = try std.mem.join(arena, "\n", try launchArgs(arena, "/c", "/p", .headless, true, 4321));
    for ([_][]const u8{
        "--proxy-server=http://127.0.0.1:4321",                "--proxy-bypass-list=<-loopback>",
        "--webrtc-ip-handling-policy=disable_non_proxied_udp",
    }) |flag| try testing.expect(std.mem.find(u8, guarded, flag) != null);
    // 名前解決を止めるフラグは、プロキシと併用すると何も開けなくなる。
    try testing.expect(std.mem.find(u8, guarded, "--host-resolver-rules") == null);
    const direct = try std.mem.join(arena, "\n", try launchArgs(arena, "/c", "/p", .headless, true, null));
    try testing.expect(std.mem.find(u8, direct, "proxy") == null);
    // 取得ごとの上流プロキシを、WebRTC が迂回しない。
    try testing.expect(std.mem.find(u8, direct, "--webrtc-ip-handling-policy=disable_non_proxied_udp") != null);
}

test "headed 段は窓を出さず、WebGL を失わない" {
    if (comptime sys.os != .linux) return error.SkipZigTest;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const headed = try std.mem.join(scratch.allocator(), "\n", try launchArgs(scratch.allocator(), "/c", "/p", .unseen, false, null));
    for ([_][]const u8{ "--ozone-platform=headless", "--enable-unsafe-swiftshader" }) |flag| {
        try testing.expect(std.mem.find(u8, headed, flag) != null);
    }
    try testing.expect(std.mem.find(u8, headed, "--headless") == null);
}

test "GPU で描くのは、画面を出さない headed 段で描画ノードがあるときだけ" {
    if (comptime sys.os != .linux) return error.SkipZigTest;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    for ([_]struct { Screen, bool, bool }{
        .{ .unseen, true, true },
        .{ .unseen, false, false },
        .{ .window, true, false },
        .{ .headless, true, false },
    }) |case| {
        const screen, const render_node, const want = case;
        const args = try std.mem.join(arena, "\n", try launchArgs(arena, "/c", "/p", screen, render_node, null));
        for ([_][]const u8{ "--use-angle=gl-egl", "--ignore-gpu-blocklist" }) |flag| {
            try testing.expectEqual(want, std.mem.find(u8, args, flag) != null);
        }
    }
}

test "Chrome は明示・環境変数・PATH の順に探し、明示が無効なら失敗する" {
    if (comptime sys.os != .linux) return error.SkipZigTest;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "chromium", .{ .permissions = .fromMode(0o755) });
    file.close(io);
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const fake = try std.fs.path.join(arena, &.{ dir, "chromium" });

    var env: Environ.Map = .init(arena);
    try env.put("ZRAWL_CHROME_PATH", "/nonexistent/chrome");
    try testing.expectError(error.ChromeNotFound, findChrome(arena, io, &env, null));
    try env.put("ZRAWL_CHROME_PATH", fake);
    try testing.expectEqualStrings(fake, try findChrome(arena, io, &env, null));
    try testing.expectError(error.ChromeNotFound, findChrome(arena, io, &env, "/nonexistent/chrome"));
    try env.put("ZRAWL_CHROME_PATH", "");
    try env.put("PATH", dir);
    const want = if (isExecutable(io, "/usr/bin/brave")) "/usr/bin/brave" else fake;
    try testing.expectEqualStrings(want, try findChrome(arena, io, &env, null));
}

test "一時プロファイルは本人だけが読め、中身ごと消える" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(parent);
    var profile: Profile = try .create(gpa, io, parent);
    const path = try gpa.dupe(u8, profile.path);
    defer gpa.free(path);
    if (sys.os != .windows) try testing.expectEqual(@as(u32, 0o700), (try profile.dir.stat(io)).permissions.toMode() & 0o777);
    try profile.dir.createDirPath(io, "Default/Cache");
    profile.delete(gpa, io);
    try testing.expectError(error.FileNotFound, Io.Dir.accessAbsolute(io, path, .{}));
}

test "長すぎる TMPDIR では Chrome が起動しないので使わない" {
    if (comptime sys.os == .windows) return error.SkipZigTest;
    var env: Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectEqualStrings("/tmp", Profile.parentDir(&env));
    try env.put("TMPDIR", "/var/tmp");
    try testing.expectEqualStrings("/var/tmp", Profile.parentDir(&env));
    try env.put("TMPDIR", "/var/lib/a/rather/deeply/nested/temporary/directory");
    try testing.expectEqualStrings("/tmp", Profile.parentDir(&env));
}

test "持ち主のいないプロファイルだけを片付ける" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const parent = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var alive: Profile = try .create(testing.allocator, io, parent);
    defer alive.delete(testing.allocator, io);
    try tmp.dir.createDirPath(io, Profile.prefix ++ "dead/Default");
    try tmp.dir.createDirPath(io, "unrelated");
    Profile.sweepOrphans(arena, io, parent);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, Profile.prefix ++ "dead", .{}));
    try tmp.dir.access(io, "unrelated", .{});
    try Io.Dir.accessAbsolute(io, alive.path, .{});
}

test "headless の名前だけを直す" {
    for ([_][]const u8{ "Mozilla/5.0 HeadlessChrome/143.0.0.0 Safari/537.36", "Mozilla/5.0 Chrome/143.0.0.0 Safari/537.36" }) |own| {
        const ua = try headfulUserAgent(testing.allocator, own);
        defer testing.allocator.free(ua);
        try testing.expectEqualStrings("Mozilla/5.0 Chrome/143.0.0.0 Safari/537.36", ua);
    }
}

/// 決まった応答を返す Chrome の代役。受けた命令を `log` に並べる。
const FakeChrome = struct {
    server: Io.net.Server,
    navigate_reply: []const u8 = "{\"frameId\":\"T\"}",
    proxy: ?*ssrf_proxy.Proxy = null,
    /// あれば、いつまでもこの文書のまま。JavaScript の配列の書き方。
    stuck_document: ?[]const u8 = null,
    /// 先に作ったページが、待つ間に落ちる。
    loses_page: bool = false,
    /// 真なら、時計を進めるまで枠しか描かない。
    draws_late: bool = false,
    /// 真なら、最初の計測の直前に文書が入れ替わる。
    replaces_document: bool = false,
    /// セレクタに合う要素が現れるまでの計測の回数。
    selector_misses: u32 = 0,
    selector_reply: []const u8 = "true",
    /// 遷移のときに、この応答で要求を止める。本文は `body_reply` で返す。
    paused_response: ?[]const u8 = null,
    body_reply: []const u8 = "{}",
    /// 真なら、見張りを入れた文書には本文が出ない。
    needs_bulk_writes: bool = false,
    /// 遷移のときに止める要求。
    paused_urls: []const []const u8 = &.{},
    cookies_reply: []const u8 = "{\"cookies\":[{\"name\":\"cf_clearance\",\"value\":\"dummy\",\"domain\":\"a.example\",\"path\":\"/\",\"expires\":-1}]}",
    /// 真なら、遷移のときにコンテキストのプロキシへ `CONNECT` を頼む。
    uses_proxy: bool = false,
    proxy_port: ?u16 = null,
    /// 最後に作ったワールドの番号。
    world: u32 = 0,
    log: std.ArrayList(u8) = .empty,

    fn run(f: *FakeChrome, io: Io) !void {
        const gpa = testing.allocator;
        const stream = try f.server.accept(io);
        defer stream.close(io);
        const read_buf = try gpa.alloc(u8, 64 * 1024);
        defer gpa.free(read_buf);
        var r = stream.reader(io, read_buf);
        // 分けて書くと、相手の遅延 ACK を 1 通ごとに 40 ms 待つ。
        var write_buf: [4096]u8 = undefined;
        var w = stream.writer(io, &write_buf);
        var key: []const u8 = "";
        var key_buf: [24]u8 = undefined;
        while (true) {
            const line = std.mem.trim(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n");
            if (line.len == 0) break;
            if (std.mem.cutPrefix(u8, line, "Sec-WebSocket-Key: ")) |value| {
                @memcpy(&key_buf, value);
                key = &key_buf;
            }
        }
        try w.interface.print("HTTP/1.1 101 OK\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&ws.acceptKey(key)});
        try w.interface.flush();
        while (true) {
            const header = while (true) {
                if (try ws.decodeHeader(r.interface.buffered())) |h| break h;
                try r.interface.fillMore();
            };
            const frame = try r.interface.take(header.len + @as(usize, @intCast(header.payload_len)));
            if (header.opcode == .close) return;
            ws.applyMask(frame[header.len..], header.mask.?);
            try f.answer(&w.interface, frame[header.len..]);
        }
    }

    fn answer(f: *FakeChrome, w: *Io.Writer, text: []const u8) !void {
        const gpa = testing.allocator;
        const command = try std.json.parseFromSlice(struct { id: u64, method: []const u8, params: Value = .null }, gpa, text, .{ .ignore_unknown_fields = true });
        defer command.deinit();
        const method = command.value.method;
        if (!std.mem.eql(u8, method, "Runtime.evaluate")) try f.log.print(gpa, "{s}\n", .{method});
        for ([_][]const u8{ "Network.setCookie", "Storage.setCookies", "Fetch.continueRequest", "Target.createBrowserContext", "Emulation.setDeviceMetricsOverride" }) |logged| {
            if (std.mem.eql(u8, method, logged)) try f.log.print(gpa, "{f}\n", .{std.json.fmt(command.value.params, .{})});
        }

        if (stringAt(command.value.params, "proxyServer")) |server| {
            f.proxy_port = try std.fmt.parseInt(u16, server[std.mem.findScalarLast(u8, server, ':').? + 1 ..], 10);
        }
        if (f.uses_proxy and std.mem.eql(u8, method, "Page.navigate")) {
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(f.proxy_port.?) };
            const stream = try address.connect(testing.io, .{ .mode = .stream });
            defer stream.close(testing.io);
            var writer = stream.writer(testing.io, &.{});
            try writer.interface.writeAll("CONNECT a.example:443 HTTP/1.1\r\n\r\n");
            var line_buf: [128]u8 = undefined;
            var reader = stream.reader(testing.io, &line_buf);
            try testing.expectEqualStrings("HTTP/1.1 502 Bad Gateway\r\n", try reader.interface.takeDelimiterInclusive('\n'));
        }

        if (f.loses_page and std.mem.eql(u8, method, "Page.navigate")) {
            const refusal = try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"error\":{{\"code\":-32001,\"message\":\"Session not found\"}}}}", .{command.value.id});
            defer gpa.free(refusal);
            return send(w, refusal);
        }
        const Reply = struct { []const u8, []const u8 };
        const replies = [_]Reply{
            .{ "Target.createBrowserContext", "{\"browserContextId\":\"C\"}" },
            .{ "Target.createTarget", "{\"targetId\":\"T\"}" },
            .{ "Target.attachToTarget", "{\"sessionId\":\"S\"}" },
            .{ "Page.navigate", f.navigate_reply },
            .{ "Network.setCookie", "{\"success\":true}" },
            .{ "Page.getFrameTree", "{\"frameTree\":{\"frame\":{\"unreachableUrl\":\"https://localhost/x\"}}}" },
            .{ "Storage.getCookies", f.cookies_reply },
            .{ "Fetch.getResponseBody", f.body_reply },
        };
        var world_buf: [48]u8 = undefined;
        var document_buf: [512]u8 = undefined;
        if (std.mem.eql(u8, method, "Page.createIsolatedWorld")) {
            try testing.expectEqualStrings("T", stringAt(command.value.params, "frameId").?);
            try testing.expect(fieldOf(command.value.params, "worldName") == .null);
            f.world += 1;
        }
        var result: []const u8 = if (std.mem.eql(u8, method, "Page.createIsolatedWorld"))
            try std.mem.print(&world_buf, "{{\"executionContextId\":{d}}}", .{f.world})
        else for (replies) |reply| {
            if (std.mem.eql(u8, method, reply[0])) break reply[1];
        } else "{}";
        if (std.mem.eql(u8, method, "Runtime.evaluate")) {
            const expression = stringAt(command.value.params, "expression").?;
            if (fieldOf(command.value.params, "contextId") == .null) {
                // ページと同じ世界で動かすのは、書き込みの見張りだけ。
                const places = std.mem.eql(u8, expression, bulk_write_script);
                if (!places) try testing.expectEqualStrings(bulk_lost_script, expression);
                try f.log.appendSlice(gpa, if (places) "placeGuard\n" else "askLost\n");
                const reply = try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"result\":{{\"result\":{{\"value\":{}}}}}}}", .{ command.value.id, !places and f.needs_bulk_writes });
                defer gpa.free(reply);
                return send(w, reply);
            }
            try testing.expectEqual(f.world, asU32(fieldOf(command.value.params, "contextId")).?);
            if (f.replaces_document) {
                f.replaces_document = false;
                const refusal = try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":\"Cannot find context\"}}}}", .{command.value.id});
                defer gpa.free(refusal);
                return send(w, refusal);
            }
            result = if (std.mem.eql(u8, expression, Snapshot.script))
                if (f.draws_late) "{\"result\":{\"value\":[2,60,900,300,4,0]}}" else "{\"result\":{\"value\":[2,1024,5000,300,4,0]}}"
            else if (std.mem.eql(u8, expression, Snapshot.visible_script))
                if (f.draws_late) "{\"result\":{\"value\":60}}" else "{\"result\":{\"value\":1024}}"
            else if (std.mem.find(u8, expression, "querySelector(\"") != null) found: {
                if (f.selector_misses == 0) break :found try std.mem.print(&world_buf, "{{\"result\":{{\"value\":{s}}}}}", .{f.selector_reply});
                f.selector_misses -= 1;
                break :found "{\"result\":{\"value\":false}}";
            } else if (std.mem.eql(u8, expression, "document.scripts.length"))
                "{\"result\":{\"value\":2}}"
            else read: {
                try f.log.appendSlice(gpa, "readDocument\n");
                if (f.stuck_document) |document| break :read try std.mem.print(&document_buf, "{{\"result\":{{\"value\":{s}}}}}", .{document});
                break :read "{\"result\":{\"value\":[\"<html>本文</html>\",\"https://a.example/final\",\"text/html\",200]}}";
            };
        }
        if (std.mem.eql(u8, method, "Page.navigate")) {
            try send(w, "{\"method\":\"Fetch.requestPaused\",\"sessionId\":\"S\",\"params\":{\"requestId\":\"r1\",\"resourceType\":\"Image\",\"request\":{\"url\":\"https://a.example/x.png\"}}}");
            if (f.paused_response) |params| for ([_][]const u8{ "{\"requestId\":\"api\",\"resourceType\":\"Fetch\",\"request\":{\"url\":\"https://a.example/api\"}}", params }) |paused| {
                const event = try std.fmt.allocPrint(gpa, "{{\"method\":\"Fetch.requestPaused\",\"sessionId\":\"S\",\"params\":{s}}}", .{paused});
                defer gpa.free(event);
                try send(w, event);
            };
            for (f.paused_urls) |url| {
                const event = try std.fmt.allocPrint(gpa, "{{\"method\":\"Fetch.requestPaused\",\"sessionId\":\"S\",\"params\":{{\"requestId\":\"{s}\",\"resourceType\":\"Script\",\"request\":{{\"url\":\"{s}\",\"headers\":{{\"Accept\":\"a\",\"X-Old\":\"b\"}}}}}}}}", .{ url, url });
                defer gpa.free(event);
                try send(w, event);
            }
            try send(w, "{\"method\":\"Page.lifecycleEvent\",\"sessionId\":\"S\",\"params\":{\"frameId\":\"T\",\"name\":\"networkIdle\"}}");
        }
        if (std.mem.eql(u8, method, "Page.reload")) {
            try send(w, "{\"method\":\"Page.lifecycleEvent\",\"sessionId\":\"S\",\"params\":{\"frameId\":\"T\",\"name\":\"init\"}}");
            try send(w, "{\"method\":\"Page.lifecycleEvent\",\"sessionId\":\"S\",\"params\":{\"frameId\":\"T\",\"name\":\"networkIdle\"}}");
        }
        if (std.mem.eql(u8, method, "Emulation.setVirtualTimePolicy")) {
            f.draws_late = false;
            try send(w, "{\"method\":\"Emulation.virtualTimeBudgetExpired\",\"sessionId\":\"S\",\"params\":{}}");
        }
        const reply = try std.fmt.allocPrint(gpa, "{{\"id\":{d},\"result\":{s}}}", .{ command.value.id, result });
        defer gpa.free(reply);
        try send(w, reply);
    }

    fn send(w: *Io.Writer, text: []const u8) !void {
        try w.writeAll(&.{ 0x81, 126, @intCast(text.len >> 8), @truncate(text.len) });
        try w.writeAll(text);
        try w.flush();
    }

    fn browser(f: *const FakeChrome) Browser {
        return .{
            .gpa = testing.allocator,
            .io = testing.io,
            .process = undefined,
            .profile = undefined,
            .proxy = f.proxy,
            .port = f.server.socket.address.getPort(),
            .ws_path = "/devtools/browser/x",
            .user_agent = "UA",
            .override_user_agent = true,
            .slots = .{ .permits = 1 },
        };
    }

    fn start() !FakeChrome {
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        return .{ .server = try address.listen(testing.io, .{}) };
    }

    fn deinit(f: *FakeChrome) void {
        f.server.deinit(testing.io);
        f.log.deinit(testing.allocator);
    }
};

test "取得の一巡: 画像を止め、Network は有効にせず、コンテキストを必ず破棄する" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var page = try b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000 });
    defer page.deinit();
    try task.await(io);

    try testing.expectEqualStrings("<html>本文</html>", page.html);
    try testing.expectEqualStrings("https://a.example/final", page.final_url);
    try testing.expectEqual(@as(u16, 200), page.status);
    try testing.expectEqual(types.WafVendor.none, page.waf_vendor);
    try testing.expect(page.elapsed_ms < 3_000);
    const clearance = page.clearance.?;
    try testing.expectEqualStrings("cf_clearance=dummy", clearance.cookie_header);
    try testing.expectEqualStrings("UA", clearance.user_agent);
    // 大きな文書を 2 度読まない。
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, fake.log.items, "readDocument\n"));
    try testing.expect(std.mem.find(u8, fake.log.items, "Fetch.fulfillRequest\n") != null);
    try testing.expect(std.mem.find(u8, fake.log.items, "Network.enable") == null);
    try testing.expect(std.mem.endsWith(u8, fake.log.items, "Storage.getCookies\n"));
    // 接続を切ると Chrome が捨てる。
    try testing.expect(std.mem.find(u8, fake.log.items, "\"disposeOnDetach\":true") != null);
    try testing.expectEqual(@as(usize, 1), b.slots.permits);
}

test "開く前に、画面の値を 1 度だけ固定する" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var page = try b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000 });
    defer page.deinit();
    try task.await(io);

    const log = fake.log.items;
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "Emulation.setDeviceMetricsOverride\n"));
    const sent = std.mem.find(u8, log, "Emulation.setDeviceMetricsOverride\n" ++
        \\{"width":1920,"height":1080,"deviceScaleFactor":1,"mobile":false,"screenWidth":2560,"screenHeight":1440,"screenOrientation":{"type":"landscapePrimary","angle":0}}
    ++ "\n").?;
    try testing.expect(sent < std.mem.find(u8, log, "Page.navigate\n").?);
}

test "先に作ったページは、遷移だけで使い、1 回で捨てる" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var warm = try b.prewarm(testing.allocator, 5_000);
    const prepared = std.mem.count(u8, fake.log.items, "\n");
    try testing.expect(std.mem.find(u8, fake.log.items, "Fetch.enable\n") != null);
    var page = try b.fetchWith(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000, .extra_cookie = "a=1" }, warm);
    defer page.deinit();
    warm = undefined;
    try task.await(io);
    try testing.expectEqualStrings("<html>本文</html>", page.html);
    var lines = std.mem.splitScalar(u8, fake.log.items, '\n');
    for (0..prepared) |_| _ = lines.next();
    try testing.expectEqualStrings("Network.setCookie", lines.next().?);
    _ = lines.next();
    try testing.expectEqualStrings("Page.navigate", lines.next().?);
}

test "先に作ったページが落ちていたら、作り直して取る" {
    const io = testing.io;
    var lost: FakeChrome = try .start();
    defer lost.deinit();
    lost.loses_page = true;
    var first = try io.concurrent(FakeChrome.run, .{ &lost, io });
    var b = lost.browser();
    const warm = try b.prewarm(testing.allocator, 5_000);

    var fake: FakeChrome = try .start();
    defer fake.deinit();
    var second = try io.concurrent(FakeChrome.run, .{ &fake, io });
    b.port = fake.server.socket.address.getPort();
    var page = try b.fetchWith(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000 }, warm);
    defer page.deinit();
    try first.await(io);
    try second.await(io);
    try testing.expectEqualStrings("<html>本文</html>", page.html);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, fake.log.items, "Page.navigate\n"));
}

test "先に作ったページは、使わなくても、頼みが間違っていても漏れない" {
    const io = testing.io;
    for ([_]bool{ true, false }) |is_used| {
        var fake: FakeChrome = try .start();
        defer fake.deinit();
        var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
        var b = fake.browser();
        var warm = try b.prewarm(testing.allocator, 5_000);
        if (is_used) try testing.expectError(error.InvalidUrl, b.fetchWith(testing.allocator, "file:///x", .{}, warm)) else warm.deinit();
        try task.await(io);
    }
    try testing.expect(Browser.canUsePrewarmed(.{ .extra_cookie = "a=1" }));
    try testing.expect(!Browser.canUsePrewarmed(.{ .upstream_proxy = "http://h:1" }));
    try testing.expect(!Browser.canUsePrewarmed(.{ .extra_headers = &.{"X: y"} }));
    try testing.expect(!Browser.canUsePrewarmed(.{ .resource_filter = .off }));
}

test "写してよい JSON は、資格情報の要らない GET の小さな応答だけ" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const Case = struct { method: []const u8 = "GET", url: []const u8 = "https://a.example/api", sent: []const u8 = "Accept", status: u16 = 200, name: []const u8 = "content-length", value: []const u8 = "1024", mime: []const u8 = "application/json; charset=utf-8", want: bool = false };
    for ([_]Case{
        .{ .want = true },
        .{ .value = "524288", .want = true },
        .{ .name = "Content-Encoding", .value = "br", .want = true },
        .{ .value = "1023" },
        .{ .value = "524289" },
        .{ .value = "x" },
        // 終わりが分からない。
        .{ .name = "transfer-encoding", .value = "chunked" },
        .{ .method = "POST" },
        .{ .status = 304 },
        .{ .mime = "application/vnd.api+JSON", .want = true },
        .{ .mime = "text/html" },
        .{ .sent = "authorization" },
        .{ .sent = "X-CSRF-Token" },
        .{ .url = "https://a.example/cdn-cgi/x" },
        .{ .url = "blob:https://a.example/x" },
    }) |case| {
        const text = try std.json.Stringify.valueAlloc(arena, .{
            .responseStatusCode = case.status,
            .request = .{ .method = case.method, .url = case.url, .headers = .{ .Accept = "a" } },
            .responseHeaders = .{ .{ .name = "Content-Type", .value = case.mime }, .{ .name = case.name, .value = case.value } },
        }, .{});
        const sent = try std.mem.replaceOwned(u8, arena, text, "\"Accept\"", try std.fmt.allocPrint(arena, "\"{s}\"", .{case.sent}));
        const params = try std.json.parseFromSliceLeaky(Value, arena, sent, .{});
        try testing.expectEqual(case.want, observableType(params) != null);
    }
}

test "頼まれたときだけ JSON を写し、止めた応答は必ずページへ渡す" {
    const io = testing.io;
    const json = "{\"text\":\"" ++ &@as([1_500]u8, @splat('a')) ++ "\"}";
    var encoded: [std.base64.standard.Encoder.calcSize(json.len)]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&encoded, json);
    const body = try std.fmt.allocPrint(testing.allocator, "{{\"base64Encoded\":true,\"body\":\"{s}\"}}", .{&encoded});
    defer testing.allocator.free(body);
    const Case = struct { options: FetchOptions, body: []const u8, asked: bool = true, want: usize = 0 };
    for ([_]Case{
        .{ .options = .{ .observe_apis = true }, .body = body, .want = 1 },
        // 読めない本文と、大きさの合わない本文。
        .{ .options = .{ .observe_apis = true }, .body = "{}" },
        .{ .options = .{ .observe_apis = true }, .body = "{\"base64Encoded\":false,\"body\":\"{}\"}" },
        .{ .options = .{}, .body = body, .asked = false },
        .{ .options = .{ .observe_apis = true, .extra_cookie = "a=1" }, .body = body, .asked = false },
    }) |case| {
        var fake: FakeChrome = try .start();
        defer fake.deinit();
        fake.paused_response =
            \\{"requestId":"api","resourceType":"Fetch","responseStatusCode":200,"request":{"url":"https://a.example/api","method":"GET","headers":{}},"responseHeaders":[{"name":"content-type","value":"application/json"},{"name":"content-length","value":"1511"}]}
        ;
        fake.body_reply = case.body;
        var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
        var b = fake.browser();
        var options = case.options;
        options.timeout_ms = 5_000;
        var page = try b.fetch(testing.allocator, "https://a.example/", options);
        defer page.deinit();
        try task.await(io);
        try testing.expectEqual(case.asked, std.mem.find(u8, fake.log.items, "Fetch.getResponseBody\n") != null);
        // 要求と応答で 1 回ずつ。
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, fake.log.items, "{\"requestId\":\"api\"}"));
        try testing.expectEqual(case.want, page.observed_apis.len);
        if (case.want > 0) try testing.expectEqualDeep(ObservedApi{ .url = "https://a.example/api", .content_type = "application/json", .body = json }, page.observed_apis[0]);
    }
}

test "書き込みの見張りは大きな JSON を読むページだけに 1 度入れ、本文が出なければ外して開き直す" {
    const io = testing.io;
    const bulk =
        \\{"requestId":"api","resourceType":"Fetch","responseStatusCode":200,"request":{"url":"https://a.example/api","method":"GET","headers":{}},"responseHeaders":[{"name":"content-type","value":"application/json"},{"name":"content-length","value":"65536"}]}
    ;
    const Case = struct { response: []const u8 = bulk, options: FetchOptions = .{}, loses: bool = false, want: [3]usize };
    // 入れた回数、確かめた回数、開き直した回数。
    for ([_]Case{
        .{ .want = .{ 1, 1, 0 } },
        .{ .loses = true, .want = .{ 1, 1, 1 } },
        .{ .options = .{ .wait_for_selector = "main" }, .want = .{ 0, 0, 0 } },
        .{ .options = .{ .resource_filter = .off }, .want = .{ 0, 0, 0 } },
        .{
            .response =
            \\{"requestId":"api","resourceType":"Fetch","responseStatusCode":200,"request":{"url":"https://a.example/api","method":"GET","headers":{}},"responseHeaders":[{"name":"content-type","value":"application/json"},{"name":"content-length","value":"65535"}]}
            ,
            .want = .{ 0, 0, 0 },
        },
    }) |case| {
        var fake: FakeChrome = try .start();
        defer fake.deinit();
        fake.paused_response = case.response;
        fake.needs_bulk_writes = case.loses;
        var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
        var b = fake.browser();
        var options = case.options;
        options.timeout_ms = 10_000;
        var page = try b.fetch(testing.allocator, "https://a.example/", options);
        defer page.deinit();
        try task.await(io);
        try testing.expectEqualStrings("<html>本文</html>", page.html);
        for ([_][]const u8{ "placeGuard\n", "askLost\n", "Page.reload\n" }, case.want) |name, want| try testing.expectEqual(want, std.mem.count(u8, fake.log.items, name));
    }
}

test "動かない Cloudflare の検査は、期限を待たずに返す" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    fake.stuck_document = "[\"<script>window._cf_chl_opt={}</script>\",\"https://a.example/\",\"text/html\",403]";
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var page = try b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 20_000 });
    defer page.deinit();
    try task.await(io);
    try testing.expectEqual(types.WafVendor.cloudflare, page.waf_vendor);
    try testing.expectEqual(null, page.clearance);
    try testing.expect(page.elapsed_ms >= challenge_stall_ms and page.elapsed_ms < challenge_stall_ms + 3_000);
}

test "通れない検査と、押されるのを待つ部品は、長く待たずに返す" {
    const io = testing.io;
    for ([_]struct { []const u8, types.WafVendor, u64 }{
        .{ "[\"<script>var dd={'rt':'c','t':'bv','host':'geo.captcha-delivery.com'}</script>\",\"https://a.example/\",\"text/html\",403]", .datadome, 1_000 },
        .{ "[\"<script src='https://challenges.cloudflare.com/turnstile/v0/api.js'></script>\",\"https://a.example/\",\"text/html\",200]", .none, 5_000 },
    }) |case| {
        var fake: FakeChrome = try .start();
        defer fake.deinit();
        fake.stuck_document, const vendor, const max_ms = case;
        fake.draws_late = true;
        var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
        var b = fake.browser();
        var page = try b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 30_000 });
        defer page.deinit();
        try task.await(io);
        try testing.expectEqual(vendor, page.waf_vendor);
        try testing.expect(page.elapsed_ms < max_ms);
        // 時計を進めると、部品が通らなくなる。
        try testing.expect(std.mem.find(u8, fake.log.items, "Emulation.setVirtualTimePolicy") == null);
    }
}

test "枠だけで静止したページは一度だけ時計を進め、本文のあるページでは進めない" {
    const io = testing.io;
    for ([_]bool{ true, false }) |draws_late| {
        var fake: FakeChrome = try .start();
        defer fake.deinit();
        fake.draws_late = draws_late;
        var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
        var b = fake.browser();
        var page = try b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 8_000 });
        defer page.deinit();
        try task.await(io);
        try testing.expectEqual(@as(usize, @intFromBool(draws_late)), std.mem.count(u8, fake.log.items, "Emulation.setVirtualTimePolicy\n"));
        // 短い文書は、初めに検査ページかどうかを見て、静止したときと進めた後にも読む。
        try testing.expectEqual(@as(usize, if (draws_late) 3 else 1), std.mem.count(u8, fake.log.items, "readDocument\n"));
        try testing.expect(page.elapsed_ms < 3_000);
    }
}

test "文書が入れ替わったら、分離ワールドを作り直して読む" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    fake.replaces_document = true;
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var page = try b.fetch(testing.allocator, "http://a.example/", .{ .timeout_ms = 5_000 });
    defer page.deinit();
    try task.await(io);
    try testing.expectEqual(@as(u32, 2), fake.world);
    try testing.expectEqualStrings("<html>本文</html>", page.html);
}

test "セレクタに合う要素が現れるまで待ち、現れなければ型付きの失敗を返す" {
    const io = testing.io;
    const Case = struct { misses: u32, reply: []const u8 = "true", want: ?FetchError = null };
    for ([_]Case{
        .{ .misses = 3 },
        .{ .misses = 1_000, .want = error.SelectorNotFound },
        .{ .misses = 0, .reply = "\"invalid\"", .want = error.InvalidSelector },
    }) |case| {
        var fake: FakeChrome = try .start();
        defer fake.deinit();
        fake.selector_misses = case.misses;
        fake.selector_reply = case.reply;
        var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
        var b = fake.browser();
        const options: FetchOptions = .{ .timeout_ms = 1_500, .wait_for_selector = "#late" };
        if (case.want) |want| {
            try testing.expectError(want, b.fetch(testing.allocator, "http://a.example/", options));
        } else {
            var page = try b.fetch(testing.allocator, "http://a.example/", options);
            defer page.deinit();
            try testing.expectEqual(@as(u32, 0), fake.selector_misses);
        }
        try task.await(io);
    }
    try testing.expectEqual(types.FailKind.timeout, failKind(error.SelectorNotFound));
    try testing.expectEqual(types.FailKind.invalid_url, failKind(error.InvalidSelector));
}

test "セレクタは文字列の外へ出られない" {
    const script = try Session.selectorScript(testing.allocator, "a[title=\"x\"]\\\n\"); steal(); (\"");
    defer testing.allocator.free(script);
    try testing.expect(std.mem.find(u8, script, "querySelector(\"a[title=\\\"x\\\"]\\\\\\n\\\"); steal(); (\\\"\")") != null);
    try testing.expectError(error.InvalidSelector, Session.selectorScript(testing.allocator, "\xff"));
}

test "ヘッダは開いた origin だけに、Cookie はそのコンテキストだけに渡す" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    fake.paused_urls = &.{ "https://a.example/app.js", "https://cdn.example/lib.js", "http://a.example/plain.js", "https://a.example.evil.example/x.js" };
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var page = try b.fetch(testing.allocator, "https://a.example/", .{
        .timeout_ms = 5_000,
        .extra_headers = &.{ "X-Key: dummy", "x-old: new" },
        .extra_cookie = "a=1; b=x=y",
    });
    defer page.deinit();
    try task.await(io);

    const log = fake.log.items;
    // 本文の画像(最初に止まった要求)と app.js のうち、中身を通す app.js だけ。
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "dummy\"}"));
    try testing.expect(std.mem.find(u8, log, "{\"requestId\":\"https://a.example/app.js\",\"headers\":[{\"name\":\"Accept\",\"value\":\"a\"},{\"name\":\"X-Key\",\"value\":\"dummy\"},{\"name\":\"x-old\",\"value\":\"new\"}]}") != null);
    try testing.expect(std.mem.find(u8, log, "{\"requestId\":\"https://cdn.example/lib.js\"}") != null);
    for ([_][]const u8{ "\"name\":\"a\",\"value\":\"1\"", "\"name\":\"b\",\"value\":\"x=y\"" }) |cookie| {
        try testing.expect(std.mem.find(u8, log, cookie) != null);
    }
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "\"url\":\"https://a.example/\",\"path\":\"/\",\"secure\":true}"));
    try testing.expect(std.mem.find(u8, log, "Network.enable") == null);
    // 呼び出し側の Cookie を、通過の証しとして保存させない。
    try testing.expectEqual(null, page.clearance);
}

test "ヘッダは https への格上げでは送り、格下げや別の origin へは送らない" {
    try testing.expect(sharesOrigin("https://a.example/", "https://a.example/x?y"));
    try testing.expect(sharesOrigin("http://a.example/", "https://a.example/"));
    for ([_][]const u8{ "http://a.example/", "https://a.example:8443/", "https://www.a.example/", "https://b.example/?https://a.example/", "data:,x" }) |url| {
        try testing.expect(!sharesOrigin("https://a.example/", url));
    }
}

test "送れないヘッダと Cookie は、Chrome に渡す前に断る" {
    var b: Browser = undefined;
    b.io = testing.io;
    for ([_][]const u8{ "no-colon", ": v", "a b: v", "X: a\r\nY: b", "X: \xff", "Cookie: a=1", "Host: evil.test", "proxy-authorization: Basic eA==" }) |line| {
        try testing.expectError(error.InvalidHeader, b.fetch(testing.allocator, "https://a.example/", .{ .extra_headers = &.{line} }));
    }
    for ([_][]const u8{ "novalue", "=v", "a=1\nb=2" }) |text| {
        try testing.expectError(error.InvalidHeader, b.fetch(testing.allocator, "https://a.example/", .{ .extra_cookie = text }));
    }
}

test "上流プロキシはその取得のコンテキストだけに付け、Chrome に資格情報を見せない" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    try testing.expectError(error.InvalidUpstreamProxy, b.fetch(testing.allocator, "https://a.example/", .{ .upstream_proxy = "https://u:hidden@p.example:1" }));
    var page = try b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000, .upstream_proxy = "socks5h://u:hidden@127.0.0.1:9" });
    defer page.deinit();
    try task.await(io);
    try testing.expect(std.mem.find(u8, fake.log.items, "\"proxyServer\":\"http://127.0.0.1:") != null);
    try testing.expect(std.mem.find(u8, fake.log.items, "\"proxyBypassList\":\"<-loopback>\"") != null);
    try testing.expect(std.mem.find(u8, fake.log.items, "hidden") == null);
    try testing.expectEqual(null, page.clearance);
}

test "上流プロキシのせいで開けなければ ProxyFailed を返し、開けたページは印を付けて返す" {
    const io = testing.io;
    // つながらない上流と、つながった後に黙る上流。
    const silent_address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var silent = try silent_address.listen(io, .{});
    defer silent.deinit(io);
    var buf: [64]u8 = undefined;
    const silent_url = try std.mem.print(&buf, "http://127.0.0.1:{d}", .{silent.socket.address.getPort()});
    const Case = struct { upstream: []const u8, reply: []const u8, opened: bool = false };
    for ([_]Case{
        .{ .upstream = "http://127.0.0.1:1", .reply = "{\"errorText\":\"net::ERR_TUNNEL_CONNECTION_FAILED\"}" },
        .{ .upstream = silent_url, .reply = "{\"errorText\":\"net::ERR_TUNNEL_CONNECTION_FAILED\"}" },
        .{ .upstream = "http://127.0.0.1:1", .reply = "{\"frameId\":\"T\"}", .opened = true },
    }) |case| {
        var fake: FakeChrome = try .start();
        defer fake.deinit();
        fake.uses_proxy = true;
        fake.navigate_reply = case.reply;
        var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
        var b = fake.browser();
        const started = nowMs(io);
        const outcome = b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 2_000, .upstream_proxy = case.upstream });
        try task.await(io);
        if (case.opened) {
            var page = try outcome;
            defer page.deinit();
            try testing.expect(page.upstream_failed);
        } else try testing.expectError(error.ProxyFailed, outcome);
        // 取り直す時間が残っている。
        try testing.expect(nowMs(io) - started < 1_500);
    }
}

test "保存した Cookie を開く前に入れ、終わった後の Cookie を書き出す" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    fake.cookies_reply =
        \\{"cookies":[{"name":"sid","value":"new","domain":".a.example","path":"/x","expires":1900000000.5,"httpOnly":true,"secure":true,"sameSite":"Lax"},
        \\{"name":"tmp","value":"","domain":"a.example","path":"/","expires":-1,"httpOnly":false,"secure":false},
        \\{"name":"part","value":"p","domain":"b.example","path":"/","expires":-1,"partitionKey":{"topLevelSite":"https://a.example","hasCrossSiteAncestor":true}},
        \\{"name":"opaque","value":"p","domain":"b.example","path":"/","expires":-1,"partitionKeyOpaque":true}]}
    ;
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var page = try b.fetch(testing.allocator, "https://a.example/", .{
        .timeout_ms = 5_000,
        .cookies = &.{
            .{ .url = "https://a.example/", .cookie = .{ .name = "sid", .value = "old", .domain = ".a.example", .expires = 1900000000 } },
            .{ .url = "https://a.example/", .cookie = .{ .name = "tmp", .value = "t", .domain = "a.example" } },
        },
        .export_cookies = true,
    });
    defer page.deinit();
    try task.await(io);

    const log = fake.log.items;
    const command = std.mem.find(u8, log, "Storage.setCookies\n{\"cookies\":[{\"name\":\"sid\",\"value\":\"old\"").?;
    try testing.expect(command < std.mem.find(u8, log, "Page.navigate\n").?);
    const sent = log[command..][0..std.mem.findScalarPos(u8, log[command..], "Storage.setCookies\n".len, '\n').?];
    for ([_][]const u8{ "\"name\":\"tmp\"", "\"domain\":\".a.example\"", "\"browserContextId\":\"C\"" }) |part| {
        try testing.expect(std.mem.find(u8, sent, part) != null);
    }

    try testing.expectEqualDeep(@as([]const state.Cookie, &.{
        .{ .name = "sid", .value = "new", .domain = ".a.example", .path = "/x", .expires = 1900000000, .http_only = true, .secure = true },
        .{ .name = "tmp", .value = "", .domain = "a.example" },
        .{ .name = "part", .value = "p", .domain = "b.example", .partition_site = "https://a.example", .cross_site_ancestor = true },
    }), page.cookies);
    try testing.expectEqual(null, page.clearance);
}

test "ヘッダを足した取得の証しは、ほかの取得へ渡さない" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    var page = try b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000, .extra_headers = &.{"Authorization: Bearer dummy"} });
    defer page.deinit();
    try task.await(io);
    try testing.expectEqual(null, page.clearance);
}

test "プロキシが断ったホストは、回線の失敗と区別する" {
    const io = testing.io;
    var proxy: *ssrf_proxy.Proxy = try .start(testing.allocator);
    defer proxy.deinit();
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(proxy.port) };
    const stream = try address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll("CONNECT localhost:443 HTTP/1.1\r\n\r\n");
    var buf: [128]u8 = undefined;
    var reader = stream.reader(io, &buf);
    try testing.expect(std.mem.startsWith(u8, try reader.interface.takeDelimiterInclusive('\n'), "HTTP/1.1 403"));

    var fake: FakeChrome = try .start();
    defer fake.deinit();
    fake.navigate_reply = "{\"errorText\":\"net::ERR_TUNNEL_CONNECTION_FAILED\"}";
    fake.proxy = proxy;
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    const failure = b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000 });
    try testing.expectError(error.BlockedAddress, failure);
    try testing.expectEqual(types.FailKind.invalid_url, failKind(error.BlockedAddress));
    try task.await(io);
}

test "開けなかったときも型付きの失敗を返し、コンテキストと空きを戻す" {
    const io = testing.io;
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    fake.navigate_reply = "{\"errorText\":\"net::ERR_NAME_NOT_RESOLVED\"}";
    var task = try io.concurrent(FakeChrome.run, .{ &fake, io });
    var b = fake.browser();
    try testing.expectError(error.NameNotResolved, b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 5_000 }));
    try task.await(io);
    try testing.expectEqual(@as(usize, 1), b.slots.permits);
    try testing.expectError(error.InvalidUrl, b.fetch(testing.allocator, "file:///etc/passwd", .{}));
}

test "空きがなければ期限で諦める" {
    var fake: FakeChrome = try .start();
    defer fake.deinit();
    var b = fake.browser();
    b.slots.permits = 0;
    try testing.expectError(error.Timeout, b.fetch(testing.allocator, "https://a.example/", .{ .timeout_ms = 30 }));
}
