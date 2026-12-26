//! Finds the public JSON API behind a page that a browser drew, so that the next fetch can read
//! that API over HTTP instead (Rung 0). Pure (sans-IO): the caller observes the responses, sends
//! the requests and stores the rule in `cache.zig`.
//!
//! The replay must send no cookie, no header of the user and no clearance. Then a rule can never
//! return what only a signed-in reader may see.

const std = @import("std");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

/// Less text than this is not the content of a page.
pub const min_text_chars = 500;

/// Part of the page's text that the API must hold. With less, the API feeds only a corner of the
/// page, and its text alone would be a page with most of the content missing.
const min_coverage_percent = 50;

/// A response to a GET request that the page itself sent. `chrome.zig` leaves out requests with an
/// `Authorization` header.
pub const ObservedApi = struct {
    url: []const u8,
    content_type: []const u8,
    body: []const u8,
};

pub const Rule = struct {
    /// Host of the page, not of the API.
    host: []const u8,
    api_url: []const u8,
    /// Letters and digits when the rule was learned. Half of it is the least a replay must give.
    min_chars: usize,
};

/// The strings of `rule` belong to the page URL and the observed APIs given to `learn`.
pub fn learn(gpa: Allocator, page_url: []const u8, page_markdown: []const u8, apis: []const ObservedApi) Allocator.Error!?Rule {
    const host = hostOf(page_url) orelse return null;
    var page = try Fingerprints.init(gpa, page_markdown);
    defer page.deinit(gpa);

    var best: ?Rule = null;
    var best_covered: usize = 0;
    for (apis) |api| {
        if (!isShareableUrl(api.url) or std.ascii.findIgnoreCase(api.content_type, "json") == null) continue;
        const result = extractFromJson(gpa, api.body, page_url) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NotContent => continue,
        };
        defer deinit(gpa, result);
        if (result.text_len < min_text_chars) continue;
        const covered = try page.coveredPercent(gpa, result.markdown);
        if (covered < min_coverage_percent) continue;
        if (best) |b| if (covered < best_covered or (covered == best_covered and result.text_len <= b.min_chars)) continue;
        best = .{ .host = host, .api_url = api.url, .min_chars = result.text_len };
        best_covered = covered;
    }
    return best;
}

pub const ReplayError = error{
    OutOfMemory,
    /// The API no longer gives what the rule was learned from. Delete the rule and fetch the page as usual.
    Drifted,
};

/// Turns the response of `rule.api_url` into the page. Free the result with `deinit`.
pub fn replay(gpa: Allocator, rule: Rule, response: types.HttpResponse, page_url: []const u8) ReplayError!types.ExtractResult {
    if (response.status != 200) return error.Drifted;
    const result = extractFromJson(gpa, response.body, page_url) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotContent => error.Drifted,
    };
    if (result.text_len >= @max(rule.min_chars / 2, 1)) return result;
    deinit(gpa, result);
    return error.Drifted;
}

pub fn deinit(gpa: Allocator, result: types.ExtractResult) void {
    gpa.free(result.title);
    gpa.free(result.markdown);
}

pub const ExtractError = error{
    OutOfMemory,
    /// Not JSON, a report of an error, or JSON without any text for readers.
    NotContent,
};

/// Text for readers in a JSON document, in document order, as Markdown. `url` is the page: relative
/// links start there. Free the result with `deinit`.
pub fn extractFromJson(gpa: Allocator, body: []const u8, url: []const u8) ExtractError!types.ExtractResult {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();

    const root = std.json.parseFromSliceLeaky(Value, arena, stripGuard(body), .{
        .duplicate_field_behavior = .use_last,
        // Prices and ids keep the digits that the server sent.
        .parse_numbers = false,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.NotContent,
    };
    switch (root) {
        .object => |map| if (reportsError(map)) return error.NotContent,
        .array => {},
        else => return error.NotContent,
    }

    var writer: Writer = .{ .arena = arena, .base = url };
    try writer.walk("", root, 2, 0);
    const text = std.mem.trim(u8, writer.out.items, "\n");
    const chars = (try Fingerprints.init(arena, text)).chars();
    if (chars == 0) return error.NotContent;

    const markdown = try std.mem.concat(gpa, u8, &.{ text, "\n" });
    errdefer gpa.free(markdown);
    return .{
        .title = try gpa.dupe(u8, writer.title),
        .markdown = markdown,
        .text_len = chars,
        .heading_count = writer.headings,
        .used_rsc = false,
        .defect = .none,
    };
}

/// Some servers start their JSON with a line that stops other sites from running it as a script.
fn stripGuard(body: []const u8) []const u8 {
    var rest = std.mem.trimStart(u8, std.mem.cutPrefix(u8, body, "\xEF\xBB\xBF") orelse body, " \t\r\n");
    for ([_][]const u8{ ")]}',", ")]}'", "while(1);", "for(;;);" }) |guard| rest = std.mem.cutPrefix(u8, rest, guard) orelse continue;
    return rest;
}

/// Many APIs answer 200 and put the failure into the body.
fn reportsError(map: std.json.ObjectMap) bool {
    for ([_][]const u8{ "error", "errors" }) |key| switch (map.get(key) orelse continue) {
        .bool => |failed| if (failed) return true,
        .string => |s| if (s.len > 0) return true,
        .array => |a| if (a.items.len > 0) return true,
        .object => |o| if (o.count() > 0) return true,
        else => {},
    };
    return false;
}

// Addresses

/// Whether the address may be stored and requested again without the user: it carries no login,
/// session or signature. A wrong refusal only costs a browser start.
fn isShareableUrl(url: []const u8) bool {
    if (!std.ascii.startsWithIgnoreCase(url, "https://") and !std.ascii.startsWithIgnoreCase(url, "http://")) return false;
    if (hostOf(url) == null) return false;
    const rest = url[std.mem.find(u8, url, "://").? + 3 ..];
    if (std.mem.findScalar(u8, rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len], '@') != null) return false;

    // Parameters also hide in the path (`;jsessionid=`) and behind `#`.
    var parts = std.mem.tokenizeAny(u8, rest, "/?#&;");
    while (parts.next()) |part| {
        var buffer: [128]u8 = undefined;
        const name, const value = std.mem.cut(u8, part, "=") orelse .{ "", part };
        // A signed token (JWT) starts with `{"` in base64.
        if (std.mem.startsWith(u8, value, "eyJ")) return false;
        if (name.len > buffer.len or isPersonalName(std.Uri.percentDecodeBackwards(&buffer, name))) return false;
    }
    return true;
}

/// `name` is changed in place.
fn isPersonalName(name: []u8) bool {
    var len: usize = 0;
    for (name) |byte| if (std.ascii.isAlphanumeric(byte)) {
        name[len] = std.ascii.toLower(byte);
        len += 1;
    };
    const plain = name[0..len];
    for ([_][]const u8{
        "token",   "sess",      "secret", "passw", "signature", "credential", "jwt",  "csrf",   "xsrf",
        "apikey",  "accesskey", "oauth",  "email", "cookie",    "ticket",     "hmac", "userid", "authoriz",
        "authkey",
    }) |part| if (std.mem.find(u8, plain, part) != null) return true;
    for ([_][]const u8{ "auth", "sid", "sig", "key", "uid", "pwd", "code", "login", "user" }) |whole| if (std.mem.eql(u8, plain, whole)) return true;
    return false;
}

// Coverage

/// Which short runs of letters a text holds, whatever its markup, spacing and punctuation.
const Fingerprints = struct {
    /// Letters and digits only.
    text: []u8,

    /// Four Japanese characters, or twelve Latin letters.
    const window = 12;

    fn init(gpa: Allocator, markdown: []const u8) Allocator.Error!Fingerprints {
        var text: std.ArrayList(u8) = try .initCapacity(gpa, markdown.len);
        errdefer text.deinit(gpa);
        var i: usize = 0;
        while (i < markdown.len) : (i += 1) {
            const byte = markdown[i];
            // The address of a link is not text of the page.
            if (std.mem.startsWith(u8, markdown[i..], "](")) {
                i = std.mem.findScalarPos(u8, markdown, i, ')') orelse i;
            } else if (std.ascii.isAlphanumeric(byte) or byte >= 0x80) text.appendAssumeCapacity(std.ascii.toLower(byte));
        }
        return .{ .text = try text.toOwnedSlice(gpa) };
    }

    fn deinit(f: *Fingerprints, gpa: Allocator) void {
        gpa.free(f.text);
        f.* = undefined;
    }

    fn chars(f: Fingerprints) usize {
        var count: usize = 0;
        for (f.text) |byte| count += @intFromBool(byte & 0xC0 != 0x80);
        return count;
    }

    /// Share of this text that also stands in `markdown`.
    fn coveredPercent(f: Fingerprints, gpa: Allocator, markdown: []const u8) Allocator.Error!usize {
        if (f.text.len < window) return 0;
        var other = try init(gpa, markdown);
        defer other.deinit(gpa);
        var known: std.AutoHashMapUnmanaged([window]u8, void) = .empty;
        defer known.deinit(gpa);
        if (other.text.len >= window) for (0..other.text.len - window + 1) |i| try known.put(gpa, other.text[i..][0..window].*, {});

        var covered: usize = 0;
        var covered_to: usize = 0;
        for (0..f.text.len - window + 1) |i| if (known.contains(f.text[i..][0..window].*)) {
            covered += i + window - @max(covered_to, i);
            covered_to = i + window;
        };
        return covered * 100 / f.text.len;
    }
};

// Markdown

/// Deeper values are left out: no page nests its text like this, but an attack may.
const max_depth = 64;

const title_keys = [_][]const u8{ "title", "headline", "name", "label", "subject", "heading", "displayName" };
const link_keys = [_][]const u8{ "url", "link", "href", "permalink", "canonicalUrl", "canonical_url", "webUrl" };
/// Under these keys a single word is text too. Elsewhere it is an id or the name of a state.
const text_keys = title_keys ++ [_][]const u8{ "text", "description", "body", "content", "summary", "caption", "message", "author", "brand", "category", "subtitle", "excerpt" };
/// Under these keys a number or date is something to read, and needs its name to be understood.
const fact_keys = [_][]const u8{ "price", "rating", "score", "date", "publishedAt", "published_at", "createdAt", "created_at", "updatedAt", "updated_at" };
/// Words under these keys are for programs.
const machine_keys = [_][]const u8{ "class", "className", "style", "css", "script", "query", "__typename", "userAgent", "user_agent" };

const Writer = struct {
    arena: Allocator,
    base: []const u8,
    out: std.ArrayList(u8) = .empty,
    title: []const u8 = "",
    headings: usize = 0,
    /// Long texts written so far. APIs often give the same one as a field and inside an object.
    seen: std.array_hash_map.String(void) = .empty,

    fn walk(w: *Writer, key: []const u8, value: Value, level: usize, depth: usize) Allocator.Error!void {
        if (depth > max_depth) return;
        switch (value) {
            .object => |map| try w.object(map, level, depth),
            .array => |items| for (items.items) |item| switch (item) {
                // A list of plain numbers is a chart or a list of ids.
                .number_string, .integer, .float => {},
                else => try w.walk(key, item, level, depth + 1),
            },
            .string => |raw| if (!isOneOf(key, &machine_keys)) {
                const text = try cleanText(w.arena, raw);
                if (isOneOf(key, &fact_keys) and text.len > 0 and !looksLikeAddress(text)) {
                    try w.fact(key, text);
                } else if (isText(key, text)) try w.block(text);
            },
            .number_string => |number| if (isOneOf(key, &fact_keys)) try w.fact(key, number),
            .null, .bool, .integer, .float => {},
        }
    }

    fn object(w: *Writer, map: std.json.ObjectMap, level: usize, depth: usize) Allocator.Error!void {
        const title_key, const title = for (title_keys) |key| {
            const raw = stringOf(map, key) orelse continue;
            const text = try oneLine(w.arena, try cleanText(w.arena, raw));
            if (isText(key, text)) break .{ key, text };
        } else .{ "", "" };
        if (title.len > 0) {
            if (depth <= 2 and w.title.len == 0) w.title = title;
            const link = for (link_keys) |key| {
                if (try w.address(stringOf(map, key) orelse continue)) |found| break found;
            } else null;
            const is_section = for (map.keys(), map.values()) |key, value| {
                if (!std.mem.eql(u8, key, title_key) and try w.hasText(key, value, title)) break true;
            } else false;

            // Neighbouring items of a list stay together.
            const after_item = std.mem.startsWith(u8, w.lastLine(), "- ");
            try w.out.appendSlice(w.arena, if (w.out.items.len == 0) "" else if (!is_section and after_item) "\n" else "\n\n");
            if (is_section) {
                try w.out.appendNTimes(w.arena, '#', level);
                try w.out.append(w.arena, ' ');
                w.headings += 1;
            } else try w.out.appendSlice(w.arena, "- ");
            if (link) |target| try w.out.print(w.arena, "[{s}]({s})", .{ title, target }) else try w.out.appendSlice(w.arena, title);
        }
        for (map.keys(), map.values()) |key, value| {
            if (title.len > 0 and value == .string and (std.mem.eql(u8, key, title_key) or std.mem.eql(u8, value.string, stringOf(map, title_key).?))) continue;
            try w.walk(key, value, if (title.len > 0) @min(level + 1, 6) else level, depth + 1);
        }
    }

    /// Whether `value` gives something to read below a title. Containers count without a look inside.
    fn hasText(w: *Writer, key: []const u8, value: Value, title: []const u8) Allocator.Error!bool {
        return switch (value) {
            .object => |map| map.count() > 0,
            .array => |items| items.items.len > 0,
            .string => |raw| !isOneOf(key, &machine_keys) and text: {
                const text = try cleanText(w.arena, raw);
                break :text !std.mem.eql(u8, text, title) and (isText(key, text) or (isOneOf(key, &fact_keys) and text.len > 0));
            },
            .number_string => isOneOf(key, &fact_keys),
            else => false,
        };
    }

    fn block(w: *Writer, text: []const u8) Allocator.Error!void {
        // Short texts repeat for a reason: prices, labels, names.
        if (text.len >= 40 and (try w.seen.getOrPut(w.arena, text)).found_existing) return;
        if (w.out.items.len > 0) try w.out.appendSlice(w.arena, "\n\n");
        try w.out.appendSlice(w.arena, text);
    }

    fn fact(w: *Writer, key: []const u8, value: []const u8) Allocator.Error!void {
        if (w.out.items.len > 0) try w.out.appendSlice(w.arena, "\n\n");
        try w.out.print(w.arena, "{s}: {s}", .{ key, value });
    }

    fn lastLine(w: *const Writer) []const u8 {
        const start = if (std.mem.findScalarLast(u8, w.out.items, '\n')) |at| at + 1 else 0;
        return w.out.items[start..];
    }

    /// An absolute http(s) address that is safe inside `[text](address)`, or null.
    fn address(w: *Writer, raw: []const u8) Allocator.Error!?[]const u8 {
        const link = std.mem.trim(u8, raw, " \t\r\n");
        for (link) |byte| if (byte <= ' ' or byte == 0x7F) return null;
        const scheme_end = std.mem.find(u8, w.base, "://") orelse return null;
        const absolute = if (std.ascii.startsWithIgnoreCase(link, "https://") or std.ascii.startsWithIgnoreCase(link, "http://"))
            link
        else if (std.mem.startsWith(u8, link, "//"))
            try std.mem.concat(w.arena, u8, &.{ w.base[0 .. scheme_end + 1], link })
        else if (std.mem.startsWith(u8, link, "/")) origin: {
            const host_start = scheme_end + 3;
            const host_end = std.mem.findAnyPos(u8, w.base, host_start, "/?#") orelse w.base.len;
            break :origin try std.mem.concat(w.arena, u8, &.{ w.base[0..host_end], link });
        } else return null;
        const opened = try std.mem.replaceOwned(u8, w.arena, absolute, "(", "%28");
        return try std.mem.replaceOwned(u8, w.arena, opened, ")", "%29");
    }
};

fn stringOf(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (map.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

fn isOneOf(key: []const u8, keys: []const []const u8) bool {
    for (keys) |known| if (std.ascii.eqlIgnoreCase(key, known)) return true;
    return false;
}

fn looksLikeAddress(text: []const u8) bool {
    if (std.mem.findAny(u8, text, " \n") != null) return false;
    return std.mem.find(u8, text, "://") != null or std.mem.startsWith(u8, text, "/") or
        std.mem.startsWith(u8, text, "data:") or std.mem.startsWith(u8, text, "#");
}

/// Whether people read this string: a sentence, or a word where a word is expected.
fn isText(key: []const u8, text: []const u8) bool {
    if (text.len == 0 or looksLikeAddress(text)) return false;
    // JSON or code inside a string.
    if ((text[0] == '{' and text[text.len - 1] == '}') or (text[0] == '[' and text[text.len - 1] == ']')) return false;
    for ([_][]const u8{ "function(", "function (", "=> {", "!important" }) |code| if (std.mem.find(u8, text, code) != null) return false;
    var has_letter = false;
    for (text) |byte| {
        if (byte >= 0x80) return true;
        has_letter = has_letter or std.ascii.isAlphabetic(byte);
    }
    return has_letter and (std.mem.findAny(u8, text, " \n") != null or isOneOf(key, &text_keys));
}

fn oneLine(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (words.next()) |word| {
        if (line.items.len > 0) try line.append(arena, ' ');
        for (word) |byte| {
            if (byte == '[' or byte == ']') try line.append(arena, '\\');
            try line.append(arena, byte);
        }
    }
    return line.items;
}

/// The text of a string that may be HTML. Tags of blocks become line breaks, other tags vanish.
fn cleanText(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, raw, "<&") == null) return std.mem.trim(u8, raw, " \t\r\n");
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') if (entityAt(raw[i..])) |entity| {
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(entity.char, &utf8) catch unreachable; // `entityAt` checked it.
            try out.appendSlice(arena, utf8[0..len]);
            i += entity.len;
            continue;
        };
        const name = if (raw[i] == '<') tagName(raw[i + 1 ..]) else null;
        if (name) |tag| {
            const end = std.mem.findScalarPos(u8, raw, i, '>') orelse break;
            const is_opening = raw[i + 1] != '/';
            i = end + 1;
            if (is_opening and isOneOf(tag, &.{ "script", "style" })) {
                var close: [16]u8 = undefined;
                const closing = std.mem.print(&close, "</{s}", .{tag}) catch unreachable;
                i = std.ascii.findIgnoreCasePos(raw, i, closing) orelse raw.len;
            } else if (isOneOf(tag, &.{ "p", "div", "li", "ul", "ol", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "table", "section", "article", "blockquote", "pre" })) {
                if (out.items.len > 0 and !std.mem.endsWith(u8, out.items, "\n\n")) try out.appendSlice(arena, "\n\n");
            } else if (isOneOf(tag, &.{"br"})) try out.append(arena, '\n');
            continue;
        }
        try out.append(arena, raw[i]);
        i += 1;
    }
    return std.mem.trim(u8, out.items, " \t\r\n");
}

/// `rest` starts behind `<`. Null when this is not a tag, as in `a < b`.
fn tagName(rest: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, rest, "!--")) return "!--";
    const name = std.mem.cutPrefix(u8, rest, "/") orelse rest;
    var len: usize = 0;
    while (len < name.len and std.ascii.isAlphanumeric(name[len])) len += 1;
    return if (len == 0 or !std.ascii.isAlphabetic(name[0])) null else name[0..len];
}

const Entity = struct { char: u21, len: usize };

fn entityAt(text: []const u8) ?Entity {
    const end = std.mem.findScalar(u8, text[0..@min(text.len, 12)], ';') orelse return null;
    const name = text[1..end];
    if (std.mem.cutPrefix(u8, name, "#")) |digits| {
        const is_hex = digits.len > 0 and (digits[0] == 'x' or digits[0] == 'X');
        const char = std.fmt.parseInt(u21, if (is_hex) digits[1..] else digits, if (is_hex) 16 else 10) catch return null;
        return if (char == 0 or !std.unicode.utf8ValidCodepoint(char)) null else .{ .char = char, .len = end + 1 };
    }
    const known = [_]struct { []const u8, u21 }{
        .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", ' ' }, .{ "yen", 0xA5 }, .{ "hellip", 0x2026 }, .{ "ndash", 0x2013 }, .{ "mdash", 0x2014 },
    };
    for (known) |entity| if (std.mem.eql(u8, name, entity[0])) return .{ .char = entity[1], .len = end + 1 };
    return null;
}

// Tests

const testing = std.testing;
const test_page_url = "https://shop.example/top";

const shop_json =
    \\{"status":"OK","requestId":"a8f3c2","data":{"title":"今日のおすすめ","count":2,"items":[
    \\{"id":"x-1","name":"足元ヒーター","url":"/item/1","price":17600,"image":"https://img.example/1.jpg","description":"360度の全方位から足元を暖めます。<br>タイマー付きで消し忘れも防げます。"},
    \\{"id":"x-2","name":"Hair Dryer (Light)","url":"//shop.example/item/2(a)","price":27700,"className":"card big","description":"Dries long hair in five minutes &amp; folds flat for travel."}]},
    \\"links":[{"title":"家電","url":"/c/1"},{"title":"食品","url":"javascript:alert(1)"}]}
;

test "JSON becomes headings, links, prices and paragraphs, without ids and addresses" {
    const result = try extractFromJson(testing.allocator, shop_json, test_page_url);
    defer deinit(testing.allocator, result);
    try testing.expectEqualStrings(
        \\## 今日のおすすめ
        \\
        \\### [足元ヒーター](https://shop.example/item/1)
        \\
        \\price: 17600
        \\
        \\360度の全方位から足元を暖めます。
        \\タイマー付きで消し忘れも防げます。
        \\
        \\### [Hair Dryer (Light)](https://shop.example/item/2%28a%29)
        \\
        \\price: 27700
        \\
        \\Dries long hair in five minutes & folds flat for travel.
        \\
        \\- [家電](https://shop.example/c/1)
        \\- 食品
        \\
    , result.markdown);
    try testing.expectEqualStrings("今日のおすすめ", result.title);
    try testing.expectEqual(3, result.heading_count);
    try testing.expectEqual(.none, result.defect);
}

test "HTML in strings loses its tags and scripts, repeated texts stay single" {
    const long = "This sentence is long enough to be found twice.";
    for ([_][2][]const u8{
        .{ "[{\"html\":\"<p>One &lt;b&gt; &#x3042;&#12356;</p><script>var a = 1;</script><p>Two <b>bold</b></p>\"}]", "One <b> あい\n\nTwo bold\n" },
        .{ "{\"a\":\"" ++ long ++ "\",\"b\":\"" ++ long ++ "\",\"c\":\"if a < b then\"}", long ++ "\n\nif a < b then\n" },
        .{ ")]}',\n{\"text\":\"Guarded\"}", "Guarded\n" },
        .{ "{\"title\":\"First\",\"title\":\"A [b]\\nc\"}", "- A \\[b\\] c\n" },
        .{ "{\"text\":\"cut <b\"}", "cut\n" },
        .{ "{\"text\":\"&#xD800; &#0; &bogus; &\"}", "&#xD800; &#0; &bogus; &\n" },
    }) |case| {
        const result = try extractFromJson(testing.allocator, case[0], test_page_url);
        defer deinit(testing.allocator, result);
        try testing.expectEqualStrings(case[1], result.markdown);
    }
}

test "what is not content is refused" {
    for ([_][]const u8{
        "",                                                   "<html><p>Sign in to continue</p></html>",                                            "{\"text\":\"cut off", "\"only a string\"",
        "[]",                                                 "{\"id\":\"abc\",\"url\":\"https://a.example\"}",                                     "[1,2,3]",             "null",
        "{\"error\":{\"message\":\"Please sign in again\"}}", "{\"errors\":[{\"message\":\"Bad query here\"}],\"data\":{\"text\":\"Half of it\"}}",
    }) |body| try testing.expectError(error.NotContent, extractFromJson(testing.allocator, body, test_page_url));
    // An empty error field is the normal case.
    const result = try extractFromJson(testing.allocator, "{\"error\":null,\"errors\":[],\"text\":\"Fine, 良い!\"}", test_page_url);
    defer deinit(testing.allocator, result);
    try testing.expectEqualStrings("Fine, 良い!\n", result.markdown);
    try testing.expectEqual(6, result.text_len);
}

test "endless nesting neither overflows the stack nor is an error" {
    const depth = 100_000;
    const body = try testing.allocator.alloc(u8, 2 * depth);
    defer testing.allocator.free(body);
    @memset(body[0..depth], '[');
    @memset(body[depth..], ']');
    try testing.expectError(error.NotContent, extractFromJson(testing.allocator, body, test_page_url));
}

test "addresses with a login, a session or a signature are never learned" {
    for ([_][]const u8{
        "https://api.example/v1/items?page=2&lang=ja",
        "https://api.example/v1/author/7?author=tanaka&sort=key",
        "http://127.0.0.1:8080/data.json",
        "https://cdn.example/feed.json#top",
    }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect(isShareableUrl(url));
    }
    for ([_][]const u8{
        "https://api.example/a?token=1",         "https://api.example/a?x=1&access_token=1", "https://api.example/a?auth=1",
        "https://api.example/a?session=1",       "https://api.example/a?PHPSESSID=1",        "https://api.example/a;jsessionid=1?x=1",
        "https://api.example/a?%74oken=1",       "https://api.example/a?api-key=1",          "https://api.example/a?X-Amz-Signature=1",
        "https://api.example/a?q=eyJhbGciOi.J9", "https://api.example/eyJhbGciOi.J9/a",      "https://user:pw@api.example/a",
        "https://api.example/a?user_id=7",       "https://api.example/a#sid=1",              "ftp://api.example/a",
        "/relative",                             "https://",                                 "https://api.example/a?" ++ @as([129]u8, @splat('x')) ++ "=1",
    }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        try testing.expect(!isShareableUrl(url));
    }
}

/// An article of about 900 characters, as a page and as the JSON behind it.
const article = article: {
    var markdown: []const u8 = "# Harbour report\n\n";
    var json: []const u8 = "{\"title\":\"Harbour report\",\"paragraphs\":[";
    for ([_][]const u8{ "herring", "mackerel", "sardine", "halibut", "anchovy", "pollock", "haddock", "sturgeon" }, 0..) |fish, i| {
        const text = "The boats that left for " ++ fish ++ " before dawn came back at noon, and the " ++ fish ++ " was sold before the ice had melted.";
        markdown = markdown ++ text ++ "\n\n";
        json = json ++ (if (i == 0) "" else ",") ++ "{\"text\":\"" ++ text ++ "\"}";
    }
    break :article .{ .markdown = markdown, .json = json ++ "]}" };
};

fn repeat(comptime text: []const u8, comptime times: usize) []const u8 {
    var out: []const u8 = "";
    for (0..times) |_| out = out ++ text;
    return out;
}

/// Long, but about something else.
const unrelated_json = "{\"text\":\"" ++ repeat("Consent text that no reader of the page has ever seen. ", 30) ++ "\"}";

test "the API that holds the page is learned and replayed" {
    const apis = [_]ObservedApi{
        .{ .url = "https://ads.example/consent", .content_type = "application/json", .body = unrelated_json },
        .{ .url = "https://api.example/report?token=1", .content_type = "application/json", .body = article.json },
        .{ .url = "https://api.example/report.js", .content_type = "text/javascript", .body = article.json },
        .{ .url = "https://api.example/broken", .content_type = "application/json", .body = article.json[0..700] },
        .{ .url = "https://api.example/report", .content_type = "application/vnd.api+JSON; charset=utf-8", .body = article.json },
    };
    const rule = (try learn(testing.allocator, test_page_url, article.markdown, &apis)).?;
    try testing.expectEqualStrings("shop.example", rule.host);
    try testing.expectEqualStrings("https://api.example/report", rule.api_url);
    try testing.expect(rule.min_chars >= min_text_chars);
    try testing.expectEqual(null, try learn(testing.allocator, test_page_url, article.markdown, apis[0..4]));
    try testing.expectEqual(null, try learn(testing.allocator, "about:blank", article.markdown, &apis));

    const result = try replay(testing.allocator, rule, jsonResponse(200, article.json), test_page_url);
    defer deinit(testing.allocator, result);
    try testing.expectEqualStrings("Harbour report", result.title);
    try testing.expectEqual(rule.min_chars, result.text_len);
}

test "an API that holds only a corner of the page is not learned" {
    const page = article.markdown ++ comptime repeat("Another part of the page, drawn from the reply of a second server. Nothing of it is in the report. ", 20);
    const api: ObservedApi = .{ .url = "https://api.example/report", .content_type = "application/json", .body = article.json };
    try testing.expectEqual(null, try learn(testing.allocator, test_page_url, page, &.{api}));
    // The page is short, but so is the text of the API.
    const short: ObservedApi = .{ .url = "https://api.example/short", .content_type = "application/json", .body = "{\"text\":\"The page says only this one sentence.\"}" };
    try testing.expectEqual(null, try learn(testing.allocator, test_page_url, "The page says only this one sentence.", &.{short}));
}

test "a rule ends when the API drifts" {
    const rule: Rule = .{ .host = "shop.example", .api_url = "https://api.example/report", .min_chars = 40 };
    for ([_]struct { u16, []const u8, bool }{
        .{ 200, "{\"text\":\"exactly twenty chars\"}", false },
        .{ 200, "{\"text\":\"this has twenty characters\"}", true },
        .{ 200, "{\"text\":\"\"}", false },
        .{ 200, "<html>Please wait for a moment while we check</html>", false },
        .{ 200, "{\"error\":\"This endpoint moved to another place\"}", false },
        .{ 404, article.json, false },
        .{ 429, article.json, false },
    }) |case| {
        const status, const body, const ok = case;
        errdefer std.debug.print("{d} {s}\n", .{ status, body });
        if (replay(testing.allocator, rule, jsonResponse(status, body), test_page_url)) |result| {
            defer deinit(testing.allocator, result);
            try testing.expect(ok);
        } else |err| {
            try testing.expectEqual(error.Drifted, err);
            try testing.expect(!ok);
        }
    }
}

fn jsonResponse(status: u16, body: []const u8) types.HttpResponse {
    return .{ .status = status, .final_url = "https://api.example/report", .content_type = "application/json", .headers_raw = "", .body = body, .elapsed_ms = 1 };
}

fn learnAndReplay(gpa: Allocator) !void {
    const api: ObservedApi = .{ .url = "https://api.example/report", .content_type = "application/json", .body = article.json };
    const rule = (try learn(gpa, test_page_url, article.markdown, &.{api})).?;
    deinit(gpa, try replay(gpa, rule, jsonResponse(200, article.json), test_page_url));
    deinit(gpa, try extractFromJson(gpa, shop_json, test_page_url));
}

test "running out of memory leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, learnAndReplay, .{});
}
