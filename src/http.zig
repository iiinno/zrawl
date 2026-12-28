//! Chrome 154 の TLS/HTTP2/HTTP3 指紋で取得する HTTP クライアント。

const std = @import("std");
const c = @import("c_curl.zig");
const headers = @import("headers.zig");
const idn = @import("idn.zig");
const proxy_url = @import("proxy.zig");
const ssrf_proxy = @import("ssrf_proxy.zig");
const sys = @import("sys.zig");
const state = @import("state.zig");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;

pub const Response = types.HttpResponse;

pub const Error = error{
    OutOfMemory,
    /// curl の初期化に失敗した、または impersonate の名前がライブラリにない。
    CurlSetup,
    InvalidUrl,
    /// Cookie に制御文字が入っている(ヘッダ注入の防止)。
    InvalidCookie,
    /// User-Agent か Accept が空、または制御文字が入っている。追加ヘッダが `headers.parse` に通らない。
    InvalidHeader,
    /// プロキシの URL を読めない。
    InvalidProxy,
    /// 宛先の名前解決がプロキシに移るので、`public_only` の保証と両立しない。
    ProxyWithPublicOnly,
    /// プロキシにつながらない、認証を断られた、または `proxy_response_timeout_ms` までに応答がない。
    /// このプロキシは休ませるとよい。
    ProxyFailed,
    /// プロキシは動いているが、宛先につなげなかった。別のプロキシからならつながることがある。
    ProxyTargetFailed,
    /// 接続先またはリダイレクト先が内部アドレスだった。
    BlockedAddress,
    Timeout,
    ResolveFailed,
    TlsFailed,
    TooManyRedirects,
    HeadersTooLarge,
    BodyTooLarge,
    NetworkFailed,
};

const default_connect_timeout_ms = 10_000;

/// 同梱の libcurl-impersonate が持つ中で最も新しい版の名前。TLS と HTTP/2 の特徴も既定ヘッダもこれで決まる。
/// 2026-12-27 に、Chrome を断った Reuters は Firefox に、ZOZO とユニクロは iPhone の Safari に答えた。
fn profileOf(identity: types.Identity) [:0]const u8 {
    return switch (identity) {
        .chrome => "chrome154:yes",
        .firefox => "firefox160:yes",
        .safari_ios => "safari270_ios:yes",
    };
}

/// `identity` で送る User-Agent。ページの `navigator.userAgent` を作る側は、これに合わせる。
pub fn userAgentOf(identity: types.Identity) [:0]const u8 {
    return switch (identity) {
        .chrome => default_user_agent,
        .firefox => "Mozilla/5.0 (X11; Linux x86_64; rv:160.0) Gecko/20100101 Firefox/160.0",
        .safari_ios => "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Mobile/15E148 Safari/604.1",
    };
}

pub const default_user_agent = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36";
/// 本文がこれを超えたら、上限までの場所を一度に取る。
const large_body = 1024 * 1024;

pub const Options = struct {
    identity: types.Identity = .chrome,
    /// 内部アドレスへの接続を、名前解決した後の IP で拒否する。
    public_only: bool = true,
    connect_timeout_ms: u31 = default_connect_timeout_ms,
    timeout_ms: u31 = 30_000,
    max_redirects: u31 = 10,
    /// 展開後の本文の上限。
    max_body_bytes: usize = 32 * 1024 * 1024,
    max_header_bytes: usize = 256 * 1024,
};

pub const FetchOptions = struct {
    /// 前の取得と違えば、接続も TLS セッションも Cookie も引き継がない。
    identity: types.Identity = .chrome,
    /// `a=1; b=2` の形。別ホストへのリダイレクトには送られない。
    /// 秘密情報なので、ログやエラーに出さないこと。
    cookie_header: ?[]const u8 = null,
    /// impersonate の User-Agent を置き換える。WAF を通過した Cookie は、発行を受けた UA と一緒に送る。
    /// Chrome の UA なら、`Sec-CH-UA` の版と OS もそれに合わせる。
    user_agent_override: ?[]const u8 = null,
    /// impersonate の Accept を置き換える。JSON API などで使う。
    accept_header: ?[]const u8 = null,
    /// Markdown を返せるサーバー(Cloudflare の Markdown for Agents など)に、HTML より優先して頼む。
    /// 対応していなければ HTML が返るので、`isMarkdown` で見分ける。`accept_header` があれば、そちらを使う。
    prefer_markdown: bool = false,
    /// あれば GET でなく POST にする。別オリジンへのリダイレクトには本文を送らず、GET で追う。
    post: ?Post = null,
    /// 上流プロキシの URL。認証情報を含んでよい。null なら直接つなぎ、環境変数のプロキシも使わない。
    /// `Options.public_only` とは併用できない。
    proxy: ?[]const u8 = null,
    /// プロキシからの最初の応答を待つ上限。過ぎたら `error.ProxyFailed`。応答が届いた後は効かない。
    /// 平文の宛先や SOCKS では、宛先が遅いだけの場合と区別できない。代わりのプロキシがあるときだけ
    /// 指定し、最後の候補では null にすること。
    proxy_response_timeout_ms: ?u31 = null,
    /// 利用者が足す `Name: Value`。使える名前は `headers.isForbidden` で決まる。同じ名前なら、impersonate の値や他の項目より優先する。
    /// `User-Agent` 以外は、別オリジンへのリダイレクトには送らない。同じホストの http から https への
    /// 格上げには送る。`extra_cookie` も同じ。値は秘密情報として扱う。
    extra_headers: []const []const u8 = &.{},
    /// 利用者が足す Cookie。`cookie_header` と合わせて送り、同じ名前ならこちらを使う。
    extra_cookie: ?[]const u8 = null,
    /// 保存したセッション。`sent` を curl に預け、送り先は curl がリダイレクトのたびに選ぶ。取得できたら
    /// `after` に終わったときの一覧が入る。`resetForReuse` の後の最初の取得で使うこと。
    jar: ?*state.Jar = null,
};

pub const Post = struct {
    body: []const u8,
    /// `extra_headers` に `Content-Type` があれば、そちらを使う。
    content_type: []const u8 = "application/json",
};

const markdown_accept: []const u8 = "text/markdown, text/html;q=0.9, */*;q=0.8";
/// ホストを直してやり直す回数の上限。http から https と、www の有無で 2 回までは普通に起きる。
const max_idn_redirects = 3;

// c_curl.zig に無い宣言。値は同梱の curl/curl.h と一致させる。
const OPT_USERAGENT: c.Option = 10018;
const OPT_HTTPHEADER: c.Option = 10023;
const OPT_POSTFIELDS: c.Option = 10015;
const OPT_POSTFIELDSIZE: c.Option = 60;
const OPT_HTTPGET: c.Option = 80;
const OPT_FRESH_CONNECT: c.Option = 74;
const OPT_PROXYUSERNAME: c.Option = 10175;
const OPT_PROXYPASSWORD: c.Option = 10176;
const OPT_NOPROXY: c.Option = 10177;
const INFO_REDIRECT_URL: c.Info = 0x100000 + 31;
const INFO_REDIRECT_COUNT: c.Info = 0x200000 + 20;
const INFO_HTTP_CONNECTCODE: c.Info = 0x200000 + 22;
const INFO_PROXY_ERROR: c.Info = 0x200000 + 59;
const E_COULDNT_RESOLVE_PROXY: c.Code = 5;
const E_COULDNT_CONNECT: c.Code = 7;
const E_GOT_NOTHING: c.Code = 52;
const E_RECV_ERROR: c.Code = 56;
const E_PROXY: c.Code = 97;
/// SOCKS プロキシが伝えてくる、宛先側の失敗(RFC 1928 6)。
const PX_REPLY_CONNECTION_REFUSED = 19;
const PX_REPLY_HOST_UNREACHABLE = 21;
const PX_REPLY_NETWORK_UNREACHABLE = 22;
const PX_REPLY_TTL_EXPIRED = 24;
const no_follow: c_long = 0;
/// `struct curl_slist`。curl は読むだけなので、自分の領域を渡せる。
const HeaderList = extern struct { data: [*:0]const u8, next: ?*const HeaderList };
const Multi = opaque {};
/// `struct CURLMsg`。
const MultiMessage = extern struct { kind: c_int, easy: *c.CURL, data: extern union { pointer: ?*anyopaque, result: c.Code } };
extern "c" fn curl_multi_init() ?*Multi;
extern "c" fn curl_multi_cleanup(multi: *Multi) c_int;
extern "c" fn curl_multi_add_handle(multi: *Multi, handle: *c.CURL) c_int;
extern "c" fn curl_multi_remove_handle(multi: *Multi, handle: *c.CURL) c_int;
extern "c" fn curl_multi_perform(multi: *Multi, running: *c_int) c_int;
extern "c" fn curl_multi_poll(multi: *Multi, extra: ?*anyopaque, extra_len: c_uint, timeout_ms: c_int, ready: ?*c_int) c_int;
extern "c" fn curl_multi_info_read(multi: *Multi, left: *c_int) ?*const MultiMessage;

/// `HttpClient.route` の、プロキシを使わないときの値。
const direct_route = 0;

/// 接続・TLS セッション・受け取った Cookie を fetch の間で使い回す。プロキシを替えると、すべて捨てる。
/// 別の取得に使い回すときは、先に `resetForReuse` を呼ぶ。
/// 同じ HttpClient を複数のスレッドから同時に使わないこと。
pub const HttpClient = struct {
    gpa: std.mem.Allocator,
    handle: *c.CURL,
    /// プロキシの応答に期限を付けた取得の接続を持つ。期限のない取得の接続は `handle` が持つ。
    multi: ?*Multi = null,
    identity: types.Identity,
    public_only: bool,
    connect_timeout_ms: u31,
    timeout_ms: u31,
    max_redirects: u31,
    max_body_bytes: usize,
    max_header_bytes: usize,
    /// `handle` が使うプロキシの URL のハッシュ。
    route: u64 = direct_route,
    /// 内部アドレスへ直接つないだ接続が残っているかもしれない。
    opened_internal: bool = false,
    /// 残っている内部への接続が、リダイレクトなしで取った 1 つの宛先だけのものなら、そのオリジン。
    internal_origin: ?u64 = null,

    pub fn init(gpa: std.mem.Allocator, options: Options) Error!HttpClient {
        var self: HttpClient = .{
            .gpa = gpa,
            .handle = undefined,
            .identity = options.identity,
            .public_only = options.public_only,
            .connect_timeout_ms = options.connect_timeout_ms,
            .timeout_ms = options.timeout_ms,
            .max_redirects = options.max_redirects,
            .max_body_bytes = options.max_body_bytes,
            .max_header_bytes = options.max_header_bytes,
        };
        self.handle = try self.newHandle(null);
        return self;
    }

    fn newHandle(self: *const HttpClient, proxy: ?proxy_url.ProxyUrl) Error!*c.CURL {
        const handle = c.curl_easy_init() orelse return error.CurlSetup;
        errdefer c.curl_easy_cleanup(handle);

        // impersonate は他の設定を上書きするので最初に置く。
        try set(handle, c.OPT_IMPERSONATE, profileOf(self.identity).ptr);
        try set(handle, c.OPT_ACCEPT_ENCODING, @as([*:0]const u8, ""));
        try set(handle, c.OPT_FOLLOWLOCATION, c.FOLLOW_SAFE);
        try set(handle, c.OPT_MAXREDIRS, @as(c_long, self.max_redirects));
        try set(handle, c.OPT_PROTOCOLS_STR, @as([*:0]const u8, "http,https"));
        try set(handle, c.OPT_REDIR_PROTOCOLS_STR, @as([*:0]const u8, "http,https"));
        try set(handle, c.OPT_CONNECTTIMEOUT_MS, @as(c_long, self.connect_timeout_ms));
        try set(handle, c.OPT_TIMEOUT_MS, @as(c_long, self.timeout_ms));
        try set(handle, c.OPT_NOSIGNAL, @as(c_long, 1));
        // 既定の 16 KiB では、1 ページを読むのに何度も受信とコールバックを繰り返す。
        try set(handle, c.OPT_BUFFERSIZE, @as(c_long, 64 * 1024));
        try setProxy(handle, proxy);
        // 空文字列は、ファイルを読まずに Cookie の受け渡しだけを有効にする。
        try set(handle, c.OPT_COOKIEFILE, @as([*:0]const u8, ""));
        // 版を固定しないと、Chrome と同じく DNS の HTTPS レコードを見て HTTP/3 を選ぶ。
        // impersonate の既定のままだと、平文の HTTP に Chrome が送らない `Upgrade: h2c` が付く。
        try set(handle, c.OPT_HTTP_VERSION, c.HTTP_VERSION_NONE);
        try set(handle, c.OPT_WRITEFUNCTION, @as(*const c.DataFn, onBody));
        try set(handle, c.OPT_HEADERFUNCTION, @as(*const c.DataFn, onHeader));
        try set(handle, c.OPT_OPENSOCKETFUNCTION, self.openSocketFn());
        return handle;
    }

    fn openSocketFn(self: *const HttpClient) *const c.OpenSocketFn {
        return if (self.public_only) openPublicSocket else openAnySocket;
    }

    /// 前の取得の Cookie と時間の上限を持ち越さないようにする。使い回す前に必ず呼ぶ。
    /// 内部アドレスへの接続が残っていれば、それも捨てる。つないだままの接続には、開くときの検査が働かない。
    /// 次に取る `url` がその接続と同じ宛先なら、利用者が自分で頼んだ相手なので残す。
    pub fn resetForReuse(self: *HttpClient, url: []const u8, timeout_ms: u31) Error!void {
        self.timeout_ms = timeout_ms;
        self.connect_timeout_ms = @min(timeout_ms, default_connect_timeout_ms);
        const keeps_internal = self.internal_origin != null and self.internal_origin == originHash(url);
        if (self.opened_internal and !keeps_internal) return self.replaceHandle(null, direct_route);
        try set(self.handle, c.OPT_COOKIELIST, @as([*:0]const u8, "ALL"));
        try set(self.handle, c.OPT_TIMEOUT_MS, @as(c_long, self.timeout_ms));
        try set(self.handle, c.OPT_CONNECTTIMEOUT_MS, @as(c_long, self.connect_timeout_ms));
    }

    /// 出口が変わったら handle ごと作り直し、接続・TLS セッション・Cookie から前の出口と結び付けられないようにする。
    /// 接続の使い回しで認証情報の違いまで見るかどうかは、curl の版に任せない。
    fn useRoute(self: *HttpClient, url: ?[]const u8) Error!void {
        const text = url orelse {
            if (self.route != direct_route) try self.replaceHandle(null, direct_route);
            return;
        };
        if (self.public_only) return error.ProxyWithPublicOnly;
        const proxy = proxy_url.parse(text) catch return error.InvalidProxy;
        const route = @max(std.hash.Wyhash.hash(0, text), direct_route + 1);
        if (self.route != route) try self.replaceHandle(proxy, route);
    }

    fn replaceHandle(self: *HttpClient, proxy: ?proxy_url.ProxyUrl, route: u64) Error!void {
        const handle = try self.newHandle(proxy);
        self.closeHandles();
        self.handle = handle;
        self.multi = null;
        self.route = route;
        self.opened_internal = false;
        self.internal_origin = null;
    }

    fn closeHandles(self: *HttpClient) void {
        c.curl_easy_cleanup(self.handle);
        if (self.multi) |multi| _ = curl_multi_cleanup(multi);
    }

    pub fn deinit(self: *HttpClient) void {
        self.closeHandles();
        self.* = undefined;
    }

    /// 戻り値は `freeResponse(client.gpa, response)` で解放する。
    /// 4xx・5xx もエラーにせず、`status` に入れて返す。
    pub fn fetch(self: *HttpClient, url: []const u8, options: FetchOptions) Error!Response {
        if (hasControlByte(url)) return error.InvalidUrl;
        var url_z = try asciiUrl(self.gpa, url);
        defer self.gpa.free(url_z);

        for (options.extra_headers) |line| _ = try headers.parse(line);
        const cookie_z = try joinCookies(self.gpa, options);
        defer if (cookie_z) |cookie| freeSecret(self.gpa, cookie);

        // 同梱の Chrome と Firefox の既定値は別の OS を名乗る。Safari は既定値のままでよく、上書きすると HTTP/1.1 でのヘッダ名の大文字と小文字が変わる。
        const own_user_agent: ?[]const u8 = if (options.identity == .safari_ios) null else userAgentOf(options.identity);
        const user_agent_z: ?[:0]u8 = if (findHeader(options.extra_headers, "User-Agent") orelse options.user_agent_override orelse own_user_agent) |user_agent| blk: {
            if (user_agent.len == 0 or hasControlByte(user_agent)) return error.InvalidHeader;
            break :blk try self.gpa.dupeSentinel(u8, user_agent, 0);
        } else null;
        defer if (user_agent_z) |user_agent| self.gpa.free(user_agent);
        var hints_buffer: [ClientHints.max_len]u8 = undefined;
        const hints: ?ClientHints = if (user_agent_z) |user_agent| .init(&hints_buffer, user_agent) else null;

        const accept_value = options.accept_header orelse if (options.prefer_markdown) markdown_accept else null;
        if (accept_value) |accept| if (accept.len == 0 or hasControlByte(accept)) return error.InvalidHeader;
        var posting = options.post;
        var lines: HeaderLines = try .init(self.gpa, options.extra_headers, accept_value, hints, posting);
        defer lines.deinit(self.gpa);

        if (options.identity != self.identity) {
            self.identity = options.identity;
            try self.replaceHandle(null, direct_route);
        }
        try self.useRoute(options.proxy);
        if (options.jar) |jar| {
            for (jar.sent) |cookie| try self.importCookie(cookie);
            try self.exportCookies(&jar.before);
        }
        // curl に追わせると、追加ヘッダを別のホストにも送り、内部アドレスの検査ではプロキシのアドレスを見る。
        // Cookie も、同じホストなら https から http への格下げで送ってしまう。POST の本文も別のホストへ送り直す。
        const follow_here = options.proxy != null or options.extra_headers.len > 0 or options.extra_cookie != null or options.post != null;
        const response_limit_ms = if (options.proxy != null) options.proxy_response_timeout_ms else null;

        var transfer: Transfer = .{
            .gpa = self.gpa,
            .max_body_bytes = self.max_body_bytes,
            .max_header_bytes = self.max_header_bytes,
            .answer_deadline_ms = if (response_limit_ms) |limit| sys.monotonicMs() + limit else null,
        };
        defer transfer.deinit();
        var error_buffer: [c.ERROR_SIZE]u8 = @splat(0);

        // プロキシ自身が内部にあるのは構わない。
        var sole_origin: ?u64 = null;
        defer if (options.proxy == null and transfer.opened_internal) {
            const only_this = !self.opened_internal or self.internal_origin == sole_origin;
            self.internal_origin = if (only_this) sole_origin else null;
            self.opened_internal = true;
        };

        try set(self.handle, c.OPT_URL, url_z.ptr);
        try set(self.handle, c.OPT_COOKIE, @as(?[*:0]const u8, if (cookie_z) |cookie| cookie.ptr else null));
        try set(self.handle, OPT_USERAGENT, @as(?[*:0]const u8, if (user_agent_z) |user_agent| user_agent.ptr else null));
        // curl はリストを複製しないので、この関数を抜ける前に外す。
        defer _ = c.curl_easy_setopt(self.handle, OPT_HTTPHEADER, @as(?*const HeaderList, null));
        try set(self.handle, OPT_HTTPHEADER, lines.head());
        // 本文も複製されない。次の取得が GET に戻るよう、抜ける前に外す。
        defer if (options.post != null) self.stopPosting() catch {};
        if (options.post) |post| {
            const len = std.math.cast(c_long, post.body.len) orelse return error.BodyTooLarge;
            try set(self.handle, OPT_POSTFIELDSIZE, len);
            try set(self.handle, OPT_POSTFIELDS, post.body.ptr);
        }
        try set(self.handle, c.OPT_WRITEDATA, &transfer);
        try set(self.handle, c.OPT_HEADERDATA, &transfer);
        try set(self.handle, c.OPT_OPENSOCKETDATA, &transfer);
        try set(self.handle, c.OPT_ERRORBUFFER, &error_buffer);
        defer _ = c.curl_easy_setopt(self.handle, c.OPT_ERRORBUFFER, @as(?[*]u8, null));

        defer self.restoreFirstRequest();
        if (follow_here) try set(self.handle, c.OPT_FOLLOWLOCATION, no_follow);
        var code = try self.perform(&transfer);
        var elapsed_us = self.totalTimeUs();

        var first_url: ?[:0]u8 = null;
        defer if (first_url) |first| self.gpa.free(first);
        const starts_internal = self.opened_internal or transfer.opened_internal;
        var redirects: u31 = 0;
        while (follow_here and code == c.E_OK) : (redirects += 1) {
            const next = try self.redirectTarget() orelse break;
            if (first_url == null) first_url = url_z else self.gpa.free(url_z);
            url_z = next;
            if (redirects == self.max_redirects) return error.TooManyRedirects;
            const remaining_ms = @as(i64, self.timeout_ms) - @divTrunc(elapsed_us, std.time.us_per_ms);
            if (remaining_ms <= 0) return error.Timeout;

            const trusted = keepsSecrets(first_url.?, url_z);
            if (!trusted and options.proxy != null) {
                // 名前の解決先はプロキシにしか分からない。URL だけで分かるものは断る。
                if (ssrf_proxy.isInternalHost(hostOf(url_z) orelse return error.InvalidUrl)) return error.BlockedAddress;
            }
            // 公開の宛先から始まったなら、同じホストでも、名前の解決先が内部に変わることがある。
            const guarded = options.proxy == null and !(trusted and starts_internal);
            const status = self.responseStatus();
            if (posting != null and (!trusted or (status != 307 and status != 308))) {
                posting = null;
                try self.stopPosting();
            }
            const next_lines: HeaderLines = try .init(self.gpa, if (trusted) options.extra_headers else &.{}, accept_value, hints, posting);
            lines.deinit(self.gpa);
            lines = next_lines;

            try set(self.handle, OPT_HTTPHEADER, lines.head());
            try set(self.handle, c.OPT_URL, url_z.ptr);
            try set(self.handle, c.OPT_COOKIE, @as(?[*:0]const u8, if (trusted and cookie_z != null) cookie_z.?.ptr else null));
            try set(self.handle, c.OPT_TIMEOUT_MS, @as(c_long, @intCast(remaining_ms)));
            try set(self.handle, c.OPT_OPENSOCKETFUNCTION, if (guarded) openPublicSocket else self.openSocketFn());
            try set(self.handle, OPT_FRESH_CONNECT, @as(c_long, @intFromBool(guarded and starts_internal)));
            transfer.body.clearRetainingCapacity();
            code = try self.perform(&transfer);
            elapsed_us += self.totalTimeUs();
        }
        for (0..max_idn_redirects) |_| {
            // macOS と Windows の curl は自分で変換を試み、できないホストを URL の間違いとして返す。
            if (code != c.E_COULDNT_RESOLVE_HOST and code != c.E_URL_MALFORMAT) break;
            const next = try self.idnRedirect() orelse break;
            self.gpa.free(url_z);
            url_z = next;
            const remaining_ms = @as(i64, self.timeout_ms) - @divTrunc(elapsed_us, std.time.us_per_ms);
            if (remaining_ms <= 0) return error.Timeout;
            // curl から見ると新しい取得になる。リダイレクトと同じく、Cookie を渡さず、内部アドレスを拒否する。
            try set(self.handle, c.OPT_URL, url_z.ptr);
            try set(self.handle, c.OPT_COOKIE, @as(?[*:0]const u8, null));
            try set(self.handle, c.OPT_TIMEOUT_MS, @as(c_long, @intCast(remaining_ms)));
            try set(self.handle, c.OPT_OPENSOCKETFUNCTION, @as(*const c.OpenSocketFn, openPublicSocket));
            code = try self.perform(&transfer);
            elapsed_us += self.totalTimeUs();
        }
        if (code != c.E_OK) {
            if (transfer.failure) |failure| return failure;
            if (options.proxy) |proxy| if (self.proxyFailure(code, proxy, &transfer)) |failure| return failure;
            return classify(code, &transfer, &error_buffer);
        }
        // 平文の要求では、認証を断るプロキシの応答がそのまま返る。
        if (options.proxy != null and self.responseStatus() == 407) return error.ProxyFailed;

        if (options.jar) |jar| try self.exportCookies(&jar.after);
        const response = try self.finish(&transfer, elapsed_us);
        if (redirects == 0 and self.redirectCount() == 0) sole_origin = originHash(url_z);
        return response;
    }

    /// Netscape 形式の 1 行にして渡す。項目を区切るタブは `Cookie.validate` が断っている。
    fn importCookie(self: *HttpClient, cookie: state.Cookie) Error!void {
        const line = try std.fmt.allocPrintSentinel(self.gpa, "{s}{s}\t{s}\t{s}\t{s}\t{d}\t{s}\t{s}", .{
            if (cookie.http_only) http_only_prefix else "",
            cookie.domain,
            if (std.mem.startsWith(u8, cookie.domain, ".")) "TRUE" else "FALSE",
            cookie.path,
            if (cookie.secure) "TRUE" else "FALSE",
            cookie.expires orelse 0,
            cookie.name,
            cookie.value,
        }, 0);
        defer freeSecret(self.gpa, line);
        try set(self.handle, c.OPT_COOKIELIST, line.ptr);
    }

    /// `into` を、いま curl が持つ一覧に置き換える。
    fn exportCookies(self: *HttpClient, into: *state.State) Error!void {
        into.cookies.clearRetainingCapacity();
        var list: ?*c.SList = null;
        if (c.curl_easy_getinfo(self.handle, c.INFO_COOKIELIST, &list) != c.E_OK) return error.OutOfMemory;
        defer c.curl_slist_free_all(list);
        defer {
            var node = list;
            while (node) |n| : (node = n.next) std.crypto.secureZero(u8, std.mem.span(n.data));
        }
        var node = list;
        while (node) |n| : (node = n.next) {
            const cookie = parseCookieLine(std.mem.span(n.data)) orelse continue;
            // 期限は `State.absorb` が見る。
            into.put(cookie, 0) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidCookie => {},
            };
        }
    }

    /// curl は、`Location` にある日本語などのホストを変換しないまま名前解決して失敗する。
    /// 止まった URL のホストが変換できるものなら、直した URL を返す。
    fn idnRedirect(self: *HttpClient) Error!?[:0]u8 {
        var effective_url: ?[*:0]const u8 = null;
        _ = c.curl_easy_getinfo(self.handle, c.INFO_EFFECTIVE_URL, &effective_url);
        const stopped_at = std.mem.span(effective_url orelse return null);
        const ascii = try asciiUrl(self.gpa, stopped_at);
        if (!std.mem.eql(u8, ascii, stopped_at)) return ascii;
        self.gpa.free(ascii);
        return null;
    }

    /// リダイレクトの応答なら、次の URL を返す。戻り値は呼び出し側が解放する。
    fn redirectTarget(self: *HttpClient) Error!?[:0]u8 {
        var target: ?[*:0]const u8 = null;
        _ = c.curl_easy_getinfo(self.handle, INFO_REDIRECT_URL, &target);
        return try asciiUrl(self.gpa, std.mem.span(target orelse return null));
    }

    fn stopPosting(self: *HttpClient) Error!void {
        try set(self.handle, OPT_POSTFIELDS, @as(?[*]const u8, null));
        try set(self.handle, OPT_HTTPGET, @as(c_long, 1));
    }

    /// `answer_deadline_ms` があれば、自分で時刻を見ながら転送を進める。curl には、プロキシの応答だけを
    /// 待つ上限がない。`CURLOPT_CONNECTTIMEOUT_MS` は、トンネルが開いた後の宛先との TLS まで数える。
    fn perform(self: *HttpClient, transfer: *const Transfer) Error!c.Code {
        const deadline = transfer.answer_deadline_ms orelse return c.curl_easy_perform(self.handle);
        const multi = self.multi orelse curl_multi_init() orelse return error.CurlSetup;
        self.multi = multi;
        if (curl_multi_add_handle(multi, self.handle) != 0) return error.CurlSetup;
        defer _ = curl_multi_remove_handle(multi, self.handle);
        while (true) {
            var running: c_int = 0;
            if (curl_multi_perform(multi, &running) != 0) return error.NetworkFailed;
            if (running == 0) break;
            const left = if (transfer.answered) std.time.ms_per_s else deadline - sys.monotonicMs();
            if (left <= 0) return error.ProxyFailed;
            if (curl_multi_poll(multi, null, 0, @intCast(@min(left, std.time.ms_per_s)), null) != 0) return error.NetworkFailed;
        }
        var remaining: c_int = 0;
        const message = curl_multi_info_read(multi, &remaining) orelse return error.NetworkFailed;
        return message.data.result;
    }

    /// 失敗がプロキシのせいか、プロキシから先のせいかを見分ける。どちらとも言えなければ null。
    fn proxyFailure(self: *HttpClient, code: c.Code, proxy: []const u8, transfer: *const Transfer) ?Error {
        switch (code) {
            E_COULDNT_RESOLVE_PROXY => return error.ProxyFailed,
            c.E_OPERATION_TIMEDOUT => {
                return if (transfer.answer_deadline_ms != null and !transfer.answered) error.ProxyFailed else null;
            },
            E_PROXY => return switch (self.infoLong(INFO_PROXY_ERROR)) {
                PX_REPLY_CONNECTION_REFUSED,
                PX_REPLY_HOST_UNREACHABLE,
                PX_REPLY_NETWORK_UNREACHABLE,
                PX_REPLY_TTL_EXPIRED,
                => error.ProxyTargetFailed,
                else => error.ProxyFailed,
            },
            // SOCKS では、黙って閉じたのは宛先かもしれない。
            E_GOT_NOTHING, E_RECV_ERROR => if (!transfer.answered) {
                const scheme = (proxy_url.parse(proxy) catch unreachable).scheme; // `useRoute` が検査している。
                return if (scheme == .socks5h) null else error.ProxyFailed;
            },
            else => {},
        }
        const connect_status = self.infoLong(INFO_HTTP_CONNECTCODE);
        // 宛先の不調を伝えられるのは、プロキシが動いているからである(RFC 9110 15.6.3)。
        if (connect_status == 502 or connect_status == 504) return error.ProxyTargetFailed;
        return if (connect_status >= 300 or code == E_COULDNT_CONNECT) error.ProxyFailed else null;
    }

    fn infoLong(self: *HttpClient, info: c.Info) c_long {
        var value: c_long = 0;
        _ = c.curl_easy_getinfo(self.handle, info, &value);
        return value;
    }

    fn restoreFirstRequest(self: *HttpClient) void {
        _ = c.curl_easy_setopt(self.handle, c.OPT_TIMEOUT_MS, @as(c_long, self.timeout_ms));
        _ = c.curl_easy_setopt(self.handle, c.OPT_OPENSOCKETFUNCTION, self.openSocketFn());
        _ = c.curl_easy_setopt(self.handle, c.OPT_FOLLOWLOCATION, c.FOLLOW_SAFE);
        _ = c.curl_easy_setopt(self.handle, OPT_FRESH_CONNECT, @as(c_long, 0));
    }

    fn responseStatus(self: *HttpClient) u16 {
        return std.math.cast(u16, self.infoLong(c.INFO_RESPONSE_CODE)) orelse 0;
    }

    fn totalTimeUs(self: *HttpClient) i64 {
        var elapsed_us: i64 = 0;
        _ = c.curl_easy_getinfo(self.handle, c.INFO_TOTAL_TIME_T, &elapsed_us);
        return elapsed_us;
    }

    fn redirectCount(self: *HttpClient) c_long {
        var count: c_long = 0;
        _ = c.curl_easy_getinfo(self.handle, INFO_REDIRECT_COUNT, &count);
        return count;
    }

    fn finish(self: *HttpClient, transfer: *Transfer, elapsed_us: i64) Error!Response {
        var effective_url: ?[*:0]const u8 = null;
        var content_type_ptr: ?[*:0]const u8 = null;
        _ = c.curl_easy_getinfo(self.handle, c.INFO_EFFECTIVE_URL, &effective_url);
        _ = c.curl_easy_getinfo(self.handle, c.INFO_CONTENT_TYPE, &content_type_ptr);

        const final_url = try self.gpa.dupe(u8, if (effective_url) |p| std.mem.span(p) else "");
        errdefer self.gpa.free(final_url);
        const content_type = try self.gpa.dupe(u8, if (content_type_ptr) |p| std.mem.span(p) else "");
        errdefer self.gpa.free(content_type);
        const headers_raw = try transfer.headers.toOwnedSlice(self.gpa);
        errdefer self.gpa.free(headers_raw);
        const body = try transfer.body.toOwnedSlice(self.gpa);

        return .{
            .status = self.responseStatus(),
            .final_url = final_url,
            .content_type = content_type,
            .headers_raw = headers_raw,
            .body = body,
            .elapsed_ms = @intCast(@divTrunc(elapsed_us, std.time.us_per_ms)),
        };
    }
};

const http_only_prefix = "#HttpOnly_";

/// curl が書き出す Netscape 形式の 1 行。文字列は `line` を指す。
fn parseCookieLine(line: []const u8) ?state.Cookie {
    const http_only = std.mem.startsWith(u8, line, http_only_prefix);
    var fields = std.mem.splitScalar(u8, if (http_only) line[http_only_prefix.len..] else line, '\t');
    var parts: [7][]const u8 = undefined;
    for (&parts) |*part| part.* = fields.next() orelse return null;
    const domain, _, const path, const secure, const expires, const name, const value = parts;
    const at = std.fmt.parseInt(i64, expires, 10) catch return null;
    return .{
        .name = name,
        .value = value,
        .domain = domain,
        .path = path,
        .expires = if (at == 0) null else at,
        .http_only = http_only,
        .secure = std.mem.eql(u8, secure, "TRUE"),
    };
}

/// 環境変数のプロキシは決して使わない。利用者が選んでいない経路になり、接続先の IP も検査できない。
fn setProxy(handle: *c.CURL, proxy: ?proxy_url.ProxyUrl) Error!void {
    try set(handle, OPT_NOPROXY, @as([*:0]const u8, ""));
    const p = proxy orelse return set(handle, c.OPT_PROXY, @as([*:0]const u8, ""));
    var server: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&server);
    p.writeServer(&w) catch return error.InvalidProxy;
    w.writeByte(0) catch return error.InvalidProxy;
    try set(handle, c.OPT_PROXY, w.buffered().ptr);

    // URL に入れて渡すと、パスワードの中の記号の読み方が curl と食い違う。
    var secret: [2 * proxy_url.max_credential]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    const credentials = p.credentials(&secret) orelse return;
    var text: [proxy_url.max_credential + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &text);
    for ([_]c.Option{ OPT_PROXYUSERNAME, OPT_PROXYPASSWORD }, [_][]const u8{ credentials.username, credentials.password }) |option, value| {
        const value_z = std.mem.printSentinel(&text, "{s}", .{value}, 0) catch return error.InvalidProxy;
        try set(handle, option, value_z.ptr);
    }
}

/// `lines` は `headers.parse` で確かめてあること。
fn findHeader(lines: []const []const u8, name: []const u8) ?[]const u8 {
    for (lines) |line| {
        const header = headers.parse(line) catch unreachable;
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// UA を替えたときに impersonate の値と食い違うヘッダ。Chrome は 3 つともすべての要求に付ける。
const ClientHints = struct {
    lines: [3][]const u8,

    /// `lines` の合計の上限。
    const max_len = 256;

    /// デスクトップの Chrome の UA でなければ null。Edge などは名乗るブランドが違い、UA からは決められない。
    fn init(buffer: *[max_len]u8, user_agent: []const u8) ?ClientHints {
        for ([_][]const u8{ "Edg/", "OPR/", "Mobile", "Android" }) |other| if (std.mem.find(u8, user_agent, other) != null) return null;
        const platform = for ([_][2][]const u8{ .{ "(X11; Linux", "Linux" }, .{ "(Windows NT", "Windows" }, .{ "(Macintosh", "macOS" } }) |known| {
            if (std.mem.find(u8, user_agent, known[0]) != null) break known[1];
        } else return null;
        _, const version = std.mem.cut(u8, user_agent, " Chrome/") orelse return null;
        const major = std.fmt.parseInt(u16, version[0 .. std.mem.findScalar(u8, version, '.') orelse return null], 10) catch return null;

        var w: std.Io.Writer = .fixed(buffer);
        writeBrands(&w, major) catch unreachable;
        const brands_len = w.end;
        w.print("sec-ch-ua-platform: \"{s}\"", .{platform}) catch unreachable;
        return .{ .lines = .{ buffer[0..brands_len], "sec-ch-ua-mobile: ?0", w.buffered()[brands_len..] } };
    }

    /// 偽のブランドの名前と版、3 つの並び順は、版の番号だけで決まる
    /// (Chromium の components/embedder_support/user_agent_utils.cc)。
    fn writeBrands(w: *std.Io.Writer, major: u16) std.Io.Writer.Error!void {
        const symbols = " (:-./);=?_";
        const fake_versions = [_][]const u8{ "8", "99", "24" };
        // 偽、Chromium、Google Chrome の置き場所。
        const orders = [_][3]u8{ .{ 0, 1, 2 }, .{ 0, 2, 1 }, .{ 1, 0, 2 }, .{ 1, 2, 0 }, .{ 2, 0, 1 }, .{ 2, 1, 0 } };
        const order = orders[major % orders.len];
        try w.writeAll("sec-ch-ua: ");
        for (0..3) |place| {
            if (place > 0) try w.writeAll(", ");
            if (order[0] == place) {
                try w.print("\"Not{c}A{c}Brand\";v=\"{s}\"", .{ symbols[major % symbols.len], symbols[(major + 1) % symbols.len], fake_versions[major % fake_versions.len] });
            } else try w.print("\"{s}\";v=\"{d}\"", .{ if (order[1] == place) "Chromium" else "Google Chrome", major });
        }
    }
};

/// curl に渡すヘッダの一覧。User-Agent は専用の設定で送るので含めない。
const HeaderLines = struct {
    nodes: []HeaderList,
    len: usize = 0,
    /// すべての行の本体。追加ヘッダは秘密情報を含む。
    text: []u8,

    const type_name = "Content-Type: ";
    const accept_name = "Accept: ";
    /// `js_dom.zig` の `navigator` と `chrome.zig` の起動フラグも、同じ言語を名乗る。
    const accept_language = "Accept-Language: en-US,en;q=0.9,ja;q=0.8";

    fn init(gpa: std.mem.Allocator, extra: []const []const u8, accept: ?[]const u8, hints: ?ClientHints, post: ?Post) Error!HeaderLines {
        var text_len = type_name.len + (if (post) |p| p.content_type.len else 0) + 1 + accept_name.len + (if (accept) |value| value.len else 0) + 1 + accept_language.len + 1;
        for (extra) |line| text_len += line.len + 1;
        const hint_lines: []const []const u8 = if (hints) |*found| &found.lines else &.{};
        for (hint_lines) |line| text_len += line.len + 1;
        const nodes = try gpa.alloc(HeaderList, extra.len + hint_lines.len + 3);
        errdefer gpa.free(nodes);
        var lines: HeaderLines = .{ .nodes = nodes, .text = try gpa.alloc(u8, text_len) };
        var w: std.Io.Writer = .fixed(lines.text);

        for (extra) |line| {
            const header = headers.parse(line) catch unreachable; // `fetch` が検査している。
            if (std.ascii.eqlIgnoreCase(header.name, "User-Agent")) continue;
            // curl は、値のない `Name:` を「送らない」と読む。空の値を送るには `Name;` と書く。
            lines.add(&w, &.{if (header.value.len == 0) header.name else line}, if (header.value.len == 0) ";" else "");
        }
        for (hint_lines) |line| lines.add(&w, &.{line}, "");
        if (post) |p| if (findHeader(extra, "Content-Type") == null) lines.add(&w, &.{ type_name, p.content_type }, "");
        if (accept) |value| if (findHeader(extra, "Accept") == null) lines.add(&w, &.{ accept_name, value }, "");
        if (findHeader(extra, "Accept-Language") == null) lines.add(&w, &.{accept_language}, "");
        return lines;
    }

    fn add(lines: *HeaderLines, w: *std.Io.Writer, parts: []const []const u8, end: []const u8) void {
        const start = w.end;
        for (parts) |part| w.writeAll(part) catch unreachable;
        w.writeAll(end) catch unreachable;
        w.writeByte(0) catch unreachable;
        lines.nodes[lines.len] = .{ .data = @ptrCast(lines.text[start..].ptr), .next = null };
        if (lines.len > 0) lines.nodes[lines.len - 1].next = &lines.nodes[lines.len];
        lines.len += 1;
    }

    fn head(lines: *const HeaderLines) ?*const HeaderList {
        return if (lines.len == 0) null else &lines.nodes[0];
    }

    fn deinit(lines: *HeaderLines, gpa: std.mem.Allocator) void {
        gpa.free(lines.nodes);
        freeSecret(gpa, lines.text);
    }
};

/// 利用者の Cookie、`cookie_header` の順につなぐ。後ろにある同じ名前のものは送らない。どれもなければ null。
fn joinCookies(gpa: std.mem.Allocator, options: FetchOptions) Error!?[:0]u8 {
    if (options.extra_cookie == null and options.cookie_header == null) return null;
    const sources = [_][]const u8{ options.extra_cookie orelse "", options.cookie_header orelse "" };

    var max_len: usize = 0;
    for (sources) |source| {
        if (hasControlByte(source)) return error.InvalidCookie;
        // `a=1;b=2` は、区切りに空白が入って伸びる。
        max_len += source.len + std.mem.countScalar(u8, source, ';') + 2;
    }
    const buf = try gpa.alloc(u8, max_len);
    defer freeSecret(gpa, buf);
    var w: std.Io.Writer = .fixed(buf);
    for (sources, 0..) |source, i| {
        var pairs = std.mem.splitScalar(u8, source, ';');
        while (pairs.next()) |raw| {
            const pair = std.mem.trim(u8, raw, " ");
            if (pair.len == 0) continue;
            if (i > 0 and hasCookie(sources[0], cookieName(pair))) continue;
            w.print("{s}{s}", .{ if (w.end == 0) "" else "; ", pair }) catch unreachable;
        }
    }
    return try gpa.dupeSentinel(u8, w.buffered(), 0);
}

fn hasCookie(cookies: []const u8, name: []const u8) bool {
    var pairs = std.mem.splitScalar(u8, cookies, ';');
    while (pairs.next()) |pair| if (std.mem.eql(u8, cookieName(std.mem.trim(u8, pair, " ")), name)) return true;
    return false;
}

fn cookieName(pair: []const u8) []const u8 {
    return pair[0 .. std.mem.findScalar(u8, pair, '=') orelse pair.len];
}

fn freeSecret(gpa: std.mem.Allocator, secret: anytype) void {
    std.crypto.secureZero(u8, secret);
    gpa.free(secret);
}

/// `from` に宛てた追加ヘッダと Cookie を `to` にも送ってよいか。同じオリジンか、同じホストの
/// http から https への格上げに限る。読めない URL には送らない。
pub fn keepsSecrets(from: []const u8, to: []const u8) bool {
    const from_host = hostOf(from) orelse return false;
    const to_host = hostOf(to) orelse return false;
    if (!std.ascii.eqlIgnoreCase(from_host, to_host)) return false;
    const from_port = portOf(from, from_host) orelse return false;
    const to_port = portOf(to, to_host) orelse return false;
    if (isHttps(from) == isHttps(to)) return from_port == to_port;
    return isHttps(to) and from_port == 80 and to_port == 443;
}

/// スキーム・ホスト・ポートが同じ URL なら同じ値。読めない URL では null。
fn originHash(url: []const u8) ?u64 {
    const host = hostOf(url) orelse return null;
    var hasher: std.hash.Wyhash = .init(portOf(url, host) orelse return null);
    hasher.update(if (isHttps(url)) "s" else "p");
    for (host) |byte| hasher.update(&.{std.ascii.toLower(byte)});
    return hasher.final();
}

fn isHttps(url: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(url, "https://");
}

/// `host` は `hostOf(url)` の結果で、`url` の一部を指していること。
pub fn portOf(url: []const u8, host: []const u8) ?u16 {
    const host_end = @intFromPtr(host.ptr) - @intFromPtr(url.ptr) + host.len;
    const after = std.mem.cutPrefix(u8, url[host_end..], "]") orelse url[host_end..];
    const text = after[0 .. std.mem.findAny(u8, after, "/?#") orelse after.len];
    if (text.len <= 1) return if (isHttps(url)) 443 else 80;
    return std.fmt.parseInt(u16, text[1..], 10) catch null;
}

pub fn freeResponse(gpa: std.mem.Allocator, response: Response) void {
    gpa.free(response.final_url);
    gpa.free(response.content_type);
    gpa.free(response.headers_raw);
    gpa.free(response.body);
}

/// 応答の `content_type` が Markdown か。
pub fn isMarkdown(content_type: []const u8) bool {
    const end = std.mem.findScalar(u8, content_type, ';') orelse content_type.len;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, content_type[0..end], " \t"), "text/markdown");
}

fn asciiUrl(gpa: std.mem.Allocator, url: []const u8) Error![:0]u8 {
    return idn.toAsciiUrl(gpa, url) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidHost => error.InvalidUrl,
    };
}

pub fn failKind(err: Error) types.FailKind {
    return switch (err) {
        error.Timeout => .timeout,
        // 指定の誤りは、段を上げても直らない。
        error.InvalidUrl, error.BlockedAddress, error.InvalidProxy, error.ProxyWithPublicOnly, error.InvalidHeader, error.InvalidCookie => .invalid_url,
        else => .network_error,
    };
}

const Transfer = struct {
    gpa: std.mem.Allocator,
    max_body_bytes: usize,
    max_header_bytes: usize,
    /// 最後の応答のヘッダだけを持つ。
    headers: std.ArrayList(u8) = .empty,
    body: std.ArrayList(u8) = .empty,
    /// `Content-Length` の値。なければ 0。
    told_length: usize = 0,
    /// コールバックが転送を止めた理由。
    failure: ?Error = null,
    refused_address: bool = false,
    opened_internal: bool = false,
    /// プロキシの最初の応答を待つ期限。
    answer_deadline_ms: ?i64 = null,
    /// 応答のヘッダが 1 行でも届いた。プロキシ自身が `CONNECT` に返したものも数える。
    answered: bool = false,

    fn deinit(self: *Transfer) void {
        self.headers.deinit(self.gpa);
        self.body.deinit(self.gpa);
    }

    /// curl には、受け取った長さと違う値を返すと転送が止まる。
    fn append(self: *Transfer, list: *std.ArrayList(u8), data: []const u8, limit: usize, too_large: Error) usize {
        if (data.len > limit - list.items.len) {
            self.failure = too_large;
            return 0;
        }
        list.appendSlice(self.gpa, data) catch {
            self.failure = error.OutOfMemory;
            return 0;
        };
        return data.len;
    }
};

fn onBody(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const transfer: *Transfer = @ptrCast(@alignCast(userdata.?));
    if (transfer.body.capacity == 0) {
        // 圧縮された本文では、知らされた長さより長くなる。足りない分は、下で伸ばす。長さが分かれば、その分だけ取る。
        // 上限まで取ると malloc が毎回新しいページを OS からもらい、写すたびにページフォールトが起きる。
        transfer.body.ensureTotalCapacityPrecise(transfer.gpa, @min(transfer.told_length, transfer.max_body_bytes)) catch {};
    }
    // 少しずつ伸ばすと、大きな本文を何度も写し直す。書かないページは実メモリを使わない。
    // 取れなければ、ふだんどおりに伸ばす。
    if (transfer.body.items.len >= large_body and transfer.body.unusedCapacitySlice().len < size * nmemb)
        transfer.body.ensureTotalCapacityPrecise(transfer.gpa, transfer.max_body_bytes) catch {};
    return transfer.append(&transfer.body, ptr[0 .. size * nmemb], transfer.max_body_bytes, error.BodyTooLarge);
}

fn onHeader(ptr: [*]const u8, size: usize, nmemb: usize, userdata: ?*anyopaque) callconv(.c) usize {
    const transfer: *Transfer = @ptrCast(@alignCast(userdata.?));
    transfer.answered = true;
    const line = ptr[0 .. size * nmemb];
    // リダイレクトや 103 Early Hints の後には、次の応答のステータス行が来る。
    if (std.mem.startsWith(u8, line, "HTTP/")) {
        transfer.headers.clearRetainingCapacity();
        transfer.told_length = 0;
    }
    if (std.ascii.startsWithIgnoreCase(line, "content-length:"))
        transfer.told_length = std.fmt.parseInt(usize, std.mem.trim(u8, line["content-length:".len..], " \t\r\n"), 10) catch 0;
    return transfer.append(&transfer.headers, line, transfer.max_header_bytes, error.HeadersTooLarge);
}

/// 名前解決の後、リダイレクトのたびに呼ばれるので、DNS リバインディングも防げる。
fn openPublicSocket(clientp: ?*anyopaque, _: c_int, address: *c.SockAddr) callconv(.c) c.Socket {
    if (!isPublicAddress(address)) {
        const transfer: *Transfer = @ptrCast(@alignCast(clientp.?));
        transfer.refused_address = true;
        return c.SOCKET_BAD;
    }
    return openSocket(address);
}

/// どこへでもつなぐが、内部アドレスへつないだことは覚えておく。
fn openAnySocket(clientp: ?*anyopaque, _: c_int, address: *c.SockAddr) callconv(.c) c.Socket {
    if (!isPublicAddress(address)) {
        const transfer: *Transfer = @ptrCast(@alignCast(clientp.?));
        transfer.opened_internal = true;
    }
    return openSocket(address);
}

fn isPublicAddress(address: *const c.SockAddr) bool {
    const raw: [*]const u8 = @ptrCast(&address.addr);
    return switch (address.family) {
        std.c.AF.INET => ssrf_proxy.isPublicIp4(raw[4..8].*),
        std.c.AF.INET6 => ssrf_proxy.isPublicIp6(raw[8..24].*),
        else => false,
    };
}

fn openSocket(address: *const c.SockAddr) c.Socket {
    return sys.openSocket(address.family, address.socktype, address.protocol, .blocking);
}

fn classify(code: c.Code, transfer: *const Transfer, error_buffer: []const u8) Error {
    if (transfer.refused_address) return error.BlockedAddress;
    if (std.mem.find(u8, error_buffer, "SSRF protection") != null) return error.BlockedAddress;
    return switch (code) {
        c.E_UNSUPPORTED_PROTOCOL, c.E_URL_MALFORMAT => error.InvalidUrl,
        c.E_COULDNT_RESOLVE_HOST => error.ResolveFailed,
        c.E_OUT_OF_MEMORY => error.OutOfMemory,
        c.E_OPERATION_TIMEDOUT => error.Timeout,
        c.E_SSL_CONNECT_ERROR, c.E_PEER_FAILED_VERIFICATION => error.TlsFailed,
        c.E_TOO_MANY_REDIRECTS => error.TooManyRedirects,
        else => error.NetworkFailed,
    };
}

fn set(handle: *c.CURL, option: c.Option, value: anytype) Error!void {
    return switch (c.curl_easy_setopt(handle, option, value)) {
        c.E_OK => {},
        c.E_OUT_OF_MEMORY => error.OutOfMemory,
        else => error.CurlSetup,
    };
}

fn hasControlByte(text: []const u8) bool {
    for (text) |byte| if (std.ascii.isControl(byte)) return true;
    return false;
}

const testing = std.testing;

test {
    _ = headers;
    _ = idn;
    _ = proxy_url;
}

/// 1 本の接続で、用意した応答を順に返すサーバー。
const TestServer = struct {
    listener: sys.Socket,
    port: u16,
    responses: []const []const u8,
    /// HTTP の前に行う SOCKS5 のやり取り。
    handshake: []const Exchange = &.{},
    handshake_buffer: [256]u8 = undefined,
    handshake_len: usize = 0,
    thread: std.Thread = undefined,
    request_buffer: [8192]u8 = undefined,
    /// 最後に受け取ったリクエスト。
    request: []const u8 = "",

    const Exchange = struct { receive: usize, send: []const u8 };

    fn start(self: *TestServer, responses: []const []const u8) !void {
        return self.startSocks(&.{}, responses);
    }

    fn startSocks(self: *TestServer, handshake: []const Exchange, responses: []const []const u8) !void {
        const listener = try sys.listenLoopback(4, .blocking);
        self.* = .{ .listener = listener.socket, .port = listener.port, .responses = responses, .handshake = handshake };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
    }

    fn stop(self: *TestServer) void {
        self.thread.join();
        sys.close(self.listener);
    }

    fn serve(self: *TestServer) void {
        const conn = sys.acceptWithin(self.listener, 5_000);
        if (conn == sys.no_socket) return;
        defer sys.close(conn);
        for (self.handshake) |step| {
            const end = self.handshake_len + step.receive;
            while (self.handshake_len < end) {
                const n = sys.recv(conn, self.handshake_buffer[self.handshake_len..end]);
                if (n <= 0) return;
                self.handshake_len += @intCast(n);
            }
            _ = sys.send(conn, step.send);
        }
        for (self.responses) |response| {
            var len: usize = 0;
            while (std.mem.find(u8, self.request_buffer[0..len], "\r\n\r\n") == null) {
                const n = sys.recv(conn, self.request_buffer[len..]);
                if (n <= 0) return;
                len += @intCast(n);
            }
            self.request = self.request_buffer[0..len];
            _ = sys.send(conn, response);
        }
        // クライアントが切るまで接続を保つ。
        var rest: [64]u8 = undefined;
        while (sys.recv(conn, &rest) > 0) {}
    }

    fn proxyUrl(self: *const TestServer, buffer: []u8, comptime prefix: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, prefix ++ "127.0.0.1:{d}", .{self.port}) catch unreachable;
    }

    fn url(self: *const TestServer, buffer: []u8, path: []const u8) []const u8 {
        return std.fmt.bufPrint(buffer, "http://127.0.0.1:{d}{s}", .{ self.port, path }) catch unreachable;
    }
};

fn expectFetchError(expected: Error, options: Options, response: []const u8) !void {
    var server: TestServer = undefined;
    try server.start(&.{response});
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, options);
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    try testing.expectError(expected, client.fetch(server.url(&buffer, "/"), .{}));
}

test "本文・ヘッダ・メタ情報を集め、Chrome 154 として名乗る" {
    var server: TestServer = undefined;
    try server.start(&.{"HTTP/1.1 404 Not Found\r\nContent-Type: text/html; charset=utf-8\r\nX-Test: yes\r\nContent-Length: 5\r\n\r\nhello"});
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();

    var buffer: [64]u8 = undefined;
    const url = server.url(&buffer, "/page");
    const response = try client.fetch(url, .{ .cookie_header = "a=1; b=2" });
    defer freeResponse(testing.allocator, response);

    try testing.expectEqual(404, response.status);
    try testing.expectEqualStrings("hello", response.body);
    try testing.expectEqualStrings(url, response.final_url);
    try testing.expectEqualStrings("text/html; charset=utf-8", response.content_type);
    try testing.expect(std.mem.startsWith(u8, response.headers_raw, "HTTP/1.1 404 Not Found\r\n"));
    try testing.expect(std.mem.find(u8, response.headers_raw, "X-Test: yes\r\n") != null);

    for ([_][]const u8{
        "GET /page HTTP/1.1\r\n",
        "User-Agent: " ++ default_user_agent ++ "\r\n",
        "\"Google Chrome\";v=\"154\"",
        "Accept-Encoding: gzip, deflate, br, zstd\r\n",
        "Cookie: a=1; b=2\r\n",
    }) |expected| try testing.expect(std.mem.find(u8, server.request, expected) != null);
    try testing.expect(std.mem.find(u8, server.request, "h2c") == null);
}

test "名乗りごとに違う User-Agent を送り、替えたら Cookie を引き継がない" {
    const answer = "HTTP/1.1 200 OK\r\nConnection: close\r\nSet-Cookie: seen=1\r\nContent-Length: 2\r\n\r\nok";
    var client: HttpClient = try .init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    inline for (comptime std.meta.tags(types.Identity)) |identity| {
        var server: TestServer = undefined;
        try server.start(&.{answer});
        defer server.stop();
        var url_buffer: [64]u8 = undefined;
        freeResponse(testing.allocator, try client.fetch(server.url(&url_buffer, "/"), .{ .identity = identity }));
        errdefer std.debug.print("{s}\n", .{server.request});
        try testing.expect(std.ascii.findIgnoreCase(server.request, "User-Agent: " ++ comptime userAgentOf(identity)) != null);
        try testing.expect(std.ascii.findIgnoreCase(server.request, "\r\nCookie:") == null);
    }
}

test "リダイレクトに従い、最後の応答だけを返し、途中の Cookie を引き継ぐ" {
    var server: TestServer = undefined;
    try server.start(&.{
        "HTTP/1.1 302 Found\r\nLocation: /final\r\nSet-Cookie: seen=1\r\nX-Hop: first\r\nContent-Length: 4\r\n\r\ngone",
        "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();

    var buffer: [64]u8 = undefined;
    const response = try client.fetch(server.url(&buffer, "/start"), .{});
    defer freeResponse(testing.allocator, response);

    try testing.expectEqual(200, response.status);
    try testing.expectEqualStrings("ok", response.body);
    try testing.expect(std.mem.endsWith(u8, response.final_url, "/final"));
    try testing.expect(std.mem.find(u8, response.headers_raw, "X-Hop") == null);
    try testing.expect(std.mem.find(u8, server.request, "Cookie: seen=1\r\n") != null);
}

fn headerCount(request: []const u8, name: []const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitSequence(u8, request, "\r\n");
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) count += 1;
    }
    return count;
}

test "Cookie・User-Agent・Accept を置き換え、次の fetch には持ち越さない" {
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var server: TestServer = undefined;
    try server.start(&.{ ok, ok });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    const replaced = [_][]const u8{
        "Cookie: cf_clearance=dummy\r\n",
        "User-Agent: Mozilla/5.0 Chrome/158.0.0.0\r\n",
        "Accept: application/json\r\n",
    };
    for ([_]FetchOptions{ .{
        .cookie_header = "cf_clearance=dummy",
        .user_agent_override = "Mozilla/5.0 Chrome/158.0.0.0",
        .accept_header = "application/json",
    }, .{} }, [_]bool{ true, false }) |options, overridden| {
        var buffer: [64]u8 = undefined;
        const response = try client.fetch(server.url(&buffer, "/"), options);
        defer freeResponse(testing.allocator, response);

        for (replaced) |line| try testing.expectEqual(overridden, std.mem.find(u8, server.request, line) != null);
        try testing.expectEqual(!overridden, std.mem.find(u8, server.request, "Chrome/154.0.0.0") != null);
        try testing.expectEqual(1, headerCount(server.request, "User-Agent"));
        try testing.expectEqual(1, headerCount(server.request, "Accept"));
        try testing.expect(std.mem.find(u8, server.request, "Accept-Encoding: gzip, deflate, br, zstd\r\n") != null);
    }
}

test "UA を Chrome の別の版に替えると、Sec-CH-UA の版と OS もそろい、次の fetch には持ち越さない" {
    var server: TestServer = undefined;
    try server.start(&.{ ok_response, ok_response });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    const linux_ua = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36";
    for ([_]FetchOptions{
        .{ .cookie_header = "cf_clearance=dummy", .user_agent_override = linux_ua },
        .{},
    }, [_][3][]const u8{
        .{ "User-Agent: " ++ linux_ua, "sec-ch-ua: \"Chromium\";v=\"158\", \"Not.A/Brand\";v=\"24\", \"Google Chrome\";v=\"158\"", "sec-ch-ua-platform: \"Linux\"" },
        .{ "User-Agent: " ++ default_user_agent, "\"Google Chrome\";v=\"154\"", "sec-ch-ua-platform: \"Linux\"" },
    }) |options, expected| {
        var buffer: [64]u8 = undefined;
        freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/"), options));
        for (expected) |text| try expectSent(server.request, text);
        for ([_][]const u8{ "User-Agent", "sec-ch-ua", "sec-ch-ua-mobile", "sec-ch-ua-platform", "Accept-Language" }) |name| {
            try testing.expectEqual(1, headerCount(server.request, name));
        }
    }
    try expectNotSent(server.request, "158");
}

test "Sec-CH-UA のブランドは、libcurl-impersonate が実物から写した値と一致する" {
    for ([_]struct { u16, []const u8 }{
        .{ 142, "\"Chromium\";v=\"142\", \"Google Chrome\";v=\"142\", \"Not_A Brand\";v=\"99\"" },
        .{ 145, "\"Not:A-Brand\";v=\"99\", \"Google Chrome\";v=\"145\", \"Chromium\";v=\"145\"" },
        .{ 146, "\"Chromium\";v=\"146\", \"Not-A.Brand\";v=\"24\", \"Google Chrome\";v=\"146\"" },
        .{ 150, "\"Not;A=Brand\";v=\"8\", \"Chromium\";v=\"150\", \"Google Chrome\";v=\"150\"" },
        .{ 151, "\"Not=A?Brand\";v=\"99\", \"Google Chrome\";v=\"151\", \"Chromium\";v=\"151\"" },
        .{ 152, "\"Chromium\";v=\"152\", \"Not?A_Brand\";v=\"24\", \"Google Chrome\";v=\"152\"" },
        .{ 154, "\"Chromium\";v=\"154\", \"Google Chrome\";v=\"154\", \"Not A(Brand\";v=\"99\"" },
    }) |known| {
        var buffer: [ClientHints.max_len]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try ClientHints.writeBrands(&w, known[0]);
        try testing.expectEqualStrings(known[1], w.buffered()["sec-ch-ua: ".len..]);
    }
    var buffer: [ClientHints.max_len]u8 = undefined;
    for ([_][]const u8{
        "Mine/2.0",
        "Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0",
        "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/154.0.0.0 Safari/537.36 Edg/154.0.0.0",
        "Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/154.0.0.0 Mobile Safari/537.36",
        "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/x.0 Safari/537.36",
    }) |user_agent| try testing.expectEqual(null, ClientHints.init(&buffer, user_agent));
}

test "Markdown を優先して頼み、返ってきた形式を見分ける" {
    var server: TestServer = undefined;
    try server.start(&.{
        "HTTP/1.1 200 OK\r\nContent-Type: Text/Markdown; charset=utf-8\r\nContent-Length: 4\r\n\r\n# ok",
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 2\r\n\r\nok",
    });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    for ([_]FetchOptions{
        .{ .prefer_markdown = true },
        .{ .prefer_markdown = true, .accept_header = "application/json" },
    }, [_][]const u8{
        "Accept: text/markdown, text/html;q=0.9, */*;q=0.8\r\n",
        "Accept: application/json\r\n",
    }, [_]bool{ true, false }) |options, accept_line, markdown| {
        var buffer: [64]u8 = undefined;
        const response = try client.fetch(server.url(&buffer, "/"), options);
        defer freeResponse(testing.allocator, response);
        try testing.expect(std.mem.find(u8, server.request, accept_line) != null);
        try testing.expectEqual(1, headerCount(server.request, "Accept"));
        try testing.expectEqual(markdown, isMarkdown(response.content_type));
    }
    try testing.expect(!isMarkdown(""));
    try testing.expect(!isMarkdown("text/markdownish"));
}

test "JSON を POST し、次の取得は GET に戻る" {
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var server: TestServer = undefined;
    try server.start(&.{ ok, ok });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/api"), .{ .post = .{ .body = "{\"id\":1}" } }));
    for ([_][]const u8{ "POST /api HTTP/1.1\r\n", "Content-Type: application/json\r\n", "Content-Length: 8\r\n" }) |line| {
        try testing.expect(std.mem.find(u8, server.request, line) != null);
    }
    freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/next"), .{}));
    try testing.expect(std.mem.find(u8, server.request, "GET /next HTTP/1.1\r\n") != null);
    try testing.expect(std.mem.find(u8, server.request, "Content-Type:") == null);
}

test "POST の本文は、同じオリジンへの 307 にだけ送り直す" {
    const ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
    var other: TestServer = undefined;
    try other.start(&.{ok});
    defer other.stop();
    var other_url: [64]u8 = undefined;
    var away: [128]u8 = undefined;
    var server: TestServer = undefined;
    try server.start(&.{
        "HTTP/1.1 307 Temporary Redirect\r\nLocation: /again\r\nContent-Length: 0\r\n\r\n",
        ok,
        try std.fmt.bufPrint(&away, "HTTP/1.1 307 Temporary Redirect\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{other.url(&other_url, "/away")}),
    });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const post: Post = .{ .body = "q=secret", .content_type = "application/x-www-form-urlencoded" };
    freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/a"), .{ .post = post }));
    try expectSent(server.request, "POST /again HTTP/1.1\r\n");
    try expectSent(server.request, "Content-Type: application/x-www-form-urlencoded\r\n");
    // 別のポートは別のオリジン。127.0.0.1 から始まっても、移った先の内部アドレスは開かない。
    try testing.expectError(error.BlockedAddress, client.fetch(server.url(&buffer, "/b"), .{ .post = post }));
    try testing.expect(std.mem.find(u8, other.request, "secret") == null);
}

test "全角のホストを ASCII に直して接続する" {
    var server: TestServer = undefined;
    try server.start(&.{"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"});
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&buffer, "http://１２７。０。０。１:{d}/a", .{server.port});
    const response = try client.fetch(url, .{});
    defer freeResponse(testing.allocator, response);
    try testing.expectEqualStrings("ok", response.body);
    try testing.expect(std.mem.startsWith(u8, response.final_url, "http://127.0.0.1:"));
}

test "リダイレクト先の全角のホストも直し、内部アドレスなら拒否する" {
    const redirect = "HTTP/1.1 302 Found\r\nLocation: http://１２７。０。０。２:9/\r\nContent-Length: 0\r\n\r\n";
    var server: TestServer = undefined;
    try server.start(&.{ redirect, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    try testing.expectError(error.BlockedAddress, client.fetch(server.url(&buffer, "/"), .{}));
    // 拒否の設定は、次の fetch に残らない。
    const response = try client.fetch(server.url(&buffer, "/"), .{});
    defer freeResponse(testing.allocator, response);
    try testing.expectEqual(200, response.status);
}

test "通信に失敗しても Cookie を標準エラーに出さない" {
    const secret = "cf_clearance=dummy-secret";
    // glibc 2.17 にはこの関数がないので、カーネルを直接呼ぶ。
    if (comptime sys.os != .linux) return error.SkipZigTest;
    const made = std.os.linux.memfd_create("stderr", 0);
    try testing.expectEqual(.SUCCESS, std.os.linux.errno(made));
    const captured: std.c.fd_t = @intCast(made);
    defer _ = std.c.close(captured);
    const saved = std.c.dup(2);
    try testing.expect(saved >= 0);
    defer _ = std.c.close(saved);

    try testing.expect(std.c.dup2(captured, 2) >= 0);
    const result = fetchTruncated(secret);
    _ = std.c.dup2(saved, 2);
    try testing.expectError(error.Timeout, result);

    var output: [16 * 1024]u8 = undefined;
    const len = std.c.pread(captured, &output, output.len, 0);
    try testing.expect(len >= 0);
    try testing.expect(std.mem.find(u8, output[0..@intCast(len)], "dummy-secret") == null);
}

fn fetchTruncated(cookie: []const u8) !void {
    var server: TestServer = undefined;
    try server.start(&.{"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhalf"});
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false, .timeout_ms = 150 });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const response = try client.fetch(server.url(&buffer, "/"), .{ .cookie_header = cookie });
    freeResponse(testing.allocator, response);
}

test "public_only は内部アドレスへの最初の接続を拒否する" {
    var client = try HttpClient.init(testing.allocator, .{});
    defer client.deinit();
    for ([_][]const u8{
        "http://127.0.0.1:9/",
        "http://localhost:9/",
        "http://2130706433:9/",
        "http://10.0.0.1:9/",
        "http://169.254.169.254/latest/meta-data/",
        "http://[::1]:9/",
        "http://[::ffff:127.0.0.1]:9/",
    }) |url| try testing.expectError(error.BlockedAddress, client.fetch(url, .{}));
}

test "public_only でなくても、内部アドレスへのリダイレクトを拒否する" {
    try expectFetchError(
        error.BlockedAddress,
        .{ .public_only = false },
        "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.2:9/\r\nContent-Length: 0\r\n\r\n",
    );
}

test "本文の上限は展開後の大きさで数える" {
    // "a" を 5000 個並べて gzip にしたもの。
    const gzip = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff\xed\xc1\x31\x01\x00\x00\x00\xc2\xa0\xac\xeb\x5f\xc2\x14\x7e\x40\x01\x00\x00\x00\x00\x6f\x03\x76\x59\xf4\x4c\x88\x13\x00\x00";
    const response = "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 41\r\n\r\n" ++ gzip;
    try expectFetchError(error.BodyTooLarge, .{ .public_only = false, .max_body_bytes = 4999 }, response);

    var server: TestServer = undefined;
    try server.start(&.{response});
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false, .max_body_bytes = 5000 });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const ok = try client.fetch(server.url(&buffer, "/"), .{});
    defer freeResponse(testing.allocator, ok);
    try testing.expectEqual(5000, ok.body.len);
    try testing.expect(std.mem.allEqual(u8, ok.body, 'a'));
}

test "大きな本文は、長さが分かれば写し直さず、分からなくても 1 回で済む" {
    const chunk: [16 * 1024]u8 = @splat('a');
    for ([_]struct { usize, usize }{ .{ 3 * large_body, 0 }, .{ 0, 1 } }) |case| {
        const told, const max_moves = case;
        var transfer: Transfer = .{ .gpa = testing.allocator, .max_body_bytes = 4 * large_body, .max_header_bytes = 0, .told_length = told };
        defer transfer.deinit();
        while (transfer.body.items.len < large_body) try testing.expectEqual(chunk.len, onBody(&chunk, 1, chunk.len, &transfer));
        var place = transfer.body.items.ptr;
        var moves: usize = 0;
        while (transfer.body.items.len < 3 * large_body) {
            try testing.expectEqual(chunk.len, onBody(&chunk, 1, chunk.len, &transfer));
            if (transfer.body.items.ptr != place) moves += 1;
            place = transfer.body.items.ptr;
        }
        try testing.expect(moves <= max_moves);
        if (told > 0) try testing.expectEqual(told, transfer.body.capacity);
        // 知らされた長さより長い本文も、上限までは受け取る。
        while (transfer.body.items.len < transfer.max_body_bytes) try testing.expectEqual(chunk.len, onBody(&chunk, 1, chunk.len, &transfer));
        try testing.expectEqual(0, onBody(&chunk, 1, 1, &transfer));
        try testing.expectEqual(error.BodyTooLarge, transfer.failure.?);
    }
}

test "ヘッダの上限を超えたら止める" {
    try expectFetchError(
        error.HeadersTooLarge,
        .{ .public_only = false, .max_header_bytes = 40 },
        "HTTP/1.1 200 OK\r\nX-Long: 0123456789012345678901234567890123456789\r\nContent-Length: 0\r\n\r\n",
    );
}

test "本文の途中で止まったらタイムアウトにする" {
    try expectFetchError(
        error.Timeout,
        .{ .public_only = false, .timeout_ms = 150 },
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhalf",
    );
}

test "不正な入力を拒否する" {
    var client = try HttpClient.init(testing.allocator, .{});
    defer client.deinit();
    for ([_][]const u8{ "", "ftp://example.com/", "file:///etc/hostname", "http://a\x00b/", "http://a/\r\nX: y", "http://\xff.jp/", "http://日本語..jp/" }) |url| {
        try testing.expectError(error.InvalidUrl, client.fetch(url, .{}));
    }
    try testing.expectError(error.InvalidCookie, client.fetch("http://example.com/", .{ .cookie_header = "a=1\r\nX: y" }));
    for ([_][]const u8{ "", "a\r\nX: y" }) |bad| {
        try testing.expectError(error.InvalidHeader, client.fetch("http://example.com/", .{ .user_agent_override = bad }));
        try testing.expectError(error.InvalidHeader, client.fetch("http://example.com/", .{ .accept_header = bad }));
    }
}

const ok_response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";

fn expectSent(request: []const u8, line: []const u8) !void {
    if (std.mem.find(u8, request, line) == null) {
        std.debug.print("ない行: {s}\n届いた要求:\n{s}\n", .{ line, request });
        return error.TestUnexpectedResult;
    }
}

fn expectNotSent(request: []const u8, text: []const u8) !void {
    try testing.expect(std.mem.find(u8, request, text) == null);
}

test "言語を指定しなければ、既定の Accept-Language を 1 回だけ送る" {
    var server: TestServer = undefined;
    try server.start(&.{ok_response});
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/"), .{}));
    try expectSent(server.request, "Accept-Language: en-US,en;q=0.9,ja;q=0.8\r\n");
    try testing.expectEqual(1, headerCount(server.request, "Accept-Language"));
}

test "利用者が Accept-Language を渡すと、その値だけを送る" {
    var server: TestServer = undefined;
    try server.start(&.{ok_response});
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/"), .{ .extra_headers = &.{"accept-language: fr"} }));
    try expectSent(server.request, "accept-language: fr\r\n");
    try testing.expectEqual(1, headerCount(server.request, "Accept-Language"));
}

test "追加ヘッダと Cookie を送り、同じ名前なら利用者の指定を使い、次の fetch には持ち越さない" {
    var server: TestServer = undefined;
    try server.start(&.{ ok_response, ok_response });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/"), .{
        .cookie_header = "cf_clearance=stored; seen=1",
        .user_agent_override = "Stored/1.0",
        .prefer_markdown = true,
        .extra_cookie = "cf_clearance=mine;a=b=c",
        .extra_headers = &.{ "X-Api-Key: k1", "accept: text/plain", "User-Agent: Mine/2.0", "X-Empty:" },
    }));
    for ([_][]const u8{
        "Cookie: cf_clearance=mine; a=b=c; seen=1\r\n", "X-Api-Key: k1\r\n", "accept: text/plain\r\n", "User-Agent: Mine/2.0\r\n", "X-Empty:",
    }) |line| try expectSent(server.request, line);
    for ([_][]const u8{ "Cookie", "User-Agent", "Accept" }) |name| try testing.expectEqual(1, headerCount(server.request, name));

    freeResponse(testing.allocator, try client.fetch(server.url(&buffer, "/"), .{}));
    for ([_][]const u8{ "X-Api-Key", "X-Empty", "Cookie:", "Mine/2.0", "text/plain" }) |text| try expectNotSent(server.request, text);
}

test "不正な追加ヘッダ・Cookie・プロキシを、接続する前に断る" {
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    const url = "http://127.0.0.1:9/";
    for ([_][]const u8{ "", "NoColon", "X: a\r\nY: b", "Host: evil.test", "Proxy-Authorization: Basic eA==", "connection: close", "Cookie: a=1" }) |bad| {
        try testing.expectError(error.InvalidHeader, client.fetch(url, .{ .extra_headers = &.{ "X-Good: 1", bad } }));
    }
    try testing.expectError(error.InvalidCookie, client.fetch(url, .{ .extra_cookie = "a=1\r\nX: y" }));
    for ([_][]const u8{ "", "http://h", "ftp://h:1", "http://h:1\r\nX: y" }) |bad| {
        try testing.expectError(error.InvalidProxy, client.fetch(url, .{ .proxy = bad }));
    }
    var guarded = try HttpClient.init(testing.allocator, .{});
    defer guarded.deinit();
    try testing.expectError(error.ProxyWithPublicOnly, guarded.fetch(url, .{ .proxy = "http://127.0.0.1:9" }));
}

test "同じオリジンへのリダイレクトには追加ヘッダと Cookie を送り続ける" {
    var server: TestServer = undefined;
    try server.start(&.{ "HTTP/1.1 302 Found\r\nLocation: /final\r\nSet-Cookie: seen=1\r\nContent-Length: 4\r\n\r\ngone", ok_response });
    defer server.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const response = try client.fetch(server.url(&buffer, "/start"), .{
        .post = .{ .body = "{}" },
        .extra_headers = &.{"X-Api-Key: k1"},
        .extra_cookie = "a=1",
    });
    defer freeResponse(testing.allocator, response);
    try testing.expectEqualStrings("ok", response.body);
    try testing.expect(std.mem.endsWith(u8, response.final_url, "/final"));
    try expectSent(server.request, "GET /final HTTP/1.1\r\n");
    try expectSent(server.request, "X-Api-Key: k1\r\n");
    try expectSent(server.request, "seen=1");
    try expectSent(server.request, "a=1");
    try expectNotSent(server.request, "Content-Type:");
}

test "追加ヘッダがあっても、内部アドレスへのリダイレクトと回数の上限を守る" {
    const loop = "HTTP/1.1 302 Found\r\nLocation: /\r\nContent-Length: 0\r\n\r\n";
    for ([_][]const []const u8{
        &.{"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.2:9/\r\nContent-Length: 0\r\n\r\n"},
        &.{"HTTP/1.1 302 Found\r\nLocation: http://１２７。０。０。２:9/\r\nContent-Length: 0\r\n\r\n"},
        &.{ loop, loop, loop },
        &.{"HTTP/1.1 302 Found\r\nLocation: file:///etc/hostname\r\nContent-Length: 0\r\n\r\n"},
    }, [_]Error{ error.BlockedAddress, error.BlockedAddress, error.TooManyRedirects, error.InvalidUrl }) |responses, expected| {
        var server: TestServer = undefined;
        try server.start(responses);
        defer server.stop();
        var client = try HttpClient.init(testing.allocator, .{ .public_only = false, .max_redirects = 2 });
        defer client.deinit();
        var buffer: [64]u8 = undefined;
        try testing.expectError(expected, client.fetch(server.url(&buffer, "/"), .{ .extra_headers = &.{"X-Api-Key: k1"} }));
    }
}

test "HTTP プロキシに認証を付け、別オリジンへのリダイレクトには追加ヘッダと Cookie を送らない" {
    var proxy: TestServer = undefined;
    try proxy.start(&.{ ok_response, "HTTP/1.1 302 Found\r\nLocation: http://other.invalid/next\r\nContent-Length: 0\r\n\r\n", ok_response });
    defer proxy.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const options: FetchOptions = .{
        .proxy = proxy.proxyUrl(&buffer, "http://user:p%40ss@"),
        .extra_headers = &.{ "X-Api-Key: k1", "User-Agent: Mine/2.0" },
        .extra_cookie = "a=1",
    };
    const auth = "Proxy-Authorization: Basic dXNlcjpwQHNz\r\n";
    freeResponse(testing.allocator, try client.fetch("http://site.invalid/a", options));
    for ([_][]const u8{ "GET http://site.invalid/a HTTP/1.1\r\n", auth, "X-Api-Key: k1\r\n", "Cookie: a=1\r\n" }) |line| try expectSent(proxy.request, line);

    const response = try client.fetch("http://site.invalid/b", options);
    defer freeResponse(testing.allocator, response);
    try testing.expectEqualStrings("http://other.invalid/next", response.final_url);
    for ([_][]const u8{ "GET http://other.invalid/next HTTP/1.1\r\n", auth, "User-Agent: Mine/2.0\r\n" }) |line| try expectSent(proxy.request, line);
    for ([_][]const u8{ "X-Api-Key", "Cookie:" }) |text| try expectNotSent(proxy.request, text);
}

test "プロキシ経由でも、内部だと分かるリダイレクト先を断る" {
    for ([_][]const u8{ "http://169.254.169.254/latest", "http://localhost/", "http://2130706433/", "http://[::1]/" }) |target| {
        var response: [160]u8 = undefined;
        var proxy: TestServer = undefined;
        try proxy.start(&.{try std.fmt.bufPrint(&response, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{target})});
        defer proxy.stop();
        var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
        defer client.deinit();
        var buffer: [64]u8 = undefined;
        try testing.expectError(error.BlockedAddress, client.fetch("http://site.invalid/", .{ .proxy = proxy.proxyUrl(&buffer, "http://") }));
    }
}

test "socks5:// でも名前をプロキシに解決させ、認証する" {
    var proxy: TestServer = undefined;
    try proxy.startSocks(&.{
        .{ .receive = 4, .send = "\x05\x02" },
        .{ .receive = 11, .send = "\x01\x00" },
        .{ .receive = 4 + 1 + "site.invalid".len + 2, .send = "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00" },
    }, &.{ok_response});
    defer proxy.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const response = try client.fetch("http://site.invalid/", .{ .proxy = proxy.proxyUrl(&buffer, "socks5://user:pass@") });
    defer freeResponse(testing.allocator, response);
    try testing.expectEqualStrings("ok", response.body);
    const received = proxy.handshake_buffer[0..proxy.handshake_len];
    try testing.expect(std.mem.find(u8, received, "\x01\x04user\x04pass") != null);
    try testing.expect(std.mem.endsWith(u8, received, "\x03\x0csite.invalid\x00\x50"));
}

test "プロキシの失敗を、宛先の失敗と区別する" {
    const denied = "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n";
    for ([_][]const u8{ "http://site.invalid/", "https://site.invalid/" }) |url| {
        var proxy: TestServer = undefined;
        try proxy.start(&.{denied});
        defer proxy.stop();
        var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
        defer client.deinit();
        var buffer: [64]u8 = undefined;
        try testing.expectError(error.ProxyFailed, client.fetch(url, .{ .proxy = proxy.proxyUrl(&buffer, "http://user:pass@") }));
        try expectSent(proxy.request, "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n");
    }
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    for ([_][]const u8{ "http://127.0.0.1:1", "socks5://127.0.0.1:1", "http://proxy.invalid:80" }) |proxy| {
        try testing.expectError(error.ProxyFailed, client.fetch("http://site.invalid/", .{ .proxy = proxy }));
    }
}

/// つながった後、何も返さないプロキシ。
const silent_proxy: []const []const u8 = &.{};

test "応答しないプロキシは期限で見切り、次のプロキシで取れる" {
    for ([_][]const u8{ "http://site.invalid/", "https://site.invalid/" }) |url| {
        inline for (.{ "http://", "socks5://" }) |scheme| {
            var silent: TestServer = undefined;
            try silent.start(silent_proxy);
            defer silent.stop();
            var alive: TestServer = undefined;
            try alive.start(&.{ok_response});
            defer alive.stop();
            var client = try HttpClient.init(testing.allocator, .{ .public_only = false, .timeout_ms = 10_000 });
            defer client.deinit();
            var buffer: [64]u8 = undefined;
            const started = sys.monotonicMs();
            try testing.expectError(error.ProxyFailed, client.fetch(url, .{ .proxy = silent.proxyUrl(&buffer, scheme), .proxy_response_timeout_ms = 200 }));
            try testing.expect(sys.monotonicMs() - started < 1_000);
            const response = try client.fetch("http://site.invalid/", .{ .proxy = alive.proxyUrl(&buffer, "http://"), .proxy_response_timeout_ms = 2_000 });
            defer freeResponse(testing.allocator, response);
            try testing.expectEqualStrings("ok", response.body);
        }
    }
}

test "プロキシが応答した後の遅れは、プロキシのせいにしない" {
    for ([_][]const u8{ "http://site.invalid/", "https://site.invalid/" }, [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhalf", "HTTP/1.1 200 Connection Established\r\n\r\n",
    }) |url, answer| {
        var proxy: TestServer = undefined;
        try proxy.start(&.{answer});
        defer proxy.stop();
        var client = try HttpClient.init(testing.allocator, .{ .public_only = false, .timeout_ms = 1_500 });
        defer client.deinit();
        var buffer: [64]u8 = undefined;
        const started = sys.monotonicMs();
        try testing.expectError(error.Timeout, client.fetch(url, .{ .proxy = proxy.proxyUrl(&buffer, "http://"), .proxy_response_timeout_ms = 200 }));
        try testing.expect(sys.monotonicMs() - started >= 1_400);
    }
}

test "プロキシが伝える宛先の失敗を、プロキシの失敗と区別する" {
    for ([_][]const u8{ "502 Bad Gateway", "504 Gateway Timeout", "403 Forbidden", "503 Service Unavailable" }, [_]Error{
        error.ProxyTargetFailed, error.ProxyTargetFailed, error.ProxyFailed, error.ProxyFailed,
    }) |status, expected| {
        var text: [96]u8 = undefined;
        var proxy: TestServer = undefined;
        try proxy.start(&.{try std.fmt.bufPrint(&text, "HTTP/1.1 {s}\r\nContent-Length: 0\r\n\r\n", .{status})});
        defer proxy.stop();
        var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
        defer client.deinit();
        var buffer: [64]u8 = undefined;
        try testing.expectError(expected, client.fetch("https://site.invalid/", .{ .proxy = proxy.proxyUrl(&buffer, "http://") }));
    }
    // 1: プロキシの不調、2: 規則による拒否、3〜6: 宛先の不調。
    for ([_][]const u8{ "\x01", "\x02", "\x03", "\x04", "\x05", "\x06" }, 1..) |code, i| {
        var text: [10]u8 = "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00".*;
        text[1] = code[0];
        var proxy: TestServer = undefined;
        try proxy.startSocks(&.{
            .{ .receive = 3, .send = "\x05\x00" },
            .{ .receive = 4 + 1 + "site.invalid".len + 2, .send = &text },
        }, &.{});
        defer proxy.stop();
        var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
        defer client.deinit();
        var buffer: [64]u8 = undefined;
        const expected: Error = if (i <= 2) error.ProxyFailed else error.ProxyTargetFailed;
        try testing.expectError(expected, client.fetch("http://site.invalid/", .{ .proxy = proxy.proxyUrl(&buffer, "socks5://") }));
    }
}

test "Cookie だけを足した取得も、curl に任せずにリダイレクトを追う" {
    var redirect: [160]u8 = undefined;
    var server: TestServer = undefined;
    // curl に追わせると、全角のホストは別の取得としてやり直すので、Cookie が落ちて内部アドレスとして断られる。
    const responses = [_][]const u8{ &redirect, ok_response };
    try server.start(&responses);
    defer server.stop();
    @memset(&redirect, ' ');
    _ = try std.fmt.bufPrint(&redirect, "HTTP/1.1 302 Found\r\nContent-Length: 0\r\nLocation: http://１２７。０。０。１:{d}/final", .{server.port});
    redirect[redirect.len - 4 ..].* = "\r\n\r\n".*;
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const response = try client.fetch(server.url(&buffer, "/"), .{ .extra_cookie = "sid=1" });
    defer freeResponse(testing.allocator, response);
    try testing.expectEqualStrings("ok", response.body);
    try expectSent(server.request, "GET /final HTTP/1.1\r\n");
    try expectSent(server.request, "Cookie: sid=1\r\n");
}

test "認証情報が違うプロキシや直接の取得に、前の接続と Cookie を使い回さない" {
    const with_cookie = "HTTP/1.1 200 OK\r\nSet-Cookie: seen=1\r\nContent-Length: 2\r\n\r\nok";
    var first: TestServer = undefined;
    // 1 本の接続しか受けないので、認証情報を替えた取得が古い接続に乗れば成功してしまう。
    try first.start(&.{ with_cookie, ok_response, ok_response });
    defer first.stop();
    var second: TestServer = undefined;
    try second.start(&.{with_cookie});
    defer second.stop();
    var direct: TestServer = undefined;
    try direct.start(&.{ok_response});
    defer direct.stop();
    // サーバーは切断を待って終わるので、先に閉じるよう最後に作る。
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();

    const url = "http://site.invalid/";
    var buffer: [64]u8 = undefined;
    for (0..2) |_| {
        const response = try client.fetch(url, .{ .proxy = first.proxyUrl(&buffer, "http://user:one@") });
        freeResponse(testing.allocator, response);
    }
    try expectSent(first.request, "Cookie: seen=1\r\n");

    client.timeout_ms = 200;
    try testing.expectError(error.Timeout, client.fetch(url, .{ .proxy = first.proxyUrl(&buffer, "http://user:two@") }));
    client.timeout_ms = 5_000;
    freeResponse(testing.allocator, try client.fetch(url, .{ .proxy = second.proxyUrl(&buffer, "http://user:one@") }));
    freeResponse(testing.allocator, try client.fetch(direct.url(&buffer, "/"), .{}));
    try expectSent(direct.request, "GET / HTTP/1.1\r\n");
    for ([_][]const u8{ second.request, direct.request }) |request| try expectNotSent(request, "Cookie:");
}

test "resetForReuse は Cookie と内部アドレスへの接続を捨て、時間の上限を入れ直す" {
    var inner: TestServer = undefined;
    try inner.start(&.{ "HTTP/1.1 200 OK\r\nSet-Cookie: seen=1\r\nContent-Length: 2\r\n\r\nok", ok_response });
    defer inner.stop();
    var inner_buffer: [64]u8 = undefined;
    const inner_url = inner.url(&inner_buffer, "/secret");
    var redirect: [160]u8 = undefined;
    var outer: TestServer = undefined;
    try outer.start(&.{try std.fmt.bufPrint(&redirect, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n\r\n", .{inner_url})});
    defer outer.stop();
    var slow: TestServer = undefined;
    try slow.start(&.{"HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhalf"});
    defer slow.stop();
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();

    freeResponse(testing.allocator, try client.fetch(inner_url, .{}));
    // 残った接続があれば、検査を受けずにそこへ届いてしまう。
    var buffer: [64]u8 = undefined;
    try client.resetForReuse(outer.url(&buffer, "/"), 2_000);
    try testing.expectError(error.BlockedAddress, client.fetch(outer.url(&buffer, "/"), .{}));
    try expectNotSent(outer.request, "Cookie:");

    try client.resetForReuse(slow.url(&buffer, "/"), 150);
    try testing.expectError(error.Timeout, client.fetch(slow.url(&buffer, "/"), .{}));
}

test "resetForReuse は、次も同じ宛先のときだけ内部への接続を残す" {
    var server: TestServer = undefined;
    try server.start(&.{ ok_response, ok_response });
    defer server.stop();
    var buffer: [64]u8 = undefined;
    const url = server.url(&buffer, "/a");
    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    freeResponse(testing.allocator, try client.fetch(url, .{}));

    const first = client.handle;
    try client.resetForReuse(url, 2_000);
    try testing.expectEqual(first, client.handle);
    try client.resetForReuse("http://127.0.0.1:1/", 2_000);
    try testing.expect(!client.opened_internal);
}

test "追加ヘッダと Cookie を送ってよいリダイレクト先を見分ける" {
    for ([_][2][]const u8{
        .{ "http://a.example/x", "http://A.example:80/y" },
        .{ "https://a.example", "https://a.example:443?q" },
        .{ "http://[::1]:8080/", "http://[::1]:8080/b" },
        .{ "http://a.example/", "https://a.example/" },
    }) |same| try testing.expect(keepsSecrets(same[0], same[1]));
    for ([_][2][]const u8{
        .{ "https://a.example/", "http://a.example/" },
        .{ "http://a.example:8080/", "https://a.example/" },
        .{ "http://a.example/", "http://b.example/" },
        .{ "http://a.example/", "http://a.example:8080/" },
        .{ "http://a.example/", "http://a.example@b.example/" },
        .{ "http://a.example/", "http://www.a.example/" },
        .{ "http://a.example/", "/relative" },
    }) |other| try testing.expect(!keepsSecrets(other[0], other[1]));
}

test "保存したセッションを送り、リダイレクトの途中で変わった分だけを受け取る" {
    const now = 1_800_000_000;
    var server: TestServer = undefined;
    try server.start(&.{
        "HTTP/1.1 302 Found\r\nLocation: /final\r\nSet-Cookie: gone=; Path=/; Max-Age=0\r\nSet-Cookie: sid=new; Path=/\r\nContent-Length: 0\r\n\r\n",
        ok_response,
    });
    defer server.stop();
    var saved: state.State = try .init(testing.allocator);
    defer saved.deinit();
    for ([_]state.Cookie{
        .{ .name = "sid", .value = "old", .domain = "127.0.0.1", .same_site = .Strict },
        .{ .name = "gone", .value = "1", .domain = "127.0.0.1" },
        .{ .name = "kept", .value = "a \"b\"", .domain = "127.0.0.1", .http_only = true, .expires = 1_900_000_000, .same_site = .None },
        .{ .name = "tls", .value = "1", .domain = "127.0.0.1", .secure = true },
        .{ .name = "other", .value = "1", .domain = ".other.test", .path = "/x/" },
        .{ .name = "chips", .value = "1", .domain = "127.0.0.1", .partition_site = "https://top.test" },
    }) |cookie| try saved.put(cookie, now);

    var client = try HttpClient.init(testing.allocator, .{ .public_only = false });
    defer client.deinit();
    var buffer: [64]u8 = undefined;
    const url = server.url(&buffer, "/");
    const sent = try saved.jarCookies(testing.allocator, url, now);
    defer testing.allocator.free(sent);
    var jar: state.Jar = try .init(testing.allocator, sent);
    defer jar.deinit();
    const response = try client.fetch(url, .{ .jar = &jar });
    defer freeResponse(testing.allocator, response);
    try expectSent(server.request, "GET /final HTTP/1.1\r\n");
    try expectSent(server.request, "sid=new");
    try expectSent(server.request, "kept=a \"b\"");
    for ([_][]const u8{ "gone=", "other=", "chips=" }) |text| try testing.expectEqual(null, std.mem.find(u8, server.request, text));

    // 取得の間に、別の取得が足した Cookie は残る。
    try saved.put(.{ .name = "parallel", .value = "1", .domain = "127.0.0.1" }, now);
    try testing.expect(try saved.absorb(jar, now));
    const expected = [_][]const u8{ "kept", "tls", "other", "chips", "sid", "parallel" };
    try testing.expectEqual(expected.len, saved.cookies.items.len);
    for (expected) |name| {
        const found = for (saved.cookies.items) |cookie| {
            if (std.mem.eql(u8, cookie.name, name)) break cookie;
        } else return error.TestUnexpectedResult;
        if (std.mem.eql(u8, name, "sid")) try testing.expectEqualDeep(state.Cookie{ .name = "sid", .value = "new", .domain = "127.0.0.1", .same_site = .Strict }, found);
        if (std.mem.eql(u8, name, "kept")) try testing.expectEqual(state.SameSite.None, found.same_site);
    }
}
