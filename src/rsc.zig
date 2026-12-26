//! Article content that a page ships as data instead of markup: the React
//! Server Components stream of the Next.js App Router, `__NEXT_DATA__`, JSON-LD,
//! and the state that Nuxt, SvelteKit, Remix, React Router, Apollo and Redux
//! leave in inline scripts. Also the addresses that serve such data, among them
//! the Atom or RSS feed that a page names.
//!
//! Every decoder rebuilds plain HTML, so the result goes through the same
//! boilerplate removal and Markdown rules as a normal page. All memory comes
//! from the caller's arena and is never freed here.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Error = Allocator.Error;

const max_depth = 256;
/// Bounds the work on payloads whose rows refer to each other many times.
const max_steps = 2_000_000;
const max_html = 16 * 1024 * 1024;

// ---------------------------------------------------------------------------
// self.__next_f.push([1,"..."])

/// Append the stream chunks that one inline script pushes to `payload`.
pub fn appendFlight(arena: Allocator, payload: *std.ArrayList(u8), script: []const u8) Error!void {
    var rest = script;
    while (std.mem.cut(u8, rest, "__next_f.push([")) |parts| {
        rest = std.mem.trimStart(u8, parts[1], " \t\r\n");
        if (rest.len == 0) return;
        const kind = rest[0];
        const literal = std.mem.trimStart(u8, rest[1..], " ,\t\r\n");
        if (literal.len == 0 or literal[0] != '"') continue;
        switch (kind) {
            '1' => rest = try unescape(arena, payload, literal[1..]),
            '3' => {
                var encoded: std.ArrayList(u8) = .empty;
                rest = try unescape(arena, &encoded, literal[1..]);
                const decoder = std.base64.standard.Decoder;
                const size = decoder.calcSizeForSlice(encoded.items) catch continue;
                const start = payload.items.len;
                decoder.decode(try payload.addManyAsSlice(arena, size), encoded.items) catch
                    payload.shrinkRetainingCapacity(start);
            },
            else => {},
        }
    }
}

/// Decode a JavaScript string literal whose opening quote is already consumed.
/// Returns what follows the closing quote.
fn unescape(arena: Allocator, out: *std.ArrayList(u8), literal: []const u8) Error![]const u8 {
    try out.ensureUnusedCapacity(arena, literal.len);
    var i: usize = 0;
    while (i < literal.len) {
        const run = std.mem.findAnyPos(u8, literal, i, "\"\\") orelse literal.len;
        out.appendSliceAssumeCapacity(literal[i..run]);
        if (run == literal.len or literal[run] == '"') return literal[@min(run + 1, literal.len)..];
        if (run + 1 == literal.len) break;
        i = run + 2;
        switch (literal[run + 1]) {
            'n' => out.appendAssumeCapacity('\n'),
            't' => out.appendAssumeCapacity('\t'),
            'r' => out.appendAssumeCapacity('\r'),
            'b' => out.appendAssumeCapacity(0x08),
            'f' => out.appendAssumeCapacity(0x0c),
            'u' => {
                var cp: u21 = hex4(literal, i) orelse continue;
                i += 4;
                if (cp >= 0xD800 and cp < 0xDC00 and std.mem.startsWith(u8, literal[i..], "\\u")) {
                    if (hex4(literal, i + 2)) |low| if (low >= 0xDC00 and low < 0xE000) {
                        cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
                        i += 6;
                    };
                }
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(cp, &utf8) catch blk: {
                    utf8[0..3].* = "\u{FFFD}".*;
                    break :blk 3;
                };
                out.appendSliceAssumeCapacity(utf8[0..len]);
            },
            'x' => {
                if (i + 2 > literal.len) break;
                const byte = std.fmt.parseInt(u8, literal[i..][0..2], 16) catch continue;
                i += 2;
                var utf8: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(byte, &utf8) catch unreachable;
                out.appendSliceAssumeCapacity(utf8[0..len]);
            },
            else => |c| out.appendAssumeCapacity(c),
        }
    }
    return "";
}

fn hex4(text: []const u8, at: usize) ?u21 {
    if (at + 4 > text.len) return null;
    return std.fmt.parseInt(u16, text[at..][0..4], 16) catch null;
}

// ---------------------------------------------------------------------------
// Flight rows

const Row = struct {
    raw: []const u8,
    kind: enum { json, text },
    value: ?Value = null,
    rendered: bool = false,
};

/// Rebuild the HTML that the React Server Components stream describes, or null
/// when the stream holds none.
pub fn flightToHtml(arena: Allocator, payload: []const u8) Error!?[]const u8 {
    var flight: Flight = .{ .arena = arena };
    try flight.readRows(payload);
    if (flight.rows.count() == 0) return null;

    if (flight.rows.getPtr(0)) |root| try flight.renderRow(root, false, 0);
    if (!hasWords(flight.out.items, 200)) {
        // Content that a client component receives in another prop than
        // `children` is not reachable from the root. Error pages are not either,
        // so these rows count only when the root shows little.
        for (flight.rows.values()) |*row| {
            if (row.kind == .json and !row.rendered) try flight.renderRow(row, false, 0);
        }
    }
    if (!hasWords(flight.out.items, 40)) {
        // Client components take their data as props, not as elements.
        var best: Article = .{};
        for (flight.rows.values()) |*row| {
            if (row.kind == .json) findArticle(try flight.parsed(row), "", &best, 0);
        }
        if (try articleHtml(arena, best)) |html| return html;
    }
    if (!hasWords(try withoutFrame(arena, flight.out.items), 200)) {
        // A front page hands its lists of articles to one client component, and
        // renders only the frame around them.
        var lists: Lists = .{ .arena = arena };
        for (flight.rows.values()) |*row| {
            if (row.kind == .json) try lists.walk(try flight.parsed(row), "", 0);
        }
        if (try lists.html()) |html| return html;
    }
    return if (hasWords(flight.out.items, 1)) flight.out.items else null;
}

const Flight = struct {
    arena: Allocator,
    rows: std.array_hash_map.Auto(u64, Row) = .empty,
    out: std.ArrayList(u8) = .empty,
    steps: usize = 0,
    in_link: bool = false,
    in_pre: bool = false,

    /// `<hex id>:<json>\n`, `<hex id>:<TAG><json>\n`, or `<hex id>:T<hex size>,<bytes>`
    /// without a line end.
    fn readRows(self: *Flight, payload: []const u8) Error!void {
        var rest = payload;
        while (rest.len > 0) {
            const colon = std.mem.findScalar(u8, rest, ':') orelse return;
            const id = std.fmt.parseInt(u64, rest[0..colon], 16) catch {
                rest = afterLine(rest);
                continue;
            };
            rest = rest[colon + 1 ..];
            if (rest.len == 0) return;
            switch (rest[0]) {
                // Text and the typed arrays carry their size.
                'T', 'A', 'O', 'o', 'U', 'S', 's', 'L', 'l', 'G', 'g', 'M', 'm', 'V' => |tag| {
                    const comma = std.mem.findScalar(u8, rest, ',') orelse return;
                    const size = std.fmt.parseInt(usize, rest[1..comma], 16) catch {
                        rest = afterLine(rest);
                        continue;
                    };
                    const bytes = rest[comma + 1 ..];
                    const end = @min(size, bytes.len);
                    if (tag == 'T') try self.rows.put(self.arena, id, .{ .raw = bytes[0..end], .kind = .text });
                    rest = bytes[end..];
                },
                '{', '[', '"', '0'...'9', '-', 't', 'f', 'n' => {
                    const line_end = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
                    try self.rows.put(self.arena, id, .{ .raw = rest[0..line_end], .kind = .json });
                    rest = afterLine(rest);
                },
                // Imports, hints, errors and debug rows hold no content.
                else => rest = afterLine(rest),
            }
        }
    }

    fn afterLine(text: []const u8) []const u8 {
        const end = std.mem.findScalar(u8, text, '\n') orelse return "";
        return text[end + 1 ..];
    }

    fn parsed(self: *Flight, row: *Row) Error!Value {
        if (row.value == null) {
            row.value = switch (row.kind) {
                .text => .{ .string = row.raw },
                .json => try parseJson(self.arena, row.raw) orelse .null,
            };
        }
        return row.value.?;
    }

    fn renderRow(self: *Flight, row: *Row, in_element: bool, depth: usize) Error!void {
        if (row.kind == .json) {
            if (row.rendered) return;
            row.rendered = true;
        }
        try self.render(try self.parsed(row), in_element, depth + 1);
    }

    /// Outside an element the payload is router state, whose strings are path
    /// segments and not page text.
    fn render(self: *Flight, value: Value, in_element: bool, depth: usize) Error!void {
        self.steps += 1;
        if (depth > max_depth or self.steps > max_steps or self.out.items.len > max_html) return;
        switch (value) {
            .string => |s| {
                if (!std.mem.startsWith(u8, s, "$") or s.len == 1) {
                    if (in_element) try appendEscaped(self.arena, &self.out, s);
                } else if (s[1] == '$') {
                    if (in_element) try appendEscaped(self.arena, &self.out, s[1..]);
                } else if (Reference.parse(s)) |ref| {
                    const row = self.rows.getPtr(ref.id) orelse return;
                    if (ref.path.len == 0) return self.renderRow(row, in_element, depth);
                    try self.render(try self.follow(row, ref.path), in_element, depth + 1);
                }
            },
            .integer => |n| if (in_element) try self.out.print(self.arena, "{d}", .{n}),
            .float => |n| if (in_element) try self.out.print(self.arena, "{d}", .{n}),
            .number_string => |s| if (in_element) try self.out.appendSlice(self.arena, s),
            .array => |items| {
                if (isElement(items.items)) return self.renderElement(items.items, depth);
                for (items.items) |item| try self.render(item, in_element, depth + 1);
            },
            .object => |map| for (map.values()) |item| try self.render(item, false, depth + 1),
            else => {},
        }
    }

    fn isElement(items: []const Value) bool {
        return items.len >= 4 and items[0] == .string and std.mem.eql(u8, items[0].string, "$") and items[1] == .string;
    }

    fn renderElement(self: *Flight, items: []const Value, depth: usize) Error!void {
        const kind = items[1].string;
        const props = switch (try self.resolve(items[3])) {
            .object => |map| map,
            else => return,
        };
        const link_before = self.in_link;
        const pre_before = self.in_pre;
        defer {
            self.in_link = link_before;
            self.in_pre = pre_before;
        }
        const start = self.out.items.len;

        const tag = if (!std.mem.startsWith(u8, kind, "$"))
            kind
        else if (!self.in_link and stringProp(props, "href") != null and props.contains("children"))
            "a" // next/link and similar wrappers
        else if (stringProp(props, "src") != null and stringProp(props, "alt") != null)
            "img" // next/image
        else if (stringProp(props, "language") != null and props.contains("children"))
            "pre" // code blocks of documentation sites
        else
            "";

        for ([_][]const u8{ "script", "style", "link", "meta" }) |skipped| {
            if (std.mem.eql(u8, tag, skipped)) return;
        }
        for (tag) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return;

        if (tag.len > 0) {
            if (std.mem.eql(u8, tag, "a")) self.in_link = true;
            if (std.mem.eql(u8, tag, "pre")) self.in_pre = true;
            try self.out.print(self.arena, "<{s}", .{tag});
            var props_it = props.iterator();
            while (props_it.next()) |entry| try self.attribute(entry.key_ptr.*, entry.value_ptr.*);
            try self.out.append(self.arena, '>');
            for ([_][]const u8{ "img", "br", "hr", "input", "source", "wbr", "col", "area", "embed", "track" }) |void_tag| {
                if (std.mem.eql(u8, tag, void_tag)) return;
            }
        }
        if (props.get("dangerouslySetInnerHTML")) |inner| {
            switch (try self.resolve(inner)) {
                .object => |map| switch (try self.resolve(map.get("__html") orelse .null)) {
                    .string => |html| try self.out.appendSlice(self.arena, html),
                    else => {},
                },
                else => {},
            }
        } else if (props.get("children")) |children| {
            try self.render(children, true, depth + 1);
        }
        if (tag.len > 0) try self.out.print(self.arena, "</{s}>", .{tag});

        // Highlighters render `<pre>` in a client component, so only the lines
        // inside `<code>` tell that this is a block.
        if (std.mem.eql(u8, tag, "code") and !self.in_pre and
            std.mem.findScalar(u8, self.out.items[start..], '\n') != null)
        {
            try self.out.insertSlice(self.arena, start, "<pre>");
            try self.out.appendSlice(self.arena, "</pre>");
        }
    }

    fn attribute(self: *Flight, name: []const u8, value: Value) Error!void {
        const names = std.StaticStringMap([]const u8).initComptime(.{
            .{ "className", "class" },             .{ "id", "id" },                  .{ "href", "href" },
            .{ "src", "src" },                     .{ "alt", "alt" },                .{ "role", "role" },
            .{ "hidden", "hidden" },               .{ "colSpan", "colspan" },        .{ "rowSpan", "rowspan" },
            .{ "aria-hidden", "aria-hidden" },     .{ "start", "start" },            .{ "data-src", "data-src" },
            .{ "data-language", "data-language" }, .{ "language", "data-language" },
        });
        const html_name = names.get(name) orelse return;
        switch (try self.resolve(value)) {
            .string => |s| {
                const escaped_dollar = std.mem.startsWith(u8, s, "$$");
                if (!escaped_dollar and std.mem.startsWith(u8, s, "$")) return; // $undefined and other markers
                try self.out.print(self.arena, " {s}=\"", .{html_name});
                try appendEscaped(self.arena, &self.out, if (escaped_dollar) s[1..] else s);
                try self.out.append(self.arena, '"');
            },
            .integer => |n| try self.out.print(self.arena, " {s}=\"{d}\"", .{ html_name, n }),
            .bool => |on| if (on) try self.out.print(self.arena, " {s}=\"true\"", .{html_name}),
            else => {},
        }
    }

    fn resolve(self: *Flight, value: Value) Error!Value {
        if (value != .string) return value;
        const ref = Reference.parse(value.string) orelse return value;
        const row = self.rows.getPtr(ref.id) orelse return .null;
        return self.follow(row, ref.path);
    }

    /// `$5:props:children:0` names a part of row 5.
    fn follow(self: *Flight, row: *Row, path: []const u8) Error!Value {
        var value = try self.parsed(row);
        var keys = std.mem.tokenizeScalar(u8, path, ':');
        while (keys.next()) |key| {
            value = switch (value) {
                .object => |map| map.get(key) orelse return .null,
                .array => |items| blk: {
                    const element_field: ?usize = if (!isElement(items.items))
                        null
                    else if (std.mem.eql(u8, key, "props")) 3 else if (std.mem.eql(u8, key, "type")) 1 else null;
                    const index = element_field orelse (std.fmt.parseInt(usize, key, 10) catch return .null);
                    if (index >= items.items.len) return .null;
                    break :blk items.items[index];
                },
                else => return .null,
            };
        }
        return value;
    }
};

const Reference = struct {
    id: u64,
    path: []const u8,

    /// `$1a`, `$L1a` (lazy), `$@1a` (promise), each with an optional `:path`.
    fn parse(text: []const u8) ?Reference {
        if (text.len < 2 or text[0] != '$') return null;
        var rest = text[1..];
        if (rest[0] == 'L' or rest[0] == '@') rest = rest[1..];
        const id_len = std.mem.findScalar(u8, rest, ':') orelse rest.len;
        // Ids are lower-case hex; upper-case letters mark other value kinds.
        for (rest[0..id_len]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return null;
        const id = std.fmt.parseInt(u64, rest[0..id_len], 16) catch return null;
        return .{ .id = id, .path = rest[id_len..] };
    }
};

// ---------------------------------------------------------------------------
// __NEXT_DATA__ and JSON-LD

/// The longest article, or else the lists of articles, in the page props of the
/// Next.js Pages Router.
pub fn nextDataToHtml(arena: Allocator, json: []const u8) Error!?[]const u8 {
    return valueToHtml(arena, try parseJson(arena, json) orelse return null);
}

fn valueToHtml(arena: Allocator, value: Value) Error!?[]const u8 {
    var best: Article = .{};
    findArticle(value, "", &best, 0);
    if (try articleHtml(arena, best)) |html| return html;
    var lists: Lists = .{ .arena = arena };
    try lists.walk(value, "", 0);
    return lists.html();
}

/// What a JSON-LD block tells about the page: the article if it holds one, or
/// else its profile, product, questions, recipe, job or list. The latter only
/// summarize a page, so they must not replace markup that has content; use
/// `jsonLdArticleToHtml` there.
pub fn jsonLdToHtml(arena: Allocator, json: []const u8) Error!?[]const u8 {
    const value = try parseJson(arena, json) orelse return null;
    var best: Article = .{};
    findArticleBody(value, &best, 0);
    return try articleHtml(arena, best) orelse try Schema.toHtml(arena, value);
}

/// `headline` and `articleBody` of a JSON-LD block (`Article`, `NewsArticle`,
/// `BlogPosting`, ... also inside `@graph`).
pub fn jsonLdArticleToHtml(arena: Allocator, json: []const u8) Error!?[]const u8 {
    if (std.mem.find(u8, json, "\"articleBody\"") == null) return null;
    var best: Article = .{};
    findArticleBody(try parseJson(arena, json) orelse return null, &best, 0);
    return articleHtml(arena, best);
}

fn titleOf(map: std.json.ObjectMap, inherited: []const u8) []const u8 {
    for ([_][]const u8{ "headline", "title", "name" }) |key| {
        if (stringProp(map, key)) |s| if (s.len > 0) return s;
    }
    return inherited;
}

const Article = struct { title: []const u8 = "", body: Value = .null, size: usize = 0 };

const min_article = 200;

const body_keys = [_][]const u8{
    "articleBody",  "body",     "content", "html", "bodyHtml", "contentHtml", "body_html",
    "content_html", "markdown", "text",
};

/// Apollo appends the arguments to the name of a field: `content({"format":"HTML"})`.
fn isBodyKey(key: []const u8) bool {
    const name = key[0 .. std.mem.findScalar(u8, key, '(') orelse key.len];
    for (body_keys) |known| if (std.mem.eql(u8, name, known)) return true;
    return false;
}

fn findArticle(value: Value, inherited_title: []const u8, best: *Article, depth: usize) void {
    if (depth > max_depth) return;
    switch (value) {
        .array => |items| for (items.items) |item| findArticle(item, inherited_title, best, depth + 1),
        .object => |map| {
            const title = titleOf(map, inherited_title);
            for (map.keys(), map.values()) |key, body| {
                if (!isBodyKey(key)) continue;
                const size = proseSize(body, 0);
                if (size >= min_article and size > best.size) best.* = .{ .title = title, .body = body, .size = size };
            }
            for (map.values()) |item| findArticle(item, title, best, depth + 1);
        },
        else => {},
    }
}

fn findArticleBody(value: Value, best: *Article, depth: usize) void {
    if (depth > max_depth) return;
    switch (value) {
        .array => |items| for (items.items) |item| findArticleBody(item, best, depth + 1),
        .object => |map| {
            if (stringProp(map, "articleBody")) |body| if (body.len > best.size) {
                best.* = .{ .title = titleOf(map, ""), .body = .{ .string = body }, .size = body.len };
            };
            for (map.values()) |item| findArticleBody(item, best, depth + 1);
        },
        else => {},
    }
}

/// Keys under which rich-text documents nest their text.
const nested_keys = [_][]const u8{ "text", "value", "html", "content", "children", "paragraphs", "blocks", "body" };

fn proseSize(value: Value, depth: usize) usize {
    if (depth > max_depth) return 0;
    switch (value) {
        .string => |s| return if ((std.mem.findScalar(u8, s, ' ') != null or !isAscii(s)) and !isCompiledMdx(s)) s.len else 0,
        .array => |items| {
            var sum: usize = 0;
            for (items.items) |item| sum += proseSize(item, depth + 1);
            return sum;
        },
        .object => |map| {
            var sum: usize = 0;
            for (nested_keys) |key| if (map.get(key)) |item| {
                sum += proseSize(item, depth + 1);
            };
            return sum;
        },
        else => return 0,
    }
}

/// Gatsby ships the `body` of an MDX page as the program that draws it.
fn isCompiledMdx(text: []const u8) bool {
    return std.mem.find(u8, text, "function _extends(") != null or std.mem.find(u8, text, "function MDXContent(") != null;
}

fn articleHtml(arena: Allocator, article: Article) Error!?[]const u8 {
    if (article.size == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "<main>");
    if (article.title.len > 0) {
        try out.appendSlice(arena, "<h1>");
        try appendText(arena, &out, article.title);
        try out.appendSlice(arena, "</h1>");
    }
    try appendBody(arena, &out, article.body, 0);
    try out.appendSlice(arena, "</main>");
    return out.items;
}

fn appendBody(arena: Allocator, out: *std.ArrayList(u8), value: Value, depth: usize) Error!void {
    if (depth > max_depth) return;
    switch (value) {
        .string => |s| {
            if (looksLikeHtml(s)) {
                try out.print(arena, "<div>{s}</div>", .{s});
                return;
            }
            var lines = std.mem.tokenizeAny(u8, s, "\r\n");
            while (lines.next()) |line| {
                try out.appendSlice(arena, "<p>");
                try appendText(arena, out, line);
                try out.appendSlice(arena, "</p>");
            }
        },
        .array => |items| {
            // Runs of `{"text": "..."}` are the styled pieces of one paragraph.
            var in_run = false;
            for (items.items) |item| {
                const piece = textLeaf(item);
                if (piece != null and !in_run) try out.appendSlice(arena, "<p>");
                if (piece == null and in_run) try out.appendSlice(arena, "</p>");
                in_run = piece != null;
                if (piece) |text| try appendText(arena, out, text) else try appendBody(arena, out, item, depth + 1);
            }
            if (in_run) try out.appendSlice(arena, "</p>");
        },
        .object => |map| {
            if (textLeaf(value)) |text| return appendBody(arena, out, .{ .string = text }, depth + 1);
            for (nested_keys) |key| if (map.get(key)) |item| try appendBody(arena, out, item, depth + 1);
        },
        else => {},
    }
}

fn textLeaf(value: Value) ?[]const u8 {
    if (value != .object) return null;
    for ([_][]const u8{ "content", "children" }) |key| {
        if (value.object.get(key)) |inner| if (inner == .array and inner.array.items.len > 0) return null;
    }
    const text = stringProp(value.object, "text") orelse stringProp(value.object, "value") orelse return null;
    return if (looksLikeHtml(text)) null else text;
}

fn looksLikeHtml(text: []const u8) bool {
    return std.mem.find(u8, text, "</") != null or std.mem.find(u8, text, "<p") != null or
        std.mem.find(u8, text, "<br") != null;
}

// ---------------------------------------------------------------------------
// Lists of articles

/// Collects the lists whose items carry a title and something about the item.
/// Menus and settings hold titles and links only, so they do not count.
const Lists = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,
    items: usize = 0,

    const min_items = 3;
    const max_items = 500;
    /// Lists beside the content. A page that shows nothing else is not restored.
    const beside = [_][]const u8{
        "related", "recommend", "similar", "popular", "trending", "sidebar", "nav",         "menu",
        "footer",  "header",    "crumb",   "banner",  "locale",   "i18n",    "translation",
    };
    const about_keys = [_][]const u8{ "summary", "excerpt", "description", "lead", "abstract" };
    const date_keys = [_][]const u8{ "publishAt", "publishedAt", "published_at", "datePublished", "createdAt", "created_at", "date" };
    const person_keys = [_][]const u8{ "user", "author", "creator" };
    const like_keys = [_][]const u8{ "likeCount", "likesCount", "likes_count" };

    fn walk(self: *Lists, value: Value, label: []const u8, depth: usize) Error!void {
        if (depth > max_depth or self.items >= max_items) return;
        switch (value) {
            .array => |array| {
                if (isList(array.items)) return self.list(array.items, label);
                for (array.items) |item| try self.walk(item, label, depth + 1);
            },
            .object => |map| {
                const own = plain(map, &.{ "labelName", "heading", "title", "name", "label" });
                each: for (map.keys(), map.values()) |key, item| {
                    for (beside) |name| if (std.ascii.findIgnoreCase(key, name) != null) continue :each;
                    try self.walk(item, if (own.len > 0) own else label, depth + 1);
                }
            },
            else => {},
        }
    }

    fn html(self: *Lists) Error!?[]const u8 {
        // A few short lines are no page.
        if (!hasWords(self.out.items, 400)) return null;
        return try std.mem.concat(self.arena, u8, &.{ "<main>", self.out.items, "</main>" });
    }

    fn isList(items: []const Value) bool {
        if (items.len < min_items) return false;
        var good: usize = 0;
        for (items) |item| {
            if (item != .object) return false;
            const map = item.object;
            const about = plain(map, &about_keys).len > 0;
            const known = about or map.contains("rank") or plain(map, &date_keys).len > 0 or personOf(map).len > 0;
            if (known and (about or itemTitle(map).len > 0)) good += 1;
        }
        return good >= min_items and good * 2 > items.len;
    }

    fn list(self: *Lists, items: []const Value, label: []const u8) Error!void {
        const arena = self.arena;
        const out = &self.out;
        if (label.len > 0) try element(arena, out, "h2", label);
        try out.appendSlice(arena, "<ul>");
        for (items) |item| {
            const map = item.object;
            const title = itemTitle(map);
            const about = plain(map, &about_keys);
            if (title.len == 0 and about.len == 0) continue;
            if (self.items == max_items) break;
            self.items += 1;
            try out.appendSlice(arena, "<li>");
            if (title.len > 0) try link(arena, out, try itemUrl(arena, map), title);
            const date = plain(map, &date_keys);
            const likes = for (like_keys) |key| {
                if (map.get(key)) |n| if (n == .integer) break try std.fmt.allocPrint(arena, "♥ {d}", .{n.integer});
            } else "";
            for ([_][]const u8{ about, personOf(map), date[0..@min(date.len, 10)], likes }) |part| {
                if (part.len == 0) continue;
                if (out.items[out.items.len - 1] != '>' or title.len > 0) try out.appendSlice(arena, " — ");
                try appendStripped(arena, out, part);
            }
            try out.appendSlice(arena, "</li>");
        }
        try out.appendSlice(arena, "</ul>");
    }

    fn itemTitle(map: std.json.ObjectMap) []const u8 {
        const own = plain(map, &.{ "headline", "title", "name" });
        if (own.len > 0) return own;
        // `gttName`, `postTitle`
        for (map.keys(), map.values()) |key, value| {
            if (!std.mem.endsWith(u8, key, "Name") and !std.mem.endsWith(u8, key, "Title")) continue;
            const text = plainText(value);
            if (text.len > 0) return text;
        }
        return "";
    }

    fn personOf(map: std.json.ObjectMap) []const u8 {
        for (person_keys) |key| switch (map.get(key) orelse continue) {
            .object => |person| {
                const name = plain(person, &.{ "nickname", "displayName", "name" });
                if (name.len > 0) return name;
            },
            .string => |name| return plainText(.{ .string = name }),
            else => {},
        };
        return "";
    }

    fn itemUrl(arena: Allocator, map: std.json.ObjectMap) Error![]const u8 {
        const given = plain(map, &.{ "url", "href", "link", "permalink", "path" });
        if (isAddress(given)) return given;
        // note.com sends the parts of the address only.
        if (map.contains("eyecatchUrl")) if (stringProp(map, "key")) |key| if (map.get("user")) |user| if (user == .object) {
            if (stringProp(user.object, "urlname")) |name| return std.fmt.allocPrint(arena, "https://note.com/{s}/n/{s}", .{ name, key });
        };
        return "";
    }

    fn plain(map: std.json.ObjectMap, keys: []const []const u8) []const u8 {
        for (keys) |key| {
            const text = plainText(map.get(key) orelse continue);
            if (text.len > 0) return text;
        }
        return "";
    }

    /// Flight marks references and special values with `$`; `$D` is a date.
    fn plainText(value: Value) []const u8 {
        if (value != .string) return "";
        const text = std.mem.trim(u8, value.string, " \t\r\n");
        if (std.mem.startsWith(u8, text, "$D")) return text[2..];
        return if (text.len > 1 and text[0] == '$') "" else text;
    }
};

fn isAddress(text: []const u8) bool {
    return std.mem.startsWith(u8, text, "/") or std.mem.startsWith(u8, text, "https://") or std.mem.startsWith(u8, text, "http://");
}

fn link(arena: Allocator, out: *std.ArrayList(u8), url: []const u8, text: []const u8) Error!void {
    if (isAddress(url)) {
        try out.appendSlice(arena, "<a href=\"");
        try appendEscaped(arena, out, url);
        try out.appendSlice(arena, "\">");
    }
    try appendStripped(arena, out, text);
    if (isAddress(url)) try out.appendSlice(arena, "</a>");
}

fn element(arena: Allocator, out: *std.ArrayList(u8), tag: []const u8, text: []const u8) Error!void {
    if (text.len == 0) return;
    try out.print(arena, "<{s}>", .{tag});
    try appendStripped(arena, out, text);
    try out.print(arena, "</{s}>", .{tag});
}

/// One line of text; markup in it becomes spaces.
fn appendStripped(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
    if (!looksLikeHtml(text)) return appendText(arena, out, text);
    var in_tag = false;
    for (text) |c| switch (c) {
        '<' => {
            in_tag = true;
            try out.append(arena, ' ');
        },
        '>' => if (in_tag) {
            in_tag = false;
        } else try out.append(arena, c),
        else => if (!in_tag) try out.append(arena, c),
    };
}

// ---------------------------------------------------------------------------
// JSON-LD without an article

const Schema = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,

    const Kind = enum { ProfilePage, FAQPage, QAPage, Product, ProductGroup, Recipe, JobPosting, ItemList };

    fn toHtml(arena: Allocator, root: Value) Error!?[]const u8 {
        var self: Schema = .{ .arena = arena };
        try self.walk(root, false, 0);
        // Lists often stand beside the thing that the page is about.
        if (self.out.items.len == 0) try self.walk(root, true, 0);
        if (!hasWords(self.out.items, 200)) return null;
        return try std.mem.concat(arena, u8, &.{ "<main>", self.out.items, "</main>" });
    }

    fn walk(self: *Schema, value: Value, lists: bool, depth: usize) Error!void {
        if (depth > max_depth) return;
        switch (value) {
            .array => |items| for (items.items) |item| try self.walk(item, lists, depth + 1),
            .object => |map| {
                if (kindOf(map)) |kind| if ((kind == .ItemList) == lists) return self.write(kind, map);
                for (map.keys(), map.values()) |key, item| {
                    if (std.ascii.findIgnoreCase(key, "related") != null or std.ascii.findIgnoreCase(key, "similar") != null) continue;
                    try self.walk(item, lists, depth + 1);
                }
            },
            else => {},
        }
    }

    fn kindOf(map: std.json.ObjectMap) ?Kind {
        switch (map.get("@type") orelse return null) {
            .string => |name| return named(name),
            .array => |names| for (names.items) |name| {
                if (name == .string) if (named(name.string)) |kind| return kind;
            },
            else => {},
        }
        return null;
    }

    fn named(name: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, if (std.mem.cutScalarLast(u8, name, '/')) |parts| parts[1] else name);
    }

    fn write(self: *Schema, kind: Kind, map: std.json.ObjectMap) Error!void {
        const arena = self.arena;
        const out = &self.out;
        switch (kind) {
            .ProfilePage => {
                const person = first(map.get("mainEntity") orelse return) orelse return;
                try element(arena, out, "h1", text(person, "name"));
                try element(arena, out, "p", text(person, "alternateName"));
                try self.body(person, "description");
                try self.counts(person, "interactionStatistic");
                try self.counts(person, "agentInteractionStatistic");
                for (many(map.get("hasPart") orelse person.get("hasPart") orelse .null)) |part| if (part == .object) {
                    const post = part.object;
                    const words = if (text(post, "text").len > 0) "text" else if (text(post, "articleBody").len > 0) "articleBody" else "description";
                    if (text(post, words).len == 0 and text(post, "headline").len == 0) continue;
                    try out.appendSlice(arena, "<article>");
                    try element(arena, out, "h2", text(post, "headline"));
                    try self.body(post, words);
                    const author = if (post.get("author")) |a| nameOf(a) else "";
                    const day = text(post, "datePublished");
                    if (author.len + day.len > 0) {
                        try out.appendSlice(arena, "<p>");
                        const label = try std.mem.concat(arena, u8, &.{ author, if (author.len > 0 and day.len > 0) " — " else "", day });
                        try link(arena, out, text(post, "url"), label);
                        try out.appendSlice(arena, "</p>");
                    }
                    try self.counts(post, "interactionStatistic");
                    try out.appendSlice(arena, "</article>");
                };
            },
            .FAQPage, .QAPage => {
                try element(arena, out, "h1", text(map, "name"));
                for (many(map.get("mainEntity") orelse return)) |entry| if (entry == .object) {
                    const question = entry.object;
                    try element(arena, out, "h2", text(question, "name"));
                    if (kind == .QAPage) try self.body(question, "text");
                    for ([_][]const u8{ "acceptedAnswer", "suggestedAnswer" }) |key| {
                        for (many(question.get(key) orelse continue)) |answer| if (answer == .object) try self.body(answer.object, "text");
                    }
                };
            },
            .Product, .ProductGroup => {
                try element(arena, out, "h1", text(map, "name"));
                try self.body(map, "description");
                try self.fact("Brand", if (map.get("brand")) |brand| nameOf(brand) else "");
                for ([_]struct { []const u8, []const u8 }{ .{ "SKU", "sku" }, .{ "Color", "color" }, .{ "Material", "material" } }) |pair| {
                    try self.fact(pair[0], text(map, pair[1]));
                }
                for (many(map.get("offers") orelse .null)) |offer| if (offer == .object) try self.price(offer.object);
                if (first(map.get("aggregateRating") orelse .null)) |rating| {
                    const score = try self.scalar(rating, "ratingValue");
                    const votes = try self.scalar(rating, if (rating.contains("reviewCount")) "reviewCount" else "ratingCount");
                    if (score.len > 0) try self.fact("Rating", try std.fmt.allocPrint(arena, "{s} ({s})", .{ score, votes }));
                }
                for (many(map.get("additionalProperty") orelse .null)) |property| if (property == .object) {
                    try self.fact(text(property.object, "name"), try self.scalar(property.object, "value"));
                };
                for (many(map.get("review") orelse .null)) |review| if (review == .object) {
                    try element(arena, out, "h2", text(review.object, "name"));
                    try self.body(review.object, "reviewBody");
                };
            },
            .Recipe => {
                try element(arena, out, "h1", text(map, "name"));
                try self.body(map, "description");
                try out.appendSlice(arena, "<ul>");
                for (many(map.get("recipeIngredient") orelse .null)) |line| if (line == .string) try element(arena, out, "li", line.string);
                try out.appendSlice(arena, "</ul>");
                try self.steps(map.get("recipeInstructions") orelse .null, 0);
            },
            .JobPosting => {
                try element(arena, out, "h1", text(map, "title"));
                try self.fact("Company", if (map.get("hiringOrganization")) |company| nameOf(company) else "");
                try self.fact("Posted", text(map, "datePosted"));
                try self.body(map, "description");
            },
            .ItemList => {
                const entries = many(map.get("itemListElement") orelse return);
                if (entries.len < Lists.min_items) return;
                try element(arena, out, "h1", text(map, "name"));
                try out.appendSlice(arena, "<ul>");
                for (entries) |entry| {
                    if (entry == .string) try element(arena, out, "li", entry.string);
                    if (entry != .object) continue;
                    const thing = first(entry.object.get("item") orelse entry) orelse entry.object;
                    const name = if (titleOf(thing, "").len > 0) titleOf(thing, "") else titleOf(entry.object, "");
                    if (name.len == 0) continue;
                    try out.appendSlice(arena, "<li>");
                    try link(arena, out, if (text(thing, "url").len > 0) text(thing, "url") else text(entry.object, "url"), name);
                    const about = text(thing, "description");
                    if (about.len > 0) {
                        try out.appendSlice(arena, " — ");
                        try appendStripped(arena, out, about);
                    }
                    try out.appendSlice(arena, "</li>");
                }
                try out.appendSlice(arena, "</ul>");
            },
        }
    }

    fn body(self: *Schema, map: std.json.ObjectMap, key: []const u8) Error!void {
        const words = text(map, key);
        if (words.len > 0) try appendBody(self.arena, &self.out, .{ .string = words }, 0);
    }

    fn fact(self: *Schema, label: []const u8, value: []const u8) Error!void {
        if (label.len == 0 or value.len == 0) return;
        try element(self.arena, &self.out, "p", try std.mem.concat(self.arena, u8, &.{ label, ": ", value }));
    }

    fn price(self: *Schema, offer: std.json.ObjectMap) Error!void {
        const low = try self.scalar(offer, if (offer.contains("price")) "price" else "lowPrice");
        if (low.len == 0) return;
        const high = try self.scalar(offer, "highPrice");
        const stock = text(offer, "availability");
        try self.fact("Price", try std.mem.concat(self.arena, u8, &.{
            low,
            if (high.len > 0) "–" else "",
            high,
            " ",
            text(offer, "priceCurrency"),
            if (stock.len > 0) " " else "",
            if (std.mem.cutScalarLast(u8, stock, '/')) |parts| parts[1] else stock,
        }));
    }

    /// `https://schema.org/LikeAction` with its count becomes `Like: 12`.
    fn counts(self: *Schema, map: std.json.ObjectMap, key: []const u8) Error!void {
        for (many(map.get(key) orelse return)) |counter| if (counter == .object) {
            const action = switch (counter.object.get("interactionType") orelse continue) {
                .string => |name| name,
                .object => |inner| text(inner, "@type"),
                else => continue,
            };
            const name = if (std.mem.cutScalarLast(u8, action, '/')) |parts| parts[1] else action;
            // The profile's own actions: whom it follows and how much it wrote.
            const own = std.mem.startsWith(u8, key, "agent");
            const label = if (own and std.mem.eql(u8, name, "FollowAction")) "Following" else if (own and std.mem.eql(u8, name, "WriteAction"))
                "Posts"
            else if (std.mem.eql(u8, name, "FollowAction")) "Followers" else std.mem.cutSuffix(u8, name, "Action") orelse name;
            try self.fact(label, try self.scalar(counter.object, "userInteractionCount"));
        };
    }

    fn steps(self: *Schema, value: Value, depth: usize) Error!void {
        if (depth > max_depth) return;
        switch (value) {
            .string => try appendBody(self.arena, &self.out, value, 0),
            .array => |items| for (items.items) |item| try self.steps(item, depth + 1),
            .object => |map| if (map.get("itemListElement")) |inner| {
                try element(self.arena, &self.out, "h2", text(map, "name"));
                try self.steps(inner, depth + 1);
            } else try self.body(map, if (map.contains("text")) "text" else "name"),
            else => {},
        }
    }

    fn scalar(self: *Schema, map: std.json.ObjectMap, key: []const u8) Error![]const u8 {
        return switch (map.get(key) orelse return "") {
            .string => |s| s,
            .number_string => |s| s,
            .integer => |n| std.fmt.allocPrint(self.arena, "{d}", .{n}),
            .float => |n| std.fmt.allocPrint(self.arena, "{d}", .{n}),
            else => "",
        };
    }

    fn text(map: std.json.ObjectMap, key: []const u8) []const u8 {
        return stringProp(map, key) orelse "";
    }

    fn nameOf(value: Value) []const u8 {
        if (value == .string) return value.string;
        return text(first(value) orelse return "", "name");
    }

    /// JSON-LD writes one value without its array.
    fn many(value: Value) []const Value {
        return switch (value) {
            .array => |items| items.items,
            .object => &.{value},
            else => &.{},
        };
    }

    fn first(value: Value) ?std.json.ObjectMap {
        const values = switch (value) {
            .object => |map| return map,
            .array => |items| items.items,
            else => return null,
        };
        return if (values.len > 0 and values[0] == .object) values[0].object else null;
    }
};

// ---------------------------------------------------------------------------
// State in inline scripts

const max_script = 4 * 1024 * 1024;

/// Global variables that hold the state of a page.
const state_names = [_][]const u8{
    "__remixContext", "__NUXT__", "__INITIAL_STATE__", "__PRELOADED_STATE__", "__APOLLO_STATE__", "__INITIAL_DATA__",
};

/// The article or the lists that a framework left in the scripts of `html`:
/// `__NUXT_DATA__`, SvelteKit, Remix, React Router, Apollo and Redux. If none of
/// them did, whatever other JSON scripts hold. Null when there is none. For pages
/// whose markup shows little.
pub fn stateToHtml(arena: Allocator, html: []const u8) Error!?[]const u8 {
    var best: ?[]const u8 = null;
    var other: ?[]const u8 = null;
    var stream: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (std.ascii.findIgnoreCasePos(html, at, "<script")) |start| {
        const open = std.mem.findScalarPos(u8, html, start, '>') orelse break;
        const end = std.ascii.findIgnoreCasePos(html, open, "</script") orelse break;
        at = end;
        const attributes = html[start..open];
        const script = html[open + 1 .. end];
        if (script.len == 0 or script.len > max_script) continue;

        if (std.mem.find(u8, attributes, "__NUXT_DATA__") != null) {
            if (try parseJson(arena, script)) |table| try keepLonger(arena, &best, try Table.read(arena, table));
        } else if (std.mem.find(u8, attributes, "data-sveltekit-fetched") != null) {
            const answer = try parseJson(arena, script) orelse continue;
            if (answer != .object) continue;
            const body = stringProp(answer.object, "body") orelse continue;
            // The body of the answer is mostly JSON inside the JSON.
            const value = try parseJson(arena, body) orelse continue;
            if (value == .object or value == .array) try keepLonger(arena, &best, value);
        } else if (isPlainState(attributes)) {
            if (try parseJson(arena, script)) |value| if (value == .object or value == .array) {
                const candidate = try valueToHtml(arena, value) orelse continue;
                if (!isTemplate(candidate) and (other == null or candidate.len > other.?.len)) other = candidate;
            };
        } else if (std.mem.find(u8, attributes, "application/ld+json") == null) {
            for (state_names) |name| if (try assigned(arena, script, name)) |value| try keepLonger(arena, &best, value);
            if (std.mem.find(u8, script, "__sveltekit") != null) if (try svelteData(arena, script)) |value| try keepLonger(arena, &best, value);
            try appendTurboStream(arena, &stream, script);
        }
    }
    // Later lines answer promises that the first one left open.
    const line = std.mem.sliceTo(stream.items, '\n');
    if (line.len > 0) if (try parseJson(arena, line)) |table| try keepLonger(arena, &best, try Table.read(arena, table));
    return best orelse other;
}

/// Whether a script holds JSON of no framework that is read elsewhere, such as Angular's
/// `ng-state` or the product of a shop. Settings and dialogs have long texts too, but not the
/// text of the page.
fn isPlainState(attributes: []const u8) bool {
    const kind = attribute(attributes, "type") orelse return false;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, std.mem.sliceTo(kind, ';'), " "), "application/json")) return false;
    if (std.mem.find(u8, attributes, "__NEXT_DATA__") != null) return false;
    for ([_][]const u8{ "consent", "cookie", "i18n", "locale", "translation", "message", "setting", "config" }) |word| {
        if (std.ascii.findIgnoreCase(attributes, word) != null) return false;
    }
    return true;
}

/// Whether a template has not been filled in: `{{ name }}`, `<%= name %>`.
fn isTemplate(html: []const u8) bool {
    for ([_][2][]const u8{ .{ "{{", "}}" }, .{ "<%", "%>" }, .{ "&lt;%", "%&gt;" }, .{ "&lt;%", "%>" } }) |marks| {
        const open = std.mem.find(u8, html, marks[0]) orelse continue;
        if (std.mem.findPos(u8, html, open, marks[1]) != null) return true;
    }
    return false;
}

fn keepLonger(arena: Allocator, best: *?[]const u8, value: Value) Error!void {
    const html = try valueToHtml(arena, value) orelse return;
    if (best.* == null or html.len > best.*.?.len) best.* = html;
}

/// The value in `name = ...`, `window["name"] = ...`.
fn assigned(arena: Allocator, script: []const u8, name: []const u8) Error!?Value {
    var rest = script;
    while (std.mem.cut(u8, rest, name)) |parts| {
        rest = parts[1];
        const after = std.mem.trimStart(u8, rest, "\"'] \t\r\n");
        if (after.len < 2 or after[0] != '=' or after[1] == '=') continue;
        return Literal.parse(arena, after[1..]);
    }
    return null;
}

/// `data: [...]` in the call that starts a SvelteKit page.
fn svelteData(arena: Allocator, script: []const u8) Error!?Value {
    const start = (std.mem.cut(u8, script, ".start(") orelse return null)[1];
    const data = (std.mem.cut(u8, start, "data:") orelse return null)[1];
    return Literal.parse(arena, data);
}

/// React Router and Remix with single fetch: `streamController.enqueue("...")`.
fn appendTurboStream(arena: Allocator, stream: *std.ArrayList(u8), script: []const u8) Error!void {
    var rest = script;
    while (std.mem.cut(u8, rest, "streamController.enqueue(\"")) |parts| rest = try unescape(arena, stream, parts[1]);
}

/// The flat arrays of devalue (Nuxt) and turbo-stream (React Router). Every
/// number inside an entry is the index of another entry. The result is a tree:
/// entries that refer back to themselves end, and `max_values` bounds the rest.
const Table = struct {
    arena: Allocator,
    entries: []const Value,
    /// Entries that are being read, to stop at cycles.
    open: []bool,
    left: usize = max_values,

    const max_values = 200_000;
    const max_nesting = 64;

    fn read(arena: Allocator, table: Value) Error!Value {
        if (table != .array or table.array.items.len == 0) return .null;
        const entries = table.array.items;
        const open = try arena.alloc(bool, entries.len);
        @memset(open, false);
        var self: Table = .{ .arena = arena, .entries = entries, .open = open };
        return self.entry(.{ .integer = 0 }, 0);
    }

    fn entry(self: *Table, reference: Value, depth: usize) Error!Value {
        // Negative numbers stand for undefined, NaN and the like.
        const index = switch (reference) {
            .integer => |n| std.math.cast(usize, n) orelse return .null,
            else => return .null,
        };
        if (index >= self.entries.len or self.open[index] or depth > max_nesting or self.left == 0) return .null;
        self.left -= 1;
        self.open[index] = true;
        defer self.open[index] = false;
        switch (self.entries[index]) {
            .object => |map| {
                var out: std.json.ObjectMap = .empty;
                for (map.keys(), map.values()) |key, value| {
                    try out.put(self.arena, self.keyOf(key), try self.entry(value, depth + 1));
                }
                return .{ .object = out };
            },
            .array => |array| {
                const items = array.items;
                if (items.len > 0 and items[0] == .string) return self.tagged(items[0].string, items[1..], depth);
                var out: std.json.Array = .init(self.arena);
                for (items) |item| try out.append(try self.entry(item, depth + 1));
                return .{ .array = out };
            },
            else => |value| return value,
        }
    }

    /// turbo-stream writes keys as references too: `_12`.
    fn keyOf(self: *const Table, key: []const u8) []const u8 {
        if (key.len < 2 or key[0] != '_') return key;
        const index = std.fmt.parseInt(usize, key[1..], 10) catch return key;
        if (index >= self.entries.len or self.entries[index] != .string) return key;
        return self.entries[index].string;
    }

    fn tagged(self: *Table, tag: []const u8, rest: []const Value, depth: usize) Error!Value {
        if (rest.len == 0) return .null;
        if (std.mem.eql(u8, tag, "Set")) {
            var out: std.json.Array = .init(self.arena);
            for (rest) |item| try out.append(try self.entry(item, depth + 1));
            return .{ .array = out };
        }
        if (std.mem.eql(u8, tag, "Map") or std.mem.eql(u8, tag, "null")) {
            var out: std.json.ObjectMap = .empty;
            var i: usize = 0;
            while (i + 1 < rest.len) : (i += 2) {
                const key = if (rest[i] == .string) rest[i] else try self.entry(rest[i], depth + 1);
                if (key == .string) try out.put(self.arena, key.string, try self.entry(rest[i + 1], depth + 1));
            }
            return .{ .object = out };
        }
        // `["Date", "2026-..."]` holds its value, `["Reactive", 5]` refers to it.
        return if (rest[0] == .string) rest[0] else self.entry(rest[0], depth + 1);
    }
};

/// JavaScript object literals, as serializers write them: JSON with bare keys,
/// `undefined`, `new Date(...)`, `JSON.parse("...")`, and the function call that
/// names repeated values, `(function(a,b){return {...}}(1,"x"))`. Whatever else
/// it meets becomes null, and nothing is ever run.
const Literal = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,
    names: std.array_hash_map.String(Value) = .empty,

    const max_nesting = 128;
    const Fault = Error || error{Unreadable};

    fn parse(arena: Allocator, text: []const u8) Error!?Value {
        var self: Literal = .{ .arena = arena, .text = text };
        const found = self.value(0) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unreadable => return null,
        };
        return if (found == .object or found == .array) found else null;
    }

    fn peek(self: *Literal) u8 {
        while (self.at < self.text.len and std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
        return if (self.at < self.text.len) self.text[self.at] else 0;
    }

    fn take(self: *Literal, c: u8) bool {
        if (self.peek() != c) return false;
        self.at += 1;
        return true;
    }

    fn expect(self: *Literal, c: u8) Fault!void {
        if (!self.take(c)) return error.Unreadable;
    }

    fn value(self: *Literal, depth: usize) Fault!Value {
        if (depth > max_nesting) return error.Unreadable;
        switch (self.peek()) {
            '{' => return self.object(depth),
            '[' => {
                self.at += 1;
                return .{ .array = try self.list(']', depth) };
            },
            '"', '\'', '`' => return .{ .string = try self.string() },
            '-', '+', '.', '0'...'9' => return self.number(),
            '!' => { // `!0` is true
                self.at += 1;
                const inner = try self.value(depth + 1);
                return .{ .bool = inner == .integer and inner.integer == 0 };
            },
            '(' => {
                self.at += 1;
                const inner = if (std.mem.startsWith(u8, self.text[self.at..], "function(")) try self.function(depth) else try self.value(depth + 1);
                try self.expect(')');
                return inner;
            },
            else => return self.word(depth),
        }
    }

    fn object(self: *Literal, depth: usize) Fault!Value {
        try self.expect('{');
        var map: std.json.ObjectMap = .empty;
        while (!self.take('}')) {
            const key = switch (self.peek()) {
                '"', '\'' => try self.string(),
                else => try self.name(),
            };
            try self.expect(':');
            try map.put(self.arena, key, try self.value(depth + 1));
            if (!self.take(',') and self.peek() != '}') return error.Unreadable;
        }
        return .{ .object = map };
    }

    /// The values up to `end`, whose opening bracket is already read.
    fn list(self: *Literal, end: u8, depth: usize) Fault!std.json.Array {
        var items: std.json.Array = .init(self.arena);
        while (!self.take(end)) {
            // Holes are written as nothing between two commas.
            if (self.take(',')) {
                try items.append(.null);
                continue;
            }
            try items.append(try self.value(depth + 1));
            if (!self.take(',') and self.peek() != end) return error.Unreadable;
        }
        return items;
    }

    fn string(self: *Literal) Fault![]const u8 {
        const quote = self.peek();
        const start = self.at + 1;
        var end = start;
        while (end < self.text.len and self.text[end] != quote) end += if (self.text[end] == '\\') 2 else 1;
        if (end >= self.text.len) return error.Unreadable;
        self.at = end + 1;
        const raw = self.text[start..end];
        if (std.mem.findScalar(u8, raw, '\\') == null) return raw;
        // `unescape` ends at a double quote, which other quotes leave bare.
        var escaped: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < raw.len) : (i += 1) {
            if (raw[i] == '"') try escaped.append(self.arena, '\\');
            try escaped.append(self.arena, raw[i]);
            if (raw[i] == '\\' and i + 1 < raw.len) {
                i += 1;
                try escaped.append(self.arena, raw[i]);
            }
        }
        var out: std.ArrayList(u8) = .empty;
        _ = try unescape(self.arena, &out, escaped.items);
        return out.items;
    }

    fn name(self: *Literal) Fault![]const u8 {
        _ = self.peek();
        const start = self.at;
        while (self.at < self.text.len) : (self.at += 1) {
            const c = self.text[self.at];
            if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$' and c != '.' and c < 0x80) break;
        }
        return if (self.at > start) self.text[start..self.at] else error.Unreadable;
    }

    fn number(self: *Literal) Fault!Value {
        const start = self.at;
        while (self.at < self.text.len) : (self.at += 1) switch (self.text[self.at]) {
            '0'...'9', '.', 'e', 'E', '+', '-' => {},
            else => break,
        };
        const digits = self.text[start..self.at];
        if (std.fmt.parseInt(i64, digits, 10)) |n| return .{ .integer = n } else |_| {}
        return .{ .float = std.fmt.parseFloat(f64, digits) catch return if (digits.len == 1) self.negated() else error.Unreadable };
    }

    /// `-Infinity`
    fn negated(self: *Literal) Fault!Value {
        _ = try self.name();
        return .null;
    }

    fn word(self: *Literal, depth: usize) Fault!Value {
        const text = try self.name();
        if (std.mem.eql(u8, text, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
        if (std.mem.eql(u8, text, "void")) {
            _ = try self.value(depth + 1);
            return .null;
        }
        if (std.mem.eql(u8, text, "new")) {
            _ = try self.name();
            return if (self.take('(')) firstOf(try self.list(')', depth)) else .null;
        }
        if (self.take('(')) {
            const inner = firstOf(try self.list(')', depth));
            if (inner != .string) return .null;
            if (std.mem.eql(u8, text, "JSON.parse")) return try parseJson(self.arena, inner.string) orelse error.Unreadable;
            if (std.mem.eql(u8, text, "decodeURIComponent")) return .{ .string = std.Uri.percentDecodeInPlace(try self.arena.dupe(u8, inner.string)) };
            return .null;
        }
        return self.names.get(text) orelse .null;
    }

    fn firstOf(items: std.json.Array) Value {
        return if (items.items.len > 0) items.items[0] else .null;
    }

    /// `function(a,b){...return X}(1,2)`. The arguments come last, so they are
    /// read first.
    fn function(self: *Literal, depth: usize) Fault!Value {
        self.at += "function(".len;
        var parameters: std.ArrayList([]const u8) = .empty;
        while (!self.take(')')) {
            try parameters.append(self.arena, try self.name());
            _ = self.take(',');
        }
        if (self.peek() != '{') return error.Unreadable;
        const body = self.at + 1;
        try self.skipBlock();
        const outer = self.at;
        _ = self.take(')');
        try self.expect('(');
        const arguments = try self.list(')', depth);
        // The caller expects one more `)`, which `(function(){...})(...)` has spent.
        const wrapped = std.mem.startsWith(u8, self.text[outer..], ")");
        const after = self.at;
        for (parameters.items, 0..) |parameter, i| {
            try self.names.put(self.arena, parameter, if (i < arguments.items.len) arguments.items[i] else .null);
        }
        self.at = body;
        while (!std.mem.startsWith(u8, self.text[self.at..], "return")) switch (self.peek()) {
            0, '}' => return error.Unreadable,
            '{', '[', '(' => try self.skipBlock(),
            '"', '\'', '`' => _ = try self.string(),
            else => if (!std.mem.startsWith(u8, self.text[self.at..], "return")) {
                self.at += 1;
            },
        };
        self.at += "return".len;
        const result = try self.value(depth + 1);
        self.at = if (wrapped) after - 1 else after;
        return result;
    }

    /// Skips from an opening bracket to behind the one that closes it.
    fn skipBlock(self: *Literal) Fault!void {
        var nesting: usize = 0;
        while (true) switch (self.peek()) {
            0 => return error.Unreadable,
            '"', '\'', '`' => _ = try self.string(),
            '{', '[', '(' => {
                nesting += 1;
                self.at += 1;
            },
            '}', ']', ')' => {
                nesting -= 1;
                self.at += 1;
                if (nesting == 0) return;
            },
            else => self.at += 1,
        };
    }
};

// ---------------------------------------------------------------------------
// Data endpoints

/// An address that serves the content of a page as data. One GET without the
/// user's cookies or headers, then `endpointToHtml`.
pub const DataEndpoint = struct {
    kind: Kind,
    /// Absolute and on the origin of the page.
    url: []u8,

    pub const Kind = enum {
        sveltekit,
        nuxt,
        next_app,
        gatsby,
        wordpress,
        /// Atom or RSS. Last, because a feed may hold fewer entries than the page.
        feed,

        /// `Name: Value` lines without which the server answers with the page itself.
        pub fn headers(kind: Kind) []const []const u8 {
            return if (kind == .next_app) &.{"RSC: 1"} else &.{};
        }

        pub fn accept(kind: Kind) []const u8 {
            return switch (kind) {
                .next_app => "text/x-component",
                .feed => "application/atom+xml, application/rss+xml, application/xml;q=0.9, text/xml;q=0.9",
                else => "application/json",
            };
        }
    };
};

/// The data endpoints that the tags and scripts of `html` point to, the best one first. Prose that
/// mentions a framework does not count. `base_url` is the final address of the page. Release the
/// result with `freeDataEndpoints`.
pub fn discoverDataEndpoints(gpa: Allocator, html: []const u8, base_url: []const u8) Error![]DataEndpoint {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const page = try Address.ofPage(arena, base_url) orelse return &.{};

    var is_next = false;
    var is_svelte = false;
    var is_nuxt = false;
    var is_gatsby = false;
    var nuxt: ?Address = null;
    var gatsby: ?Address = null;
    var post: ?Address = null;
    var wordpress: ?Address = null;
    var feed: ?Address = null;

    var tags: Tags = .{ .html = html };
    while (tags.next()) |tag| {
        if (std.mem.find(u8, tag.attributes, "data-sveltekit-") != null) is_svelte = true;
        const id = attribute(tag.attributes, "id") orelse "";
        if (std.mem.eql(u8, id, "___gatsby")) is_gatsby = true;
        if (tag.is("script")) {
            if (std.mem.find(u8, tag.content, "__next_f.push(") != null) is_next = true;
            if (std.mem.find(u8, tag.content, "__sveltekit_") != null) is_svelte = true;
            if (std.mem.eql(u8, id, "__NUXT_DATA__")) {
                is_nuxt = true;
                if (attribute(tag.attributes, "data-src")) |src| nuxt = try page.resolve(arena, src) orelse nuxt;
            }
        } else if (tag.is("link")) {
            const href = attribute(tag.attributes, "href") orelse continue;
            const rel = attribute(tag.attributes, "rel") orelse continue;
            const target = try page.resolve(arena, href) orelse continue;
            if (std.mem.eql(u8, rel, "https://api.w.org/")) {
                wordpress = target;
            } else if (hasToken(rel, "alternate")) {
                const media_type = std.mem.trim(u8, std.mem.sliceTo(attribute(tag.attributes, "type") orelse "", ';'), " \t\r\n");
                if (std.ascii.eqlIgnoreCase(media_type, "application/json")) {
                    if (std.mem.find(u8, href, "/wp/v2/") != null) post = target;
                } else if (std.ascii.eqlIgnoreCase(media_type, "application/atom+xml") or std.ascii.eqlIgnoreCase(media_type, "application/rss+xml")) {
                    if (feed == null and try page.isListedBy(arena, target)) feed = target;
                }
            } else if (std.ascii.eqlIgnoreCase(rel, "preload")) {
                if (std.mem.endsWith(u8, target.path, "/_payload.json")) nuxt = target;
                if (std.mem.endsWith(u8, target.path, "/page-data.json")) gatsby = target;
            }
        }
    }

    const directory = std.mem.trimEnd(u8, page.path, "/");
    var found: std.ArrayList(DataEndpoint) = .empty;
    errdefer {
        for (found.items) |endpoint| gpa.free(endpoint.url);
        found.deinit(gpa);
    }
    for (std.enums.values(DataEndpoint.Kind)) |kind| {
        const address: Address = switch (kind) {
            // The same rule as `add_data_suffix` in SvelteKit.
            .sveltekit => if (!is_svelte) continue else page.with(
                try std.mem.concat(arena, u8, &.{ directory, if (std.mem.endsWith(u8, directory, ".html")) "" else "/", "__data.json" }),
                page.query,
            ),
            .nuxt => nuxt orelse if (!is_nuxt) continue else page.with(try std.mem.concat(arena, u8, &.{ directory, "/_payload.json" }), ""),
            .next_app => if (!is_next) continue else page.with(page.path, try joinQuery(arena, page.query, "_rsc=1")),
            .gatsby => gatsby orelse if (!is_gatsby) continue else page.with(
                try std.mem.concat(arena, u8, &.{ "/page-data", if (directory.len == 0) "/index" else directory, "/page-data.json" }),
                "",
            ),
            .wordpress => if (post) |single|
                single.with(single.path, try joinQuery(arena, single.query, post_fields))
            else if (wordpress) |root|
                try wordpressPosts(arena, root, directory) orelse continue
            else
                continue,
            .feed => feed orelse continue,
        };
        const url = try address.write(gpa);
        found.append(gpa, .{ .kind = kind, .url = url }) catch |err| {
            gpa.free(url);
            return err;
        };
    }
    return found.toOwnedSlice(gpa);
}

pub fn freeDataEndpoints(gpa: Allocator, endpoints: []DataEndpoint) void {
    for (endpoints) |endpoint| gpa.free(endpoint.url);
    gpa.free(endpoints);
}

/// The content in the answer of a data endpoint, or null when it holds none. The answer may be an
/// error or belong to another page, so compare the result with the page before using it.
pub fn endpointToHtml(arena: Allocator, kind: DataEndpoint.Kind, body: []const u8) Error!?[]const u8 {
    if (body.len > max_script) return null;
    if (kind == .feed) return Feed.toHtml(arena, body);
    if (std.mem.startsWith(u8, std.mem.trimStart(u8, body, " \t\r\n"), "<")) return null;
    var best: ?[]const u8 = null;
    switch (kind) {
        .feed => unreachable,
        .next_app => return flightToHtml(arena, body),
        .nuxt => if (try parseJson(arena, body)) |table| try keepLonger(arena, &best, try Table.read(arena, table)),
        .sveltekit => {
            // One answer in the first line, and one for each promise in the lines after it.
            var lines = std.mem.tokenizeScalar(u8, body, '\n');
            while (lines.next()) |line| {
                const answer = try parseJson(arena, line) orelse continue;
                if (answer != .object) continue;
                if (answer.object.get("data")) |data| try keepLonger(arena, &best, try Table.read(arena, data));
                const nodes = answer.object.get("nodes") orelse continue;
                if (nodes != .array) continue;
                for (nodes.array.items) |node| if (node == .object) {
                    if (node.object.get("data")) |data| try keepLonger(arena, &best, try Table.read(arena, data));
                };
            }
        },
        .gatsby => {
            const answer = try parseJson(arena, body) orelse return null;
            if (answer == .object) try keepLonger(arena, &best, answer.object.get("result") orelse return null);
        },
        .wordpress => return postsToHtml(arena, try parseJson(arena, body) orelse return null),
    }
    return best;
}

const post_fields = "_fields=title,content,link,date";

/// The post whose address ends in the last part of the path, or the latest posts for a front page.
fn wordpressPosts(arena: Allocator, root: Address, directory: []const u8) Error!?Address {
    const slug = if (std.mem.cutScalarLast(u8, directory, '/')) |parts| parts[1] else "";
    // Years and page numbers.
    if (slug.len > 0 and for (slug) |c| (if (!std.ascii.isDigit(c)) break false) else true) return null;
    const wanted = if (slug.len == 0)
        "per_page=20&_fields=title,excerpt,link,date"
    else
        try std.mem.concat(arena, u8, &.{ "slug=", slug, "&", post_fields });
    // Without permalinks the root is `/index.php?rest_route=/`.
    if (root.query.len > 0) return root.with(root.path, try std.mem.concat(arena, u8, &.{ root.query, "wp/v2/posts&", wanted }));
    return root.with(try std.mem.concat(arena, u8, &.{ std.mem.trimEnd(u8, root.path, "/"), "/wp/v2/posts" }), wanted);
}

/// Posts of the WordPress REST API, whose fields are already HTML.
fn postsToHtml(arena: Allocator, answer: Value) Error!?[]const u8 {
    const posts = switch (answer) {
        .array => |items| items.items,
        .object => &.{answer},
        else => return null,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "<main>");
    for (posts) |post| {
        if (post != .object) continue;
        const title = rendered(post.object, "title");
        const content = rendered(post.object, if (posts.len == 1) "content" else "excerpt");
        if (title.len == 0 and content.len == 0) continue;
        if (posts.len == 1) {
            try out.print(arena, "<h1>{s}</h1>{s}", .{ title, content });
            continue;
        }
        try out.appendSlice(arena, "<article><h2><a href=\"");
        try appendEscaped(arena, &out, stringProp(post.object, "link") orelse "");
        try out.print(arena, "\">{s}</a></h2>{s}</article>", .{ title, content });
    }
    try out.appendSlice(arena, "</main>");
    return if (hasWords(out.items, 1)) out.items else null;
}

/// Empty for a post behind a password.
fn rendered(post: std.json.ObjectMap, field: []const u8) []const u8 {
    const value = post.get(field) orelse return "";
    if (value != .object) return "";
    if (value.object.get("protected")) |protected| if (protected == .bool and protected.bool) return "";
    return stringProp(value.object, "rendered") orelse "";
}

fn joinQuery(arena: Allocator, query: []const u8, more: []const u8) Error![]const u8 {
    return if (query.len == 0) more else std.mem.concat(arena, u8, &.{ query, "&", more });
}

// ---------------------------------------------------------------------------
// Atom and RSS

/// The elements of an XML document in order. Declared entities are refused, so a small document
/// cannot grow into a large one.
const Xml = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,
    open: std.ArrayList([]const u8) = .empty,
    /// The last tag was `<name/>`, so its end comes next.
    is_empty: bool = false,

    const Fault = Error || error{Malformed};
    const Start = struct { name: []const u8, attributes: []const u8 };
    const Event = union(enum) { start: Start, end, text: []const u8, cdata: []const u8, other };
    const Content = struct {
        /// Without the tags of nested elements.
        text: []const u8,
        /// As it stands in the document.
        markup: []const u8,
        is_nested: bool,
    };

    /// The end of the text before the root is closed is `Malformed`, because the document was cut off.
    fn next(self: *Xml) Fault!Event {
        if (self.is_empty) {
            self.is_empty = false;
            _ = self.open.pop();
            return .end;
        }
        const rest = self.text[self.at..];
        if (rest.len == 0) return error.Malformed;
        if (rest[0] != '<') {
            const end = std.mem.findScalar(u8, rest, '<') orelse rest.len;
            self.at += end;
            return .{ .text = rest[0..end] };
        }
        if (std.mem.startsWith(u8, rest, "<![CDATA[")) return .{ .cdata = try self.pass("<![CDATA[", "]]>") };
        if (std.mem.startsWith(u8, rest, "</")) {
            const name = std.mem.trimEnd(u8, try self.pass("</", ">"), " \t\r\n");
            if (!std.mem.eql(u8, name, self.open.pop() orelse return error.Malformed)) return error.Malformed;
            return .end;
        }
        if (std.mem.startsWith(u8, rest, "<!--")) {
            _ = try self.pass("<!--", "-->");
            return .other;
        }
        if (std.mem.startsWith(u8, rest, "<?")) {
            _ = try self.pass("<?", "?>");
            return .other;
        }
        if (std.mem.startsWith(u8, rest, "<!")) {
            if (std.mem.findScalar(u8, try self.pass("<!", ">"), '[') != null) return error.Malformed;
            return .other;
        }
        const name_end = std.mem.findAnyPos(u8, rest, 1, " \t\r\n/>") orelse return error.Malformed;
        const end = Tags.tagEnd(rest, name_end) orelse return error.Malformed;
        if (name_end == 1 or self.open.items.len == max_depth) return error.Malformed;
        self.at += end + 1;
        self.is_empty = rest[end - 1] == '/';
        const start: Start = .{ .name = rest[1..name_end], .attributes = rest[name_end..end] };
        try self.open.append(self.arena, start.name);
        return .{ .start = start };
    }

    /// What stands between two marks, the first of which is next.
    fn pass(self: *Xml, before: []const u8, after: []const u8) Fault![]const u8 {
        const from = self.at + before.len;
        const to = std.mem.findPos(u8, self.text, from, after) orelse return error.Malformed;
        self.at = to + after.len;
        return self.text[from..to];
    }

    /// The next element inside the current one, or null at its end. Read each one to its end with
    /// `child`, `content` or `skip`.
    fn child(self: *Xml) Fault!?Start {
        while (true) switch (try self.next()) {
            .start => |start| return start,
            .end => return null,
            else => {},
        };
    }

    fn content(self: *Xml) Fault!Content {
        const depth = self.open.items.len;
        const from = self.at;
        var to = from;
        var out: std.ArrayList(u8) = .empty;
        var is_nested = false;
        while (self.open.items.len >= depth) {
            to = self.at;
            switch (try self.next()) {
                .start => is_nested = true,
                .text => |raw| try appendDecoded(self.arena, &out, raw),
                .cdata => |raw| try out.appendSlice(self.arena, raw),
                .end, .other => {},
            }
        }
        return .{ .text = std.mem.trim(u8, out.items, " \t\r\n"), .markup = self.text[from..to], .is_nested = is_nested };
    }

    fn skip(self: *Xml) Fault!void {
        const depth = self.open.items.len;
        while (self.open.items.len >= depth) _ = try self.next();
    }

    /// Leaves references that XML does not know, such as `&nbsp;`, for the HTML parser.
    fn appendDecoded(arena: Allocator, out: *std.ArrayList(u8), raw: []const u8) Error!void {
        var rest = raw;
        while (std.mem.findScalar(u8, rest, '&')) |i| {
            try out.appendSlice(arena, rest[0..i]);
            rest = rest[i..];
            const end = std.mem.findScalar(u8, rest[0..@min(rest.len, 12)], ';') orelse 0;
            const char = if (end > 0) character(rest[1..end]) else null;
            var utf8: [4]u8 = undefined;
            const text = if (char) |c| utf8[0 .. std.unicode.utf8Encode(c, &utf8) catch unreachable] else "&";
            try out.appendSlice(arena, text);
            rest = rest[if (char != null) end + 1 else 1..];
        }
        try out.appendSlice(arena, rest);
    }

    fn character(name: []const u8) ?u21 {
        if (std.mem.cutPrefix(u8, name, "#")) |number| {
            const is_hex = std.mem.startsWith(u8, number, "x");
            const char = std.fmt.parseInt(u32, if (is_hex) number[1..] else number, if (is_hex) 16 else 10) catch return null;
            return switch (char) {
                '\t', '\n', '\r', 0x20...0xd7ff, 0xe000...0x10ffff => @intCast(char),
                else => std.unicode.replacement_character,
            };
        }
        for ([_]struct { []const u8, u21 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' } }) |known| {
            if (std.mem.eql(u8, name, known[0])) return known[1];
        }
        return null;
    }
};

/// Atom, RSS 2.0 and RSS 1.0.
const Feed = struct {
    arena: Allocator,
    xml: Xml,
    is_atom: bool = false,
    title: Text = .{},
    entries: std.ArrayList(Entry) = .empty,

    const Text = struct {
        value: []const u8 = "",
        kind: enum {
            plain,
            /// RSS does not say whether a text is HTML.
            unknown,
            html,
        } = .plain,
    };

    const Entry = struct {
        title: Text = .{},
        link: []const u8 = "",
        date: []const u8 = "",
        author: []const u8 = "",
        summary: Text = .{},
        content: Text = .{},
    };

    const Field = enum {
        title,
        link,
        guid,
        published,
        pubDate,
        @"dc:date",
        updated,
        author,
        @"dc:creator",
        summary,
        description,
        content,
        @"content:encoded",
    };

    /// Null for a feed without entries, a feed of comments, and all that is no complete feed.
    fn toHtml(arena: Allocator, body: []const u8) Error!?[]const u8 {
        const text = std.mem.cutPrefix(u8, body, "\xEF\xBB\xBF") orelse body;
        // Other encodings would give wrong letters. ISO-2022-JP is valid UTF-8, but holds escapes.
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0x1b) != null) return null;
        var feed: Feed = .{ .arena = arena, .xml = .{ .arena = arena, .text = text } };
        feed.read() catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => return null,
        };
        return feed.write();
    }

    fn read(self: *Feed) Xml.Fault!void {
        const root = try self.xml.child() orelse return error.Malformed;
        self.is_atom = std.mem.eql(u8, root.name, "feed");
        if (!self.is_atom and !std.mem.eql(u8, root.name, "rss") and !std.mem.eql(u8, root.name, "rdf:RDF")) return error.Malformed;
        try self.readList();
    }

    fn readList(self: *Feed) Xml.Fault!void {
        while (try self.xml.child()) |tag| {
            if (std.mem.eql(u8, tag.name, "channel") and self.xml.open.items.len == 2) {
                try self.readList();
            } else if (std.mem.eql(u8, tag.name, "title")) {
                self.title = try self.readText(tag);
            } else if (std.mem.eql(u8, tag.name, if (self.is_atom) "entry" else "item")) {
                const entry = try self.readEntry();
                // The feed of a single post lists the comments on it.
                if (std.mem.find(u8, entry.link, "#comment") == null) try self.entries.append(self.arena, entry);
            } else try self.xml.skip();
        }
    }

    fn readEntry(self: *Feed) Xml.Fault!Entry {
        const xml = &self.xml;
        var entry: Entry = .{};
        var permalink: []const u8 = "";
        while (try xml.child()) |tag| switch (std.meta.stringToEnum(Field, tag.name) orelse {
            try xml.skip();
            continue;
        }) {
            .title => entry.title = try self.readText(tag),
            .summary, .description => entry.summary = try self.readText(tag),
            .content, .@"content:encoded" => entry.content = try self.readText(tag),
            .published, .pubDate, .@"dc:date" => entry.date = (try xml.content()).text,
            .updated => {
                const date = (try xml.content()).text;
                if (entry.date.len == 0) entry.date = date;
            },
            .author, .@"dc:creator" => if (self.is_atom and tag.name[0] == 'a') {
                while (try xml.child()) |part| {
                    if (std.mem.eql(u8, part.name, "name")) entry.author = (try xml.content()).text else try xml.skip();
                }
            } else {
                entry.author = (try xml.content()).text;
            },
            .link => {
                const text = (try xml.content()).text;
                if (entry.link.len > 0 or !hasToken(attribute(tag.attributes, "rel") orelse "alternate", "alternate")) continue;
                const href = attribute(tag.attributes, "href") orelse {
                    entry.link = text;
                    continue;
                };
                var decoded: std.ArrayList(u8) = .empty;
                try Xml.appendDecoded(self.arena, &decoded, href);
                entry.link = std.mem.trim(u8, decoded.items, " \t\r\n");
            },
            .guid => {
                const text = (try xml.content()).text;
                if (!std.mem.eql(u8, attribute(tag.attributes, "isPermaLink") orelse "true", "false")) permalink = text;
            },
        };
        if (entry.link.len == 0) entry.link = permalink;
        if (!isAddress(entry.link)) entry.link = "";
        return entry;
    }

    /// Empty for a media type that is no text.
    fn readText(self: *Feed, tag: Xml.Start) Xml.Fault!Text {
        const content = try self.xml.content();
        if (content.is_nested) return .{ .value = content.markup, .kind = .html };
        const media_type = attribute(tag.attributes, "type") orelse return .{ .value = content.text, .kind = if (self.is_atom) .plain else .unknown };
        for ([_][]const u8{ "text", "text/plain" }) |plain| if (std.ascii.eqlIgnoreCase(media_type, plain)) return .{ .value = content.text };
        for ([_][]const u8{ "html", "xhtml", "text/html", "application/xhtml+xml" }) |html| {
            if (std.ascii.eqlIgnoreCase(media_type, html)) return .{ .value = content.text, .kind = .html };
        }
        return .{};
    }

    fn write(self: *Feed) Error!?[]const u8 {
        const arena = self.arena;
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(arena, "<main>");
        if (self.title.value.len > 0) {
            try out.appendSlice(arena, "<h1>");
            try self.writeLine(&out, self.title);
            try out.appendSlice(arena, "</h1>");
        }
        var written: usize = 0;
        for (self.entries.items) |entry| {
            var body: std.ArrayList(u8) = .empty;
            // As for the posts of WordPress, a list shows what each entry is about.
            const texts: [2]Text = if (self.entries.items.len == 1) .{ entry.content, entry.summary } else .{ entry.summary, entry.content };
            for (texts) |text| if (!hasWords(body.items, 1)) {
                body.clearRetainingCapacity();
                try self.writeBody(&body, text);
            };
            const title: Text = if (entry.title.value.len > 0) entry.title else .{ .value = entry.link };
            if (entry.title.value.len == 0 and !hasWords(body.items, 1)) continue;
            written += 1;
            try out.appendSlice(arena, "<article>");
            if (title.value.len > 0) {
                try out.appendSlice(arena, "<h2>");
                if (entry.link.len > 0) {
                    try out.appendSlice(arena, "<a href=\"");
                    try appendEscaped(arena, &out, entry.link);
                    try out.appendSlice(arena, "\">");
                }
                try self.writeLine(&out, title);
                try out.appendSlice(arena, if (entry.link.len > 0) "</a></h2>" else "</h2>");
            }
            if (entry.date.len + entry.author.len > 0) {
                try out.appendSlice(arena, "<p>");
                try appendEscaped(arena, &out, entry.date);
                if (entry.date.len > 0 and entry.author.len > 0) try out.append(arena, ' ');
                try appendEscaped(arena, &out, entry.author);
                try out.appendSlice(arena, "</p>");
            }
            try out.appendSlice(arena, body.items);
            try out.appendSlice(arena, "</article>");
        }
        try out.appendSlice(arena, "</main>");
        return if (written > 0) out.items else null;
    }

    fn writeLine(self: *Feed, out: *std.ArrayList(u8), text: Text) Error!void {
        switch (text.kind) {
            .plain => try appendEscaped(self.arena, out, text.value),
            .unknown => try appendText(self.arena, out, text.value),
            .html => try appendStripped(self.arena, out, text.value),
        }
    }

    fn writeBody(self: *Feed, out: *std.ArrayList(u8), text: Text) Error!void {
        const is_html = switch (text.kind) {
            .plain => false,
            .unknown => looksLikeHtml(text.value) or std.mem.find(u8, text.value, "<img") != null,
            .html => true,
        };
        if (is_html) return appendSafe(self.arena, out, text.value);
        var lines = std.mem.tokenizeAny(u8, text.value, "\r\n");
        while (lines.next()) |line| {
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            try out.appendSlice(self.arena, "<p>");
            try self.writeLine(out, .{ .value = line, .kind = text.kind });
            try out.appendSlice(self.arena, "</p>");
        }
    }
};

const SafeTag = enum {
    a,
    b,
    blockquote,
    br,
    code,
    dd,
    del,
    div,
    dl,
    dt,
    em,
    figcaption,
    figure,
    h1,
    h2,
    h3,
    h4,
    h5,
    h6,
    hr,
    i,
    img,
    kbd,
    li,
    ol,
    p,
    pre,
    s,
    strong,
    sub,
    sup,
    table,
    tbody,
    td,
    tfoot,
    th,
    thead,
    tr,
    u,
    ul,
};

/// HTML that stands inside other data. Keeps the elements of a text and their addresses, without
/// scripts and other attributes. Every element ends here, so it cannot take in what comes after.
fn appendSafe(arena: Allocator, out: *std.ArrayList(u8), html: []const u8) Error!void {
    var open: std.ArrayList(SafeTag) = .empty;
    var at: usize = 0;
    scan: while (at < html.len) {
        const start = std.mem.findScalarPos(u8, html, at, '<') orelse html.len;
        try out.appendSlice(arena, html[at..start]);
        if (start == html.len) break;
        at = start + 1;
        if (std.mem.startsWith(u8, html[at..], "!--")) {
            at = (std.mem.findPos(u8, html, start + 4, "-->") orelse break) + 3;
            continue;
        }
        const is_end = std.mem.startsWith(u8, html[at..], "/");
        const name_start = if (is_end) at + 1 else at;
        if (name_start == html.len or !std.ascii.isAlphabetic(html[name_start])) {
            if (std.mem.startsWith(u8, html[at..], "!")) {
                at = (std.mem.findScalarPos(u8, html, at, '>') orelse break) + 1;
            } else try out.appendSlice(arena, "&lt;");
            continue;
        }
        const name_end = std.mem.findAnyPos(u8, html, name_start, " \t\r\n\x0c/>") orelse break;
        const end = Tags.tagEnd(html, name_end) orelse break;
        at = end + 1;
        const name = html[name_start..name_end];
        if (!is_end) for ([_][]const u8{ "script", "style", "iframe", "noscript", "template", "svg", "textarea", "title" }) |hidden| {
            if (!std.ascii.eqlIgnoreCase(name, hidden)) continue;
            while (true) : (at += 2) {
                at = std.mem.findPos(u8, html, at, "</") orelse break :scan;
                if (std.ascii.startsWithIgnoreCase(html[at + 2 ..], hidden)) continue :scan;
            }
        };
        var buffer: [@tagName(SafeTag.blockquote).len]u8 = undefined;
        if (name.len > buffer.len) continue;
        const tag = std.meta.stringToEnum(SafeTag, std.ascii.lowerString(&buffer, name)) orelse continue;
        if (is_end) {
            const opened = std.mem.findScalarLast(SafeTag, open.items, tag) orelse continue;
            while (open.items.len > opened) try out.print(arena, "</{t}>", .{open.pop().?});
            continue;
        }
        if (open.items.len == max_depth) continue;
        const attributes = html[name_end..end];
        switch (tag) {
            .br, .hr => {
                try out.print(arena, "<{t}>", .{tag});
                continue;
            },
            .a, .img => {
                const address = std.mem.trim(u8, attribute(attributes, if (tag == .a) "href" else "src") orelse "", " \t\r\n");
                if (!isAddress(address)) continue;
                try out.appendSlice(arena, if (tag == .a) "<a href=\"" else "<img src=\"");
                try appendAttribute(arena, out, address);
                if (tag == .img) {
                    try out.appendSlice(arena, "\" alt=\"");
                    try appendAttribute(arena, out, attribute(attributes, "alt") orelse "");
                }
                try out.appendSlice(arena, "\">");
                if (tag == .img) continue;
            },
            else => try out.print(arena, "<{t}>", .{tag}),
        }
        try open.append(arena, tag);
    }
    while (open.pop()) |tag| try out.print(arena, "</{t}>", .{tag});
}

/// The raw value of an attribute, whose quotes may have been others.
fn appendAttribute(arena: Allocator, out: *std.ArrayList(u8), raw: []const u8) Error!void {
    for (raw) |c| switch (c) {
        '"' => try out.appendSlice(arena, "&quot;"),
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        else => try out.append(arena, c),
    };
}

/// An address on the origin of the page. There is no way to make one for another origin.
const Address = struct {
    page: std.Uri,
    path: []const u8,
    /// Without `?`.
    query: []const u8,

    fn ofPage(arena: Allocator, url: []const u8) Error!?Address {
        const page = std.Uri.parse(try arena.dupe(u8, url)) catch return null;
        if (!std.ascii.eqlIgnoreCase(page.scheme, "https") and !std.ascii.eqlIgnoreCase(page.scheme, "http")) return null;
        if (page.host == null or text(page.host).len == 0) return null;
        return .{ .page = page, .path = if (text(page.path).len == 0) "/" else text(page.path), .query = text(page.query) };
    }

    /// Null for an address on another origin. `href` is the raw value of an attribute.
    fn resolve(self: Address, arena: Allocator, href: []const u8) Error!?Address {
        const plain = try std.mem.replaceOwned(u8, arena, try std.mem.replaceOwned(u8, arena, std.mem.trim(u8, href, " \t\r\n"), "&#038;", "&"), "&amp;", "&");
        // The rest is where the two paths are joined.
        var buffer = try arena.alloc(u8, 2 * plain.len + self.path.len + 2);
        @memcpy(buffer[0..plain.len], plain);
        const uri = std.Uri.resolveInPlace(self.page, plain.len, &buffer) catch return null;
        const same = std.ascii.eqlIgnoreCase(uri.scheme, self.page.scheme) and
            std.ascii.eqlIgnoreCase(text(uri.host), text(self.page.host)) and portOf(uri) == portOf(self.page);
        if (!same) return null;
        return .{ .page = self.page, .path = if (text(uri.path).len == 0) "/" else text(uri.path), .query = text(uri.query) };
    }

    fn with(self: Address, path: []const u8, query: []const u8) Address {
        return .{ .page = self.page, .path = path, .query = query };
    }

    /// Whether `feed` stands directly below this address, as in `/tags/zig` and `/tags/zig/feed`.
    /// Articles name the feed of the whole site too, and its other articles are not their content.
    fn isListedBy(self: Address, arena: Allocator, feed: Address) Error!bool {
        var own: std.ArrayList(u8) = .empty;
        try appendEncoded(arena, &own, std.mem.trimEnd(u8, self.path, "/"));
        var other: std.ArrayList(u8) = .empty;
        try appendEncoded(arena, &other, std.mem.trimEnd(u8, feed.path, "/"));
        if (!std.ascii.startsWithIgnoreCase(other.items, own.items)) return false;
        const name = other.items[own.items.len..];
        if (name.len > 0 and (std.mem.findScalar(u8, "/.", name[0]) == null or std.mem.findScalar(u8, name[1..], '/') != null)) return false;
        if (self.query.len == 0) return true;
        // Page 2, or the answer to a search.
        const wanted = try std.mem.concat(arena, u8, &.{ "&", self.query, "&" });
        return std.mem.find(u8, try std.mem.concat(arena, u8, &.{ "&", feed.query, "&" }), wanted) != null;
    }

    fn write(self: Address, gpa: Allocator) Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.print(gpa, "{s}://{s}", .{ self.page.scheme, text(self.page.host) });
        if (self.page.port) |port| try out.print(gpa, ":{d}", .{port});
        try appendEncoded(gpa, &out, self.path);
        if (self.query.len > 0) {
            try out.append(gpa, '?');
            try appendEncoded(gpa, &out, self.query);
        }
        return out.toOwnedSlice(gpa);
    }

    /// Keeps escapes, and escapes what may not stand in a request line.
    fn appendEncoded(gpa: Allocator, out: *std.ArrayList(u8), part: []const u8) Error!void {
        for (part) |c| switch (c) {
            0...' ', '"', '<', '>', '\\', '^', '`', '{', '|', '}', 0x7f...0xff => try out.print(gpa, "%{X:0>2}", .{c}),
            else => try out.append(gpa, c),
        };
    }

    fn text(component: ?std.Uri.Component) []const u8 {
        return switch (component orelse return "") {
            .raw, .percent_encoded => |s| s,
        };
    }

    fn portOf(uri: std.Uri) u16 {
        return uri.port orelse if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
    }
};

/// The start tags of a page in order. Skips comments and the text of scripts.
const Tags = struct {
    html: []const u8,
    at: usize = 0,

    const Tag = struct {
        name: []const u8,
        attributes: []const u8,
        /// Of a script or another element that holds no tags.
        content: []const u8 = "",

        fn is(tag: Tag, name: []const u8) bool {
            return std.ascii.eqlIgnoreCase(tag.name, name);
        }
    };

    fn next(self: *Tags) ?Tag {
        const html = self.html;
        while (std.mem.findScalarPos(u8, html, self.at, '<')) |open| {
            self.at = open + 1;
            if (std.mem.startsWith(u8, html[open..], "<!--")) {
                self.at = (std.mem.findPos(u8, html, open + 4, "-->") orelse return null) + 3;
                continue;
            }
            if (self.at == html.len or !std.ascii.isAlphabetic(html[self.at])) continue;
            const name_end = std.mem.findAnyPos(u8, html, self.at, " \t\r\n\x0c/>") orelse return null;
            const end = tagEnd(html, name_end) orelse return null;
            var tag: Tag = .{ .name = html[self.at..name_end], .attributes = html[name_end..end] };
            self.at = end + 1;
            for ([_][]const u8{ "script", "style", "textarea", "title" }) |raw| if (tag.is(raw)) {
                var close = self.at;
                while (std.mem.findPos(u8, html, close, "</")) |i| : (close = i + 2) {
                    if (std.ascii.startsWithIgnoreCase(html[i + 2 ..], raw)) {
                        close = i;
                        break;
                    }
                } else close = html.len;
                tag.content = html[self.at..close];
                self.at = close;
            };
            return tag;
        }
        return null;
    }

    fn tagEnd(html: []const u8, start: usize) ?usize {
        var at = start;
        while (std.mem.findAnyPos(u8, html, at, ">=")) |i| {
            if (html[i] == '>') return i;
            at = i + 1;
            while (at < html.len and std.ascii.isWhitespace(html[at])) at += 1;
            if (at < html.len and (html[at] == '"' or html[at] == '\'')) at = (std.mem.findScalarPos(u8, html, at + 1, html[at]) orelse return null) + 1;
        }
        return null;
    }
};

/// The raw value of an attribute, empty if it has none.
fn attribute(attributes: []const u8, name: []const u8) ?[]const u8 {
    const space = " \t\r\n\x0c";
    var rest = attributes;
    while (true) {
        rest = std.mem.trimStart(u8, rest, space ++ "/");
        if (rest.len == 0) return null;
        const name_end = std.mem.findAnyPos(u8, rest, 1, space ++ "/=>") orelse rest.len;
        const key = rest[0..name_end];
        rest = std.mem.trimStart(u8, rest[name_end..], space);
        var value: []const u8 = "";
        if (std.mem.cutPrefix(u8, rest, "=")) |after| {
            rest = std.mem.trimStart(u8, after, space);
            if (rest.len > 0 and (rest[0] == '"' or rest[0] == '\'')) {
                const end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse rest.len;
                value = rest[1..end];
                rest = rest[@min(end + 1, rest.len)..];
            } else {
                const end = std.mem.findAny(u8, rest, space ++ ">") orelse rest.len;
                value = rest[0..end];
                rest = rest[end..];
            }
        }
        if (std.ascii.eqlIgnoreCase(key, name)) return value;
        if (std.mem.startsWith(u8, rest, ">")) return null;
    }
}

/// Whether a list of words separated by spaces, such as `rel`, holds `word`.
fn hasToken(list: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, list, " \t\r\n\x0c");
    while (words.next()) |found| if (std.ascii.eqlIgnoreCase(found, word)) return true;
    return false;
}

// ---------------------------------------------------------------------------

fn stringProp(map: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (map.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// Sites publish JSON-LD with raw line breaks inside strings, so a failed parse
/// is tried once more with control characters blanked.
fn parseJson(arena: Allocator, text: []const u8) Error!?Value {
    const start = std.mem.findAny(u8, text, "{[\"0123456789-tfn") orelse return null;
    const json = std.mem.trimEnd(u8, text[start..], " \t\r\n;");
    if (std.json.parseFromSliceLeaky(Value, arena, json, .{})) |value| return value else |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    const clean = try arena.dupe(u8, json);
    for (clean) |*c| if (c.* < 0x20) {
        c.* = ' ';
    };
    return std.json.parseFromSliceLeaky(Value, arena, clean, .{}) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

fn appendEscaped(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
    for (text) |c| switch (c) {
        '<' => try out.appendSlice(arena, "&lt;"),
        '>' => try out.appendSlice(arena, "&gt;"),
        '&' => try out.appendSlice(arena, "&amp;"),
        '"' => try out.appendSlice(arena, "&quot;"),
        else => try out.append(arena, c),
    };
}

/// Like `appendEscaped`, but character references stay, because the text fields
/// of CMS data often hold them.
fn appendText(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
    for (text) |c| switch (c) {
        '<' => try out.appendSlice(arena, "&lt;"),
        else => try out.append(arena, c),
    };
}

fn isAscii(text: []const u8) bool {
    for (text) |c| if (c >= 0x80) return false;
    return true;
}

/// `html` without what surrounds the content.
fn withoutFrame(arena: Allocator, html: []const u8) Error![]const u8 {
    var kept = html;
    for ([_][2][]const u8{ .{ "<footer", "</footer>" }, .{ "<nav", "</nav>" }, .{ "<title", "</title>" } }) |tag| {
        var out: std.ArrayList(u8) = .empty;
        var rest = kept;
        while (std.mem.cut(u8, rest, tag[0])) |parts| {
            try out.appendSlice(arena, parts[0]);
            rest = if (std.mem.cut(u8, parts[1], tag[1])) |after| after[1] else "";
        }
        try out.appendSlice(arena, rest);
        kept = out.items;
    }
    return kept;
}

/// Whether `html` has at least `min` letters outside its tags.
fn hasWords(html: []const u8, min: usize) bool {
    var in_tag = false;
    var letters: usize = 0;
    for (html) |c| switch (c) {
        '<' => in_tag = true,
        '>' => in_tag = false,
        else => if (!in_tag and (std.ascii.isAlphanumeric(c) or c >= 0x80)) {
            letters += 1;
            if (letters >= min) return true;
        },
    };
    return false;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return .init(testing.allocator);
}

test "flight chunks are joined and unescaped across scripts" {
    var arena = testArena();
    defer arena.deinit();
    var payload: std.ArrayList(u8) = .empty;
    try appendFlight(arena.allocator(), &payload, "(self.__next_f=self.__next_f||[]).push([0])");
    try appendFlight(arena.allocator(), &payload,
        \\self.__next_f.push([1,"0:[\"$\",\"p\",null,{\"chil"])
    );
    try appendFlight(arena.allocator(), &payload,
        \\self.__next_f.push([1,"dren\":\"a\\n\u003cb\u003e \ud83d\ude00 \ud83d é\"}]\n"]);self.__next_f.push([3,"MTpudWxsCg=="])
    );
    try testing.expectEqualStrings(
        \\0:["$","p",null,{"children":"a\n<b> 😀 � é"}]
        \\1:null
        \\
    , payload.items);
}

test "flight rows become html, and router state does not" {
    var arena = testArena();
    defer arena.deinit();
    const html = (try flightToHtml(arena.allocator(),
        \\1:"$Sreact.fragment"
        \\2:I[123,["/_next/static/chunks/a.js"],"default"]
        \\:HL["/a.css","style"]
        \\6:T14,Text with
        \\two lines.
        \\0:{"b":"build","f":[[["",{"children":["blog",{"children":["__PAGE__",{}]}]}],["$","$1","c",{"children":["$L3",null]}]]]}
        \\3:["$","main",null,{"className":"$undefined","children":[["$","h1",null,{"children":"Tea & cups"}],["$","p",null,{"children":["Costs ",3," or $$5. ","$6"]}],"$L4","$5:props:children"]}]
        \\4:["$","$L2",null,{"href":"/more?a=1&b=2","className":"card","children":["$","h2",null,{"children":"Read more about the history of tea"}]}]
        \\5:["$","div",null,{"children":["$","img",null,{"src":"/x.png","alt":"A cup"}]}]
        \\
    )).?;
    try testing.expectEqualStrings("<main><h1>Tea &amp; cups</h1><p>Costs 3 or $$5. Text with\ntwo lines.</p>" ++
        "<a href=\"/more?a=1&amp;b=2\" class=\"card\"><h2>Read more about the history of tea</h2></a>" ++
        "<img src=\"/x.png\" alt=\"A cup\"></main>", html[0 .. std.mem.find(u8, html, "</main>").? + 7]);
    try testing.expect(std.mem.find(u8, html, "blog") == null);
}

test "flight rows that refer to themselves end" {
    var arena = testArena();
    defer arena.deinit();
    try testing.expectEqual(null, try flightToHtml(arena.allocator(),
        \\0:["$","div",null,{"children":["$L1","$0:props:children"]}]
        \\1:["$","div",null,{"children":["$L0","$1:props:children","$1:props:children"]}]
        \\
    ));
    try testing.expectEqual(null, try flightToHtml(arena.allocator(), "garbage without rows"));
    try testing.expectEqual(null, try flightToHtml(arena.allocator(), "0:T"));
}

test "code lines keep their block when the client renders the frame" {
    var arena = testArena();
    defer arena.deinit();
    const html = (try flightToHtml(arena.allocator(),
        \\1:["$","$L9",null,{"language":"bash","children":[["$","span",null,{"children":"ls"}],"\n",["$","span",null,{"children":"pwd"}]]}]
        \\0:["$","main",null,{"children":["$","$L8",null,{"children":["$","code",null,{"children":[["$","span",null,{"children":"npm install"}],"\n",["$","span",null,{"children":"npm test and then publish"}]]}]}]}]
        \\
    )).?;
    try testing.expectEqualStrings("<main><pre><code><span>npm install</span>\n<span>npm test and then publish</span></code></pre></main>" ++
        "<pre data-language=\"bash\"><span>ls</span>\n<span>pwd</span></pre>", html);
}

test "rows that the root does not show stay out of a full page" {
    var arena = testArena();
    defer arena.deinit();
    const words: [30][8]u8 = @splat("content ".*);
    const payload = try std.fmt.allocPrint(arena.allocator(),
        \\2:["$","h1",null,{{"children":"404: This page could not be found."}}]
        \\0:["$","$L1",null,{{"notFound":"$L2","children":["$","p",null,{{"children":"{s}"}}]}}]
        \\
    , .{@as([]const u8, @ptrCast(&words))});
    const html = (try flightToHtml(arena.allocator(), payload)).?;
    try testing.expect(std.mem.startsWith(u8, html, "<p>content "));
    try testing.expect(std.mem.find(u8, html, "404") == null);
}

test "client component props supply the article" {
    var arena = testArena();
    defer arena.deinit();
    const body: [10][27]u8 = @splat("<p>Sentence of a story.</p>".*);
    const payload = try std.fmt.allocPrint(arena.allocator(),
        \\0:["$","$L1",null,{{"post":{{"title":"Story","content":"{s}"}}}}]
        \\
    , .{@as([]const u8, @ptrCast(&body))});
    const html = (try flightToHtml(arena.allocator(), payload)).?;
    try testing.expect(std.mem.startsWith(u8, html, "<main><h1>Story</h1><div><p>Sentence of a story.</p>"));
}

test "__NEXT_DATA__ yields the longest article and joins styled pieces" {
    var arena = testArena();
    defer arena.deinit();
    const html = (try nextDataToHtml(arena.allocator(),
        \\{"props":{"pageProps":{"related":[{"title":"Other","body":"short text"}],
        \\"post":{"title":"R&amp;D notes","body":[{"type":"paragraph","children":[{"text":"The first paragraph is made of "},{"text":"two styled pieces","bold":true},{"text":" that belong together, and it is long enough to count as an article body."}]},
        \\{"type":"paragraph","children":[{"text":"The second paragraph closes the story with another full sentence, so that the total passes the limit for articles."}]}]}}}}
    )).?;
    try testing.expectEqualStrings("<main><h1>R&amp;D notes</h1><p>The first paragraph is made of two styled pieces that belong together, " ++
        "and it is long enough to count as an article body.</p><p>The second paragraph closes the story with another full sentence, " ++
        "so that the total passes the limit for articles.</p></main>", html);
    try testing.expectEqual(null, try nextDataToHtml(arena.allocator(), "{\"props\":{\"pageProps\":{}}}"));
    try testing.expectEqual(null, try nextDataToHtml(arena.allocator(), "{broken"));
}

test "JSON-LD articleBody is read from a graph, even with raw line breaks" {
    var arena = testArena();
    defer arena.deinit();
    const html = (try jsonLdToHtml(arena.allocator(), "\n{\"@graph\":[{\"@type\":\"WebSite\",\"name\":\"Site\"}," ++
        "{\"@type\":\"NewsArticle\",\"headline\":\"Rain & wind\",\"articleBody\":\"First < line.\\nSecond\nline.\"}]}")).?;
    try testing.expectEqualStrings("<main><h1>Rain & wind</h1><p>First &lt; line.</p><p>Second line.</p></main>", html);
    try testing.expectEqual(null, try jsonLdToHtml(arena.allocator(), "{\"@type\":\"Product\",\"name\":\"Cup\"}"));
}

test "a client component's lists become headings and links" {
    var arena = testArena();
    defer arena.deinit();
    const note =
        \\{"key":"n1a","name":"A long title that says what the note is about","publishAt":"2026-12-23T10:34:51.000+09:00","eyecatchUrl":"https://x/y.png","user":{"nickname":"Hana","urlname":"hana"},"likeCount":80}
    ;
    const payload = try std.fmt.allocPrint(arena.allocator(),
        \\0:{{"P":null,"c":["",""],"t":{{"d":{{"r":["$","$1","c",{{"children":["$","footer",null,{{"children":"{s}"}}]}}]}}}}}}
        \\4a:["$","$L89",null,{{"lang":"ja","initialData":{{"sections":[{{"labelName":"Notes of the day","notes":[{s},{s},{s},{s},{s},{s}]}},
    ++
        \\{{"labelName":"Topics","items":[{{"rank":1,"gttName":"Muse","summary":"First<br/>second"}},{{"rank":2,"gttName":"B","summary":"$undefined"}},{{"rank":3,"gttName":"C","summary":"c"}}]}}],
    ++
        \\"relatedNotes":[{s},{s},{s}]}}}}]
        \\
    , .{ filler, note, note, note, note, note, note, note, note, note });
    const html = (try flightToHtml(arena.allocator(), payload)).?;
    try testing.expect(std.mem.startsWith(u8, html, "<main><h2>Notes of the day</h2><ul><li><a href=\"https://note.com/hana/n/n1a\">" ++
        "A long title that says what the note is about</a> — Hana — 2026-12-23 — ♥ 80</li>"));
    try testing.expect(std.mem.endsWith(u8, html, "<h2>Topics</h2><ul><li>Muse — First second</li><li>B</li><li>C — c</li></ul></main>"));
}

test "menus, short lists and lists beside the content are no page" {
    var arena = testArena();
    defer arena.deinit();
    const words: [12][8]u8 = @splat("content ".*);
    const long: []const u8 = @ptrCast(&words);
    const link_only = try std.fmt.allocPrint(arena.allocator(), "{{\"title\":\"{s}\",\"url\":\"/a\"}}", .{long});
    const teaser = try std.fmt.allocPrint(arena.allocator(), "{{\"title\":\"{s}\",\"url\":\"/a\",\"excerpt\":\"{s}\"}}", .{ long, long });
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "items", link_only, false },
        .{ "relatedPosts", teaser, false },
        .{ "posts", "{\"title\":\"a\",\"excerpt\":\"b\"}", false },
        .{ "posts", teaser, true },
    }) |case| {
        const json = try std.fmt.allocPrint(arena.allocator(), "{{\"props\":{{\"pageProps\":{{\"{s}\":[{s},{s},{s}]}}}}}}", .{ case[0], case[1], case[1], case[1] });
        try testing.expectEqual(case[2], try nextDataToHtml(arena.allocator(), json) != null);
    }
}

fn expectJsonLd(json: []const u8, expected: []const u8) !void {
    var arena = testArena();
    defer arena.deinit();
    try testing.expectEqualStrings(expected, try jsonLdToHtml(arena.allocator(), json) orelse return error.NothingRestored);
    try testing.expectEqual(null, try jsonLdArticleToHtml(arena.allocator(), json));
}

const filler = "This sentence is long enough to make the restored part count as a page of its own, because pages with a few words only are left to the browser. " ++
    "Another sentence follows it here, and with that one there are clearly more than two hundred letters in the part.";

test "JSON-LD: a profile with its posts" {
    try expectJsonLd("{\"@context\":\"https://schema.org\",\"@type\":\"ProfilePage\",\"mainEntity\":{\"@type\":\"Person\",\"name\":\"Bluesky\",\"alternateName\":\"@bsky.app\"," ++
        "\"description\":\"" ++ filler ++ "\",\"interactionStatistic\":[{\"interactionType\":\"https://schema.org/FollowAction\",\"userInteractionCount\":36}]," ++
        "\"agentInteractionStatistic\":{\"interactionType\":\"https://schema.org/WriteAction\",\"userInteractionCount\":9}}," ++
        "\"hasPart\":[{\"@type\":\"DiscussionForumPosting\",\"url\":\"https://a/1\",\"text\":\"Hello < world\",\"datePublished\":\"2026-12-18\",\"author\":{\"name\":\"B\"}},{\"image\":\"x\"}]}", "<main><h1>Bluesky</h1><p>@bsky.app</p><p>" ++ filler ++ "</p><p>Followers: 36</p><p>Posts: 9</p>" ++
        "<article><p>Hello &lt; world</p><p><a href=\"https://a/1\">B — 2026-12-18</a></p></article></main>");
}

test "JSON-LD: questions, products, recipes and lists" {
    try expectJsonLd("{\"@type\":[\"WebPage\",\"FAQPage\"],\"mainEntity\":[{\"@type\":\"Question\",\"name\":\"Why?\",\"acceptedAnswer\":{\"text\":\"<p>" ++ filler ++ "</p>\"}}]}", "<main><h2>Why?</h2><div><p>" ++ filler ++ "</p></div></main>");
    try expectJsonLd("{\"@graph\":[{\"@type\":\"ItemList\",\"itemListElement\":[{\"name\":\"x\"},{\"name\":\"y\"},{\"name\":\"z\"}]},{\"@type\":\"http://schema.org/Product\",\"name\":\"Cup\",\"description\":\"" ++ filler ++
        "\",\"brand\":{\"name\":\"Mug\"},\"offers\":{\"price\":12.5,\"priceCurrency\":\"EUR\",\"availability\":\"https://schema.org/InStock\"},\"aggregateRating\":{\"ratingValue\":\"4.5\",\"reviewCount\":7}," ++
        "\"isRelatedTo\":[{\"@type\":\"Product\",\"name\":\"Other\"}]}]}", "<main><h1>Cup</h1><p>" ++ filler ++ "</p><p>Brand: Mug</p><p>Price: 12.5 EUR InStock</p><p>Rating: 4.5 (7)</p></main>");
    try expectJsonLd("{\"@type\":\"Recipe\",\"name\":\"Tea\",\"recipeIngredient\":[\"water\",\"leaves\"],\"recipeInstructions\":[{\"@type\":\"HowToStep\",\"text\":\"" ++ filler ++ "\"}]}", "<main><h1>Tea</h1><ul><li>water</li><li>leaves</li></ul><p>" ++ filler ++ "</p></main>");
    try expectJsonLd("{\"@type\":\"ItemList\",\"name\":\"Best\",\"itemListElement\":[{\"@type\":\"ListItem\",\"position\":1,\"item\":{\"name\":\"One\",\"url\":\"https://a/1\",\"description\":\"" ++ filler ++
        "\"}},{\"name\":\"Two\",\"url\":\"/2\"},{\"position\":3}]}", "<main><h1>Best</h1><ul><li><a href=\"https://a/1\">One</a> — " ++ filler ++ "</li><li><a href=\"/2\">Two</a></li></ul></main>");
}

test "JSON-LD that only names a page is no content" {
    var arena = testArena();
    defer arena.deinit();
    for ([_][]const u8{
        "{\"@type\":\"ProfilePage\"}",                                                          "{\"@type\":\"ProfilePage\",\"mainEntity\":{\"name\":\"A\"}}",
        "{\"@type\":\"FAQPage\",\"mainEntity\":[1,{}]}",                                        "{\"@type\":\"Product\",\"name\":\"Cup\",\"offers\":[{\"price\":1}]}",
        "{\"@type\":\"BreadcrumbList\",\"itemListElement\":[{\"name\":\"" ++ filler ++ "\"}]}", "{\"@type\":5}",
        "[]",
    }) |json| try testing.expectEqual(null, try jsonLdToHtml(arena.allocator(), json));
}

fn expectState(html: []const u8, expected: ?[]const u8) !void {
    var arena = testArena();
    defer arena.deinit();
    const found = try stateToHtml(arena.allocator(), html);
    if (expected) |text| try testing.expectEqualStrings(text, found orelse return error.NothingRestored) else try testing.expectEqual(null, found);
}

const story = "<main><h1>Story</h1><p>" ++ filler ++ "</p></main>";

test "Nuxt 3 payloads are resolved, with cycles" {
    try expectState("<script type=\"application/json\" id=\"__NUXT_DATA__\" data-ssr=\"true\">[{\"data\":1,\"state\":-1},[\"ShallowReactive\",2],{\"post\":3}," ++
        "{\"title\":4,\"body\":5,\"self\":3,\"date\":6,\"tags\":7,\"none\":99},\"Story\",\"" ++ filler ++ "\",[\"Date\",\"2026-01-01\"],[\"Set\",4,3]]</script>", story);
    // An entry that repeats itself many times over ends.
    try expectState("<script id=\"__NUXT_DATA__\">[[1,1,1,1,1,1,1,1],[2,2,2,2,2,2,2,2],[3,3,3,3,3,3,3,3],[4,4,4,4,4,4,4,4],[5,5,5,5,5,5,5,5],[6,6,6,6,6,6,6,6],[7,7,7,7,7,7,7,7],[8,8,8,8,8,8,8,8],\"x\"]</script>", null);
}

test "SvelteKit: fetched answers and hydration data" {
    try expectState("<script type=\"application/json\" data-sveltekit-fetched data-url=\"/api\">{\"status\":200,\"body\":\"{\\\"title\\\":\\\"Story\\\",\\\"content\\\":\\\"" ++ filler ++ "\\\"}\"}</script>", story);
    try expectState("<script>{__sveltekit_1ab = {base: new URL(\".\", location).pathname};const element = document.currentScript.parentElement;Promise.all([import(\"./a.js\")]).then(([kit, app]) => {" ++
        "kit.start(app, element, {node_ids: [0, 2],data: [null,{type:\"data\",data:{post:{title:'Story',at:new Date(1),body:\"" ++ filler ++ "\"},none:void 0},uses:{}}],form: null});});}</script>", story);
}

test "Remix, React Router and Redux state" {
    try expectState("<script>window.__remixContext = {\"state\":{\"loaderData\":{\"routes/a\":{\"title\":\"Story\",\"body\":\"" ++ filler ++ "\"}}}};</script>", story);
    try expectState("<script>window.__reactRouterContext.streamController.enqueue(\"[{\\\"_1\\\":2},\\\"loaderData\\\",{\\\"_3\\\":4,\\\"_5\\\":6},\\\"title\\\",\\\"Story\\\",\\\"body\\\",\\\"" ++ filler ++ "\\\"]\\n\");</script>" ++
        "<script>window.__reactRouterContext.streamController.enqueue(\"P9:[1]\\n\");</script>", story);
    try expectState("<script>if (window.__INITIAL_STATE__ == null) {} window[\"__INITIAL_STATE__\"] = {post: {title: \"Story\", text: '" ++ filler ++ "', x: undefined, y: !0, z: -Infinity}};</script>", story);
    try expectState("<script>window.__PRELOADED_STATE__=JSON.parse('{\"title\":\"Story\",\"text\":\"" ++ filler ++ "\"}')</script>", story);
    try expectState("<script>window.__APOLLO_STATE__={\"Post:1\":{\"title\":\"Story\",\"content({\\\"format\\\":\\\"TEXT\\\"})\":\"" ++ filler ++ "\"}}</script>", story);
}

test "Nuxt 2 names repeated values as arguments" {
    try expectState("<script>window.__NUXT__=(function(a,b){b.x=\"return {\";return {data:[{title:a,body:b,no:null}]}}(\"Story\",\"" ++ filler ++ "\"));</script>", story);
    try expectState("<script>window.__NUXT__=(function(a,b){return {data:[{title:a,body:b}]}})(\"Story\",\"" ++ filler ++ "\");</script>", story);
}

test "JSON scripts of no known framework" {
    const angular = "<script id=ng-state type=\"application/json\">{\"81\":{\"b\":{\"title\":\"Story\",\"body\":\"" ++ filler ++ "\"},\"s\":200}}</script>";
    try expectState(angular, story);
    // A framework's own state wins, however short.
    try expectState("<script type=application/json>{\"title\":\"Other\",\"body\":\"" ++ filler ++ filler ++ "\"}</script><script>window.__INITIAL_STATE__={title:\"Story\",body:\"" ++ filler ++ "\"}</script>", story);
    for ([_][]const u8{
        "<script type=application/json>{\"title\":\"Hello {{ name }}\",\"body\":\"" ++ filler ++ "\"}</script>",
        "<script type=application/json>{\"title\":\"T\",\"body\":\"<%= intro %>" ++ filler ++ "\"}</script>",
        "<script type=application/json id=cookie-banner>{\"title\":\"We use cookies\",\"text\":\"" ++ filler ++ "\"}</script>",
        "<script type=application/json data-drupal-selector=drupal-settings-json>{\"title\":\"T\",\"text\":\"" ++ filler ++ "\"}</script>",
        "<script type=text/template>{\"title\":\"T\",\"text\":\"" ++ filler ++ "\"}</script>",
        "<script type=application/json>\"" ++ filler ++ "\"</script>",
        "<script type=application/json>{broken</script>",
    }) |html| try expectState(html, null);
}

fn expectEndpoints(html: []const u8, base_url: []const u8, expected: []const u8) !void {
    const found = try discoverDataEndpoints(testing.allocator, html, base_url);
    defer freeDataEndpoints(testing.allocator, found);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (found) |endpoint| try out.print(testing.allocator, "{t} {s}\n", .{ endpoint.kind, endpoint.url });
    try testing.expectEqualStrings(expected, out.items);
}

test "data endpoints of the frameworks" {
    const svelte = "<body data-sveltekit-preload-data=\"hover\">";
    const nuxt = "<script type=\"application/json\" data-nuxt-data=\"nuxt-app\" id=\"__NUXT_DATA__\">[]</script>";
    const next = "<script>self.__next_f.push([1,\"0:null\"])</script>";
    const gatsby = "<div id=\"___gatsby\">";
    for ([_][3][]const u8{
        .{ svelte, "https://a.test", "sveltekit https://a.test/__data.json\n" },
        .{ svelte, "https://a.test/docs/kit/?v=2&x#top", "sveltekit https://a.test/docs/kit/__data.json?v=2&x\n" },
        .{ svelte, "https://a.test/old.html", "sveltekit https://a.test/old.html__data.json\n" },
        .{ "<script>{__sveltekit_1ab = {}}</script>", "http://a.test:8080/x", "sveltekit http://a.test:8080/x/__data.json\n" },
        .{ nuxt, "https://a.test/", "nuxt https://a.test/_payload.json\n" },
        .{ nuxt, "https://a.test/blog/a?utm=1", "nuxt https://a.test/blog/a/_payload.json\n" },
        .{ "<script id=__NUXT_DATA__ data-src=\"/blog/_payload.json?1f-2a\"></script>", "https://a.test/blog", "nuxt https://a.test/blog/_payload.json?1f-2a\n" },
        .{ "<link rel=\"preload\" as=\"fetch\" href=\"./_payload.json?h\">", "https://a.test/blog/", "nuxt https://a.test/blog/_payload.json?h\n" },
        .{ next, "https://a.test/blog", "next_app https://a.test/blog?_rsc=1\n" },
        .{ next, "https://user:pw@a.test/s?q=a b&p=日", "next_app https://a.test/s?q=a%20b&p=%E6%97%A5&_rsc=1\n" },
        .{ gatsby, "https://a.test/", "gatsby https://a.test/page-data/index/page-data.json\n" },
        .{ gatsby, "https://a.test/blog/post/", "gatsby https://a.test/page-data/blog/post/page-data.json\n" },
        .{ gatsby ++ "<link rel=preload as=fetch href=/sub/page-data/blog/page-data.json>", "https://a.test/sub/blog/", "gatsby https://a.test/sub/page-data/blog/page-data.json\n" },
    }) |case| try expectEndpoints(case[0], case[1], case[2]);
    try testing.expectEqualStrings("RSC: 1", DataEndpoint.Kind.next_app.headers()[0]);
    try testing.expectEqual(0, DataEndpoint.Kind.nuxt.headers().len);
}

test "data endpoints of WordPress" {
    const root = "<link rel=\"https://api.w.org/\" href=\"https://a.test/news/wp-json/\" />";
    for ([_][3][]const u8{
        .{ root ++ "<link rel=\"alternate\" title=\"JSON\" type=\"application/json\" href=\"https://a.test/news/wp-json/wp/v2/posts/7\" />", "https://a.test/news/x/", "wordpress https://a.test/news/wp-json/wp/v2/posts/7?_fields=title,content,link,date\n" },
        .{ root, "https://a.test/news/2026/12/my-post/?a=1", "wordpress https://a.test/news/wp-json/wp/v2/posts?slug=my-post&_fields=title,content,link,date\n" },
        .{ root, "https://a.test/", "wordpress https://a.test/news/wp-json/wp/v2/posts?per_page=20&_fields=title,excerpt,link,date\n" },
        .{ root, "https://a.test/news/page/2/", "" },
        .{ "<link rel='https://api.w.org/' href='https://a.test/index.php?rest_route=/' />", "https://a.test/p", "wordpress https://a.test/index.php?rest_route=/wp/v2/posts&slug=p&_fields=title,content,link,date\n" },
        .{ "<link rel=alternate type=application/json href='/?rest_route=/wp/v2/pages/3&#038;x=1'>", "https://a.test/p", "wordpress https://a.test/?rest_route=/wp/v2/pages/3&x=1&_fields=title,content,link,date\n" },
    }) |case| try expectEndpoints(case[0], case[1], case[2]);
}

test "no data endpoint on another origin, and none for prose" {
    for ([_][2][]const u8{
        .{ "<link rel='https://api.w.org/' href='https://b.test/wp-json/'>", "https://a.test/p" },
        .{ "<link rel='https://api.w.org/' href='http://a.test/wp-json/'>", "https://a.test/p" },
        .{ "<link rel='https://api.w.org/' href='https://a.test:444/wp-json/'>", "https://a.test/p" },
        .{ "<link rel='https://api.w.org/' href='//127.0.0.1/wp-json/'>", "https://a.test/p" },
        .{ "<link rel='https://api.w.org/' href='https://a.test@b.test/wp-json/'>", "https://a.test/p" },
        .{ "<link rel=preload href='https://b.test/_payload.json'>", "https://a.test/p" },
        .{ "<link rel=alternate type='application/json+oembed' href='/wp-json/oembed/1.0/embed?url=/wp/v2/'>", "https://a.test/p" },
        .{ "<p>Call self.__next_f.push( or __sveltekit_x, id=\"___gatsby\", &lt;script id=__NUXT_DATA__></p><!-- <div id=___gatsby> -->", "https://a.test/p" },
        .{ "<body data-sveltekit-preload-data>", "file:///etc/passwd" },
        .{ "<body data-sveltekit-preload-data>", "not a url" },
        .{ "<body data-sveltekit-preload-data", "https://a.test/" },
        .{ "", "" },
    }) |case| try expectEndpoints(case[0], case[1], "");
}

test "discovering data endpoints survives a failed allocation" {
    const Case = struct {
        fn check(gpa: Allocator) !void {
            const html = "<body data-sveltekit-x><script>self.__next_f.push([1])</script><script id=__NUXT_DATA__></script><div id=___gatsby><link rel='https://api.w.org/' href=/wp-json/>";
            const found = try discoverDataEndpoints(gpa, html, "https://a.test/p?q");
            defer freeDataEndpoints(gpa, found);
            try testing.expectEqual(5, found.len);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.check, .{});
}

test "answers of data endpoints" {
    const table = "[{\"post\":1},{\"title\":2,\"body\":3},\"Story\",\"" ++ filler ++ "\"]";
    for ([_]struct { DataEndpoint.Kind, []const u8, ?[]const u8 }{
        .{ .nuxt, table, story },
        .{ .sveltekit, "{\"type\":\"data\",\"nodes\":[null,{\"type\":\"skip\"},{\"type\":\"data\",\"data\":" ++ table ++ ",\"uses\":{}}]}\n", story },
        .{ .sveltekit, "{\"type\":\"data\",\"nodes\":[{\"type\":\"data\",\"data\":[{\"p\":1},[\"Promise\",2],1]}]}\n{\"type\":\"chunk\",\"id\":1,\"data\":" ++ table ++ "}\n", story },
        .{ .sveltekit, "{\"type\":\"redirect\",\"location\":\"/login\"}", null },
        .{ .gatsby, "{\"path\":\"/a/\",\"result\":{\"data\":{\"markdownRemark\":{\"title\":\"Story\",\"html\":\"" ++ filler ++ "\"}}}}", story },
        .{ .gatsby, "{\"result\":{\"data\":{\"mdx\":{\"title\":\"Story\",\"body\":\"var _excluded = []; function _extends() {} " ++ filler ++ "\"}}}}", null },
        .{ .next_app, "0:[\"$\",\"main\",null,{\"children\":[[\"$\",\"h1\",null,{\"children\":\"Story\"}],[\"$\",\"p\",null,{\"children\":\"" ++ filler ++ "\"}]]}]\n", story },
        .{ .wordpress, "[{\"title\":{\"rendered\":\"Story\"},\"content\":{\"rendered\":\"<p>" ++ filler ++ "</p>\",\"protected\":false}}]", story },
        .{ .wordpress, "{\"title\":{\"rendered\":\"A &amp; B\"},\"content\":{\"rendered\":\"secret\",\"protected\":true}}", "<main><h1>A &amp; B</h1></main>" },
        .{ .wordpress, "[{\"title\":{\"rendered\":\"A\"},\"link\":\"https://a.test/?a&b\",\"excerpt\":{\"rendered\":\"<p>x</p>\"}},{\"title\":{\"rendered\":\"B\"}}]", "<main><article><h2><a href=\"https://a.test/?a&amp;b\">A</a></h2><p>x</p></article><article><h2><a href=\"\">B</a></h2></article></main>" },
        .{ .wordpress, "[]", null },
        .{ .wordpress, "{\"code\":\"rest_no_route\",\"message\":\"No route\",\"data\":{\"status\":404}}", null },
        .{ .gatsby, "<!doctype html><title>Not found</title>", null },
        .{ .nuxt, "<html>", null },
        .{ .next_app, "<!doctype html><p>" ++ filler, null },
    }) |case| {
        var arena = testArena();
        defer arena.deinit();
        const found = try endpointToHtml(arena.allocator(), case[0], case[1]);
        errdefer std.debug.print("{t}: {s}\n", .{ case[0], case[1] });
        if (case[2]) |text| try testing.expectEqualStrings(text, found orelse return error.NothingRestored) else try testing.expectEqual(null, found);
    }
}

fn expectFeed(xml: []const u8, expected: ?[]const u8) !void {
    var arena = testArena();
    defer arena.deinit();
    errdefer std.debug.print("{s}\n", .{xml});
    const found = try endpointToHtml(arena.allocator(), .feed, xml);
    if (expected) |html| try testing.expectEqualStrings(html, found orelse return error.NothingRestored) else try testing.expectEqual(null, found);
}

test "a page names the feed that lists it" {
    const atom = "<link rel=\"alternate\" type=\"application/atom+xml\" title=\"Atom Feed\" href=\"https://a.test/tags/zig/feed\" />";
    for ([_][3][]const u8{
        .{ atom, "https://a.test/tags/zig", "feed https://a.test/tags/zig/feed\n" },
        .{ atom, "https://a.test/tags/ZIG/", "feed https://a.test/tags/zig/feed\n" },
        .{ "<LINK HREF='feed.xml?a=1&amp;b=2' TYPE='application/rss+xml; charset=utf-8' REL='home Alternate'>", "https://a.test/blog/", "feed https://a.test/blog/feed.xml?a=1&b=2\n" },
        .{ "<link type=application/rss+xml rel=alternate href=/index.xml>", "http://a.test:8080", "feed http://a.test:8080/index.xml\n" },
        .{ "<link rel=alternate type=application/atom+xml href=/r/releases.atom>", "https://a.test/r/releases", "feed https://a.test/r/releases.atom\n" },
        .{ "<link rel=alternate type=application/rss+xml href='/tags/日本/feed'>", "https://a.test/tags/%e6%97%a5%E6%9C%AC", "feed https://a.test/tags/%E6%97%A5%E6%9C%AC/feed\n" },
        .{ "<link rel=alternate type=application/rss+xml href='/s.rss?q=zig'>", "https://a.test/s?q=zig", "feed https://a.test/s.rss?q=zig\n" },
        // The first one, after the data of a framework.
        .{ "<link rel=alternate type=application/rss+xml href=/feed/><link rel=alternate type=application/rss+xml href=/comments/>" ++
            "<link rel='https://api.w.org/' href=/wp-json/>", "https://a.test/", "wordpress https://a.test/wp-json/wp/v2/posts?per_page=20&_fields=title,excerpt,link,date\nfeed https://a.test/feed/\n" },
        // The feed of the site or of another part of it.
        .{ "<link rel=alternate type=application/rss+xml href=/feed.xml>", "https://a.test/posts/zig", "" },
        .{ "<link rel=alternate type=application/rss+xml href=/blog/feed.xml>", "https://a.test/", "" },
        .{ "<link rel=alternate type=application/rss+xml href=/tags/ziggy/feed>", "https://a.test/tags/zig", "" },
        .{ atom, "https://a.test/tags/zig?page=2", "" },
        // Another origin.
        .{ "<link rel=alternate type=application/atom+xml href=https://b.test/feed>", "https://a.test/", "" },
        .{ "<link rel=alternate type=application/atom+xml href=//127.0.0.1/feed>", "https://a.test/", "" },
        .{ "<link rel=alternate type=application/atom+xml href=http://a.test/feed>", "https://a.test/", "" },
        .{ "<link rel=alternate type=application/atom+xml href=https://a.test:444/feed>", "https://a.test/", "" },
        .{ "<link rel=alternate type=application/atom+xml href=https://a.test@b.test/feed>", "https://a.test/", "" },
        .{ "<link rel=alternate type=application/atom+xml href=file:///feed>", "https://a.test/", "" },
        // No feed.
        .{ "<link rel=self type=application/atom+xml href=/feed>", "https://a.test/", "" },
        .{ "<link rel=alternate type=text/html hreflang=ja href=/ja>", "https://a.test/", "" },
        .{ "<!-- " ++ atom ++ " --><script>'" ++ atom ++ "'</script>", "https://a.test/tags/zig", "" },
    }) |case| try expectEndpoints(case[0], case[1], case[2]);
}

test "Atom feeds" {
    // The shape of the feeds of tags on Qiita.
    try expectFeed(
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<feed xml:lang="ja-JP" xmlns="http://www.w3.org/2005/Atom">
        \\  <id>tag:a.test,2005:/tags/zig/feed</id>
        \\  <link rel="self" type="application/atom+xml" href="https://a.test/tags/zig/feed"/>
        \\  <title>ZIGの新着記事</title>
        \\  <description>説明</description>
        \\  <link>https://a.test/tags/zig</link>
        \\  <entry>
        \\    <published>2026-12-26T16:52:21+09:00</published>
        \\    <updated>2026-12-27T00:00:00+09:00</updated>
        \\    <link rel="alternate" type="text/html" href="https://a.test/items/1?a=1&amp;b=2"/>
        \\    <url>https://a.test/items/1</url>
        \\    <title>Vec&lt;T&gt; &amp; タプル</title>
        \\    <content type="text">はじめに
        \\
        \\a &lt; b のとき...</content>
        \\    <author>
        \\      <name>alice</name><uri>https://a.test/alice</uri>
        \\    </author>
        \\  </entry>
        \\  <entry><title type="html">&lt;b&gt;Two&lt;/b&gt; &amp;amp; three</title><updated>2026-12-25</updated><link rel="edit" href="/edit"/><link href='/items/2'/><source><title>Other</title></source></entry>
        \\</feed>
    , "<main><h1>ZIGの新着記事</h1><article><h2><a href=\"https://a.test/items/1?a=1&amp;b=2\">Vec&lt;T&gt; &amp; タプル</a></h2><p>2026-12-26T16:52:21+09:00 alice</p>" ++
        "<p>はじめに</p><p>a &lt; b のとき...</p></article><article><h2><a href=\"/items/2\"> Two  &amp; three</a></h2><p>2026-12-25</p></article></main>");
    // Markup inside the XML, and an entry of its own shows all of its content.
    try expectFeed("<feed><entry><title>A</title><summary>short</summary><content type='xhtml'><div xmlns='x'><p class='c'>long <em>text</em></p></div></content></entry></feed>", "<main><article><h2>A</h2><div><p>long <em>text</em></p></div></article></main>");
    // An image is no text.
    try expectFeed("<feed><entry><title>A</title><content type='image/png'>iVBORw0KGgo</content></entry></feed>", "<main><article><h2>A</h2></article></main>");
}

test "RSS feeds" {
    try expectFeed(
        \\<?xml version="1.0"?>
        \\<!DOCTYPE rss PUBLIC "-//Netscape Communications//DTD RSS 0.91//EN" "http://my.netscape.com/publish/formats/rss-0.91.dtd">
        \\<rss version="2.0"><channel>
        \\  <title>News</title><atom:link href="https://a.test/feed" rel="self"/><link>https://a.test/</link><image><title>Logo</title></image>
        \\  <item><title><![CDATA[Q&#038;A <soon>]]></title><link>https://a.test/1</link><pubDate>Fri, 25 Dec 2026 00:00:00 +0000</pubDate>
        \\    <dc:creator><![CDATA[Bob]]></dc:creator><media:title>photo</media:title>
        \\    <description><![CDATA[<p>One &amp; two</p>]]></description><content:encoded><![CDATA[<p>All of it</p>]]></content:encoded></item>
        \\  <item><title>Plain</title><guid>https://a.test/2</guid><description>Tom &amp;amp; Jerry &#x65E5;&#26412;&nbsp;1 &lt; 2</description></item>
        \\  <item><guid isPermaLink="false">id-3</guid><description>No title</description></item>
        \\  <item><link>https://a.test/4</link><description/><content:encoded>Only content</content:encoded></item>
        \\  <item><link>https://a.test/5</link></item>
        \\</channel></rss>
    , "<main><h1>News</h1><article><h2><a href=\"https://a.test/1\">Q&#038;A &lt;soon></a></h2><p>Fri, 25 Dec 2026 00:00:00 +0000 Bob</p><p>One &amp; two</p></article>" ++
        "<article><h2><a href=\"https://a.test/2\">Plain</a></h2><p>Tom &amp; Jerry 日本&nbsp;1 &lt; 2</p></article><article><p>No title</p></article>" ++
        "<article><h2><a href=\"https://a.test/4\">https://a.test/4</a></h2><p>Only content</p></article></main>");
    // RSS 1.0 keeps its items beside the channel.
    try expectFeed("\xEF\xBB\xBF<rdf:RDF><channel><title>T</title><items><rdf:Seq/></items></channel><item><title>A</title><link>https://a.test/1</link><dc:date>2026-12-25</dc:date></item></rdf:RDF>", "<main><h1>T</h1><article><h2><a href=\"https://a.test/1\">A</a></h2><p>2026-12-25</p></article></main>");
}

test "a feed cannot bring scripts or change the page around it" {
    for ([_][2][]const u8{
        .{ "a<script>alert(1)</script><style>p{}</style><SVG onload=x><p>s</p></SVG>b</p>", "ab" },
        .{ "<p onclick=\"x('>')\" style=a>t</p></article></main>", "<p>t</p>" },
        .{ "<a href=\"javascript:alert(1)\">x</a><a href='&#106;avascript:x'>y</a><a href='/z?\"><script>'>z</a>", "xy<a href=\"/z?&quot;&gt;&lt;script&gt;\">z</a>" },
        .{ "<img src=/i.png alt='\"q' onerror=x><img src=data:x><br/>", "<img src=\"/i.png\" alt=\"&quot;q\"><br>" },
        .{ "<pre><b>x</pre>y<ul><li>z", "<pre><b>x</b></pre>y<ul><li>z</li></ul>" },
        .{ "<!-- <p>no</p> -->1 < 2 <!x>&lt;script&gt;<p", "1 &lt; 2 &lt;script&gt;" },
        .{ "a</p><script>never closed <p>x</p>", "a" },
    }) |case| {
        var arena = testArena();
        defer arena.deinit();
        var out: std.ArrayList(u8) = .empty;
        try appendSafe(arena.allocator(), &out, case[0]);
        try testing.expectEqualStrings(case[1], out.items);
    }
    try expectFeed("<rss><channel><title>&lt;script&gt;x&lt;/script&gt;</title><item><title>&lt;img src=x onerror=y&gt;</title><link>javascript:alert(1)</link><author>&lt;b&gt;</author></item></channel></rss>", "<main><h1>&lt;script>x&lt;/script></h1><article><h2>&lt;img src=x onerror=y></h2><p>&lt;b&gt;</p></article></main>");
    // Control characters and numbers of no character.
    try expectFeed("<rss><item><title>a&#0;&#xD800;&#x110000;&#27;&bad;&</title></item></rss>", "<main><article><h2>a\u{FFFD}\u{FFFD}\u{FFFD}\u{FFFD}&bad;&</h2></article></main>");
}

fn repeated(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    return comptime std.mem.asBytes(&@as([n][text.len]u8, @splat(text[0..text.len].*)));
}

test "broken, empty and foreign feeds are no content" {
    const item = "<item><title>A</title><description>text</description></item>";
    for ([_][]const u8{
        "",
        "   ",
        "\xEF\xBB\xBF",
        "{\"items\":[]}",
        "<!doctype html><html><title>Not found</title><p>" ++ filler ++ "</p></html>",
        "<feed><title>Nothing here yet</title></feed>",
        "<feed/>",
        "<rss><channel><title>T</title></channel></rss>",
        "<rss><channel>" ++ item,
        "<rss><channel>" ++ item ++ "</rss></channel>",
        "<rss><channel>" ++ item ++ "<item><title>cut o",
        "<rss><channel>" ++ item ++ "<item><title><![CDATA[cut",
        "<rss><channel>" ++ item ++ "<item><link href=\"cut",
        "<rss><channel>" ++ item ++ "<!-- cut",
        "<rss><channel>< x>" ++ item ++ "</channel></rss>",
        "<rss><channel><item/><item><title> </title><description> </description></item></channel></rss>",
        // Comments on the post that the page should have shown.
        "<rss><channel><title>Comments on: A</title><item><title>By: Bob</title><link>https://a.test/a/#comment-7</link><description>Nice</description></item></channel></rss>",
        // Declared entities.
        "<!DOCTYPE rss [<!ENTITY a \"aaaa\"><!ENTITY b \"&a;&a;\">]><rss><channel>" ++ item ++ "</channel></rss>",
        // Shift_JIS and ISO-2022-JP.
        "<rss><item><title>\x93\xfa\x96\x7b</title></item></rss>",
        "<rss><item><title>\x1b$BF|K\\\x1b(B</title></item></rss>",
        "<rss>" ++ @as([4000]u8, @splat('<')),
        "<rss>" ++ repeated("<a>", 1000),
        "<rss><channel>" ++ repeated("<channel>", 1000),
    }) |xml| try expectFeed(xml, null);
}

test "reading a feed survives a failed allocation" {
    const Case = struct {
        fn check(gpa: Allocator) !void {
            const link_tag = "<link rel=alternate type=application/rss+xml href=/a/feed>";
            const found = try discoverDataEndpoints(gpa, link_tag, "https://a.test/a?");
            defer freeDataEndpoints(gpa, found);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const html = try endpointToHtml(arena.allocator(), found[0].kind, "<rss><channel><item><title>A</title><description>&lt;p&gt;x&lt;/p&gt;</description></item></channel></rss>");
            try testing.expectEqualStrings("<main><article><h2>A</h2><p>x</p></article></main>", html.?);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.check, .{});
}

test "broken state is no content" {
    for ([_][]const u8{
        "<script>window.__NUXT__=(function(a",                      "<script>window.__NUXT__=(function(a)</script>", "<script>window.__NUXT__=(function(a){return</script>",
        "<script>window.__NUXT__=(function(a){return {}}</script>", "<script>__INITIAL_STATE__=</script>",           "<script>__INITIAL_STATE__={a:\"x\\</script>",
        "<script>__INITIAL_STATE__={a:-}</script>",                 "<script>__INITIAL_STATE__=[[[[</script>",       "<script id=__NUXT_DATA__>[5]</script>",
        "<script id=__NUXT_DATA__>[[\"Set\"],{]</script>",          "<script",                                       "<script>x.streamController.enqueue(\"[[-5,0]]",
        "<script data-sveltekit-fetched>{\"body\":\"5\"}</script>", "",                                              "<script>__INITIAL_STATE__=" ++ @as([1000]u8, @splat('[')) ++ "</script>",
    }) |html| try expectState(html, null);
}
