//! 上流プロキシの URL の読み取りと、複数のプロキシの選び分け。通信も時計の読み取りもしない。
//!
//! プロキシの URL には認証情報が入る。ログ、エラー、JSON に出すときは必ず `redact` を通すこと。

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Scheme = enum {
    http,
    https,
    /// 名前解決は必ずプロキシに任せる。`socks5://` と書かれても、手元の DNS に宛先を漏らさない。
    socks5h,
};

pub const ParseError = error{
    InvalidProxyUrl,
    UnsupportedProxyScheme,
    /// 既定のポートは実装ごとに違うので、推測しない。
    MissingProxyPort,
};

/// ユーザー名とパスワードの、復号した後のそれぞれの上限。
pub const max_credential = 1024;
/// RFC 1929 は長さを 1 バイトで送る。
const max_socks_credential = 255;
const max_host = 253;

pub const Credentials = struct { username: []const u8, password: []const u8 };

/// 読み取ったプロキシの URL。スライスは元の文字列の一部を指す。
pub const ProxyUrl = struct {
    scheme: Scheme,
    /// IPv6 の角括弧は含まない。
    host: []const u8,
    port: u16,
    /// パーセント符号のままの `user[:pass]`。使うときは `credentials` で復号する。
    userinfo: ?[]const u8,

    /// 認証情報がなければ null。戻り値は `buf` の一部を指す秘密情報なので、使い終えたら `buf` を消すこと。
    pub fn credentials(p: ProxyUrl, buf: *[2 * max_credential]u8) ?Credentials {
        const userinfo = p.userinfo orelse return null;
        const username, const password = splitUserinfo(userinfo);
        return .{
            .username = decode(buf[0..max_credential], username).?, // `parse` が検査している。
            .password = decode(buf[max_credential..], password).?,
        };
    }

    /// `scheme://host:port`。認証情報は含まない。
    pub fn writeServer(p: ProxyUrl, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try p.writeAs("", w);
    }

    /// `{f}` で出しても認証情報は出ない。
    pub fn format(p: ProxyUrl, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try p.writeAs(if (p.userinfo == null) "" else "***@", w);
    }

    fn writeAs(p: ProxyUrl, userinfo: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v6 = std.mem.findScalar(u8, p.host, ':') != null;
        try w.print("{t}://{s}{s}{s}{s}:{d}", .{ p.scheme, userinfo, if (v6) "[" else "", p.host, if (v6) "]" else "", p.port });
    }
};

/// `scheme://[user[:pass]@]host:port[/]`。前後の空白も受け付けない。
pub fn parse(url: []const u8) ParseError!ProxyUrl {
    for (url) |byte| if (byte <= ' ' or byte >= 0x7f) return error.InvalidProxyUrl;
    const scheme_text, const rest = std.mem.cut(u8, url, "://") orelse return error.InvalidProxyUrl;
    const scheme = for ([_]struct { []const u8, Scheme }{
        .{ "http", .http }, .{ "https", .https }, .{ "socks5", .socks5h }, .{ "socks5h", .socks5h },
    }) |known| {
        if (std.ascii.eqlIgnoreCase(scheme_text, known[0])) break known[1];
    } else return error.UnsupportedProxyScheme;

    // `/` より後ろを黙って捨てると、符号化を忘れたパスワードの途中をホストと読み違える。
    const authority = std.mem.cutSuffix(u8, rest, "/") orelse rest;
    if (std.mem.findAny(u8, authority, "/?#\\") != null) return error.InvalidProxyUrl;
    const userinfo: ?[]const u8, const server = if (std.mem.cutScalarLast(u8, authority, '@')) |parts| parts else .{ null, authority };
    if (userinfo) |text| {
        var buf: [max_credential]u8 = undefined;
        defer std.crypto.secureZero(u8, &buf);
        const limit: usize = if (scheme == .socks5h) max_socks_credential else max_credential;
        const username, const password = splitUserinfo(text);
        for ([_][]const u8{ username, password }) |part| {
            if (decode(buf[0..limit], part) == null) return error.InvalidProxyUrl;
        }
        if (username.len == 0) return error.InvalidProxyUrl;
    }

    const host, const after = if (std.mem.cutPrefix(u8, server, "[")) |inner| v6: {
        const host, const after = std.mem.cutScalar(u8, inner, ']') orelse return error.InvalidProxyUrl;
        if (std.mem.findScalar(u8, host, ':') == null) return error.InvalidProxyUrl;
        for (host) |byte| if (!std.ascii.isHex(byte) and byte != ':' and byte != '.') return error.InvalidProxyUrl;
        break :v6 .{ host, after };
    } else name: {
        const end = std.mem.findScalar(u8, server, ':') orelse server.len;
        for (server[0..end]) |byte| switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_' => {},
            else => return error.InvalidProxyUrl,
        };
        break :name .{ server[0..end], server[end..] };
    };
    if (host.len == 0 or host.len > max_host) return error.InvalidProxyUrl;
    if (after.len == 0) return error.MissingProxyPort;
    if (after[0] != ':') return error.InvalidProxyUrl;
    const digits = after[1..];
    if (digits.len == 0) return error.MissingProxyPort;
    for (digits) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidProxyUrl;
    const port = std.fmt.parseInt(u16, digits, 10) catch return error.InvalidProxyUrl;
    if (port == 0) return error.InvalidProxyUrl;
    return .{ .scheme = scheme, .host = host, .port = port, .userinfo = userinfo };
}

fn splitUserinfo(userinfo: []const u8) struct { []const u8, []const u8 } {
    return std.mem.cutScalar(u8, userinfo, ':') orelse .{ userinfo, "" };
}

/// パーセント符号を戻す。符号が壊れている、制御文字になる、`buf` に収まらないときは null。
fn decode(buf: []u8, text: []const u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (len += 1) {
        if (len == buf.len) return null;
        buf[len] = if (text[i] == '%') escaped: {
            if (text.len - i < 3) return null;
            const high = std.fmt.charToDigit(text[i + 1], 16) catch return null;
            const low = std.fmt.charToDigit(text[i + 2], 16) catch return null;
            i += 3;
            break :escaped high * 16 + low;
        } else plain: {
            i += 1;
            break :plain text[i - 1];
        };
        if (std.ascii.isControl(buf[len])) return null;
    }
    return buf[0..len];
}

/// 認証情報を伏せた表示。`{f}` で書き出す。
pub fn redact(url: []const u8) Redacted {
    return .{ .url = url };
}

pub const Redacted = struct {
    url: []const u8,

    /// 読めない URL は、どこが認証情報か分からないので一部も出さない。
    pub fn format(r: Redacted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const parsed = parse(r.url) catch return w.writeAll("(invalid proxy URL)");
        try parsed.format(w);
    }
};

/// `ZRAWL_PROXIES` の値を、カンマか改行で分ける。要素は `text` の一部を指し、配列は呼び出し側が解放する。
/// パスワードの中のカンマは `%2C` と書く。
pub fn splitList(gpa: Allocator, text: []const u8) Allocator.Error![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    var parts = std.mem.splitAny(u8, text, ",\r\n");
    while (parts.next()) |part| {
        const url = std.mem.trim(u8, part, " \t");
        if (url.len > 0) try list.append(gpa, url);
    }
    return list.toOwnedSlice(gpa);
}

/// 失敗したプロキシを休ませる時間。
pub const cooldown_ms = 60_000;

/// プロキシの一覧。新しいホストには順番に割り当て、同じホストには同じプロキシを使い続ける。
/// 排他はしないので、複数のスレッドから使うときは呼び出し側で守ること。時刻は単調増加のミリ秒で渡す。
pub const ProxyPool = struct {
    gpa: Allocator,
    entries: []Entry,
    /// ホスト名のハッシュから、割り当てたプロキシの番号へ。
    sticky: std.AutoHashMapUnmanaged(u64, usize) = .empty,
    next: usize = 0,

    const Entry = struct {
        url: []u8,
        /// この時刻までは選ばない。
        rests_until_ms: i64 = std.math.minInt(i64),
    };

    pub const Pick = struct {
        /// `reportFailure` に渡す番号。
        index: usize,
        /// 認証情報を含む。`ProxyPool` が生きている間だけ使える。
        url: []const u8,
        /// まだ試しておらず、休んでもいないプロキシが、ほかにもあるか。
        has_spare: bool,
    };

    /// URL は写し取る。1 つでも読めなければ失敗し、黙って飛ばさない。`urls` は 1 つ以上。
    pub fn init(gpa: Allocator, urls: []const []const u8) (ParseError || Allocator.Error)!ProxyPool {
        std.debug.assert(urls.len > 0);
        for (urls) |url| _ = try parse(url);
        const entries = try gpa.alloc(Entry, urls.len);
        errdefer gpa.free(entries);
        for (entries, urls, 0..) |*entry, url, i| {
            errdefer freeUrls(gpa, entries[0..i]);
            entry.* = .{ .url = try gpa.dupe(u8, url) };
        }
        return .{ .gpa = gpa, .entries = entries };
    }

    pub fn deinit(pool: *ProxyPool) void {
        freeUrls(pool.gpa, pool.entries);
        pool.gpa.free(pool.entries);
        pool.sticky.deinit(pool.gpa);
        pool.* = undefined;
    }

    fn freeUrls(gpa: Allocator, entries: []const Entry) void {
        for (entries) |entry| {
            std.crypto.secureZero(u8, entry.url);
            gpa.free(entry.url);
        }
    }

    /// `tried` は、この取得でもう試した番号が true の表で、空なら何も試していない。1 つは残っていること。
    /// 残りがすべて休んでいるときは、最も早く明けるものを返す。プロキシなしの接続へは切り替えない。
    pub fn pick(pool: *ProxyPool, host: []const u8, now_ms: i64, tried: []const bool) Allocator.Error!Pick {
        const slot = try pool.sticky.getOrPut(pool.gpa, hashHost(host));
        if (!slot.found_existing or isTried(tried, slot.value_ptr.*) or pool.entries[slot.value_ptr.*].rests_until_ms > now_ms) {
            slot.value_ptr.* = pool.advance(now_ms, tried);
        }
        const index = slot.value_ptr.*;
        const has_spare = for (pool.entries, 0..) |entry, i| {
            if (i != index and !isTried(tried, i) and entry.rests_until_ms <= now_ms) break true;
        } else false;
        return .{ .index = index, .url = pool.entries[index].url, .has_spare = has_spare };
    }

    fn isTried(tried: []const bool, index: usize) bool {
        return index < tried.len and tried[index];
    }

    fn advance(pool: *ProxyPool, now_ms: i64, tried: []const bool) usize {
        var best: ?usize = null;
        for (0..pool.entries.len) |step| {
            const index = (pool.next + step) % pool.entries.len;
            if (isTried(tried, index)) continue;
            const rests_until_ms = pool.entries[index].rests_until_ms;
            if (rests_until_ms <= now_ms) {
                best = index;
                break;
            }
            if (best == null or rests_until_ms < pool.entries[best.?].rests_until_ms) best = index;
        }
        pool.next = (best.? + 1) % pool.entries.len;
        return best.?;
    }

    /// このプロキシを `cooldown_ms` の間休ませる。使っていたホストは、次の `pick` で別のプロキシへ移る。
    pub fn reportFailure(pool: *ProxyPool, index: usize, now_ms: i64) void {
        pool.entries[index].rests_until_ms = now_ms +| cooldown_ms;
    }
};

fn hashHost(host: []const u8) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (host) |byte| h.update(&.{std.ascii.toLower(byte)});
    return h.final();
}

const testing = std.testing;

test "プロキシの URL を読む" {
    const plain = try parse("http://proxy.example:8080/");
    try testing.expectEqual(Scheme.http, plain.scheme);
    try testing.expectEqualStrings("proxy.example", plain.host);
    try testing.expectEqual(8080, plain.port);
    var buf: [2 * max_credential]u8 = undefined;
    try testing.expectEqual(null, plain.credentials(&buf));

    try testing.expectEqual(Scheme.https, (try parse("HTTPS://p:443")).scheme);
    for ([_][]const u8{ "socks5://127.0.0.1:1080", "socks5h://127.0.0.1:1080" }) |url| {
        try testing.expectEqual(Scheme.socks5h, (try parse(url)).scheme);
    }
    try testing.expectEqualStrings("::1", (try parse("http://u:p@[::1]:3128")).host);

    for ([_][3][]const u8{
        .{ "http://user:p%40ss%3A%2F@h:1", "user", "p@ss:/" },
        .{ "socks5://user:a:b@h:1", "user", "a:b" },
        .{ "http://user:p@ss@h:1", "user", "p@ss" },
        .{ "http://token@h:1", "token", "" },
    }) |case| {
        const found = (try parse(case[0])).credentials(&buf).?;
        try testing.expectEqualStrings(case[1], found.username);
        try testing.expectEqualStrings(case[2], found.password);
    }
}

test "使えないプロキシの URL を断る" {
    for ([_][]const u8{
        "",                    "proxy.example:8080",     "http://",            "http://:8080",      "http://h:0",
        "http://h:65536",      "http://h:+80",           "http://h:8_0",       "http://h:80/path",  "http://h:80?x",
        "http://h:80\r\nX: y", "http://u%0d%0aX:p@h:80", "http://u:p%00@h:80", "http://u:p%4@h:80", "http://u:p%zz@h:80",
        "http://u:12#x@h:80",  "http://u:p/x@h:80",      "http://h h:80",      " http://h:80",      "http://[::1:80",
        "http://[h]:80",       "http://[::1]80",         "http://@h:80",       "http://:p@h:80",
        "http://日本:80",
        "http://h:80:u:p",     "http://h%00.example:80",
    }) |url| try testing.expectError(error.InvalidProxyUrl, parse(url));
    for ([_][]const u8{ "ftp://h:21", "socks4://h:1080", "socks5x://h:1", "://h:1" }) |url| {
        try testing.expectError(error.UnsupportedProxyScheme, parse(url));
    }
    for ([_][]const u8{ "http://h", "http://u:p@h", "http://h:", "socks5://[::1]" }) |url| {
        try testing.expectError(error.MissingProxyPort, parse(url));
    }
    // SOCKS5 の認証は 255 バイトまで、HTTP はそれより長いトークンも通す。
    const long: [256]u8 = @splat('a');
    try testing.expectError(error.InvalidProxyUrl, parse("socks5://u:" ++ long ++ "@h:1"));
    _ = try parse("http://u:" ++ long ++ "@h:1");
}

test "表示に認証情報を出さない" {
    var buf: [128]u8 = undefined;
    for ([_][2][]const u8{
        .{ "http://alice:s3cret@proxy.example:8080", "http://***@proxy.example:8080" },
        .{ "socks5://alice@[::1]:1080/", "socks5h://***@[::1]:1080" },
        .{ "https://proxy.example:443", "https://proxy.example:443" },
        // 読めない形では、認証情報が思わぬ場所にある。
        .{ "http://proxy.example:8080:alice:s3cret", "(invalid proxy URL)" },
        .{ "alice:s3cret@proxy.example:8080", "(invalid proxy URL)" },
        .{ "http://alice:s3/cret@proxy.example:8080", "(invalid proxy URL)" },
        .{ "ftp://alice:s3cret@proxy.example:21", "(invalid proxy URL)" },
    }) |case| {
        const shown = try std.mem.print(&buf, "{f}", .{redact(case[0])});
        try testing.expectEqualStrings(case[1], shown);
    }
}

test "環境変数の一覧をカンマと改行で分ける" {
    const list = try splitList(testing.allocator, " http://a:1, http://b:2\r\n\n,socks5://c:3\n");
    defer testing.allocator.free(list);
    try testing.expectEqual(3, list.len);
    for ([_][]const u8{ "http://a:1", "http://b:2", "socks5://c:3" }, list) |expected, url| try testing.expectEqualStrings(expected, url);
    const none = try splitList(testing.allocator, " \n, ");
    defer testing.allocator.free(none);
    try testing.expectEqual(0, none.len);
}

test "新しいホストには順番に割り当て、同じホストには同じプロキシを使う" {
    var pool: ProxyPool = try .init(testing.allocator, &.{ "http://a:1", "http://b:2", "http://c:3" });
    defer pool.deinit();
    for ([_][]const u8{ "one.example", "two.example", "three.example", "four.example", "ONE.example", "two.example" }, [_]usize{ 0, 1, 2, 0, 0, 1 }) |host, index| {
        try testing.expectEqual(index, (try pool.pick(host, 0, &.{})).index);
    }
    try testing.expectEqualStrings("http://b:2", (try pool.pick("two.example", 0, &.{})).url);
}

test "失敗したプロキシを休ませ、移ったホストはそのまま使い続ける" {
    var pool: ProxyPool = try .init(testing.allocator, &.{ "http://a:1", "http://b:2" });
    defer pool.deinit();
    try testing.expectEqual(0, (try pool.pick("x.example", 1_000, &.{})).index);
    pool.reportFailure(0, 1_000);
    try testing.expectEqual(1, (try pool.pick("x.example", 1_001, &.{})).index);
    try testing.expectEqual(1, (try pool.pick("new.example", 1_002, &.{})).index);
    try testing.expectEqual(1, (try pool.pick("x.example", 1_000 + cooldown_ms, &.{})).index);
    try testing.expectEqual(0, (try pool.pick("y.example", 1_000 + cooldown_ms, &.{})).index);
}

test "試したプロキシは休んでいなくても飛ばし、ホストは移った先を使い続ける" {
    var pool: ProxyPool = try .init(testing.allocator, &.{ "http://a:1", "http://b:2", "http://c:3" });
    defer pool.deinit();
    const first = try pool.pick("x.example", 0, &.{ false, false, false });
    try testing.expectEqual(0, first.index);
    try testing.expect(first.has_spare);
    pool.reportFailure(1, 0);
    const second = try pool.pick("x.example", 1, &.{ true, false, false });
    try testing.expectEqual(2, second.index);
    // 休んでいるものしか残っていなければ、控えとは数えない。
    try testing.expect(!second.has_spare);
    // 最後に残ったものは、休んでいても使う。
    try testing.expectEqual(1, (try pool.pick("x.example", 2, &.{ true, false, true })).index);
    pool.reportFailure(1, 2);
    try testing.expectEqual(2, (try pool.pick("x.example", 3, &.{})).index);
}

test "すべて休んでいるときは、最も早く明けるプロキシを使う" {
    var pool: ProxyPool = try .init(testing.allocator, &.{ "http://a:1", "http://b:2" });
    defer pool.deinit();
    pool.reportFailure(1, 0);
    pool.reportFailure(0, 500);
    try testing.expectEqual(1, (try pool.pick("x.example", 600, &.{})).index);
}

test "読めない URL が混じる一覧は作れない" {
    try testing.expectError(error.UnsupportedProxyScheme, ProxyPool.init(testing.allocator, &.{ "http://a:1", "ftp://b:2" }));
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var pool: ProxyPool = try .init(gpa, &.{ "http://a:1", "http://b:2" });
            defer pool.deinit();
            _ = try pool.pick("x.example", 0, &.{});
        }
    }.run, .{});
}
