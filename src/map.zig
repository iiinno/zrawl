//! robots.txt、サイトマップ、フレームから、次に取得する URL を取り出す。I/O はしない。
//! 入力は信頼できない。返すのは http と https の絶対 URL だけで、重複とフラグメントは除いてある。
//! どの一覧も呼び出し側が `freeUrls` で解放する。

const std = @import("std");
const hostOf = @import("url.zig").hostOf;
const Allocator = std.mem.Allocator;
const Uri = std.Uri;

/// robots.txt のうち読む長さ。RFC 9309 は 500 KiB 以上を読むよう求めている。
pub const max_robots_bytes = 500 * 1024;
/// 1 ページから取り出すフレームの数。
pub const max_frames = 10;

pub fn freeUrls(gpa: Allocator, urls: []const []const u8) void {
    for (urls) |url| gpa.free(url);
    gpa.free(urls);
}

/// `Sitemap:` の行が指す URL。どの User-agent の組に書いてあっても拾う。
pub fn parseRobotsSitemaps(gpa: Allocator, body: []const u8) Allocator.Error![][]const u8 {
    var urls: UrlSet = .{ .gpa = gpa };
    errdefer urls.deinit();
    const text = std.mem.cutPrefix(u8, body, "\xEF\xBB\xBF") orelse body;
    // 上限で切れた最後の行を、短い別の URL として読まない。
    const end = if (text.len <= max_robots_bytes) text.len else std.mem.findScalarLast(u8, text[0..max_robots_bytes], '\n') orelse 0;
    var lines = std.mem.tokenizeAny(u8, text[0..end], "\r\n");
    while (lines.next()) |line| {
        const name, const rest = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, name, " \t"), "sitemap")) continue;
        try urls.addAbsolute(rest);
    }
    return urls.toOwnedSlice();
}

/// `<sitemapindex>` か。true なら `parseSitemapUrls` が返すのはページではなく、次に読むサイトマップ。
pub fn isSitemapIndex(xml: []const u8) bool {
    var scanner: Scanner = .{ .text = xml, .syntax = .xml };
    const root = scanner.next() orelse return false;
    return std.mem.eql(u8, splitPrefix(root.name)[1], "sitemapindex");
}

/// `<urlset>` か `<sitemapindex>` の `<loc>` を、文書の順に `limit` 件まで返す。
/// サイトマップでない文書(404 の代わりに返る HTML など)からは何も返さない。
pub fn parseSitemapUrls(gpa: Allocator, xml: []const u8, limit: usize) Allocator.Error![][]const u8 {
    var urls: UrlSet = .{ .gpa = gpa };
    errdefer urls.deinit();
    var scanner: Scanner = .{ .text = xml, .syntax = .xml };
    const root = scanner.next() orelse return urls.toOwnedSlice();
    const prefix, const kind = splitPrefix(root.name);
    if (!std.mem.eql(u8, kind, "urlset") and !std.mem.eql(u8, kind, "sitemapindex")) return urls.toOwnedSlice();
    while (urls.count() < limit) {
        const tag = scanner.next() orelse break;
        // `<image:loc>` や `<video:content_loc>` はページではない。
        const tag_prefix, const name = splitPrefix(tag.name);
        if (tag.closing or !std.mem.eql(u8, name, "loc") or !std.mem.eql(u8, tag_prefix, prefix)) continue;
        while (scanner.nextAttr()) |_| {}
        const start = scanner.pos;
        const end = std.mem.findPos(u8, xml, start, "</") orelse break;
        scanner.pos = end;
        var text = std.mem.trim(u8, xml[start..end], whitespace);
        if (std.mem.cutPrefix(u8, text, "<![CDATA[")) |inner| text = std.mem.cutSuffix(u8, inner, "]]>") orelse continue;
        try urls.addAbsolute(text);
    }
    return urls.toOwnedSlice();
}

/// `<frame>` と `<iframe>` のうち、`base_url` と同じオリジンのものを文書の順に `max_frames` 件まで返す。
/// `base_url` 自身は含めない。本文が十分にあるページの `<iframe>` を取るかは、呼び出し側が決める。
pub fn extractFrameUrls(gpa: Allocator, html: []const u8, base_url: []const u8) Allocator.Error![][]const u8 {
    var urls: UrlSet = .{ .gpa = gpa };
    errdefer urls.deinit();
    const page_url = try absoluteUrl(gpa, base_url) orelse return urls.toOwnedSlice();
    defer gpa.free(page_url);
    const page = Uri.parse(page_url) catch return urls.toOwnedSlice();

    var base_href: ?[]const u8 = null;
    defer if (base_href) |url| gpa.free(url);
    var scanner: Scanner = .{ .text = html, .syntax = .html };
    while (urls.count() < max_frames) {
        const tag = scanner.next() orelse break;
        if (tag.closing) continue;
        const is_frame = std.ascii.eqlIgnoreCase(tag.name, "frame") or std.ascii.eqlIgnoreCase(tag.name, "iframe");
        const is_base = std.ascii.eqlIgnoreCase(tag.name, "base");
        if (!is_frame and !is_base) continue;
        var target: ?[]const u8 = null;
        var inline_document = false;
        while (scanner.nextAttr()) |attr| {
            if (std.ascii.eqlIgnoreCase(attr.name, if (is_base) "href" else "src")) {
                target = target orelse attr.value;
            } else if (std.ascii.eqlIgnoreCase(attr.name, "srcdoc")) inline_document = true;
        }
        const reference = target orelse continue;
        if (is_base) {
            // 2 つ目からの <base href> は効かない。
            if (base_href == null) base_href = try resolve(gpa, page, reference);
            continue;
        }
        // srcdoc があれば、ブラウザは src を読まない。
        if (inline_document or std.mem.trim(u8, reference, whitespace).len == 0) continue;
        const base = if (base_href) |url| Uri.parse(url) catch page else page;
        const url = try resolve(gpa, base, reference) orelse continue;
        const same = if (Uri.parse(url)) |uri| sameOrigin(page, uri) else |_| false;
        if (!same or std.mem.eql(u8, url, page_url)) {
            gpa.free(url);
            continue;
        }
        try urls.addOwned(url);
    }
    return urls.toOwnedSlice();
}

const whitespace = " \t\r\n\x0C";

/// 入った順を保つ URL の集合。
const UrlSet = struct {
    gpa: Allocator,
    map: std.array_hash_map.String(void) = .empty,

    fn deinit(set: *UrlSet) void {
        for (set.map.keys()) |url| set.gpa.free(url);
        set.map.deinit(set.gpa);
    }

    fn count(set: *const UrlSet) usize {
        return set.map.count();
    }

    fn addAbsolute(set: *UrlSet, text: []const u8) Allocator.Error!void {
        if (try absoluteUrl(set.gpa, text)) |url| try set.addOwned(url);
    }

    /// `url` を引き取る。
    fn addOwned(set: *UrlSet, url: []const u8) Allocator.Error!void {
        errdefer set.gpa.free(url);
        const entry = try set.map.getOrPut(set.gpa, url);
        if (entry.found_existing) set.gpa.free(url);
    }

    fn toOwnedSlice(set: *UrlSet) Allocator.Error![][]const u8 {
        const urls = try set.gpa.dupe([]const u8, set.map.keys());
        set.map.deinit(set.gpa);
        return urls;
    }
};

// ---------------------------------------------------------------------------
// URL

fn absoluteUrl(gpa: Allocator, text: []const u8) Allocator.Error!?[]const u8 {
    return resolve(gpa, null, text);
}

/// `reference` を絶対 URL にする。`base` がなければ、絶対 URL だけを受け取る。
/// http と https のほか、読めないものは null。
fn resolve(gpa: Allocator, base: ?Uri, reference: []const u8) Allocator.Error!?[]const u8 {
    const target = try cleanReference(gpa, reference);
    defer gpa.free(target);
    const base_path = if (base) |b| b.path.percent_encoded.len else 0;
    // 参照そのものと、base のディレクトリに参照をつないだパスが入る。
    const buffer = try gpa.alloc(u8, target.len * 2 + base_path + 1);
    defer gpa.free(buffer);
    @memcpy(buffer[0..target.len], target);
    var rest = buffer;
    const uri = if (base) |b| b.resolveInPlace(target.len, &rest) catch return null else Uri.parse(target) catch return null;
    if (defaultPort(uri.scheme) == null) return null;
    const url = try gpa.print("{f}", .{uri.fmt(.{ .scheme = true, .authentication = true, .authority = true, .path = true, .query = true })});
    if (hostOf(url) != null) return url;
    gpa.free(url);
    return null;
}

/// 文字参照を戻し、前後の空白、改行、フラグメントを除き、URL に書けない文字を %XX にする。
fn cleanReference(gpa: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(gpa);
    var rest = text;
    while (rest.len > 0) {
        if (rest[0] == '&') if (decodeEntity(rest)) |entity| {
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(entity.char, &utf8) catch 0;
            try decoded.appendSlice(gpa, utf8[0..len]);
            rest = rest[entity.len..];
            continue;
        };
        try decoded.append(gpa, rest[0]);
        rest = rest[1..];
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var in_query = false;
    const before_fragment = decoded.items[0 .. std.mem.findScalar(u8, decoded.items, '#') orelse decoded.items.len];
    for (std.mem.trim(u8, before_fragment, whitespace)) |c| switch (c) {
        '\t', '\r', '\n' => {},
        // ブラウザと同じく、パスの `\` は `/` として読む。
        '\\' => try out.appendSlice(gpa, if (in_query) "%5C" else "/"),
        0...8, 11, 12, 14...31, ' ', '"', '<', '>', '`', '{', '}', '|', '^', 127...255 => try out.print(gpa, "%{X:0>2}", .{c}),
        else => {
            if (c == '?') in_query = true;
            try out.append(gpa, c);
        },
    };
    return out.toOwnedSlice(gpa);
}

const Entity = struct { char: u21, len: usize };

/// `text` の先頭の文字参照。URL に現れるものだけを読み、`;` のない `&copy=1` は触らない。
fn decodeEntity(text: []const u8) ?Entity {
    const end = std.mem.findScalar(u8, text[0..@min(text.len, 12)], ';') orelse return null;
    const name = text[1..end];
    const char: u21 = if (std.mem.cutPrefix(u8, name, "#")) |number| number: {
        const hex = number.len > 0 and (number[0] == 'x' or number[0] == 'X');
        break :number std.fmt.parseInt(u21, if (hex) number[1..] else number, if (hex) 16 else 10) catch return null;
    } else for ([_]struct { []const u8, u21 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' } }) |known| {
        if (std.mem.eql(u8, name, known[0])) break known[1];
    } else return null;
    return .{ .char = char, .len = end + 1 };
}

fn defaultPort(scheme: []const u8) ?u16 {
    if (std.ascii.eqlIgnoreCase(scheme, "http")) return 80;
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return 443;
    return null;
}

fn sameOrigin(a: Uri, b: Uri) bool {
    const a_host = a.host orelse return false;
    const b_host = b.host orelse return false;
    return std.ascii.eqlIgnoreCase(a.scheme, b.scheme) and
        std.ascii.eqlIgnoreCase(a_host.percent_encoded, b_host.percent_encoded) and
        (a.port orelse defaultPort(a.scheme)) == (b.port orelse defaultPort(b.scheme));
}

// ---------------------------------------------------------------------------
// タグ

fn splitPrefix(name: []const u8) struct { []const u8, []const u8 } {
    return std.mem.cutScalar(u8, name, ':') orelse .{ "", name };
}

const Tag = struct { name: []const u8, closing: bool };
const Attr = struct { name: []const u8, value: []const u8 };

/// タグだけを順に読む。木は作らず、コメントと、中にタグを書けない要素の中身は飛ばす。
const Scanner = struct {
    text: []const u8,
    syntax: enum { html, xml },
    pos: usize = 0,
    /// タグ名の後ろで、`>` をまだ読んでいない。
    in_tag: bool = false,
    /// このタグを閉じるまで、中身を文字として飛ばす。
    raw_element: ?[]const u8 = null,

    fn next(s: *Scanner) ?Tag {
        while (s.nextAttr()) |_| {}
        if (s.raw_element) |name| s.skipRawText(name);
        while (std.mem.findScalarPos(u8, s.text, s.pos, '<')) |start| {
            const rest = s.text[start..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                s.skipPast(start + 4, "-->");
                continue;
            }
            if (s.syntax == .xml and std.mem.startsWith(u8, rest, "<![CDATA[")) {
                s.skipPast(start + 9, "]]>");
                continue;
            }
            if (std.mem.startsWith(u8, rest, "<!") or std.mem.startsWith(u8, rest, "<?")) {
                s.skipPast(start + 2, ">");
                continue;
            }
            const closing = std.mem.startsWith(u8, rest, "</");
            const name_start = start + 1 + @as(usize, @intFromBool(closing));
            if (name_start >= s.text.len or !std.ascii.isAlphabetic(s.text[name_start])) {
                s.pos = start + 1;
                continue;
            }
            s.pos = std.mem.findAnyPos(u8, s.text, name_start, whitespace ++ "/>") orelse s.text.len;
            s.in_tag = true;
            const name = s.text[name_start..s.pos];
            if (s.syntax == .html and !closing) s.raw_element = rawElement(name);
            return .{ .name = name, .closing = closing };
        }
        s.pos = s.text.len;
        return null;
    }

    /// 今のタグの次の属性。なくなると、タグの後ろまで進んで null を返す。
    fn nextAttr(s: *Scanner) ?Attr {
        if (!s.in_tag) return null;
        s.skipAny(whitespace ++ "/");
        if (s.pos >= s.text.len or s.text[s.pos] == '>') {
            s.pos = @min(s.pos + 1, s.text.len);
            s.in_tag = false;
            return null;
        }
        const name_start = s.pos;
        // 先頭の `=` は名前の一部として読む。必ず 1 文字は進む。
        s.pos = std.mem.findAnyPos(u8, s.text, s.pos + 1, whitespace ++ "/>=") orelse s.text.len;
        const name = s.text[name_start..s.pos];
        s.skipAny(whitespace);
        if (s.pos >= s.text.len or s.text[s.pos] != '=') return .{ .name = name, .value = "" };
        s.pos += 1;
        s.skipAny(whitespace);
        if (s.pos >= s.text.len) return .{ .name = name, .value = "" };
        const quote = s.text[s.pos];
        const quoted = quote == '"' or quote == '\'';
        const start = s.pos + @as(usize, @intFromBool(quoted));
        const end = (if (quoted) std.mem.findScalarPos(u8, s.text, start, quote) else std.mem.findAnyPos(u8, s.text, start, whitespace ++ ">")) orelse s.text.len;
        s.pos = @min(end + @as(usize, @intFromBool(quoted)), s.text.len);
        return .{ .name = name, .value = s.text[start..end] };
    }

    fn skipAny(s: *Scanner, bytes: []const u8) void {
        while (s.pos < s.text.len and std.mem.findScalar(u8, bytes, s.text[s.pos]) != null) s.pos += 1;
    }

    fn skipPast(s: *Scanner, from: usize, end: []const u8) void {
        s.pos = if (std.mem.findPos(u8, s.text, from, end)) |found| found + end.len else s.text.len;
    }

    /// `</name` の前まで進む。閉じていなければ、ブラウザと同じく文書の終わりまで。
    fn skipRawText(s: *Scanner, name: []const u8) void {
        s.raw_element = null;
        while (std.mem.findPos(u8, s.text, s.pos, "</")) |found| {
            if (std.ascii.startsWithIgnoreCase(s.text[found + 2 ..], name)) {
                s.pos = found;
                return;
            }
            s.pos = found + 2;
        }
        s.pos = s.text.len;
    }

    fn rawElement(name: []const u8) ?[]const u8 {
        for ([_][]const u8{ "script", "style", "title", "textarea", "xmp", "noframes", "template" }) |raw| {
            if (std.ascii.eqlIgnoreCase(name, raw)) return raw;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectUrls(expected: []const []const u8, result: Allocator.Error![][]const u8) !void {
    const urls = try result;
    defer freeUrls(testing.allocator, urls);
    for (expected, 0..) |url, i| {
        if (i < urls.len) try testing.expectEqualStrings(url, urls[i]);
    }
    try testing.expectEqual(expected.len, urls.len);
}

test "robots.txt の Sitemap 行だけを拾う" {
    try expectUrls(&.{ "https://a.test/s.xml", "https://cdn.test/s2.xml?x=1&y=2", "http://a.test/3.xml" }, parseRobotsSitemaps(testing.allocator, "\xEF\xBB\xBFSitemap: https://a.test/s.xml\r\n" ++
        "User-agent: *\nDisallow: /sitemap: https://a.test/no.xml\n" ++
        "  SITEMAP :https://cdn.test/s2.xml?x=1&y=2  # 控え\r" ++
        "sitemap: https://a.test/s.xml\n# Sitemap: https://a.test/comment.xml\n" ++
        "Sitemap: /relative.xml\nSitemap: ftp://a.test/s.xml\nSitemap:\nSitemap: https://\nsitemap:http://a.test/3.xml"));
    try expectUrls(&.{}, parseRobotsSitemaps(testing.allocator, ""));
}

test "robots.txt の長すぎる分は、途中で切れた行ごと捨てる" {
    const line = "Sitemap: https://a.test/long-name.xml";
    const head = "Sitemap: https://a.test/s.xml\n#";
    const text = head ++ @as([max_robots_bytes - head.len - 20]u8, @splat('x')) ++ "\n" ++ line;
    try expectUrls(&.{"https://a.test/s.xml"}, parseRobotsSitemaps(testing.allocator, text));
}

test "サイトマップの loc を順に、重複なく、上限まで返す" {
    const xml =
        \\<?xml version="1.0"?><!-- <urlset><url><loc>https://a.test/comment</loc></url> -->
        \\<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:image="i">
        \\<url><loc> https://a.test/?a=1&amp;b=&#50; </loc><lastmod>2026-12-26</lastmod>
        \\  <image:image><image:loc>https://a.test/photo.jpg</image:loc></image:image></url>
        \\<url><loc><![CDATA[https://a.test/c d]]></loc></url>
        \\<url><loc>https://a.test/?a=1&amp;b=2#part</loc></url>
        \\<url><loc>javascript:alert(1)</loc></url><url><loc></loc></url><url><loc/></url>
        \\<url><loc>https://a.test/日</loc></url>
        \\</urlset>
    ;
    try expectUrls(&.{ "https://a.test/?a=1&b=2", "https://a.test/c%20d", "https://a.test/%E6%97%A5" }, parseSitemapUrls(testing.allocator, xml, 100));
    try expectUrls(&.{ "https://a.test/?a=1&b=2", "https://a.test/c%20d" }, parseSitemapUrls(testing.allocator, xml, 2));
    try expectUrls(&.{}, parseSitemapUrls(testing.allocator, xml, 0));
    try testing.expect(!isSitemapIndex(xml));
}

test "サイトマップの索引と、接頭辞つきの名前空間" {
    const index = "<sitemapindex><sitemap><loc>https://a.test/1.xml</loc></sitemap><sitemap><loc>https://a.test/2.xml</loc></sitemap></sitemapindex>";
    try testing.expect(isSitemapIndex(index));
    try expectUrls(&.{ "https://a.test/1.xml", "https://a.test/2.xml" }, parseSitemapUrls(testing.allocator, index, 9));
    const prefixed = "<sm:urlset><sm:url><sm:loc>https://a.test/1</sm:loc><loc>https://a.test/2</loc></sm:url></sm:urlset>";
    try expectUrls(&.{"https://a.test/1"}, parseSitemapUrls(testing.allocator, prefixed, 9));
}

test "サイトマップでない文書と、途中で切れた文書" {
    try expectUrls(&.{}, parseSitemapUrls(testing.allocator, "<!doctype html><html><body><loc>https://a.test/</loc></body></html>", 9));
    try expectUrls(&.{}, parseSitemapUrls(testing.allocator, "", 9));
    try expectUrls(&.{"https://a.test/1"}, parseSitemapUrls(testing.allocator, "<urlset><url><loc>https://a.test/1</loc></url><url><loc>https://a.test/cut", 9));
    try testing.expect(!isSitemapIndex("not xml"));
}

test "フレームの URL を文書の順に絶対化する" {
    const html =
        \\<HTML><HEAD><TITLE><frame src=t.html></TITLE></HEAD>
        \\<!-- <frame src="old.html"> --><script>document.write('<frame src="js.html">')</script>
        \\<FRAMESET cols="20%,*"><FRAME name=menu SRC=menu.html><frameset><frame src='../top.cgi?a=1&amp;b=2#x'>
        \\<frame src="/main/&#x65E5;.html" title="a > b"><frame src=".\sub\p.html"></frameset>
        \\<frame src="menu.html"><noframes><iframe src="noframes.html"></iframe></noframes></FRAMESET></HTML>
    ;
    try expectUrls(&.{
        "http://city.test/a/menu.html",
        "http://city.test/top.cgi?a=1&b=2",
        "http://city.test/main/%E6%97%A5.html",
        "http://city.test/a/sub/p.html",
    }, extractFrameUrls(testing.allocator, html, "http://city.test/a/index.html"));
}

test "別のオリジン、自分自身、中身のないフレームは返さない" {
    const html =
        \\<iframe src="https://ads.test/x"></iframe><iframe src="//ads.test/x"></iframe><iframe src="\\ads.test\x"></iframe>
        \\<iframe src="http://city.test/x"></iframe><iframe src="https://city.test:8443/x"></iframe><iframe src="https://city.test@ads.test/"></iframe>
        \\<iframe src="about:blank"></iframe><iframe src="javascript:void(0)"></iframe><iframe src=""></iframe><iframe src=" "></iframe><iframe></iframe>
        \\<iframe src="#here"></iframe><iframe src="/page"></iframe><iframe srcdoc="<p>a</p>" src="/ignored"></iframe><iframe src="data:text/html,a"></iframe>
        \\<iframe src="HTTPS://CITY.test:443/ok"></iframe>
    ;
    try expectUrls(&.{"HTTPS://CITY.test:443/ok"}, extractFrameUrls(testing.allocator, html, "https://city.test/page#top"));
    try expectUrls(&.{}, extractFrameUrls(testing.allocator, "<frame src=a.html>", "about:blank"));
}

test "最初の <base href> を基準にし、オリジンは元のページと比べる" {
    try expectUrls(&.{"http://a.test/docs/f.html"}, extractFrameUrls(testing.allocator, "<base target=_top><base href='/docs/'><base href='/no/'><frame src=f.html>", "http://a.test/"));
    try expectUrls(&.{}, extractFrameUrls(testing.allocator, "<base href='http://b.test/'><frame src=f.html>", "http://a.test/"));
}

test "フレームの数の上限" {
    const urls = try extractFrameUrls(testing.allocator, "<frame src=1><frame src=2><frame src=3><frame src=4><frame src=5><frame src=6>" ++
        "<frame src=7><frame src=8><frame src=9><frame src=10><frame src=11>", "http://a.test");
    defer freeUrls(testing.allocator, urls);
    try testing.expectEqual(max_frames, urls.len);
    try testing.expectEqualStrings("http://a.test/1", urls[0]);
}

test "壊れた入力でも、止まり、範囲の外を読まない" {
    const pieces = [_][]const u8{
        "<",     "</",  "<!--", "-->", "<![CDATA[", "]]>", "<frame src=", "<iframe ", "<base href=", "\"",    "'",      ">",  "=",    "/",        "..", "?",
        "#",     "&#x", ";",    "://", "http:",     "\\",  "<script>",    "</script", "<urlset>",    "<loc>", "</loc>", "\n", "\xff", "a.test:9", "[",  "]",
        "&amp;", "%",   " ",    "@",   "Sitemap:",  "//",
    };
    var prng: std.Random.DefaultPrng = .init(7);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    for (0..4000) |_| {
        text.clearRetainingCapacity();
        for (0..prng.random().uintLessThan(usize, 24)) |_| {
            try text.appendSlice(testing.allocator, pieces[prng.random().uintLessThan(usize, pieces.len)]);
        }
        freeUrls(testing.allocator, try parseRobotsSitemaps(testing.allocator, text.items));
        freeUrls(testing.allocator, try parseSitemapUrls(testing.allocator, text.items, 5));
        const frames = try extractFrameUrls(testing.allocator, text.items, "http://a.test:9/x/y?z");
        defer freeUrls(testing.allocator, frames);
        for (frames) |url| try testing.expect(std.ascii.startsWithIgnoreCase(url, "http://") and std.mem.eql(u8, hostOf(url).?, "a.test"));
    }
}

test "メモリが足りなくても漏らさない" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            freeUrls(gpa, try parseRobotsSitemaps(gpa, "Sitemap: http://a.test/1\nSitemap: http://a.test/1\n"));
            freeUrls(gpa, try parseSitemapUrls(gpa, "<urlset><loc>http://a.test/1</loc><loc>http://a.test/2</loc></urlset>", 9));
            freeUrls(gpa, try extractFrameUrls(gpa, "<base href=/b/><frame src=1><frame src=2><frame src=//c.test>", "http://a.test/"));
        }
    }.run, .{});
}
