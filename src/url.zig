//! URL のホストを取り出し、ドメインと比べる。割り当てはせず、返す文字列は `url` の一部を指す。
//! ホストの読み方がファイルごとに違うと、Cookie や学習のキーがずれるので、ここだけに置く。

const std = @import("std");

/// ホスト名。userinfo、ポート、IPv6 の角括弧は含まない。`scheme://` かホストがなければ null。
pub fn hostOf(url: []const u8) ?[]const u8 {
    const scheme, const rest = std.mem.cut(u8, url, "://") orelse return null;
    // `/login?next=https://…` のような相対 URL の中の `://` を数えない。
    if (scheme.len == 0 or std.mem.findAny(u8, scheme, "/?#") != null) return null;
    const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
    const after_userinfo = if (std.mem.findScalarLast(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
    const host = if (std.mem.cutPrefix(u8, after_userinfo, "[")) |inner|
        inner[0 .. std.mem.findScalar(u8, inner, ']') orelse return null]
    else
        after_userinfo[0 .. std.mem.findScalar(u8, after_userinfo, ':') orelse after_userinfo.len];
    return if (host.len == 0) null else host;
}

/// `host` が `domain` そのものか、その下のホストか。大文字と小文字は区別しない。
pub fn isWithin(host: []const u8, domain: []const u8) bool {
    if (!std.ascii.endsWithIgnoreCase(host, domain)) return false;
    return host.len == domain.len or host[host.len - domain.len - 1] == '.';
}

const testing = std.testing;

test "ホスト名だけを取り出す" {
    for ([_][2][]const u8{
        .{ "https://example.com", "example.com" },
        .{ "https://user@example.com:8443/a?b#c", "example.com" },
        .{ "https://user:p@ss@example.com/", "example.com" },
        .{ "https://example.com?u=https://other.example/@x", "example.com" },
        .{ "https://example.com/@user:1", "example.com" },
        .{ "http://[::1]:8080/a", "::1" },
        .{ "HTTP://127.0.0.1:9", "127.0.0.1" },
    }) |case| try testing.expectEqualStrings(case[1], hostOf(case[0]).?);
}

test "ホストのない URL は null" {
    for ([_][]const u8{ "", "not a url", "about:blank", "://example.com", "https://", "https:///a", "https://user@:80/", "http://[::1", "/login?next=https://example.com/" }) |url| {
        try testing.expectEqual(null, hostOf(url));
    }
}

test "サブドメインは含み、名前の後ろが同じだけのホストは含まない" {
    try testing.expect(isWithin("example.com", "example.com"));
    try testing.expect(isWithin("WWW.Example.com", "example.com"));
    try testing.expect(!isWithin("badexample.com", "example.com"));
    try testing.expect(!isWithin("com", "example.com"));
}
