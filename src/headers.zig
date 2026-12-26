//! 利用者が足す要求ヘッダの検査。HTTP の段とブラウザの段が同じ規則を使う。通信もメモリの確保もしない。
const std = @import("std");

pub const Header = struct { name: []const u8, value: []const u8 };

/// 送信の仕組みが自分で決めるもの。利用者が上書きすると、要求の境界、宛先、本文の展開が壊れる。
const forbidden_names = [_][]const u8{
    // 宛先と食い違うと、共有キャッシュを持つプロキシが別のサイトの応答を返す。
    "Host",
    "Content-Length",
    "Transfer-Encoding",
    // 隣の相手とだけ交わすもの(RFC 9110 7.6.1)。
    "Connection",
    "Keep-Alive",
    "TE",
    "Trailer",
    "Upgrade",
    "Expect",
    // Cookie は専用の指定で渡す。
    "Cookie",
    "Cookie2",
    "Set-Cookie",
    "Accept-Encoding",
    // Fetch の規格がページのスクリプトに禁じていて、ページを開く要求には付かないもの。
    "Accept-Charset",
    "Access-Control-Request-Headers",
    "Access-Control-Request-Method",
    "DNT",
};

const forbidden_prefixes = [_][]const u8{
    // `Proxy-Authorization` は宛先のサイトにも届いてしまう。プロキシの認証は URL で渡す。
    "Proxy-",
    // Chrome の指紋の一部。User-Agent と食い違うと見破られる。
    "Sec-",
};

/// 利用者に指定させない名前か。大文字と小文字は区別しない。
pub fn isForbidden(name: []const u8) bool {
    for (forbidden_names) |forbidden| if (std.ascii.eqlIgnoreCase(name, forbidden)) return true;
    for (forbidden_prefixes) |prefix| if (std.ascii.startsWithIgnoreCase(name, prefix)) return true;
    return false;
}

/// `Name: Value` を読む。値は前後の空白を除いたもので、空でもよい。返り値は `line` の一部を指す。
pub fn parse(line: []const u8) error{InvalidHeader}!Header {
    const name, const value = std.mem.cutScalar(u8, line, ':') orelse return error.InvalidHeader;
    if (name.len == 0 or isForbidden(name)) return error.InvalidHeader;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$%&'*+-.^_`|~", byte) == null) return error.InvalidHeader;
    }
    for (value) |byte| if (std.ascii.isControl(byte) and byte != '\t') return error.InvalidHeader;
    return .{ .name = name, .value = std.mem.trim(u8, value, " \t") };
}

/// `Name: Value` の形で、改行などの制御文字を含まず、指定してよい名前か。
pub fn validateHeaderLine(line: []const u8) bool {
    _ = parse(line) catch return false;
    return true;
}

const testing = std.testing;

test "送信の仕組みに関わる名前を、大文字と小文字によらず断る" {
    for ([_][]const u8{
        "Host: evil.test",    "hOsT: evil.test",            "Proxy-Authorization: Basic eA==", "proxy-connection: x", "Proxy-Foo: x",
        "Content-Length: 5",  "TRANSFER-ENCODING: chunked", "Connection: close",               "TE: trailers",        "Trailer: X",
        "Upgrade: websocket", "Keep-Alive: 1",              "Expect: 100-continue",            "Cookie: a=1",         "Set-Cookie: a=1",
        "Sec-CH-UA: \"x\"",   "sec-fetch-site: none",       "Accept-Encoding: gzip",
    }) |line| {
        try testing.expect(!validateHeaderLine(line));
        try testing.expect(isForbidden(line[0..std.mem.findScalar(u8, line, ':').?]));
    }
}

test "ふつうのヘッダは通す" {
    for ([_][]const u8{
        "Authorization: Bearer x",   "Accept-Language: ja", "Accept: */*",    "User-Agent: Mine/1.0", "Referer: https://a.example/",
        "Origin: https://a.example", "X-Api-Key:k",         "X-Hosting: yes", "X-Empty:",
        "X-Name: 日本語",
        "Secret: x",                 "Proxying: x",         "X-Tab: a\tb",
    }) |line| try testing.expect(validateHeaderLine(line));
    const header = try parse("X-Time: \t12:30 ");
    try testing.expectEqualStrings("X-Time", header.name);
    try testing.expectEqualStrings("12:30", header.value);
}

test "形の崩れた行と制御文字を断る" {
    for ([_][]const u8{
        "",          "NoColon",         ": v",        "Bad Name: v", "X : v",    " X: v",
        "日本: v",
        "X\r\nY: v", "X: a\r\nHost: b", "X: a\nY: b", "X: a\x00b",   "X: a\x7f",
    }) |line| try testing.expectError(error.InvalidHeader, parse(line));
}
