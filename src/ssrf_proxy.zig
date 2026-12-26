//! 公開アドレスにしかつながない、loopback 限定の HTTP プロキシ。
//!
//! Chrome の通信をすべてここへ通す。名前解決、検査、接続を 1 か所で行い、検査した IP へ
//! そのまま接続するので、DNS の答えを後から差し替えられても内部のアドレスには届かない。
//! `CONNECT` は中身を見ずに中継し、平文の `http://` は origin-form に直して転送する。
//!
//! 上流プロキシを指定すると、検査をやめてすべてをそこへ流す。宛先の名前解決が上流に移るので、
//! 公開アドレスかどうかは手元で確かめられない。認証はここで付けるので、Chrome は認証情報を持たない。
//!
//! 接続ごとに 1 スレッドを使う。スレッドはヒープを使わず、`stop` を読める状態にすると終わる。
const std = @import("std");
const c = std.c;
const linux = std.os.linux;
const proxy_url = @import("proxy.zig");
const Allocator = std.mem.Allocator;

/// 要求行とヘッダの上限。
const max_head = 16 * 1024;
const relay_buffer = 32 * 1024;
/// Chrome は 1 つのプロキシに、BrowserContext ごとに 32 本までつなぐ。
const max_connections = 256;
const connect_timeout_ms = 8_000;
/// 上流プロキシにつなぎ始めてから、最初の応答が届くまで。
pub const default_upstream_timeout_ms = 10_000;
/// 応答しない IP があっても、次の IP をこの間隔で試し始める(RFC 8305)。
const connect_stagger_ms = 250;
const idle_timeout_ms = 120_000;
const max_addresses = 8;

pub const StartError = error{ProxyStartFailed} || Allocator.Error;

pub const Options = struct {
    /// `http://`、`socks5://`、`socks5h://` の URL。認証情報を含んでよい。
    /// null なら、公開アドレスにだけ直接つなぐ。
    upstream_proxy: ?[]const u8 = null,
    /// 上流プロキシにつなぎ始めてから、最初の応答が届くまでの上限。過ぎたら `UpstreamFailure.timeout` にする。
    upstream_timeout_ms: u31 = default_upstream_timeout_ms,
};

/// 上流プロキシのせいで通信できなかった理由。宛先の不調は含まない。
pub const UpstreamFailure = enum(u8) {
    /// つながらない。名前を解決できない場合も含む。
    connect_failed = 1,
    /// 期限までにつながらない、または応答しない。
    timeout,
    /// 認証を断られた。
    auth_failed,
    /// トンネルを断られた、途中で切られた、または応答を読めない。
    handshake_failed,
};

pub const OptionsError = StartError || proxy_url.ParseError || error{
    /// 中継は TLS を持たないので、`https://` の上流にはつなげない。
    UnsupportedUpstreamProxy,
};

pub const Proxy = struct {
    gpa: Allocator,
    listener: c.fd_t,
    /// 停止の合図。書き込むと、待っているスレッドがすべて起きる。
    stop: c.fd_t,
    port: u16,
    route: Route,
    acceptor: std.Thread,
    /// 持ち主と、動いているスレッドの数。0 にした者が解放する。
    refs: std.atomic.Value(u32) = .init(1),
    /// 最近断ったホスト名のハッシュ。古いものから上書きする。
    refused: [64]std.atomic.Value(u64) = @splat(.init(0)),
    refused_count: std.atomic.Value(usize) = .init(0),
    /// まだ引き取られていない `UpstreamFailure`。0 は空き。古いものから上書きする。
    upstream_failures: [16]std.atomic.Value(u8) = @splat(.init(0)),
    upstream_failure_count: std.atomic.Value(usize) = .init(0),

    /// `gpa` はスレッドセーフであること。名前解決が終わらないスレッドは `deinit` の後に
    /// 解放することがあるので、`gpa` は `Proxy` より長く生きること。
    pub fn start(gpa: Allocator) StartError!*Proxy {
        return startWith(gpa, .{ .direct = isPublic });
    }

    /// `start` と同じ。上流プロキシを指定したときは、宛先が公開アドレスであることを保証しない。
    pub fn startWithOptions(gpa: Allocator, options: Options) OptionsError!*Proxy {
        const url = options.upstream_proxy orelse return start(gpa);
        if ((try proxy_url.parse(url)).scheme == .https) return error.UnsupportedUpstreamProxy;
        const owned = try gpa.dupe(u8, url);
        errdefer freeSecret(gpa, owned);
        return startWith(gpa, .{ .upstream = .{ .url = owned, .timeout_ms = options.upstream_timeout_ms } });
    }

    const Route = union(enum) {
        /// 宛先へ直接つなぐ。許されたアドレスに限る。
        direct: *const fn (Address) bool,
        upstream: Upstream,
    };

    const Upstream = struct {
        /// 検査を終えた URL。認証情報を含む。
        url: []u8,
        timeout_ms: u31,
    };

    fn startWith(gpa: Allocator, route: Route) StartError!*Proxy {
        const listener = c.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC | c.SOCK.NONBLOCK, 0);
        if (listener < 0) return error.ProxyStartFailed;
        errdefer _ = c.close(listener);
        var address: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        if (c.bind(listener, @ptrCast(&address), len) != 0 or
            c.listen(listener, 128) != 0 or
            c.getsockname(listener, @ptrCast(&address), &len) != 0) return error.ProxyStartFailed;

        const stop = c.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (stop < 0) return error.ProxyStartFailed;
        errdefer _ = c.close(stop);

        const p = try gpa.create(Proxy);
        errdefer gpa.destroy(p);
        p.* = .{
            .gpa = gpa,
            .listener = listener,
            .stop = stop,
            .port = std.mem.bigToNative(u16, address.port),
            .route = route,
            .acceptor = undefined,
        };
        p.acceptor = std.Thread.spawn(.{ .stack_size = stack_size }, accept, .{p}) catch return error.ProxyStartFailed;
        return p;
    }

    /// 中継中の接続も切る。
    pub fn deinit(p: *Proxy) void {
        _ = c.write(p.stop, std.mem.asBytes(&@as(u64, 1)), 8);
        p.acceptor.join();
        _ = c.close(p.listener);
        // 名前解決は途中で止められない。待ち続けず、残ったスレッドに後始末を任せる。
        for (0..100) |_| {
            if (p.refs.load(.acquire) == 1) break;
            pause(2);
        }
        p.release();
    }

    /// 内部のアドレスだったために、このホストへの接続を最近断ったか。
    pub fn wasRefused(p: *const Proxy, host: []const u8) bool {
        const hash = hashHost(host);
        for (&p.refused) |*slot| if (slot.load(.monotonic) == hash) return true;
        return false;
    }

    fn noteRefused(p: *Proxy, host: []const u8) void {
        if (p.wasRefused(host)) return;
        const at = p.refused_count.fetchAdd(1, .monotonic) % p.refused.len;
        p.refused[at].store(hashHost(host), .monotonic);
        std.log.debug("内部アドレスへの接続を断りました: {s}", .{host});
    }

    /// 上流プロキシのせいで失敗した接続があるか。`takeUpstreamFailure` で引き取った分は数えない。
    pub fn upstreamFailed(p: *const Proxy) bool {
        for (&p.upstream_failures) |*slot| if (slot.load(.acquire) != 0) return true;
        return false;
    }

    /// 溜まった失敗をすべて引き取り、最も新しいものを返す。
    pub fn takeUpstreamFailure(p: *Proxy) ?UpstreamFailure {
        const count = p.upstream_failure_count.load(.acquire);
        var newest: ?UpstreamFailure = null;
        for (1..p.upstream_failures.len + 1) |back| {
            const taken = p.upstream_failures[(count -% back) % p.upstream_failures.len].swap(0, .acq_rel);
            if (newest == null and taken != 0) newest = @fromBackingInt(taken);
        }
        return newest;
    }

    fn noteUpstreamFailure(p: *Proxy, failure: UpstreamFailure) void {
        const at = p.upstream_failure_count.fetchAdd(1, .acq_rel) % p.upstream_failures.len;
        p.upstream_failures[at].store(@backingInt(failure), .release);
        std.log.debug("上流プロキシを使えませんでした: {t}", .{failure});
    }

    fn release(p: *Proxy) void {
        if (p.refs.fetchSub(1, .acq_rel) != 1) return;
        _ = c.close(p.stop);
        switch (p.route) {
            .direct => {},
            .upstream => |upstream| freeSecret(p.gpa, upstream.url),
        }
        p.gpa.destroy(p);
    }

    /// `getaddrinfo` が読み込む NSS モジュールの分も見込む。
    const stack_size = 1024 * 1024;

    fn accept(p: *Proxy) void {
        while (wait(p.listener, c.POLL.IN, p.stop, -1)) {
            const fd = c.accept4(p.listener, null, null, c.SOCK.CLOEXEC | c.SOCK.NONBLOCK);
            if (fd < 0) {
                // 記述子が足りないと、待たずに失敗し続ける。
                if (c.errno(fd) != .AGAIN) pause(20);
                continue;
            }
            if (p.refs.fetchAdd(1, .acq_rel) <= max_connections) {
                if (std.Thread.spawn(.{ .stack_size = stack_size }, serve, .{ p, fd })) |thread| {
                    thread.detach();
                    continue;
                } else |_| {}
            }
            _ = c.close(fd);
            p.release();
        }
    }

    fn serve(p: *Proxy, client: c.fd_t) void {
        defer p.release();
        defer _ = c.close(client);
        setNoDelay(client);
        var head: Head = .{};
        while (head.read(client, p.stop)) |found| {
            const bytes = found orelse return reply(client, "400 Bad Request");
            const rest = head.buf[bytes.len..head.len];
            const request = Request.parse(bytes) orelse return reply(client, "400 Bad Request");
            if (rest.len > request.body_len) return reply(client, "400 Bad Request");

            var up: Pipe = .{};
            var down: Pipe = .{};
            if (request.forward == null) down.append("HTTP/1.1 200 Connection Established\r\n\r\n");
            const upstream = p.open(request, &up, &down) catch |err| return switch (err) {
                error.Refused => {
                    p.noteRefused(request.host);
                    reply(client, "403 Forbidden");
                },
                error.Unreachable, error.TimedOut => reply(client, "502 Bad Gateway"),
                error.TooLong => reply(client, "400 Bad Request"),
            };
            defer _ = c.close(upstream);

            if (rest.len > up.buf.len - up.end) return reply(client, "400 Bad Request");
            up.append(rest);
            if (relay(p.stop, client, upstream, &up, &down, request.body_len - rest.len) == .closed) return;
            head.len = 0;
        }
    }

    const DialError = error{ Refused, Unreachable, TimedOut };

    /// 要求の行き先へつなぐ。平文の要求なら、先に送る要求行とヘッダを `up` に置く。
    /// 上流プロキシから先に届いたデータは `down` に足す。
    fn open(p: *Proxy, request: Request, up: *Pipe, down: *Pipe) (DialError || error{TooLong})!c.fd_t {
        switch (p.route) {
            .direct => |permits| {
                if (request.forward) |forward| if (!forward.write(up, null)) return error.TooLong;
                return p.dial(request.host, request.port, permits, nowMs() + connect_timeout_ms);
            },
            .upstream => |upstream| return p.openUpstream(upstream, request, up, down) catch |err| {
                p.noteUpstreamFailure(switch (err) {
                    error.TooLong => return error.TooLong,
                    error.TargetFailed => return error.Unreachable,
                    error.ConnectFailed => .connect_failed,
                    error.UpstreamTimeout => .timeout,
                    error.AuthFailed => .auth_failed,
                    error.HandshakeFailed => .handshake_failed,
                });
                return error.Unreachable;
            },
        }
    }

    fn openUpstream(p: *Proxy, upstream: Upstream, request: Request, up: *Pipe, down: *Pipe) (Handshake.Error || error{ ConnectFailed, TooLong })!c.fd_t {
        const server = proxy_url.parse(upstream.url) catch unreachable; // `startWithOptions` が検査している。
        var secret: [2 * proxy_url.max_credential]u8 = undefined;
        defer std.crypto.secureZero(u8, &secret);
        const credentials = server.credentials(&secret);

        const deadline = nowMs() + upstream.timeout_ms;
        const fd = p.dial(server.host, server.port, isAny, @min(deadline, nowMs() + connect_timeout_ms)) catch |err| return switch (err) {
            error.TimedOut => error.UpstreamTimeout,
            error.Refused, error.Unreachable => error.ConnectFailed,
        };
        errdefer _ = c.close(fd);
        const peer: Handshake = .{ .fd = fd, .stop = p.stop, .deadline = deadline };
        switch (server.scheme) {
            .https => unreachable, // `startWithOptions` が断っている。
            .http => {
                var line: [max_basic_auth]u8 = undefined;
                defer std.crypto.secureZero(u8, &line);
                const authorization = basicAuth(&line, credentials);
                if (request.forward) |forward| {
                    if (!forward.write(up, .{ .host = request.host, .port = request.port, .authorization = authorization })) return error.TooLong;
                    // 本文のある要求は、送り終えるまで応答が来ないので待たない。
                    if (request.body_len == 0) try peer.awaitAnswer(up, down);
                } else try peer.connectHttp(request.host, request.port, authorization, down);
            },
            .socks5h => {
                if (request.forward) |forward| if (!forward.write(up, null)) return error.TooLong;
                try peer.connectSocks(request.host, request.port, credentials);
            },
        }
        return fd;
    }

    /// 解決した結果は使い回さない。1 つでも許されないアドレスが混じる名前は、全体を断る。
    fn dial(p: *Proxy, host: []const u8, port: u16, permits: *const fn (Address) bool, deadline: i64) DialError!c.fd_t {
        var host_z: [256]u8 = undefined;
        if (host.len >= host_z.len) return error.Unreachable;
        @memcpy(host_z[0..host.len], host);
        host_z[host.len] = 0;
        var port_z: [6]u8 = undefined;
        const port_text = std.mem.printSentinel(&port_z, "{d}", .{port}, 0) catch unreachable;

        const hints: c.addrinfo = .{
            .flags = .{ .NUMERICSERV = true },
            .family = c.AF.UNSPEC,
            .socktype = c.SOCK.STREAM,
            .protocol = c.IPPROTO.TCP,
            .addrlen = 0,
            .addr = null,
            .canonname = null,
            .next = null,
        };
        var list: ?*c.addrinfo = null;
        if (c.getaddrinfo(host_z[0..host.len :0], port_text, &hints, &list) != @as(c.EAI, @fromBackingInt(0))) return error.Unreachable;
        defer if (list) |l| c.freeaddrinfo(l);

        var addresses: [max_addresses]Address = undefined;
        var count: usize = 0;
        var it = list;
        while (it) |info| : (it = info.next) {
            const address = Address.from(info.addr orelse continue) orelse return error.Refused;
            if (!permits(address)) return error.Refused;
            if (count == addresses.len) continue;
            addresses[count] = address;
            count += 1;
        }
        return connectAny(addresses[0..count], p.stop, deadline) orelse if (nowMs() >= deadline) error.TimedOut else error.Unreachable;
    }
};

fn freeSecret(gpa: Allocator, secret: []u8) void {
    std.crypto.secureZero(u8, secret);
    gpa.free(secret);
}

// 上流プロキシ

const basic_auth_prefix = "Proxy-Authorization: Basic ";
const max_basic_auth = basic_auth_prefix.len + std.base64.standard.Encoder.calcSize(2 * proxy_url.max_credential + 1) + 2;

/// `Proxy-Authorization` のヘッダ行。認証情報がなければ空。
fn basicAuth(buf: *[max_basic_auth]u8, credentials: ?proxy_url.Credentials) []const u8 {
    const found = credentials orelse return "";
    var plain: [2 * proxy_url.max_credential + 1]u8 = undefined;
    defer std.crypto.secureZero(u8, &plain);
    const pair = std.mem.print(&plain, "{s}:{s}", .{ found.username, found.password }) catch unreachable;
    buf[0..basic_auth_prefix.len].* = basic_auth_prefix.*;
    const encoded = std.base64.standard.Encoder.encode(buf[basic_auth_prefix.len..], pair);
    const end = basic_auth_prefix.len + encoded.len;
    buf[end..][0..2].* = "\r\n".*;
    return buf[0 .. end + 2];
}

/// つないだばかりの上流プロキシに、宛先までのトンネルを頼む。
const Handshake = struct {
    fd: c.fd_t,
    stop: c.fd_t,
    deadline: i64,

    const Error = error{
        UpstreamTimeout,
        AuthFailed,
        HandshakeFailed,
        /// 上流は動いているが、宛先につなげない。
        TargetFailed,
    };

    /// 平文の要求を送り、応答の先頭を `down` に受け取る。
    fn awaitAnswer(h: Handshake, up: *Pipe, down: *Pipe) Error!void {
        try h.send(up.buf[up.start..up.end]);
        up.* = .{};
        while (down.end < status_line_len) down.end += try h.receive(down.buf[down.end..]);
        // ほかの状態コードは、宛先のものかもしれないのでそのまま渡す。
        if (statusOf(down.buf[0..down.end]) == 407) return error.AuthFailed;
    }

    /// `HTTP/1.1 200`
    const status_line_len = 12;

    fn statusOf(answer: []const u8) ?u16 {
        if (answer.len < status_line_len or !std.mem.startsWith(u8, answer, "HTTP/1.") or answer[8] != ' ') return null;
        return std.fmt.parseInt(u16, answer[9..12], 10) catch null;
    }

    fn connectHttp(h: Handshake, host: []const u8, port: u16, authorization: []const u8, down: *Pipe) Error!void {
        var buf: [max_head]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const authority: Authority = .{ .host = host, .port = port };
        try h.send(std.mem.print(&buf, "CONNECT {f} HTTP/1.1\r\nHost: {f}\r\n{s}\r\n", .{ authority, authority, authorization }) catch return error.TargetFailed);
        var len: usize = 0;
        const head_len = while (true) {
            if (std.mem.find(u8, buf[0..len], "\r\n\r\n")) |end| break end + 4;
            if (len == buf.len) return error.HandshakeFailed;
            len += try h.receive(buf[len..]);
        };
        switch (statusOf(buf[0..head_len]) orelse return error.HandshakeFailed) {
            200...299 => {},
            407 => return error.AuthFailed,
            // 宛先の不調を伝えられるのは、上流が動いているからである(RFC 9110 15.6.3)。
            502, 504 => return error.TargetFailed,
            else => return error.HandshakeFailed,
        }
        down.append(buf[head_len..len]);
    }

    /// RFC 1928 と RFC 1929。名前はそのまま渡し、解決は上流に任せる。
    fn connectSocks(h: Handshake, host: []const u8, port: u16, credentials: ?proxy_url.Credentials) Error!void {
        const none = 0;
        const password = 2;
        try h.send(if (credentials == null) &.{ 5, 1, none } else &.{ 5, 2, none, password });
        const chosen = try h.receiveArray(2);
        if (chosen[0] != 5) return error.HandshakeFailed;
        if (chosen[1] == password and credentials != null) {
            var buf: [3 + 2 * 255]u8 = undefined;
            defer std.crypto.secureZero(u8, &buf);
            var w: std.Io.Writer = .fixed(&buf);
            w.writeByte(1) catch unreachable;
            for ([_][]const u8{ credentials.?.username, credentials.?.password }) |part| {
                w.writeByte(@intCast(part.len)) catch unreachable;
                w.writeAll(part) catch unreachable;
            }
            try h.send(w.buffered());
            if ((try h.receiveArray(2))[1] != 0) return error.AuthFailed;
        } else if (chosen[1] != none) return error.AuthFailed;

        var buf: [4 + 1 + 255 + 2]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeAll(&.{ 5, 1, 0 }) catch unreachable;
        if (literalAddress(host)) |address| switch (address) {
            .ip4 => |a| {
                w.writeByte(1) catch unreachable;
                w.writeAll(std.mem.asBytes(&a.addr)) catch unreachable;
            },
            .ip6 => |a| {
                w.writeByte(4) catch unreachable;
                w.writeAll(&a.addr) catch unreachable;
            },
        } else {
            if (host.len > 255) return error.TargetFailed;
            w.writeAll(&.{ 3, @intCast(host.len) }) catch unreachable;
            w.writeAll(host) catch unreachable;
        }
        w.writeInt(u16, port, .big) catch unreachable;
        try h.send(w.buffered());

        // 後に続くのは宛先のデータなので、応答の長さちょうどだけ読む。
        const head = try h.receiveArray(4);
        if (head[0] != 5) return error.HandshakeFailed;
        switch (head[1]) {
            0 => {},
            // 宛先のネットワークやホストに届かない、断られた、TTL が切れた。
            3...6 => return error.TargetFailed,
            else => return error.HandshakeFailed,
        }
        const address_len: usize = switch (head[3]) {
            1 => 4,
            3 => (try h.receiveArray(1))[0],
            4 => 16,
            else => return error.HandshakeFailed,
        };
        var bound: [255 + 2]u8 = undefined;
        try h.receiveAll(bound[0 .. address_len + 2]);
    }

    fn send(h: Handshake, bytes: []const u8) Error!void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            try h.ready(c.POLL.OUT);
            const n = c.send(h.fd, bytes[sent..].ptr, bytes.len - sent, c.MSG.NOSIGNAL);
            if (n < 0 and wouldBlock(n)) continue;
            if (n <= 0) return error.HandshakeFailed;
            sent += @intCast(n);
        }
    }

    fn receive(h: Handshake, buf: []u8) Error!usize {
        while (true) {
            try h.ready(c.POLL.IN);
            const n = c.recv(h.fd, buf.ptr, buf.len, 0);
            if (n < 0 and wouldBlock(n)) continue;
            return if (n > 0) @intCast(n) else error.HandshakeFailed;
        }
    }

    fn receiveAll(h: Handshake, buf: []u8) Error!void {
        var len: usize = 0;
        while (len < buf.len) len += try h.receive(buf[len..]);
    }

    fn receiveArray(h: Handshake, comptime len: usize) Error![len]u8 {
        var buf: [len]u8 = undefined;
        try h.receiveAll(&buf);
        return buf;
    }

    fn ready(h: Handshake, want: i16) Error!void {
        const left = h.deadline - nowMs();
        if (left <= 0 or !wait(h.fd, want, h.stop, @intCast(left))) return error.UpstreamTimeout;
    }
};

const Authority = struct {
    host: []const u8,
    port: u16,

    pub fn format(a: Authority, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v6 = std.mem.findScalar(u8, a.host, ':') != null;
        try w.print("{s}{s}{s}:{d}", .{ if (v6) "[" else "", a.host, if (v6) "]" else "", a.port });
    }
};

// アドレス

pub const Address = union(enum) {
    ip4: c.sockaddr.in,
    ip6: c.sockaddr.in6,

    fn from(any: *const c.sockaddr) ?Address {
        return switch (any.family) {
            c.AF.INET => .{ .ip4 = @as(*const c.sockaddr.in, @ptrCast(@alignCast(any))).* },
            c.AF.INET6 => .{ .ip6 = @as(*const c.sockaddr.in6, @ptrCast(@alignCast(any))).* },
            else => null,
        };
    }

    fn connect(address: *const Address, fd: c.fd_t) c_int {
        return switch (address.*) {
            .ip4 => |*a| c.connect(fd, @ptrCast(a), @sizeOf(c.sockaddr.in)),
            .ip6 => |*a| c.connect(fd, @ptrCast(a), @sizeOf(c.sockaddr.in6)),
        };
    }
};

fn isPublic(address: Address) bool {
    return switch (address) {
        .ip4 => |a| isPublicIp4(@bitCast(a.addr)),
        .ip6 => |a| isPublicIp6(a.addr),
    };
}

/// 上流プロキシのアドレスには、利用者が選んだものなので制限をかけない。
fn isAny(_: Address) bool {
    return true;
}

/// 名前解決をせずに、内部を指すと分かるホストか。`2130706433` のような数値の書き方も読む。
/// 名前が内部のアドレスに解決されるかどうかは分からない。
pub fn isInternalHost(host: []const u8) bool {
    if (literalAddress(host)) |address| return !isPublic(address);
    const name = std.mem.trimEnd(u8, host, ".");
    return std.ascii.eqlIgnoreCase(name, "localhost") or std.ascii.endsWithIgnoreCase(name, ".localhost");
}

/// ホストが IP アドレスそのものなら返す。名前解決はしない。
fn literalAddress(host: []const u8) ?Address {
    var host_z: [256]u8 = undefined;
    const text = std.mem.printSentinel(&host_z, "{s}", .{host}, 0) catch return null;
    var hints = std.mem.zeroes(c.addrinfo);
    hints.flags = .{ .NUMERICHOST = true };
    hints.socktype = c.SOCK.STREAM;
    var list: ?*c.addrinfo = null;
    if (c.getaddrinfo(text, null, &hints, &list) != @as(c.EAI, @fromBackingInt(0))) return null;
    const found = list orelse return null;
    defer c.freeaddrinfo(found);
    return Address.from(found.addr orelse return null);
}

pub fn isPublicIp4(ip: [4]u8) bool {
    return switch (ip[0]) {
        0, 10, 127 => false,
        100 => ip[1] & 0xc0 != 64, // 100.64/10 CGNAT
        169 => ip[1] != 254, // リンクローカル。クラウドのメタデータもここ
        172 => ip[1] & 0xf0 != 16,
        192 => !(ip[1] == 168 or (ip[1] == 0 and (ip[2] == 0 or ip[2] == 2))),
        198 => !(ip[1] & 0xfe == 18 or (ip[1] == 51 and ip[2] == 100)),
        203 => !(ip[1] == 0 and ip[2] == 113),
        224...255 => false,
        else => true,
    };
}

pub fn isPublicIp6(ip: [16]u8) bool {
    const nat64 = [_]u8{ 0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0 };
    const mapped = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff };
    if (std.mem.eql(u8, ip[0..12], &nat64) or std.mem.eql(u8, ip[0..12], &mapped)) return isPublicIp4(ip[12..16].*);
    // グローバルユニキャストは 2000::/3 だけ。
    if (ip[0] & 0xe0 != 0x20) return false;
    if (ip[0] == 0x20 and ip[1] == 0x02) return isPublicIp4(ip[2..6].*); // 6to4
    if (ip[0] == 0x20 and ip[1] == 0x01) {
        if (ip[2] == 0 and ip[3] == 0) return false; // Teredo
        if (ip[2] == 0x0d and ip[3] == 0xb8) return false; // 文書用
    }
    return true;
}

fn hashHost(host: []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (host) |byte| h.update(&.{std.ascii.toLower(byte)});
    return @max(h.final(), 1); // 0 は空きの印
}

/// 前の IP の失敗を待ち切らずに次を試し、最初につながったものを返す。
fn connectAny(addresses: []const Address, stop: c.fd_t, deadline: i64) ?c.fd_t {
    var polls: [max_addresses + 1]c.pollfd = undefined;
    polls[0] = .{ .fd = stop, .events = c.POLL.IN, .revents = 0 };
    var pending: usize = 0;
    var winner: ?c.fd_t = null;
    defer for (polls[1..][0..pending]) |p| {
        if (p.fd != winner) _ = c.close(p.fd);
    };

    var next: usize = 0;
    var start_next = true;
    while (true) {
        while (next < addresses.len and (start_next or pending == 0)) {
            const address = &addresses[next];
            next += 1;
            const family: c_uint = switch (address.*) {
                .ip4 => c.AF.INET,
                .ip6 => c.AF.INET6,
            };
            const fd = c.socket(family, c.SOCK.STREAM | c.SOCK.CLOEXEC | c.SOCK.NONBLOCK, 0);
            if (fd < 0) continue;
            const rc = address.connect(fd);
            if (rc != 0 and c.errno(rc) != .INPROGRESS) {
                _ = c.close(fd);
                continue;
            }
            pending += 1;
            polls[pending] = .{ .fd = fd, .events = c.POLL.OUT, .revents = 0 };
            start_next = false;
        }
        if (pending == 0) return null;

        const left = deadline - nowMs();
        if (left <= 0) return null;
        const timeout = if (next < addresses.len) @min(left, connect_stagger_ms) else left;
        const ready = c.poll(&polls, pending + 1, @intCast(timeout));
        if (ready < 0 and c.errno(ready) != .INTR) return null;
        if (ready == 0) start_next = true;
        if (ready <= 0) continue;
        if (polls[0].revents != 0) return null;

        var i: usize = 1;
        while (i <= pending) {
            if (polls[i].revents == 0) {
                i += 1;
                continue;
            }
            var failure: c_int = 0;
            var len: c.socklen_t = @sizeOf(c_int);
            if (c.getsockopt(polls[i].fd, c.SOL.SOCKET, c.SO.ERROR, &failure, &len) == 0 and failure == 0) {
                winner = polls[i].fd;
                setNoDelay(winner.?);
                return winner;
            }
            _ = c.close(polls[i].fd);
            polls[i] = polls[pending];
            pending -= 1;
            start_next = true;
        }
    }
}

// 要求

/// 要求の先頭(要求行とヘッダ)の置き場。続けて届いた本文も後ろに入る。
const Head = struct {
    buf: [max_head]u8 = undefined,
    len: usize = 0,

    /// 空行までを返す。中の null は長すぎる要求、外の null は接続の終わり。
    fn read(h: *Head, client: c.fd_t, stop: c.fd_t) ??[]const u8 {
        while (true) {
            if (std.mem.find(u8, h.buf[0..h.len], "\r\n\r\n")) |end| return h.buf[0 .. end + 4];
            if (h.len == h.buf.len) return @as(?[]const u8, null);
            if (!wait(client, c.POLL.IN, stop, idle_timeout_ms)) return null;
            const n = c.recv(client, h.buf[h.len..].ptr, h.buf.len - h.len, 0);
            if (n < 0 and wouldBlock(n)) continue;
            if (n <= 0) return null;
            h.len += @intCast(n);
        }
    }
};

const Request = struct {
    host: []const u8,
    port: u16,
    /// ヘッダの後に続くバイト数。終わりが分からなければ最大値。
    body_len: u64,
    /// `CONNECT` なら null。
    forward: ?Forward,

    fn parse(head: []const u8) ?Request {
        const line, const headers = std.mem.cut(u8, head, "\r\n").?;
        const method, const rest = std.mem.cutScalar(u8, line, ' ') orelse return null;
        const target, const version = std.mem.cutScalar(u8, rest, ' ') orelse return null;
        if (method.len == 0 or !std.mem.startsWith(u8, version, "HTTP/1.")) return null;
        for (target) |byte| if (byte <= ' ' or byte == 0x7f) return null;

        if (std.mem.eql(u8, method, "CONNECT")) {
            const host, const port = splitAuthority(target) orelse return null;
            return .{ .host = host, .port = port orelse return null, .body_len = std.math.maxInt(u64), .forward = null };
        }
        const scheme = "http://";
        if (!std.ascii.startsWithIgnoreCase(target, scheme)) return null;
        const after = target[scheme.len..];
        const authority_end = std.mem.findAny(u8, after, "/?") orelse after.len;
        const host, const port = splitAuthority(after[0..authority_end]) orelse return null;

        var body_len: u64 = 0;
        var lines = std.mem.splitSequence(u8, headers, "\r\n");
        while (lines.next()) |header| {
            const name, const value = std.mem.cutScalar(u8, header, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(name, "Transfer-Encoding")) {
                body_len = std.math.maxInt(u64);
                break;
            }
            if (std.ascii.eqlIgnoreCase(name, "Content-Length")) {
                body_len = std.fmt.parseInt(u64, std.mem.trim(u8, value, " \t"), 10) catch return null;
            }
        }
        return .{
            .host = host,
            .port = port orelse 80,
            .body_len = body_len,
            .forward = .{ .method = method, .path = after[authority_end..], .headers = headers },
        };
    }
};

/// 上流へ送る要求。応答の終わりを接続の終わりで知るため、毎回閉じてもらう。
const Forward = struct {
    method: []const u8,
    path: []const u8,
    headers: []const u8,

    /// HTTP プロキシへ送るときに足すもの。
    const Via = struct { host: []const u8, port: u16, authorization: []const u8 };

    /// `via` が null なら、宛先へ直接送る形にする。
    fn write(f: Forward, out: *Pipe, via: ?Via) bool {
        var w: std.Io.Writer = .fixed(&out.buf);
        f.writeTo(&w, via) catch return false;
        out.end = w.end;
        return true;
    }

    fn writeTo(f: Forward, w: *std.Io.Writer, via: ?Via) std.Io.Writer.Error!void {
        try w.print("{s} ", .{f.method});
        if (via) |v| try w.print("http://{f}", .{Authority{ .host = v.host, .port = v.port }});
        try w.print("{s}{s} HTTP/1.1\r\n", .{ if (std.mem.startsWith(u8, f.path, "/")) "" else "/", f.path });
        var lines = std.mem.splitSequence(u8, f.headers, "\r\n");
        while (lines.next()) |header| {
            const name = (std.mem.cutScalar(u8, header, ':') orelse continue)[0];
            const own = for ([_][]const u8{ "Connection", "Proxy-Connection", "Proxy-Authorization", "Keep-Alive" }) |hop| {
                if (std.ascii.eqlIgnoreCase(name, hop)) break true;
            } else false;
            if (!own) try w.print("{s}\r\n", .{header});
        }
        if (via) |v| try w.writeAll(v.authorization);
        try w.writeAll("Connection: close\r\n\r\n");
    }
};

/// `host:port`、`[v6]:port`。利用者名を含むものは読まない。
fn splitAuthority(text: []const u8) ?struct { []const u8, ?u16 } {
    if (std.mem.findScalar(u8, text, '@') != null) return null;
    const host, const after = if (std.mem.cutPrefix(u8, text, "[")) |inner|
        std.mem.cutScalar(u8, inner, ']') orelse return null
    else at: {
        const end = std.mem.findScalar(u8, text, ':') orelse text.len;
        break :at .{ text[0..end], text[end..] };
    };
    if (host.len == 0) return null;
    if (after.len == 0) return .{ host, null };
    if (after[0] != ':') return null;
    return .{ host, std.fmt.parseInt(u16, after[1..], 10) catch return null };
}

fn reply(client: c.fd_t, comptime status: []const u8) void {
    const text = "HTTP/1.1 " ++ status ++ "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
    _ = c.send(client, text, text.len, c.MSG.NOSIGNAL);
}

// 中継

const Pipe = struct {
    buf: [relay_buffer]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    fn append(p: *Pipe, bytes: []const u8) void {
        @memcpy(p.buf[p.end..][0..bytes.len], bytes);
        p.end += bytes.len;
    }

    fn isEmpty(p: *const Pipe) bool {
        return p.start == p.end;
    }

    fn hasSpace(p: *const Pipe) bool {
        return p.end < p.buf.len;
    }

    /// 相手が閉じていれば null。
    fn fill(p: *Pipe, fd: c.fd_t, limit: u64) ?usize {
        const space = p.buf[p.end..];
        const n = c.recv(fd, space.ptr, @intCast(@min(space.len, limit)), 0);
        if (n < 0 and wouldBlock(n)) return 0;
        if (n <= 0) return null;
        p.end += @intCast(n);
        return @intCast(n);
    }

    /// 送れるだけ送る。相手が閉じていれば false。
    fn flush(p: *Pipe, fd: c.fd_t) bool {
        while (!p.isEmpty()) {
            const n = c.send(fd, p.buf[p.start..].ptr, p.end - p.start, c.MSG.NOSIGNAL);
            if (n < 0) return wouldBlock(n);
            p.start += @intCast(n);
        }
        p.start = 0;
        p.end = 0;
        return true;
    }
};

/// どちらかが閉じるまで中継する。`request_left` バイトを送り終えた後にクライアントから届くのは
/// 次の要求で、行き先が違うことがあるので、中継せずに `.next_request` を返す。
fn relay(stop: c.fd_t, client: c.fd_t, upstream: c.fd_t, up: *Pipe, down: *Pipe, request_len: u64) enum { closed, next_request } {
    var request_left = request_len;
    var upstream_open = true;
    while (true) {
        // 上流が本文を読まずに応答して閉じることがある。届いている応答は読み切る。
        if (!up.flush(upstream)) up.* = .{};
        if (!down.flush(client)) return .closed;
        if (!upstream_open and down.isEmpty()) return .closed;

        const read_client = request_left == 0 or up.hasSpace();
        const read_upstream = upstream_open and down.hasSpace();
        const client_events = events(read_client, !down.isEmpty());
        const upstream_events = events(read_upstream, !up.isEmpty());
        var polls = [_]c.pollfd{
            .{ .fd = stop, .events = c.POLL.IN, .revents = 0 },
            // 待つものがない記述子を外さないと、切断の通知で空回りする。
            .{ .fd = if (client_events != 0) client else -1, .events = client_events, .revents = 0 },
            .{ .fd = if (upstream_events != 0) upstream else -1, .events = upstream_events, .revents = 0 },
        };
        const ready = c.poll(&polls, polls.len, idle_timeout_ms);
        if (ready < 0 and c.errno(ready) == .INTR) continue;
        if (ready <= 0 or polls[0].revents != 0) return .closed;

        const readable = c.POLL.IN | c.POLL.HUP | c.POLL.ERR;
        if (read_client and polls[1].revents & readable != 0) {
            if (request_left == 0) {
                var byte: [1]u8 = undefined;
                return if (c.recv(client, &byte, 1, c.MSG.PEEK) > 0) .next_request else .closed;
            }
            request_left -= up.fill(client, request_left) orelse return .closed;
        }
        if (read_upstream and polls[2].revents & readable != 0) {
            if (down.fill(upstream, std.math.maxInt(u64)) == null) upstream_open = false;
        }
    }
}

fn events(read: bool, write: bool) i16 {
    return (if (read) @as(i16, c.POLL.IN) else 0) | (if (write) @as(i16, c.POLL.OUT) else 0);
}

// 記述子

/// `fd` が使えるまで待つ。停止の合図か時間切れなら false。
fn wait(fd: c.fd_t, want: i16, stop: c.fd_t, timeout_ms: c_int) bool {
    var polls = [_]c.pollfd{
        .{ .fd = stop, .events = c.POLL.IN, .revents = 0 },
        .{ .fd = fd, .events = want, .revents = 0 },
    };
    while (true) {
        const ready = c.poll(&polls, polls.len, timeout_ms);
        if (ready < 0 and c.errno(ready) == .INTR) continue;
        return ready > 0 and polls[0].revents == 0;
    }
}

fn wouldBlock(rc: isize) bool {
    return switch (c.errno(rc)) {
        .AGAIN, .INTR => true,
        else => false,
    };
}

/// 小さな TLS レコードをためずに送る。
fn setNoDelay(fd: c.fd_t) void {
    const on: c_int = 1;
    _ = c.setsockopt(fd, c.IPPROTO.TCP, linux.TCP.NODELAY, &on, @sizeOf(c_int));
}

fn nowMs() i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * std.time.ms_per_s + @divTrunc(@as(i64, ts.nsec), std.time.ns_per_ms);
}

fn pause(ms: isize) void {
    const ts: c.timespec = .{ .sec = 0, .nsec = ms * std.time.ns_per_ms };
    _ = c.nanosleep(&ts, null);
}

// テスト

const testing = std.testing;

test "公開アドレスだけを通す" {
    const public = [_][4]u8{ .{ 8, 8, 8, 8 }, .{ 100, 63, 0, 1 }, .{ 100, 128, 0, 1 }, .{ 172, 15, 0, 1 }, .{ 172, 32, 0, 1 }, .{ 192, 167, 0, 1 }, .{ 169, 253, 0, 1 } };
    for (public) |ip| try testing.expect(isPublicIp4(ip));
    const internal = [_][4]u8{
        .{ 127, 0, 0, 1 },   .{ 127, 0, 0, 2 },       .{ 10, 0, 0, 1 },   .{ 172, 16, 0, 1 },  .{ 172, 31, 255, 255 },
        .{ 192, 168, 1, 1 }, .{ 169, 254, 169, 254 }, .{ 100, 64, 0, 1 }, .{ 100, 127, 0, 1 }, .{ 0, 0, 0, 0 },
        .{ 224, 0, 0, 1 },   .{ 255, 255, 255, 255 }, .{ 198, 18, 0, 1 }, .{ 203, 0, 113, 1 },
    };
    for (internal) |ip| try testing.expect(!isPublicIp4(ip));
}

test "IPv6 は埋め込まれた IPv4 まで見る" {
    for ([_][]const u8{ "2606:4700::1111", "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1" }) |text| {
        try testing.expect(isPublic(literalAddress(text).?));
    }
    for ([_][]const u8{
        "::",         "::1",     "::ffff:127.0.0.1", "::ffff:169.254.169.254", "::127.0.0.1", "fe80::1",
        "fd00::1",    "ff02::1", "64:ff9b::a00:1",   "2002:7f00:1::1",         "2001:db8::1", "2001:0:1::1",
        "2130706433", "0x7f.1",  "0177.0.0.1",
    }) |text| try testing.expect(!isPublic(literalAddress(text).?));
}

test "要求の行き先と本文の長さを読む" {
    const tunnel = Request.parse("CONNECT [2606:4700::1]:443 HTTP/1.1\r\nHost: x\r\n\r\n").?;
    try testing.expectEqualStrings("2606:4700::1", tunnel.host);
    try testing.expectEqual(@as(u16, 443), tunnel.port);
    try testing.expectEqual(null, tunnel.forward);
    const post = Request.parse("POST http://a.example:8080?q=1 HTTP/1.1\r\ncontent-length: 12\r\n\r\n").?;
    try testing.expectEqualStrings("a.example", post.host);
    try testing.expectEqual(@as(u16, 8080), post.port);
    try testing.expectEqual(@as(u64, 12), post.body_len);
    try testing.expectEqualStrings("?q=1", post.forward.?.path);
    for ([_][]const u8{
        "GET / HTTP/1.1\r\n\r\n",                   "GET https://a.example/ HTTP/1.1\r\n\r\n",  "CONNECT a.example HTTP/1.1\r\n\r\n",
        "CONNECT a.example:99999 HTTP/1.1\r\n\r\n", "GET http://u@a.example/ HTTP/1.1\r\n\r\n", "GET http:///x HTTP/1.1\r\n\r\n",
        "CONNECT [::1:443 HTTP/1.1\r\n\r\n",        "GET http://a.example/\r\n\r\n",            "\r\n\r\n",
    }) |bad| try testing.expectEqual(null, Request.parse(bad));
}

/// テスト用の上流。1 接続ごとに要求を 1 つ読み、決まった応答を返して閉じる。
const TestUpstream = struct {
    listener: c.fd_t,
    port: u16,
    thread: std.Thread,
    connections: usize,
    keep_open: bool,
    received: [4096]u8 = undefined,
    received_len: usize = 0,

    fn start(u: *TestUpstream, connections: usize, keep_open: bool) !void {
        var address: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
        try testing.expect(c.bind(fd, @ptrCast(&address), len) == 0 and c.listen(fd, 8) == 0);
        try testing.expect(c.getsockname(fd, @ptrCast(&address), &len) == 0);
        u.* = .{ .listener = fd, .port = std.mem.bigToNative(u16, address.port), .thread = undefined, .connections = connections, .keep_open = keep_open };
        if (connections > 0) u.thread = try .spawn(.{}, run, .{u});
    }

    fn run(u: *TestUpstream) void {
        var open: [4]c.fd_t = undefined;
        for (0..u.connections) |i| {
            const fd = c.accept(u.listener, null, null);
            open[i] = fd;
            const from = u.received_len;
            while (std.mem.find(u8, u.received[from..u.received_len], "\r\n\r\n") == null) {
                const n = c.recv(fd, u.received[u.received_len..].ptr, u.received.len - u.received_len, 0);
                if (n <= 0) break;
                u.received_len += @intCast(n);
            }
            const text = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok";
            _ = c.send(fd, text, text.len, c.MSG.NOSIGNAL);
            if (!u.keep_open) _ = c.close(fd);
        }
        if (u.keep_open) for (open[0..u.connections]) |fd| {
            var byte: [1]u8 = undefined;
            _ = c.recv(fd, &byte, 1, 0);
            _ = c.close(fd);
        };
    }

    fn join(u: *TestUpstream) void {
        if (u.connections > 0) u.thread.join();
        u.connections = 0;
    }

    fn deinit(u: *TestUpstream) void {
        u.join();
        _ = c.close(u.listener);
    }

    /// 誰も接続していないこと。
    fn untouched(u: *const TestUpstream) bool {
        var polls = [_]c.pollfd{.{ .fd = u.listener, .events = c.POLL.IN, .revents = 0 }};
        return c.poll(&polls, 1, 50) == 0;
    }
};

const TestClient = struct {
    fd: c.fd_t,
    buf: [4096]u8 = undefined,

    fn connect(port: u16) !TestClient {
        const address: c.sockaddr.in = .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
        const limit: c.timeval = .{ .sec = 5, .usec = 0 };
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVTIMEO, &limit, @sizeOf(c.timeval));
        try testing.expect(c.connect(fd, @ptrCast(&address), @sizeOf(c.sockaddr.in)) == 0);
        return .{ .fd = fd };
    }

    fn close(t: *TestClient) void {
        _ = c.close(t.fd);
    }

    /// `end` で終わるまで読む。
    fn ask(t: *TestClient, request: []const u8, end: []const u8) ![]const u8 {
        try testing.expectEqual(@as(isize, @intCast(request.len)), c.send(t.fd, request.ptr, request.len, c.MSG.NOSIGNAL));
        var len: usize = 0;
        while (!std.mem.endsWith(u8, t.buf[0..len], end)) {
            const n = c.recv(t.fd, t.buf[len..].ptr, t.buf.len - len, 0);
            if (n <= 0) return error.ConnectionClosed;
            len += @intCast(n);
        }
        return t.buf[0..len];
    }
};

fn isLoopback(address: Address) bool {
    return !isPublic(address);
}

test "内部のアドレスは 403 で断り、上流に触れない" {
    var proxy: *Proxy = try .start(testing.allocator);
    defer proxy.deinit();
    var upstream: TestUpstream = undefined;
    try upstream.start(0, false);
    defer upstream.deinit();
    var buf: [128]u8 = undefined;
    for ([_][]const u8{ "127.0.0.1", "127.0.0.2", "10.0.0.1", "169.254.169.254", "100.64.0.1", "[::1]", "[::ffff:127.0.0.1]", "[fd00::1]", "localhost" }) |host| {
        inline for (.{ "CONNECT {s}:{d} HTTP/1.1\r\n\r\n", "GET http://{s}:{d}/a HTTP/1.1\r\n\r\n" }) |form| {
            var client: TestClient = try .connect(proxy.port);
            defer client.close();
            const request = try std.mem.print(&buf, form, .{ host, upstream.port });
            try testing.expect(std.mem.startsWith(u8, try client.ask(request, "\r\n\r\n"), "HTTP/1.1 403 Forbidden\r\n"));
        }
        try testing.expect(proxy.wasRefused(std.mem.trim(u8, host, "[]")));
    }
    try testing.expect(!proxy.wasRefused("example.com"));
    try testing.expect(upstream.untouched());
}

test "CONNECT は両方向をそのまま中継する" {
    var proxy: *Proxy = try .startWith(testing.allocator, .{ .direct = isLoopback });
    defer proxy.deinit();
    var upstream: TestUpstream = undefined;
    try upstream.start(1, false);
    defer upstream.deinit();
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    var buf: [128]u8 = undefined;
    const connect = try std.mem.print(&buf, "CONNECT 127.0.0.1:{d} HTTP/1.1\r\n\r\n", .{upstream.port});
    try testing.expectEqualStrings("HTTP/1.1 200 Connection Established\r\n\r\n", try client.ask(connect, "\r\n\r\n"));
    try testing.expectEqualStrings("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", try client.ask("raw bytes\r\n\r\n", "ok"));
    upstream.join();
    try testing.expectEqualStrings("raw bytes\r\n\r\n", upstream.received[0..upstream.received_len]);
}

test "平文の要求は origin-form に直し、同じ接続の次の要求は別の上流へ送る" {
    var proxy: *Proxy = try .startWith(testing.allocator, .{ .direct = isLoopback });
    defer proxy.deinit();
    // 閉じるよう頼んでも閉じない上流。次の要求を取り違えないことを見る。
    var first: TestUpstream = undefined;
    try first.start(1, true);
    defer first.deinit();
    var second: TestUpstream = undefined;
    try second.start(1, false);
    defer second.deinit();
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    var buf: [256]u8 = undefined;
    const get = try std.mem.print(&buf, "GET http://127.0.0.1:{d}/a?b=c HTTP/1.1\r\nHost: a.example\r\nProxy-Connection: keep-alive\r\n\r\n", .{first.port});
    _ = try client.ask(get, "ok");
    const next = try std.mem.print(&buf, "GET http://127.0.0.1:{d} HTTP/1.1\r\nHost: b.example\r\n\r\n", .{second.port});
    _ = try client.ask(next, "ok");
    first.join();
    second.join();
    try testing.expectEqualStrings("GET /a?b=c HTTP/1.1\r\nHost: a.example\r\nConnection: close\r\n\r\n", first.received[0..first.received_len]);
    try testing.expectEqualStrings("GET / HTTP/1.1\r\nHost: b.example\r\nConnection: close\r\n\r\n", second.received[0..second.received_len]);
}

test "読めない要求は 400、つながらない相手は 502" {
    var proxy: *Proxy = try .startWith(testing.allocator, .{ .direct = isLoopback });
    defer proxy.deinit();
    var closed: TestUpstream = undefined;
    try closed.start(0, false);
    closed.deinit();
    var buf: [64]u8 = undefined;
    const dead = try std.mem.print(&buf, "CONNECT 127.0.0.1:{d} HTTP/1.1\r\n\r\n", .{closed.port});
    var long: [max_head]u8 = @splat('a');
    @memcpy(long[0..17], "GET http://a.b/ X");
    for ([_][2][]const u8{ .{ "GET / HTTP/1.1\r\n\r\n", "400" }, .{ &long, "400" }, .{ dead, "502" } }) |case| {
        var client: TestClient = try .connect(proxy.port);
        defer client.close();
        const answer = try client.ask(case[0], "\r\n\r\n");
        try testing.expectEqualStrings(case[1], answer["HTTP/1.1 ".len..][0..3]);
    }
}

test "中継の途中でも、すぐに止まって後始末する" {
    var proxy: *Proxy = try .startWith(testing.allocator, .{ .direct = isLoopback });
    var upstream: TestUpstream = undefined;
    try upstream.start(1, true);
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    var buf: [64]u8 = undefined;
    _ = try client.ask(try std.mem.print(&buf, "CONNECT 127.0.0.1:{d} HTTP/1.1\r\n\r\n", .{upstream.port}), "\r\n\r\n");
    _ = try client.ask("x\r\n\r\n", "ok");
    const started = nowMs();
    proxy.deinit();
    try testing.expect(nowMs() - started < 150);
    upstream.deinit();
}

test "名前解決をせずに内部のホストを見分ける" {
    for ([_][]const u8{ "localhost", "LOCALHOST.", "a.localhost", "127.0.0.1", "2130706433", "::1", "10.1.2.3", "169.254.169.254" }) |host| {
        try testing.expect(isInternalHost(host));
    }
    for ([_][]const u8{ "example.com", "localhost.example", "8.8.8.8", "2606:4700::1111", "" }) |host| {
        try testing.expect(!isInternalHost(host));
    }
}

/// 決まったやり取りをする上流プロキシ。届いたバイトが違えば、そこで接続を閉じる。
const TestScript = struct {
    listener: c.fd_t,
    port: u16,
    steps: []const Step,
    thread: std.Thread,
    /// 期待どおりに届いた手順の数。
    matched: usize = 0,

    const Step = struct { expect: []const u8, send: []const u8 };

    fn start(t: *TestScript, steps: []const Step) !void {
        var address: c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        var len: c.socklen_t = @sizeOf(c.sockaddr.in);
        const fd = c.socket(c.AF.INET, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0);
        const limit: c.timeval = .{ .sec = 5, .usec = 0 };
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVTIMEO, &limit, @sizeOf(c.timeval));
        try testing.expect(c.bind(fd, @ptrCast(&address), len) == 0 and c.listen(fd, 8) == 0);
        try testing.expect(c.getsockname(fd, @ptrCast(&address), &len) == 0);
        t.* = .{ .listener = fd, .port = std.mem.bigToNative(u16, address.port), .steps = steps, .thread = undefined };
        t.thread = try .spawn(.{}, run, .{t});
    }

    fn run(t: *TestScript) void {
        const fd = c.accept(t.listener, null, null);
        if (fd < 0) return;
        defer _ = c.close(fd);
        var buf: [1024]u8 = undefined;
        for (t.steps) |step| {
            var len: usize = 0;
            while (len < step.expect.len) {
                const n = c.recv(fd, buf[len..].ptr, step.expect.len - len, 0);
                if (n <= 0) return;
                len += @intCast(n);
            }
            if (!std.mem.eql(u8, step.expect, buf[0..len])) return;
            t.matched += 1;
            _ = c.send(fd, step.send.ptr, step.send.len, c.MSG.NOSIGNAL);
        }
        // 読み残したまま閉じると RST になり、送った返事が相手に届く前に消えることがある。
        _ = c.shutdown(fd, c.SHUT.WR);
        while (c.recv(fd, &buf, buf.len, 0) > 0) {}
    }

    fn finish(t: *TestScript) usize {
        t.thread.join();
        _ = c.close(t.listener);
        return t.matched;
    }
};

const TestAsk = struct { send: []const u8, answer: []const u8 };

fn expectRelayed(comptime scheme_and_user: []const u8, steps: []const TestScript.Step, asks: []const TestAsk) !void {
    var upstream: TestScript = undefined;
    try upstream.start(steps);
    var buf: [128]u8 = undefined;
    const url = try std.mem.print(&buf, scheme_and_user ++ "127.0.0.1:{d}", .{upstream.port});
    const outcome = askThrough(url, asks);
    const matched = upstream.finish();
    try outcome;
    try testing.expectEqual(steps.len, matched);
}

fn askThrough(url: []const u8, asks: []const TestAsk) !void {
    var proxy: *Proxy = try .startWithOptions(testing.allocator, .{ .upstream_proxy = url });
    defer proxy.deinit();
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    for (asks) |ask| try testing.expectEqualStrings(ask.answer, try client.ask(ask.send, ask.answer[ask.answer.len - 2 ..]));
}

const established = "HTTP/1.1 200 Connection Established\r\n\r\n";
const bad_gateway = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";

test "HTTP の上流に、認証を付けて CONNECT を頼む" {
    // 名前は手元で解決できないものでよい。
    try expectRelayed("http://user:p%40ss@", &.{
        .{
            .expect = "CONNECT site.invalid:443 HTTP/1.1\r\nHost: site.invalid:443\r\nProxy-Authorization: Basic dXNlcjpwQHNz\r\n\r\n",
            .send = "HTTP/1.1 200 OK\r\nX-Proxy: 1\r\n\r\n",
        },
        .{ .expect = "ping", .send = "pong" },
    }, &.{
        .{ .send = "CONNECT site.invalid:443 HTTP/1.1\r\nProxy-Authorization: Basic ZHVtbXk=\r\n\r\n", .answer = established },
        .{ .send = "ping", .answer = "pong" },
    });
}

test "開通の応答と一緒に届いたデータも渡す" {
    try expectRelayed("http://", &.{.{
        .expect = "CONNECT [2606:4700::1]:22 HTTP/1.1\r\nHost: [2606:4700::1]:22\r\n\r\n",
        .send = "HTTP/1.0 200 OK\r\n\r\nbanner",
    }}, &.{.{ .send = "CONNECT [2606:4700::1]:22 HTTP/1.1\r\n\r\n", .answer = established ++ "banner" }});
}

test "平文の要求は、認証を付けて absolute-form のまま HTTP の上流へ送る" {
    try expectRelayed("http://user:pass@", &.{.{
        .expect = "GET http://site.invalid:80/a?b=c HTTP/1.1\r\nHost: site.invalid\r\nProxy-Authorization: Basic dXNlcjpwYXNz\r\nConnection: close\r\n\r\n",
        .send = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    }}, &.{.{
        .send = "GET http://site.invalid/a?b=c HTTP/1.1\r\nHost: site.invalid\r\nProxy-Connection: keep-alive\r\n\r\n",
        .answer = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok",
    }});
}

const socks_ok = "\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00";

test "SOCKS5 の上流に、認証してから名前のまま頼む" {
    try expectRelayed("socks5://user:pass@", &.{
        .{ .expect = "\x05\x02\x00\x02", .send = "\x05\x02" },
        .{ .expect = "\x01\x04user\x04pass", .send = "\x01\x00" },
        .{ .expect = "\x05\x01\x00\x03\x0csite.invalid\x01\xbb", .send = "\x05\x00\x00\x03\x03abc\x00\x00banner" },
        .{ .expect = "ping", .send = "pong" },
    }, &.{
        .{ .send = "CONNECT site.invalid:443 HTTP/1.1\r\n\r\n", .answer = established ++ "banner" },
        .{ .send = "ping", .answer = "pong" },
    });
}

test "SOCKS5 の上流へは、平文の要求を origin-form で送る" {
    try expectRelayed("socks5h://", &.{
        .{ .expect = "\x05\x01\x00", .send = "\x05\x00" },
        .{ .expect = "\x05\x01\x00\x01\x08\x08\x08\x08\x00\x50", .send = socks_ok },
        .{ .expect = "GET /a HTTP/1.1\r\nHost: 8.8.8.8\r\nConnection: close\r\n\r\n", .send = "HTTP/1.1 204 No Content\r\n\r\n" },
    }, &.{.{ .send = "GET http://8.8.8.8/a HTTP/1.1\r\nHost: 8.8.8.8\r\n\r\n", .answer = "HTTP/1.1 204 No Content\r\n\r\n" }});
}

test "上流プロキシに断られたら 502 を返し、直接はつながない" {
    const ask: TestAsk = .{ .send = "CONNECT site.invalid:443 HTTP/1.1\r\n\r\n", .answer = bad_gateway };
    try expectRelayed("http://", &.{.{
        .expect = "CONNECT site.invalid:443 HTTP/1.1\r\nHost: site.invalid:443\r\n\r\n",
        .send = "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n",
    }}, &.{ask});
    try expectRelayed("socks5://user:pass@", &.{
        .{ .expect = "\x05\x02\x00\x02", .send = "\x05\x02" },
        .{ .expect = "\x01\x04user\x04pass", .send = "\x01\x01" },
    }, &.{ask});
    // 認証を頼んでいないのに求めてくる。
    try expectRelayed("socks5://", &.{.{ .expect = "\x05\x01\x00", .send = "\x05\x02" }}, &.{ask});
    // 宛先につながらない。
    try expectRelayed("socks5://", &.{
        .{ .expect = "\x05\x01\x00", .send = "\x05\x00" },
        .{ .expect = "\x05\x01\x00\x03\x0csite.invalid\x01\xbb", .send = "\x05\x05\x00\x01\x00\x00\x00\x00\x00\x00" },
    }, &.{ask});
}

/// `answer` だけを返す上流を通して 1 回頼み、記録された失敗を返す。`answer` が null なら、つないだまま黙る。
fn failureThrough(comptime scheme: []const u8, request: []const u8, answer: ?[]const u8) !?UpstreamFailure {
    var upstream: TestScript = undefined;
    // 届くバイト数だけを合わせ、中身は見ない。
    try upstream.start(if (answer) |text| &.{.{ .expect = "", .send = text }} else &.{.{ .expect = &@as([1024]u8, @splat(0)), .send = "" }});
    defer _ = upstream.finish();
    var buf: [64]u8 = undefined;
    var proxy: *Proxy = try .startWithOptions(testing.allocator, .{
        .upstream_proxy = try std.mem.print(&buf, scheme ++ "127.0.0.1:{d}", .{upstream.port}),
        .upstream_timeout_ms = 200,
    });
    defer proxy.deinit();
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    const started = nowMs();
    try testing.expectEqualStrings(bad_gateway, try client.ask(request, "\r\n\r\n"));
    try testing.expect(nowMs() - started < 1_000);
    const failed = proxy.upstreamFailed();
    const failure = proxy.takeUpstreamFailure();
    try testing.expectEqual(failed, failure != null);
    try testing.expect(!proxy.upstreamFailed());
    return failure;
}

test "上流プロキシの失敗を種類ごとに記録し、宛先の失敗とは区別する" {
    const tunnel = "CONNECT site.invalid:443 HTTP/1.1\r\n\r\n";
    const plain = "GET http://site.invalid/ HTTP/1.1\r\n\r\n";
    const denied = "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n";
    try testing.expectEqual(.timeout, try failureThrough("http://", tunnel, null));
    try testing.expectEqual(.timeout, try failureThrough("http://", plain, null));
    try testing.expectEqual(.timeout, try failureThrough("socks5://", tunnel, null));
    try testing.expectEqual(.auth_failed, try failureThrough("http://", tunnel, denied));
    try testing.expectEqual(.auth_failed, try failureThrough("http://", plain, denied));
    try testing.expectEqual(.auth_failed, try failureThrough("socks5://", tunnel, "\x05\xff"));
    try testing.expectEqual(.handshake_failed, try failureThrough("http://", tunnel, "HTTP/1.1 403 Forbidden\r\n\r\n"));
    try testing.expectEqual(.handshake_failed, try failureThrough("http://", tunnel, "SSH-2.0-x\r\n\r\n"));
    try testing.expectEqual(.handshake_failed, try failureThrough("socks5://", tunnel, "\x05\x00\x05\x01\x00\x01"));
    for ([_][]const u8{ "502 Bad Gateway", "504 Gateway Timeout" }) |status| {
        var buf: [64]u8 = undefined;
        try testing.expectEqual(null, try failureThrough("http://", tunnel, try std.mem.print(&buf, "HTTP/1.1 {s}\r\n\r\n", .{status})));
    }
    try testing.expectEqual(null, try failureThrough("socks5://", tunnel, "\x05\x00\x05\x05\x00\x01"));
}

test "つながらない上流プロキシを記録し、溜まった失敗は最も新しいものを返して空にする" {
    var closed: TestUpstream = undefined;
    try closed.start(0, false);
    closed.deinit();
    var buf: [64]u8 = undefined;
    var proxy: *Proxy = try .startWithOptions(testing.allocator, .{ .upstream_proxy = try std.mem.print(&buf, "http://127.0.0.1:{d}", .{closed.port}) });
    defer proxy.deinit();
    try testing.expect(!proxy.upstreamFailed());
    try testing.expectEqual(null, proxy.takeUpstreamFailure());
    for (0..proxy.upstream_failures.len + 3) |_| proxy.noteUpstreamFailure(.timeout);
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    try testing.expectEqualStrings(bad_gateway, try client.ask("CONNECT site.invalid:443 HTTP/1.1\r\n\r\n", "\r\n\r\n"));
    try testing.expect(proxy.upstreamFailed());
    try testing.expectEqual(.connect_failed, proxy.takeUpstreamFailure());
    try testing.expect(!proxy.upstreamFailed());
}

test "上流プロキシの返事を待っていても、すぐに止まる" {
    var upstream: TestUpstream = undefined;
    try upstream.start(0, false);
    defer upstream.deinit();
    var buf: [64]u8 = undefined;
    var proxy: *Proxy = try .startWithOptions(testing.allocator, .{ .upstream_proxy = try std.mem.print(&buf, "socks5://u:p@127.0.0.1:{d}", .{upstream.port}) });
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    const request = "CONNECT site.invalid:443 HTTP/1.1\r\n\r\n";
    _ = c.send(client.fd, request, request.len, c.MSG.NOSIGNAL);
    try testing.expect(!upstream.untouched());
    const started = nowMs();
    proxy.deinit();
    try testing.expect(nowMs() - started < 150);
}

test "上流プロキシがなければ `start` と同じく検査し、使えない URL は断る" {
    var proxy: *Proxy = try .startWithOptions(testing.allocator, .{});
    defer proxy.deinit();
    var client: TestClient = try .connect(proxy.port);
    defer client.close();
    const answer = try client.ask("CONNECT 127.0.0.1:9 HTTP/1.1\r\n\r\n", "\r\n\r\n");
    try testing.expect(std.mem.startsWith(u8, answer, "HTTP/1.1 403 Forbidden\r\n"));

    for ([_][]const u8{ "https://u:p@h:443", "ftp://h:21", "http://h", "" }, [_]anyerror{
        error.UnsupportedUpstreamProxy, error.UnsupportedProxyScheme, error.MissingProxyPort, error.InvalidProxyUrl,
    }) |url, expected| {
        try testing.expectError(expected, Proxy.startWithOptions(testing.allocator, .{ .upstream_proxy = url }));
    }
}
