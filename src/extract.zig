//! HTML to Markdown for the main content of a page.
//!
//! The page is parsed once. One walk over the tree removes boilerplate and
//! records how much text and link text each element holds; the densest part is
//! then written as Markdown. Only when that leaves little text does the content
//! that the page ships as data (`rsc.zig`) take its place.

const std = @import("std");
const scan = @import("scan.zig");
const vocabulary = @import("vocabulary.zig");
const lxb = @import("c_lexbor.zig");
const metadata = @import("metadata.zig");
const plain_tree = @import("plain_tree.zig");
const rsc = @import("rsc.zig");
const sns = @import("sns.zig");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;
const isWithin = @import("url.zig").isWithin;

const Allocator = std.mem.Allocator;
const Node = lxb.Node;
const Tag = lxb.Tag;

pub const Error = lxb.Document.Error;

pub const Options = struct {
    /// Final address of the page; relative links are resolved against it.
    url: []const u8 = "",
    /// Content-Type header, for the character encoding of non-UTF-8 pages.
    content_type: []const u8 = "",
    /// Write the title of an article or a thread above its text. Without it the
    /// title is only in `ExtractResult.title`.
    keep_title: bool = false,
    /// When set, populated with page metadata from the same parsed DOM.
    /// The caller owns the returned `Metadata` and must call `deinit`.
    metadata_out: ?*?metadata.Metadata = null,
};

/// Extract the main content of `html`. `title` and `markdown` of the result
/// belong to `gpa`; release them with `deinit`.
///
/// `text_len` counts the visible characters of the Markdown without white space
/// and link targets. `used_rsc` tells that the content came from page data
/// (React Server Components, `__NEXT_DATA__` or JSON-LD) instead of the markup.
pub fn extract(gpa: Allocator, html: []const u8, options: Options) Error!types.ExtractResult {
    if (isJson(options.content_type)) return jsonBlock(gpa, html);
    // An article about YouTube may quote the same script.
    const on_youtube = if (hostOf(options.url)) |host| isWithin(host, "youtube.com") else options.url.len == 0;
    if (on_youtube) {
        if (try sns.extractYouTubeFromHtml(gpa, html)) |video| return video;
    }

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var marks = scan.marksOf(html);
    const source = if (!marks.is_plain_utf8 and needsDecoding(html)) try lxb.decodeToUtf8(arena, html, options.content_type) else html;
    if (!marks.is_plain_utf8) marks = scan.marksOf(source);
    var data: PageData = .{};
    const dom = try renderPage(gpa, arena, source, marks, options, &data);
    errdefer if (options.metadata_out) |out| if (out.*) |m| {
        m.deinit();
        out.* = null;
    };

    var best = dom;
    var used_data = false;
    const sparse = dom.size.weight < sparse_page;
    // The decoders need many times the size of their input; free that after each.
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (data.json_ld.items) |json| {
        // A summary of the page may stand in for markup only when that shows little.
        const candidate = try (if (sparse) rsc.jsonLdToHtml(scratch.allocator(), json) else rsc.jsonLdArticleToHtml(scratch.allocator(), json)) orelse continue;
        // Behind a teaser the full article may still be in the metadata.
        if (sparse or candidate.len > 3 * dom.size.weight)
            used_data = try takeLonger(arena, &scratch, candidate, options, &best) or used_data;
    }
    if (sparse) for ([_]*const fn (Allocator, []const u8) Error!?[]const u8{ flightOf, nextDataOf, rsc.stateToHtml }) |decode| {
        if (try decode(scratch.allocator(), source)) |candidate|
            used_data = try takeLonger(arena, &scratch, candidate, options, &best) or used_data;
        _ = scratch.reset(.free_all);
    };

    const title = try gpa.dupe(u8, if (best.title.len > 0) best.title else dom.title);
    errdefer gpa.free(title);
    return .{
        .title = title,
        .markdown = try gpa.dupe(u8, best.markdown),
        .text_len = best.size.chars,
        .heading_count = best.headings,
        .repeated_words = best.repeated_words,
        .used_rsc = used_data,
        .paywalled = data.paywalled,
        .defect = if (isAccessWall(options.url, if (dom.title.len > 0) dom.title else best.title, best))
            .blocked
        else if (best.is_remnant)
            .thin
        else
            defectOf(best.size, !best.is_whole and data.scripts > 0 and html.len > 8 * best.size.weight and
                // Page data may hold the frame of a list whose entries a script fetches.
                (!used_data or !hasSentence(best.markdown))),
    };
}

pub fn deinit(gpa: Allocator, result: types.ExtractResult) void {
    gpa.free(result.title);
    gpa.free(result.markdown);
}

/// Whether the URL has no path, query or fragment.
fn isFrontPage(url: []const u8) bool {
    const at = scan.find(url, "://") orelse return false;
    const rest = url[at + 3 ..];
    const end = std.mem.findAny(u8, rest, "/?#") orelse return true;
    return std.mem.eql(u8, rest[end..], "/");
}

/// Whether the path is one plain word, as in `/science/`. Articles have dates, numbers or a title there.
fn isSectionPage(url: []const u8) bool {
    const at = scan.find(url, "://") orelse return false;
    const rest = url[at + 3 ..];
    const path = std.mem.trim(u8, rest[std.mem.findScalar(u8, rest, '/') orelse return false ..], "/");
    if (path.len == 0 or path.len > 16) return false;
    return for (path) |c| {
        if (!std.ascii.isAlphabetic(c)) break false;
    } else true;
}

pub fn isJson(content_type: []const u8) bool {
    const essence = std.mem.trim(u8, std.mem.sliceTo(content_type, ';'), " ");
    return std.ascii.endsWithIgnoreCase(essence, "/json") or std.ascii.endsWithIgnoreCase(essence, "+json");
}

/// A JSON body keeps its bytes; the fence tells the reader that it is data.
fn jsonBlock(gpa: Allocator, body: []const u8) Allocator.Error!types.ExtractResult {
    const json = std.mem.trim(u8, body, " \t\r\n\u{FEFF}");
    const is_empty = for ([_][]const u8{ "", "{}", "[]", "null", "\"\"" }) |nothing| {
        if (std.mem.eql(u8, json, nothing)) break true;
    } else false;
    const title = try gpa.dupe(u8, "");
    errdefer gpa.free(title);
    return .{
        .title = title,
        .markdown = if (is_empty) try gpa.dupe(u8, "") else try std.mem.concat(gpa, u8, &.{ "```json\n", json, "\n```\n" }),
        .text_len = if (is_empty) 0 else measure(json).chars,
        .heading_count = 0,
        .used_rsc = false,
        .defect = if (is_empty) .empty else .none,
    };
}

/// Sites that answer 200 with a login form or a refusal in place of the page.
const Wall = struct {
    hosts: []const []const u8,
    /// Addresses that show nothing but the wall.
    paths: []const []const u8,
    /// Lower case; how a line of the wall starts.
    phrases: []const []const u8 = &.{},
    /// Found in the title only when the post itself was served.
    post_titles: []const []const u8 = &.{},
};

const walls = [_]Wall{
    .{
        .hosts = &.{ "x.com", "twitter.com" },
        .paths = &.{ "/login", "/i/flow/", "/i/jf/onboarding/", "/account/access" },
        .phrases = &.{
            "log in to x",   "log in to twitter",
            "sign in to x",  "something went wrong",
            "happening now", "javascript is not available",
            "xにログイン",
            "問題が発生しました",
            "「いま」起きていること",
            "すべての話題が、ここに",
        },
        .post_titles = &.{ " on X: ", " on Twitter: ", "さん: 「" },
    },
    .{
        .hosts = &.{"reddit.com"},
        .paths = &.{ "/login", "/account/login", "/register" },
        .phrases = &.{
            "please log in",                           "log in to reddit",
            "you've been blocked by network security",
            "you’ve been blocked by network security",
            "whoa there, pardner",                     "prove your humanity",
            "to continue, log in",
            "オールド reddit を使用するにはログイン",
        },
        .post_titles = &.{ " : r/", " : " },
    },
    .{ .hosts = &.{ "consent.youtube.com", "consent.google.com" }, .paths = &.{"/"} },
};

/// Text weight above which a page holds more than a wall.
const max_wall = 1500;

/// Whether the page is one of the `walls`. A login button next to a post is not
/// one: the phrase must start a line of a short page that shows no post.
fn isAccessWall(url: []const u8, title: []const u8, page: Rendered) bool {
    const host = hostOf(url) orelse return false;
    const after_host = url[@intFromPtr(host.ptr) - @intFromPtr(url.ptr) + host.len ..];
    const path = after_host[std.mem.findAny(u8, after_host, "/?#") orelse after_host.len ..];
    for (walls) |wall| {
        for (wall.hosts) |name| {
            if (isWithin(host, name)) break;
        } else continue;
        for (wall.paths) |start| if (std.mem.startsWith(u8, path, start)) return true;
        if (page.size.weight > max_wall) return false;
        for (wall.post_titles) |mark| if (scan.find(title, mark) != null) return false;
        if (startsWithAny(title, wall.phrases)) return true;
        var lines = std.mem.tokenizeScalar(u8, page.markdown, '\n');
        while (lines.next()) |line| if (startsWithAny(std.mem.trimStart(u8, line, "#*->[ "), wall.phrases)) return true;
        return false;
    }
    return false;
}

fn startsWithAny(text: []const u8, phrases: []const []const u8) bool {
    for (phrases) |phrase| if (std.ascii.startsWithIgnoreCase(text, phrase)) return true;
    return false;
}

/// `is_shell`: the page is mostly scripts and markup, so a short text is more
/// likely a loading or challenge screen than a short page. That holds before
/// scripts have run; `judge.zig` accepts some `.thin` pages that a browser drew.
fn defectOf(size: Size, is_shell: bool) types.FailKind {
    if (size.weight == 0) return .empty;
    return if (size.weight < 40 or (size.weight < 200 and is_shell)) .thin else .none;
}

/// Whether the Markdown has more than headings and the names of links.
fn hasSentence(markdown: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, markdown, '\n');
    while (lines.next()) |line| if (line[0] != '#' and measure(line).weight >= 40) return true;
    return false;
}

/// Text weight under which a page may be a shell whose content is in its data.
const sparse_page = 500;

/// `html` is in `scratch`, which is empty afterwards.
fn takeLonger(arena: Allocator, scratch: *std.heap.ArenaAllocator, html: []const u8, options: Options, best: *Rendered) Error!bool {
    defer _ = scratch.reset(.free_all);
    var ignored: PageData = .{};
    var decoded_options = options;
    decoded_options.metadata_out = null;
    const candidate = try renderPage(scratch.allocator(), scratch.allocator(), html, scan.marksOf(html), decoded_options, &ignored);
    if (candidate.size.weight * 2 <= best.size.weight * 3) return false;
    best.* = candidate;
    best.title = try arena.dupe(u8, candidate.title);
    best.markdown = try arena.dupe(u8, candidate.markdown);
    return true;
}

fn flightOf(arena: Allocator, html: []const u8) Error!?[]const u8 {
    var payload: std.ArrayList(u8) = .empty;
    try rsc.appendFlight(arena, &payload, html);
    return rsc.flightToHtml(arena, payload.items);
}

fn nextDataOf(arena: Allocator, html: []const u8) Error!?[]const u8 {
    var scripts: RawTexts = .{ .html = html };
    while (scripts.next()) |raw| {
        if (scan.find(raw.tag, "__NEXT_DATA__") != null) return rsc.nextDataToHtml(arena, html[raw.start..raw.end]);
    }
    return null;
}

pub fn needsDecoding(html: []const u8) bool {
    if (scan.marksOf(html).is_plain_utf8) return false;
    // ISO-2022-JP is made of ASCII bytes only; its escape sequences give it away.
    return !std.unicode.utf8ValidateSlice(html) or scan.find(html, "\x1b$") != null;
}

/// Content that scripts carry, collected during the walk. Slices point into the
/// parsed document until `renderPage` copies them to the arena.
const PageData = struct {
    json_ld: std.ArrayList([]const u8) = .empty,
    /// Number of executable scripts.
    scripts: usize = 0,
    paywalled: bool = false,
};

const Rendered = struct {
    title: []const u8,
    markdown: []const u8,
    size: Size,
    headings: usize,
    repeated_words: usize = 0,
    /// The page has much more text than the few words written, or those are from
    /// a window over the page.
    is_remnant: bool = false,
    /// The page names these few words as the whole text of an article.
    is_whole: bool = false,
};

fn renderPage(gpa: Allocator, arena: Allocator, html: []const u8, marks: scan.Marks, options: Options, data: *PageData) Error!Rendered {
    const url = options.url;
    const doc = try parseMarked(html, marks);
    defer doc.deinit();
    const collected_meta: ?metadata.Metadata = if (options.metadata_out) |out| meta: {
        const m = try metadata.extractFromDoc(gpa, doc, url);
        out.* = m;
        break :meta m;
    } else null;
    errdefer if (options.metadata_out) |out| if (out.*) |m| {
        m.deinit();
        out.* = null;
    };
    if (doc.notes.may_have_segments or marks.has_dollar_r and hasStreamCall(html)) try placeStreamedSegments(arena, doc, html);
    if (doc.notes.may_have_programs) dropPrograms(doc);

    var page: Page = .init(arena, doc, data);
    page.kind = if (collected_meta) |m| m.page_type else metadata.classify(metadata.collect(doc, url));
    page.is_front = isFrontPage(url);
    page.is_section = isSectionPage(url);
    page.html = html;
    page.keep_title = options.keep_title or switch (page.kind) {
        .article, .forum => page.is_front,
        // The name of a list or a product is a part of what the page says.
        else => true,
    };
    try page.analyze();
    if (page.dropped_teasers and page.isHub()) {
        page.keep_teasers = true;
        try page.analyze();
    }
    var writer: Writer = try .init(arena, &page, url);
    try writer.writeRoot(try page.joinSections(try page.trimmedRoot(&writer)));

    var size = writer.size();
    if (size.weight < sparse_page and page.fallback_text >= sparse_page and page.fallback_text > 2 * size.weight) {
        // Forum software in particular gives readers without scripts the whole thread.
        page.keep_fallback = true;
        try page.analyze();
        writer = try .init(arena, &page, url);
        try writer.writeRoot(try page.joinSections(try page.trimmedRoot(&writer)));
        size = writer.size();
    }
    if (size.weight < sparse_page and page.concealed_text >= sparse_page) {
        // The whole page waits for a script to show it.
        page.reveal = true;
        try page.analyze();
        writer = try .init(arena, &page, url);
        try writer.writeRoot(try page.joinSections(try page.trimmedRoot(&writer)));
        size = writer.size();
    }
    if (size.weight < 200 and !page.is_whole) {
        // The class names may have misled: keep what only they marked as noise,
        // and side columns, as long as that is not just links.
        page.relaxed = true;
        try page.analyze();
        const root = try page.contentRoot();
        if (statOf(root)) |stat| if (stat.text - stat.link >= 200) {
            writer = try .init(arena, &page, url);
            try writer.writeRoot(root);
            size = writer.size();
        };
        // A shop may name its list after related goods, or hide it until a script has run. The
        // goods are links, so prices tell them from a menu.
        for ([_]bool{ false, true }) |shows_main| {
            if (size.weight >= 200) break;
            page.shows_main = shows_main;
            try page.analyze();
            const list = try page.contentRoot();
            if (pricesUnder(list) < min_prices) continue;
            writer = try .init(arena, &page, url);
            try writer.writeRoot(list);
            size = writer.size();
        }
    }
    const title = try writer.pageTitle();
    return .{
        .title = title,
        .markdown = writer.out.items,
        .size = size,
        .headings = writer.heading_count,
        .repeated_words = writer.repeated.words,
        .is_remnant = !page.is_whole and page.isRemnant(writer.out.items, writer.repeated.words),
        .is_whole = page.is_whole,
    };
}

const min_prices = 3;

fn pricesUnder(root: *Node) usize {
    var count: usize = 0;
    var walk: Walk = .init(root);
    while (walk.next()) |node| {
        if (node.type == .text) {
            const text = std.mem.trim(u8, node.data(), " \t\r\n");
            if (text.len > 0 and text.len < 24 and metadata.isPrice(text)) count += 1;
        } else if (statOf(node) == null) walk.skip = true;
    }
    return count;
}

/// Markdown of `nodes`, elements of `doc` in document order, for a caller who
/// asked for them: nothing is taken for boilerplate. An element inside one that
/// is already written is left out. The result belongs to `gpa`.
pub fn renderNodes(gpa: Allocator, doc: lxb.Document, nodes: []const *Node, url: []const u8) Error![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var data: PageData = .{};
    var page: Page = .init(arena, doc, &data);
    page.keep_all = true;
    try page.analyze();
    var writer: Writer = try .init(arena, &page, url);
    var written: std.AutoHashMapUnmanaged(*Node, void) = .empty;
    next: for (nodes) |node| {
        var around = node.parent;
        while (around) |outer| : (around = outer.parent) if (written.contains(outer)) continue :next;
        try written.put(arena, node, {});
        try writer.write(node, 0);
        try writer.flush();
    }
    if (writer.out.items.len > 0) try writer.out.append(arena, '\n');
    return gpa.dupe(u8, writer.out.items);
}

// ---------------------------------------------------------------------------
// Large scripts

/// Bytes from which the body of a script, style sheet, or inline SVG stays out
/// of the DOM tree. Neither extraction nor metadata reads them.
const large_script = 256;

extern "c" fn lxb_html_document_parse_chunk_begin(document: *anyopaque) lxb.Status;
extern "c" fn lxb_html_document_parse_chunk(document: *anyopaque, html: [*]const u8, size: usize) lxb.Status;
extern "c" fn lxb_html_document_parse_chunk_end(document: *anyopaque) lxb.Status;

/// Parse the page with non-data scripts, style sheets, and inline SVGs empty.
/// JSON-LD and MathJax formulas are kept because they are read from the tree.
pub fn parseLean(html: []const u8) Error!lxb.Document {
    return parseMarked(html, scan.marksOf(html));
}

fn parseMarked(html: []const u8, marks: scan.Marks) Error!lxb.Document {
    return try parsePlain(html, marks) orelse parseAny(html);
}

/// Null when the page needs the full rules of HTML.
fn parsePlain(html: []const u8, marks: scan.Marks) Error!?lxb.Document {
    const gpa = std.heap.c_allocator;
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    var doc: lxb.Document = .{ .raw = undefined, .plain = arena };
    errdefer doc.deinit();
    const root = try plain_tree.parse(arena.allocator(), html, marks, &doc.notes, RawTexts) orelse {
        doc.deinit();
        return null;
    };
    doc.raw = @ptrCast(root);
    return doc;
}

/// For tests: whether the tree of `plain_tree.zig` is the one of lexbor.
const Likeness = enum { no_plain, same, different };

fn sameTrees(html: []const u8) Error!Likeness {
    const plain = try parsePlain(html, scan.marksOf(html)) orelse return .no_plain;
    defer plain.deinit();
    const full = try parseAny(html);
    defer full.deinit();
    return if (isSameTree(plain.root(), full.root())) .same else .different;
}

fn isSameTree(plain: *Node, full: *Node) bool {
    if (plain.type != full.type) return false;
    if (plain.element()) |element| {
        const other = full.element().?;
        var length: usize = 0;
        const name = (lxb_dom_element_local_name(other, &length) orelse return false)[0..length];
        const custom = 1 << 63;
        if (if (plain.local_name >= custom) plain.local_name != std.hash.Wyhash.hash(0, name) | custom else plain.local_name != full.local_name) return false;
        var a = element.plainAttrs();
        var b = other.first_attr;
        while (true) : ({
            a = a.?.next;
            b = b.?.next;
        }) {
            while (b) |unread| : (b = unread.next) if (plain_tree.attrId(localName(unread)) != null) break;
            const attr = a orelse break;
            const twin = b orelse return false;
            const id = twin.node.local_name;
            for ([_]usize{ lxb.attr_class, lxb.attr_id, lxb.attr_href, lxb.attr_alt, lxb.attr_style }) |fixed| {
                if ((attr.id == fixed) != (id == fixed)) return false;
            }
            if (!std.mem.eql(u8, attr.value, twin.value())) return false;
            if (!std.mem.eql(u8, attr.name, localName(twin))) return false;
        }
        if (b != null) return false;
    } else if (!std.mem.eql(u8, plain.data(), full.data())) return false;
    // Lexbor opens formatting elements again inside of a text area, against the standard.
    if (full.type == .element and full.tag() == .textarea) return std.mem.eql(u8, firstText(plain), firstText(full));
    var a = plain.first_child;
    var b = full.first_child;
    while (true) {
        while (b) |node| : (b = node.next) if (node.type != .document_type) break;
        const child = a orelse return b == null;
        if (!isSameTree(child, b orelse return false)) return false;
        a = child.next;
        b = b.?.next;
    }
}

fn firstText(node: *Node) []const u8 {
    var at = node;
    while (at.first_child) |child| at = child;
    return at.data();
}

fn localName(attr: *lxb.Attr) []const u8 {
    var length: usize = 0;
    return (lxb_dom_attr_local_name_noi(attr, &length) orelse return "")[0..length];
}
extern "c" fn lxb_dom_attr_local_name_noi(attr: *lxb.Attr, len: *usize) ?[*]const u8;

fn parseAny(html: []const u8) Error!lxb.Document {
    var doc: ?lxb.Document = null;
    errdefer if (doc) |started| started.deinit();
    var fed: usize = 0;
    var texts: RawTexts = .{ .html = html };
    while (texts.next()) |raw| {
        if (!RawTexts.isDropped(raw, html)) continue;
        if (doc == null) {
            doc = try .parse("");
            if (lxb_html_document_parse_chunk_begin(doc.?.raw) != lxb.status_ok) return error.ParseFailed;
        }
        if (lxb_html_document_parse_chunk(doc.?.raw, html[fed..].ptr, raw.start - fed) != lxb.status_ok) return error.ParseFailed;
        if (raw.is_unclosed and lxb_html_document_parse_chunk(doc.?.raw, "</iframe>", 9) != lxb.status_ok) return error.ParseFailed;
        fed = raw.end;
    }
    const lean = doc orelse return .parse(html);
    if (lxb_html_document_parse_chunk(lean.raw, html[fed..].ptr, html.len - fed) != lxb.status_ok or
        lxb_html_document_parse_chunk_end(lean.raw) != lxb.status_ok) return error.ParseFailed;
    return lean;
}

/// The scripts, style sheets, and inline SVGs in the source of a page.
const RawTexts = struct {
    html: []const u8,
    at: usize = 0,

    /// `tag` is the start tag without its brackets; the text is `html[start..end]`.
    pub const RawText = struct {
        tag: []const u8,
        start: usize,
        end: usize,
        is_script: bool,
        is_unclosed: bool = false,
        /// Whether there is a `<!--` in it, once somebody has looked.
        has_comment: ?bool = null,
    };

    pub fn isDropped(raw: RawText, html: []const u8) bool {
        if (raw.is_unclosed) return true;
        if (raw.end - raw.start < large_script) return false;
        return !raw.is_script or scan.find(raw.tag, "ld+json") == null and scan.find(raw.tag, "math/tex") == null and
            !(raw.has_comment orelse (scan.find(html[raw.start..raw.end], "<!--") != null));
    }

    /// `<noscript><iframe /></noscript>`: no browser that runs scripts looks inside,
    /// but to a parser without them the frame would hold the rest of the page.
    pub fn isUnclosedFrame(rest: []const u8) bool {
        return std.ascii.startsWithIgnoreCase(std.mem.trimStart(u8, rest, " \t\r\n"), "</noscript");
    }

    fn isTagDelim(c: u8) bool {
        return c == ' ' or c == '\t' or c == '\r' or c == '\n' or c == '/' or c == '>';
    }

    fn next(self: *RawTexts) ?RawText {
        const html = self.html;
        while (std.mem.findScalarPos(u8, html, self.at, '<')) |open| {
            const rest = html[open + 1 ..];
            self.at = open + 1;
            if (rest.len < 4) continue;
            const c0 = rest[0];
            if (c0 == '!') {
                if (std.mem.startsWith(u8, rest, "!--")) {
                    self.at = (scan.findPos(html, open + 4, "-->") orelse return null) + 3;
                }
                continue;
            }
            const lower = c0 | 0x20;
            if (lower == 'i' and rest.len > 6 and std.ascii.startsWithIgnoreCase(rest, "iframe") and isTagDelim(rest[6])) {
                const gt = tagEnd(html, open) orelse return null;
                self.at = gt + 1;
                if (html[gt - 1] != '/' or !isUnclosedFrame(html[gt + 1 ..])) continue;
                return .{ .tag = "", .start = gt + 1, .end = gt + 1, .is_script = false, .is_unclosed = true };
            }
            if (lower != 's' and lower != 't') continue;
            const name: []const u8 = if (lower == 's') blk: {
                if (rest.len > 6 and std.ascii.startsWithIgnoreCase(rest, "script") and isTagDelim(rest[6])) break :blk "script";
                if (rest.len > 5 and std.ascii.startsWithIgnoreCase(rest, "style") and isTagDelim(rest[5])) break :blk "style";
                if (rest.len > 3 and std.ascii.startsWithIgnoreCase(rest, "svg") and isTagDelim(rest[3])) break :blk "svg";
                continue;
            } else blk: {
                if (rest.len > 8 and std.ascii.startsWithIgnoreCase(rest, "textarea") and isTagDelim(rest[8])) break :blk "textarea";
                if (rest.len > 5 and std.ascii.startsWithIgnoreCase(rest, "title") and isTagDelim(rest[5])) break :blk "title";
                continue;
            };
            const close_gt = tagEnd(html, open) orelse return null;
            const start = close_gt + 1;
            if (std.mem.eql(u8, name, "svg")) {
                // Self-closing `<svg ... />` has no body.
                const tag_body = std.mem.trimEnd(u8, html[open + 1 .. close_gt], " \t\r\n");
                if (tag_body.len > 0 and tag_body[tag_body.len - 1] == '/') {
                    self.at = start;
                    continue;
                }
                const end = findSvgEnd(html, start) orelse return null;
                self.at = end + 6;
                return .{ .tag = html[open + 1 .. close_gt], .start = start, .end = end, .is_script = false };
            }
            var end = start;
            self.at = while (scan.findPos(html, end, "</")) |close| {
                if (std.ascii.startsWithIgnoreCase(html[close + 2 ..], name)) {
                    end = close;
                    break close;
                }
                end = close + 2;
            } else return null;
            if (lower == 's') return .{ .tag = html[open + 1 .. close_gt], .start = start, .end = end, .is_script = name.len == 6 };
        }
        return null;
    }

    pub fn findSvgEnd(html: []const u8, start: usize) ?usize {
        var depth: usize = 1;
        var pos = start;
        while (std.mem.findScalarPos(u8, html, pos, '<')) |lt| {
            const rest = html[lt + 1 ..];
            pos = lt + 1;
            if (rest.len < 4) continue;
            if (rest[0] == '/' and rest.len >= 4 and std.ascii.startsWithIgnoreCase(rest[1..], "svg") and (rest.len == 4 or isTagDelim(rest[4]))) {
                depth -= 1;
                if (depth == 0) return lt;
            } else if ((rest[0] | 0x20) == 's' and rest.len > 3 and std.ascii.startsWithIgnoreCase(rest, "svg") and isTagDelim(rest[3])) {
                const gt = tagEnd(html, lt) orelse return null;
                const tag_body = std.mem.trimEnd(u8, html[lt + 1 .. gt], " \t\r\n");
                if (tag_body.len == 0 or tag_body[tag_body.len - 1] != '/') depth += 1;
                pos = gt + 1;
            }
        }
        return null;
    }

    /// The `>` that is not in the value of an attribute.
    fn tagEnd(html: []const u8, open: usize) ?usize {
        var quote: ?u8 = null;
        // Only a quote right after `=` begins a value.
        var before: u8 = 0;
        for (html[open..], open..) |c, i| {
            if (quote) |mark| {
                if (c == mark) quote = null;
            } else if (c == '>') return i else if (before == '=' and (c == '"' or c == '\'')) quote = c;
            if (!std.ascii.isWhitespace(c)) before = c;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Streamed React pages

fn hasStreamCall(html: []const u8) bool {
    var at: usize = 0;
    while (scan.findPos(html, at, "$R")) |start| : (at = start + 2) {
        const call = html[start + 2 ..];
        if (call.len >= 3 and call[1] == '(' and call[2] == '"' and std.mem.findScalar(u8, "CSR", call[0]) != null) return true;
    }
    return false;
}

/// React streams a suspended part of a page as `<div hidden id="S:0">` at the
/// end of the document and moves it into place with `$RC("B:0","S:0")` or
/// `$RS("S:1","P:1")`. Make the same moves on the parsed tree.
fn placeStreamedSegments(arena: Allocator, doc: lxb.Document, html: []const u8) Error!void {
    var ids: std.StringHashMapUnmanaged(*Node) = .empty;
    var walk: Walk = .init(doc.root());
    while (walk.next()) |node| {
        const element = node.element() orelse continue;
        const id = element.attr("id") orelse continue;
        const entry = try ids.getOrPut(arena, id);
        if (!entry.found_existing) entry.value_ptr.* = node;
    }

    var rest = html;
    while (scan.find(rest, "$R")) |call| {
        rest = rest[call + 2 ..];
        if (rest.len < 3 or !std.mem.startsWith(u8, rest[1..], "(\"")) continue;
        const kind = rest[0];
        const first, const tail = std.mem.cutScalar(u8, rest[3..], '"') orelse return;
        if (!std.mem.startsWith(u8, tail, ",\"")) continue;
        const second, _ = std.mem.cutScalar(u8, tail[2..], '"') orelse return;
        const template = ids.get(if (kind == 'S') second else first) orelse continue;
        const segment = ids.get(if (kind == 'S') first else second) orelse continue;
        if (template.tag() != .template or template == segment or isInside(template, segment)) continue;

        const last_replaced = if (kind == 'S') template else boundaryEnd(template) orelse continue;
        lxb.detach(segment);
        while (segment.first_child) |child| {
            lxb.detach(child);
            lxb.insertBefore(template, child);
        }
        var node = template;
        while (true) {
            const next = node.next;
            lxb.detach(node);
            if (node == last_replaced) break;
            node = next orelse break;
        }
    }
    // The answer may have been cut before the calls; the marks tell the places.
    var left = ids.iterator();
    while (left.next()) |entry| {
        const number = std.mem.cutPrefix(u8, entry.key_ptr.*, "S:") orelse continue;
        const segment = entry.value_ptr.*;
        if (segment.first_child == null) continue;
        for ([_][]const u8{ "P:", "B:" }) |mark| {
            const template = ids.get(try std.mem.concat(arena, u8, &.{ mark, number })) orelse continue;
            if (template.tag() != .template or template.parent == null or isInside(template, segment)) continue;
            while (segment.first_child) |child| {
                lxb.detach(child);
                lxb.insertBefore(template, child);
            }
            break;
        }
    }
}

/// The comment that ends the Suspense boundary which `template` starts.
fn boundaryEnd(template: *Node) ?*Node {
    var depth: usize = 0;
    var sibling = template.next;
    while (sibling) |node| : (sibling = node.next) {
        if (node.type != .comment) continue;
        const text = node.data();
        if (std.mem.eql(u8, text, "/$") or std.mem.eql(u8, text, "/&")) {
            if (depth == 0) return node;
            depth -= 1;
        } else if (text.len > 0 and text.len <= 2 and (text[0] == '$' or text[0] == '&')) depth += 1;
    }
    return null;
}

fn isInside(node: *Node, ancestor: *Node) bool {
    var at: ?*Node = node;
    while (at) |n| : (at = n.parent) if (n == ancestor) return true;
    return false;
}

/// A component that writes a `<script>` leaves its source as bare text when the
/// page data is turned into HTML, and so does a template that forgets the tag.
fn dropPrograms(doc: lxb.Document) void {
    var walk: Walk = .init(doc.root());
    var last: ?*Node = null;
    while (walk.next()) |node| {
        if (last) |program| lxb.detach(program);
        last = null;
        switch (node.type) {
            .text => if (isProgram(node.data())) {
                last = node;
            },
            .element => switch (node.tag()) {
                .pre, .code, .script, .style, .textarea, .noscript, .template, .svg, .math, .samp, .kbd, .tt => walk.skip = true,
                else => {},
            },
            else => {},
        }
    }
    if (last) |program| lxb.detach(program);
}

const is_program_sign: [256]bool = table: {
    var table: [256]bool = @splat(false);
    for ("(){}[];=") |c| table[c] = true;
    break :table table;
};

/// Whether a text that is not marked as code is the source of a script or a style
/// sheet: a statement for the browser, and signs of its grammar all over it.
fn isProgram(text: []const u8) bool {
    if (text.len < 40 or std.mem.findScalar(u8, text, '{') == null) return false;
    const source = std.mem.trim(u8, text, " \t\r\n");
    if (source.len < 40 or std.mem.findScalar(u8, source, '{') == null or std.mem.findScalar(u8, source, '}') == null) return false;
    var signs: usize = 0;
    for (source) |c| signs += @intFromBool(is_program_sign[c]);
    if (signs * 12 < source.len) return false;
    for ([_][]const u8{
        "function(", "function (", "=>",         "window.", "document.", "window,", "var ", "const ", "let ",
        "@media",    "@font-face", "!important", "@import",
    }) |statement| if (scan.find(source, statement) != null) return true;
    return false;
}

/// Pre-order walk over the descendants of a node, without recursion.
const Walk = struct {
    root: *Node,
    at: *Node,
    skip: bool = false,

    fn init(root: *Node) Walk {
        return .{ .root = root, .at = root };
    }

    fn next(self: *Walk) ?*Node {
        if (!self.skip) if (self.at.first_child) |child| {
            self.at = child;
            return child;
        };
        self.skip = false;
        while (self.at != self.root) {
            if (self.at.next) |sibling| {
                self.at = sibling;
                return sibling;
            }
            self.at = self.at.parent orelse return null;
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Analysis

/// What an element holds after boilerplate removal. `Node.user` points to it;
/// null there means that the element is boilerplate.
const Stat = struct {
    text: usize = 0,
    link: usize = 0,
    /// Text outside links in runs long enough to be sentences.
    prose: usize = 0,
    /// Prose that is not inside a block below this element.
    own: usize = 0,
    /// The prose of paragraphs, which are blocks with a sentence or more of their own.
    paragraphs: usize = 0,
    links: usize = 0,
    has: Has = .{},
    noise: Noise = .none,
    is_content: bool = false,
    /// Surrounds the content on pages of this kind.
    is_foreign: bool = false,
    is_person: bool = false,
    /// Not shown when the page loads.
    is_concealed: bool = false,
    /// A part of the text that opens on a click, by its class or role.
    is_panel: bool = false,
    /// Opens over the page.
    is_modal: bool = false,
    /// The same, by a class that says so. Many texts are in a `newsletter`.
    is_window: bool = false,
    /// Called a banner by a word that may also name a section of the content.
    is_section: bool = false,
    /// Counted by `Page.dropComments`, with all that it holds.
    is_counted: bool = false,
    /// All letters inside, to find a block that the page shows twice.
    said: Said = .{},

    const Has = packed struct(u16) {
        block: bool = false,
        heading: bool = false,
        h1: bool = false,
        content: bool = false,
        table: bool = false,
        th: bool = false,
        pre: bool = false,
        quote: bool = false,
        nav: bool = false,
        /// Something to fill in.
        field: bool = false,
        _: u6 = 0,
    };
};

/// What an element says: a range of the pieces of text that the walk has met, and where its links lead.
/// So nothing is read a second time unless two elements weigh the same.
const Said = struct {
    from: u32 = 0,
    to: u32 = 0,
    /// Does not change when a part is dropped.
    weight: usize = 0,

    const Piece = struct {
        text: []const u8,
        /// Where to go on when what begins here is no part of the element around it.
        skip: u32 = 0,
    };

    /// White space does not count, and neither do the elements around the words.
    fn isSame(a: Said, b: Said, pieces: []const Piece) bool {
        if (a.weight != b.weight) return false;
        var one: Reader = .{ .pieces = pieces, .at = a.from, .to = a.to };
        var other: Reader = .{ .pieces = pieces, .at = b.from, .to = b.to };
        while (true) {
            if (one.rest.len == 0 and other.rest.len == 0) {
                const has_one = one.nextPiece();
                const has_other = other.nextPiece();
                if (has_one and has_other and std.mem.eql(u8, one.rest, other.rest)) {
                    one.rest = "";
                    other.rest = "";
                    continue;
                }
            }
            const c = one.next();
            if (c != other.next()) return false;
            if (c == null) return true;
        }
    }

    const Reader = struct {
        pieces: []const Piece,
        at: usize,
        to: usize,
        rest: []const u8 = "",

        fn nextPiece(self: *Reader) bool {
            while (self.at < self.to) {
                const piece = self.pieces[self.at];
                if (piece.skip > 0 and piece.skip <= self.to) {
                    self.at = piece.skip;
                    continue;
                }
                self.at += 1;
                self.rest = piece.text;
                return true;
            }
            return false;
        }

        fn next(self: *Reader) ?u8 {
            while (true) {
                for (self.rest, 1..) |c, after| if (c > 0x20) {
                    self.rest = self.rest[after..];
                    return c;
                };
                self.rest = "";
                if (!self.nextPiece()) return null;
            }
        }
    };
};

fn statOf(node: *const Node) ?*Stat {
    return @ptrCast(@alignCast(node.user));
}

/// What class names and ids say about an element. A mark alone never removes
/// anything; `Page.isNoise` also looks at the content.
const Noise = enum(u8) {
    none,
    /// What a site adds to each of its articles. Only noise on an article page.
    companion,
    /// Buttons to pass the page on: noise when they are links, and always on an
    /// article page.
    share,
    /// Links to other pages: noise next to an article, but the content of a page
    /// that is a collection of such sections.
    teasers,
    /// Navigation: noise when it consists of links.
    links,
    /// The foot of the page: noise when it consists of links, and on an article
    /// page also when it does not.
    footer,
    /// What readers wrote. Only an article page can do without it.
    comments,
    /// Banners and dialogs: noise when short.
    banner,
    /// Text for screen readers only.
    unseen,
    /// Controls that belong to the site and never to the text.
    control,
};

/// Classes of the controls and columns around a list of products.
/// How shops begin a section of other goods.
const offer_headings = [_][]const u8{
    "people who viewed",    "people who bought", "people also",        "customers also",        "customers who",
    "others also",          "others like you",   "you may also",       "you might also",        "similar items",
    "similar products",     "explore related",   "related products",   "related items",         "related searches",
    "recently viewed",      "recommended for",   "frequently bought",  "often bought together", "sponsored",
    "shop similar",         "better together",   "variations of this", "more from ",            "complete the look",
    "compare with similar", "compare similar",   "more items to",
};
fn isForeign(kind: metadata.PageType, named: vocabulary.Facts) bool {
    return switch (kind) {
        .forum => named.has(.thread),
        .product => named.has(.shop),
        .collection, .listing => named.has(.list),
        else => false,
    };
}

/// Words of the longest text in such a window that is no content.
const max_window = 150;

const dropped_roles = std.StaticStringMap(void).initComptime(.{
    .{"navigation"}, .{"contentinfo"}, .{"dialog"},  .{"alertdialog"},   .{"menu"},
    .{"menubar"},    .{"search"},      .{"toolbar"}, .{"complementary"}, .{"tooltip"},
});

/// `LXB_TAG_LABEL`
const tag_label: Tag = @fromBackingInt(0x6f);

/// Prose of the shortest text that can be an article.
const min_article = 200;
/// Lists of links that may stand in an article without being its subject.
const max_farms = 4;

const stats_in_block = 256;

const Page = struct {
    /// Every analysis fills them again from the start.
    stats: std.ArrayList(*[stats_in_block]Stat) = .empty,
    stats_used: usize = 0,
    /// See `Said`.
    pieces: std.ArrayList(Said.Piece) = .empty,

    arena: Allocator,
    doc: lxb.Document,
    data: *PageData,
    relaxed: bool = false,
    /// Keep everything that a reader could see.
    keep_all: bool = false,
    /// Keep sections of links in the main content that have a heading.
    keep_teasers: bool = false,
    /// Such a section was removed.
    dropped_teasers: bool = false,
    scripts_read: bool = false,
    /// Formulas are in scripts.
    html: []const u8 = "",
    /// The page says about itself that it is one article.
    is_article: bool = false,
    kind: metadata.PageType = .article,
    /// Letters in `<noscript>`, and whether to read them as a part of the page.
    fallback_text: usize = 0,
    keep_fallback: bool = false,
    /// Questions have answers, and comments beside them.
    has_answers: bool = false,
    /// Elements that surround the content on a page of this kind, inner ones first.
    foreign: std.ArrayList(*Node) = .empty,
    /// Hidden elements that are written only because of the length of their text.
    revealed: std.ArrayList(*Node) = .empty,
    /// Write the title above the text, or leave it to `ExtractResult.title`.
    keep_title: bool = true,
    /// The front page of a site is a list, even when it calls itself an article.
    is_front: bool = false,
    is_section: bool = false,
    /// Elements that hold comments, inner ones first.
    comments: std.ArrayList(*Node) = .empty,
    /// What the last trimming removed, in order.
    dropped: std.ArrayList(struct { node: *Node, stat: *Stat }) = .empty,

    title: []const u8 = "",
    og_title: []const u8 = "",
    description: []const u8 = "",
    base_href: []const u8 = "",
    body: ?*Node = null,
    /// What was written last.
    root: ?*Node = null,
    h1: ?*Node = null,
    /// What is written is the `shortBody`.
    is_whole: bool = false,
    mains: std.ArrayList(*Node) = .empty,
    articles: std.ArrayList(*Node) = .empty,

    pre_depth: usize = 0,
    link_depth: usize = 0,
    heading_depth: usize = 0,
    content_depth: usize = 0,
    section_depth: usize = 0,
    concealed_depth: usize = 0,
    /// Prose in hidden elements that are no dialogs, and whether to write it.
    concealed_text: usize = 0,
    reveal: bool = false,
    /// Write what is hidden in the main content, whatever it is.
    shows_main: bool = false,

    ids: struct { hidden: ?usize, aria_hidden: ?usize, role: ?usize, itemprop: ?usize, itemtype: ?usize },

    fn init(arena: Allocator, doc: lxb.Document, data: *PageData) Page {
        return .{ .arena = arena, .doc = doc, .data = data, .ids = .{
            .hidden = doc.attrId("hidden"),
            .aria_hidden = doc.attrId("aria-hidden"),
            .role = doc.attrId("role"),
            .itemprop = doc.attrId("itemprop"),
            .itemtype = doc.attrId("itemtype"),
        } };
    }

    fn analyze(self: *Page) Error!void {
        self.h1 = null;
        self.is_whole = false;
        self.concealed_text = 0;
        self.mains.clearRetainingCapacity();
        self.articles.clearRetainingCapacity();
        self.comments.clearRetainingCapacity();
        self.foreign.clearRetainingCapacity();
        self.revealed.clearRetainingCapacity();
        self.stats_used = 0;
        self.pieces.clearRetainingCapacity();
        const root = self.doc.root();
        root.user = try self.newStat();
        defer self.scripts_read = true;
        var node = root.first_child orelse return;
        while (true) {
            if (try self.enter(node)) {
                if (node.first_child) |child| {
                    node = child;
                    continue;
                }
                try self.leave(node);
            }
            while (node.next == null) {
                node = node.parent orelse return;
                if (node == root) return;
                try self.leave(node);
            }
            node = node.next.?;
        }
    }

    /// Whether a page of 300 words or more came down to less than 40: a loading
    /// message or the labels around content that a script draws.
    fn isRemnant(self: *Page, markdown: []const u8, repeated: usize) bool {
        const words = wordsOf(markdown, max_window) + repeated;
        if (words >= max_window) return false;
        const body = self.body orelse return false;
        // All that is left is a question to the reader in a window over the page.
        var at = self.root;
        while (at) |node| : (at = node.parent) {
            if (node == body) break;
            const stat = statOf(node) orelse break;
            if (stat.has.h1 or stat.has.content or stat.is_content) break;
            if (vocabulary.of(node.element().?.attr("class") orelse "").has(.cover)) return true;
        }
        return words < 40 and wordsUnder(body) >= 300;
    }

    /// The text of an article of a few lines, such as a diary entry, when the page names
    /// that element below its title and shows little other prose. Next to it, the lists
    /// of a blog would pass for the content.
    fn shortBody(self: *Page) ?*Node {
        if (self.kind != .article or self.is_front or self.h1 == null) return null;
        const body = self.body orelse return null;
        var found: ?*Node = null;
        var walk: Walk = .init(body);
        while (walk.next()) |node| {
            if (node.type != .element) continue;
            const stat = statOf(node) orelse {
                walk.skip = true;
                continue;
            };
            if (!isTextBody(node)) continue;
            // Two of them are the entries of a list.
            if (found != null or stat.text < 80 or stat.text >= min_article or stat.link * 5 > stat.text) return null;
            found = node;
            walk.skip = true;
        }
        const node = found orelse return null;
        return if (statOf(body).?.paragraphs - @min(statOf(node).?.paragraphs, statOf(body).?.paragraphs) < min_article) node else null;
    }

    /// Whether the main content is a collection of links and not a text: what is
    /// left of it has too few sentences outside links for an article.
    fn isHub(self: *Page) bool {
        const main = self.largest(self.mains.items, self.body orelse return false) orelse return false;
        const stat = statOf(main).?;
        return stat.prose < 200 or stat.prose * 5 < stat.text * 2;
    }

    /// Whether the only word for a banner in the class or id is one that also names
    /// parts of the content: a company promotes its own services, and a shop puts
    /// the details of a product into windows that the page already holds.
    fn isSection(self: *const Page, named: vocabulary.Facts) bool {
        return !named.has(.bar) and switch (self.kind) {
            .product => self.content_depth > 0 and !named.has(.banner_but_modal),
            .service, .collection, .listing => !named.has(.banner_but_promo),
            .article, .documentation, .forum => false,
        };
    }

    fn newStat(self: *Page) Error!*Stat {
        const block = self.stats_used / stats_in_block;
        if (block == self.stats.items.len) try self.stats.append(self.arena, try self.arena.create([stats_in_block]Stat));
        const stat = &self.stats.items[block][self.stats_used % stats_in_block];
        self.stats_used += 1;
        stat.* = .{ .said = .{ .from = @intCast(self.pieces.items.len) } };
        return stat;
    }

    /// Returns whether the node is an element to look into.
    fn enter(self: *Page, node: *Node) Error!bool {
        if (node.type == .text or node.type == .cdata) {
            try self.countText(node);
            return false;
        }
        const element = node.element() orelse return false;
        node.user = null;
        const tag = node.tag();
        switch (tag) {
            .script => {
                if (isTex(element)) {
                    // MathJax 2 keeps the source of a formula in a script.
                    node.user = try self.newStat();
                    return true;
                }
                if (!self.scripts_read) try self.collectScript(element);
                return false;
            },
            .title => {
                if (self.title.len == 0) if (node.first_child) |text| {
                    self.title = try self.arena.dupe(u8, text.data());
                };
                return false;
            },
            .meta => {
                if (!self.scripts_read) self.readMeta(element);
                if (self.description.len == 0) {
                    const name = element.attr("property") orelse element.attr("name") orelse "";
                    if (std.mem.eql(u8, name, "og:description") or std.mem.eql(u8, name, "description"))
                        self.description = try self.arena.dupe(u8, element.attr("content") orelse "");
                }
                if (self.og_title.len == 0) if (element.attr("property")) |property| {
                    if (std.mem.eql(u8, property, "og:title"))
                        self.og_title = try self.arena.dupe(u8, element.attr("content") orelse "");
                };
                return false;
            },
            .base => {
                if (self.base_href.len == 0) self.base_href = try self.arena.dupe(u8, element.attr("href") orelse "");
                return false;
            },
            .noscript => if (!self.keep_fallback) {
                if (!self.scripts_read) self.fallback_text += proseOf(node);
                return false;
            },
            .style, .template, .svg, .iframe, .object, .embed, .canvas, .audio, .video, .link => return false,
            else => if (self.keep_all) return self.enterAny(node),
        }
        switch (tag) {
            .input, .select, .textarea => {
                if (!std.ascii.eqlIgnoreCase(element.attr("type") orelse "", "hidden")) if (statOf(node.parent.?)) |around| {
                    around.has.field = true;
                };
                return false;
            },
            .datalist, .option, .dialog, .rp => return false,
            .nav, .search => {
                if (statOf(node.parent.?)) |around| around.has.nav = true;
                return false;
            },
            tag_label => if (labelsField(node)) return false,
            .footer => if (node.parent.?.tag() != .blockquote) return false,
            .button => if (self.heading_depth == 0) return false,
            else => {},
        }
        // What MathJax 2 has drawn from that source.
        if (element.attr("class")) |class| if (std.mem.startsWith(u8, class, "MathJax") and scan.find(self.html, "\"math/tex") != null) return false;

        const is_page = tag == .html or tag == .body;
        var stat: Stat = .{ .is_content = tag == .main or tag == .article };
        var callout = false;
        var attrs = element.attrs();
        while (attrs.next()) |a| {
            const id = a.id;
            const value = a.value;
            if (id == self.ids.itemprop) {
                if (std.mem.eql(u8, value, "articleBody")) self.is_article = true;
            } else if (id == self.ids.itemtype) {
                if (std.mem.endsWith(u8, value, "/Person")) stat.is_person = true;
                if (std.mem.endsWith(u8, value, "/Answer")) self.has_answers = true;
            } else if (id == lxb.attr_class or id == lxb.attr_id) {
                if (is_page or tag == .main or tag == .article) continue;
                const named = a.facts orelse vocabulary.of(value);
                if (self.pre_depth > 0) {
                    if (tag != .code and named.has(.gutter)) return false;
                    continue;
                }
                if (tag == .sup and named.has(.reference)) return false;
                if (tag == .aside) callout = callout or named.has(.callout);
                const noise = noiseOf(named);
                stat.is_panel = stat.is_panel or id == lxb.attr_id and std.mem.startsWith(u8, value, "S:") or named.has(.panel);
                stat.is_modal = stat.is_modal or named.has(.modal);
                stat.is_window = stat.is_window or named.has(.window);
                stat.is_foreign = stat.is_foreign or isForeign(self.kind, named);
                // `toc-backref` and the like sit inside headings that are content.
                if (self.heading_depth > 0 and noise != .control) continue;
                if (noise == .banner and self.isSection(named)) {
                    // `promo__text` is a part of the `promo` around it.
                    if (self.section_depth > 0) continue;
                    stat.is_section = stat.noise != .banner;
                } else if (noise == .banner) stat.is_section = false;
                stat.noise = @fromBackingInt(@intCast(@max(@backingInt(stat.noise), @backingInt(noise))));
            } else if (id == self.ids.role) {
                if (std.mem.eql(u8, value, "main")) stat.is_content = true;
                if (is_page or stat.is_content) continue;
                if (dropped_roles.has(value)) return false;
                if (std.mem.eql(u8, value, "tablist") and stat.noise == .none) stat.noise = .links;
                if (std.mem.eql(u8, value, "tabpanel") or std.mem.eql(u8, value, "region")) stat.is_panel = true;
                if (std.mem.eql(u8, value, "banner") and stat.noise == .none) stat.noise = .links;
            } else if (is_page or tag == .main) {
                continue; // Some pages hide the body until a script has run.
            } else if (id == self.ids.hidden) {
                stat.is_concealed = !std.mem.eql(u8, value, "until-found");
            } else if (id == self.ids.aria_hidden) {
                if (tag != .img and std.mem.eql(u8, value, "true")) stat.is_concealed = true;
            } else if (id == lxb.attr_style) {
                if (hidesElement(value) and !holdsMath(node)) stat.is_concealed = true;
            }
        }
        if (tag == .aside and !callout and !self.relaxed) return false;

        const stored = try self.newStat();
        stat.said = stored.said;
        stored.* = stat;
        node.user = stored;
        switch (tag) {
            .pre => self.pre_depth += 1,
            .a => self.link_depth += 1,
            .h1, .h2, .h3, .h4, .h5, .h6 => self.heading_depth += 1,
            .body => self.body = node,
            else => {},
        }
        if (stat.is_content) self.content_depth += 1;
        if (stat.is_concealed) self.concealed_depth += 1;
        if (stat.is_section) self.section_depth += 1;
        return true;
    }

    fn enterAny(self: *Page, node: *Node) Error!bool {
        node.user = try self.newStat();
        switch (node.tag()) {
            .pre => self.pre_depth += 1,
            .a => self.link_depth += 1,
            .h1, .h2, .h3, .h4, .h5, .h6 => self.heading_depth += 1,
            .body => self.body = node,
            else => {},
        }
        return true;
    }

    fn readMeta(self: *Page, element: *lxb.Element) void {
        const property = element.attr("property") orelse return;
        if (std.mem.eql(u8, property, "og:type")) {
            if (std.ascii.eqlIgnoreCase(element.attr("content") orelse "", "article")) self.is_article = true;
        } else if (std.mem.eql(u8, property, "article:published_time")) self.is_article = true;
    }

    fn readJsonLd(self: *Page, json: []const u8) void {
        for ([_][]const u8{ "Article\"", "\"BlogPosting\"" }) |kind| {
            if (scan.find(json, kind) != null) self.is_article = true;
        }
        if (saysNotFree(json)) self.data.paywalled = true;
    }

    /// Whether any `isAccessibleForFree` is false. Many sites write it as the string "False".
    fn saysNotFree(json: []const u8) bool {
        const key = "\"isAccessibleForFree\"";
        var rest = json;
        while (scan.find(rest, key)) |at| {
            rest = std.mem.trimStart(u8, rest[at + key.len ..], " \t\r\n");
            if (!std.mem.startsWith(u8, rest, ":")) continue;
            const value = std.mem.trimStart(u8, rest[1..], " \t\r\n");
            if (std.mem.startsWith(u8, value, "false") or std.ascii.startsWithIgnoreCase(value, "\"false\"")) return true;
        }
        return false;
    }

    fn countText(self: *Page, node: *Node) Error!void {
        const weight = node.textWeight().weight;
        if (weight == 0) return;
        const stat = statOf(node.parent orelse return) orelse return;
        stat.text += weight;
        stat.said.weight += weight;
        try self.pieces.append(self.arena, .{ .text = node.data() });
        if (self.link_depth > 0) {
            stat.link += weight;
            // Cards are links around a heading and a sentence about what they lead to.
            if (weight >= 80 and self.kind == .service) stat.prose += weight;
        } else if (weight >= 20 or self.pre_depth > 0) {
            stat.prose += weight;
            stat.own += weight;
        }
    }

    /// What is inside does not count for the elements around it.
    fn leaveOut(self: *Page, node: *Node, stat: *const Stat) Error!void {
        node.user = null;
        if (stat.said.from == self.pieces.items.len) return;
        try self.pieces.append(self.arena, .{ .text = "" });
        self.pieces.items[stat.said.from].skip = @intCast(self.pieces.items.len);
    }

    fn leave(self: *Page, node: *Node) Error!void {
        const stat = statOf(node).?;
        stat.said.to = @intCast(self.pieces.items.len);
        const tag = node.tag();
        switch (tag) {
            .pre => self.pre_depth -= 1,
            .a => self.link_depth -= 1,
            .h1, .h2, .h3, .h4, .h5, .h6 => self.heading_depth -= 1,
            else => {},
        }
        if (stat.is_content) self.content_depth -= 1;
        if (stat.is_section) self.section_depth -= 1;
        if (stat.is_concealed) self.concealed_depth -= 1;
        if (stat.is_concealed and !(self.shows_main and self.content_depth > 0 and !stat.is_modal) and !isBehindWindow(node, stat)) {
            if (tag == .a and self.concealed_depth == 0 and self.isHiddenSummary(node, stat)) return self.keepSummary(node, stat);
            // React leaves parts of a page in hidden elements until its scripts have run.
            const is_text = !stat.is_modal and stat.prose >= 40 and stat.link * 2 < stat.text;
            const is_long = stat.prose >= 200 and self.kind != .article and self.kind != .documentation;
            if ((!stat.is_panel or !is_text) and !self.reveal and self.isTabTwin(node, stat)) {
                try self.revealed.append(self.arena, node);
            } else if (is_text and !stat.is_panel and !self.reveal and is_long) {
                try self.revealed.append(self.arena, node);
            } else if (!is_text or !stat.is_panel and !self.reveal) {
                if (self.concealed_depth == 0 and !stat.is_modal) self.concealed_text += stat.prose;
                return self.leaveOut(node, stat);
            }
        }
        if (!self.keep_all and self.isNoise(node, stat)) return self.leaveOut(node, stat);

        if (tag == .a) {
            stat.links += 1;
            // Cards may have the same text and lead to different pages.
            if (node.element().?.attr("href")) |href| try self.pieces.append(self.arena, .{ .text = href });
            stat.said.to = @intCast(self.pieces.items.len);
        }
        if (isBlock(tag) and isParagraph(stat)) stat.paragraphs += stat.own;

        var has = stat.has;
        has.block = has.block or isBlock(tag);
        switch (tag) {
            .h1, .h2, .h3, .h4, .h5, .h6 => has.heading = has.heading or stat.text > 0,
            .pre => has.pre = true,
            .blockquote => has.quote = true,
            .th => has.th = true,
            .table => {
                has.table = true;
                has.th = false;
            },
            else => {},
        }
        // A first heading that only links somewhere is the logo of the site.
        if (tag == .h1 and stat.text > 0 and (self.content_depth > 0 or stat.link < stat.text)) {
            has.h1 = true;
            if (self.h1 == null and self.concealed_depth == 0) self.h1 = node;
        }
        if (stat.is_content) {
            has.content = true;
            const list = if (tag == .article) &self.articles else &self.mains;
            try list.append(self.arena, node);
        }
        const is_foreign = stat.is_foreign or switch (self.kind) {
            .forum => stat.is_person or self.has_answers and stat.noise == .comments,
            .product, .collection => stat.noise == .footer or leadsElsewhere(node, stat),
            .listing, .service => stat.noise == .footer,
            else => false,
        };
        if (is_foreign) try self.foreign.append(self.arena, node);
        if (stat.noise == .comments or stat.noise == .footer or stat.is_window) try self.comments.append(self.arena, node);
        const parent = statOf(node.parent.?).?;
        parent.said.weight += stat.said.weight;
        parent.text += stat.text;
        parent.link += stat.link;
        parent.prose += stat.prose;
        parent.paragraphs += stat.paragraphs;
        if (!isBlock(tag)) parent.own += stat.own;
        parent.links += stat.links;
        parent.has = @bitCast(@as(u16, @bitCast(parent.has)) | @as(u16, @bitCast(has)));
    }

    /// Whether the element is a section of other goods: its first words say so,
    /// and it is the innermost one that holds more than those words. What is
    /// around it may go on with the goods of the page.
    fn leadsElsewhere(node: *Node, stat: *const Stat) bool {
        if (!stat.has.block or !isContainer(node.tag())) return false;
        var at = node;
        var inner: usize = 0;
        while (at.type != .text) {
            var child = at.first_child;
            const parent = at;
            at = while (child) |c| : (child = c.next) {
                if (c.type == .text and c.textWeight().weight > 0) break c;
                if (statOf(c)) |first| if (first.text > 0) {
                    if (parent == node and isContainer(c.tag())) inner = first.text;
                    break c;
                };
            } else return false;
        }
        const words = at.textWeight().weight + 40;
        if (stat.text < words or inner >= words) return false;
        const text = std.mem.trimStart(u8, at.data(), " \t\r\n");
        for (offer_headings) |heading| if (std.ascii.startsWithIgnoreCase(text, heading)) return true;
        return false;
    }

    /// Whether the hidden element is a tab behind one that shows: the page has put
    /// it next to an element of the same class, and it reads like content.
    fn isTabTwin(self: *Page, node: *Node, stat: *const Stat) bool {
        switch (self.kind) {
            .product, .service, .collection => {},
            .article, .documentation, .forum, .listing => return false,
        }
        if (self.concealed_depth > 0 or stat.is_modal or stat.has.field or !stat.has.heading) return false;
        // The other half of a shelf is cards, which are links to a good part. An office
        // puts its forms and questions behind tabs, also as links.
        const is_list = self.kind == .collection or self.kind == .service and stat.is_panel;
        const is_text = if (is_list) stat.text >= 200 else stat.text - stat.link >= 300 and stat.link * 2 < stat.text;
        if (!is_text) return false;
        const class = firstClass(node) orelse return false;
        var sibling = node.parent.?.first_child;
        while (sibling) |other| : (sibling = other.next) {
            if (other == node or other.type != .element or other.tag() != node.tag()) continue;
            const twin = statOf(other) orelse continue;
            if (!twin.is_concealed and std.mem.eql(u8, firstClass(other) orelse continue, class)) return true;
        }
        return false;
    }

    fn firstClass(node: *Node) ?[]const u8 {
        var classes = std.mem.tokenizeAny(u8, node.element().?.attr("class") orelse return null, " \t\r\n");
        return classes.next();
    }

    /// A list makes the summary of an entry a second link to it and hides that from
    /// screen readers, because the heading already leads there. Readers see it.
    fn isHiddenSummary(self: *Page, node: *Node, stat: *const Stat) bool {
        switch (self.kind) {
            .product, .service, .collection, .listing => {},
            .article, .documentation, .forum => return false,
        }
        const element = node.element().?;
        return !self.keep_all and std.mem.eql(u8, element.attr("aria-hidden") orelse "", "true") and element.attr("hidden") == null and
            !hidesElement(element.attr("style") orelse "") and stat.noise == .none and !stat.is_modal and
            !stat.has.block and stat.text >= 80;
    }

    /// Whether the element is the list of a shop behind a window that asks for the address. Shops hide the page from
    /// screen readers as long as the window is open, but it can still be seen.
    fn isBehindWindow(node: *Node, stat: *const Stat) bool {
        if (stat.is_modal or stat.text < 2000) return false;
        const element = node.element().?;
        return element.attr("hidden") == null and !hidesElement(element.attr("style") orelse "") and pricesUnder(node) >= min_prices;
    }

    /// Count the link as the plain text that `Writer.anchor` makes of it.
    fn keepSummary(_: *Page, node: *Node, stat: *Stat) Error!void {
        stat.link = 0;
        stat.prose = stat.text;
        stat.own = stat.text;
        const parent = statOf(node.parent.?).?;
        parent.said.weight += stat.said.weight;
        parent.text += stat.text;
        parent.prose += stat.prose;
        parent.own += stat.own;
    }

    fn isParagraph(stat: *const Stat) bool {
        return stat.own >= 60 and stat.link * 2 < stat.text;
    }

    fn isNoise(self: *Page, node: *Node, stat: *const Stat) bool {
        if (stat.has.h1 or stat.has.content or stat.is_content) return false;
        const mostly_links = stat.link * 5 >= stat.text * 2;
        if (node.tag() == .header and self.content_depth == 0 and (stat.prose < 200 or stat.has.nav and !stat.has.heading)) return true;
        return switch (stat.noise) {
            .none => false,
            .teasers => {
                if (!mostly_links or self.relaxed) return false;
                if (self.content_depth == 0 or !stat.has.heading) return true;
                self.dropped_teasers = true;
                return !self.keep_teasers;
            },
            .links => mostly_links and !self.relaxed and !isGoods(node, stat),
            .share, .footer => mostly_links and !self.relaxed,
            .companion, .comments => false,
            .banner => stat.text < 1200 and !(stat.is_section and stat.has.heading and stat.text >= 100 and !stat.has.field),
            .unseen => !stat.has.heading,
            .control => true,
        };
    }

    /// Whether the element is a card with a price. A shop may name one after the pager below the list.
    fn isGoods(node: *Node, stat: *const Stat) bool {
        return stat.has.block and stat.links > 0 and stat.text >= 40 and stat.text < 1200 and pricesUnder(node) > 0;
    }

    fn collectScript(self: *Page, element: *lxb.Element) Error!void {
        const kind = element.attr("type") orelse "";
        if (std.ascii.eqlIgnoreCase(kind, "application/ld+json")) {
            const text = (element.node.first_child orelse return).data();
            self.readJsonLd(text);
            try self.data.json_ld.append(self.arena, try self.arena.dupe(u8, text));
        } else if (!std.mem.endsWith(u8, kind, "json")) self.data.scripts += 1;
    }

    /// The content without what a page adds to its article, or to the description
    /// of a service or product. Lists, manuals and forums are left as they are.
    fn trimmedRoot(self: *Page, writer: *Writer) Error!*Node {
        try self.dropUsurpers();
        try self.dropForeign();
        const is_trimmed = self.kind == .article or self.kind == .service or self.kind == .product;
        if (!is_trimmed or self.is_front) return try self.contentRoot();
        if (!self.is_article and self.isDiscussion()) return try self.contentRoot();
        if (self.kind == .article and !try self.dropComments()) return try self.contentRoot();
        if (self.shortBody()) |node| {
            self.is_whole = true;
            return node;
        }
        const lead = if (self.is_article) try self.leadArticle(writer) else null;
        const whole = lead orelse try self.contentRoot();
        const root = if (self.kind == .product and statOf(whole).?.has.h1) whole else self.textColumn(whole);
        // A page of cards may call itself an article too.
        const page = statOf(whole).?;
        const stat = statOf(root).?;
        if (stat.paragraphs < min_article or stat.link * 2 >= stat.text) return whole;
        if (stat.paragraphs * 3 < page.text - page.link or (whole != self.body and page.link * 2 >= page.text)) return whole;
        const untrimmed = stat.*;
        self.dropped.clearRetainingCapacity();
        try self.dropCompanions(root);
        try self.dropEdges(writer, root);
        if (stat.text * 2 < untrimmed.text or stat.prose * 4 < untrimmed.prose * 3) {
            // More than what surrounds an article: the page is of another kind.
            while (self.dropped.pop()) |last| restore(last.node, last.stat);
            return root;
        }
        // The smallest element with nearly all of the text leaves the rest behind.
        return densest(root, 95);
    }

    /// The element around the entries of a list and the text about what they have
    /// in common, which often stands above them. `root` when there is none.
    fn joinSections(self: *Page, root: *Node) Error!*Node {
        if (self.kind != .collection and self.kind != .listing) return root;
        const body = self.body orelse return root;
        const own = (statOf(root) orelse return root).text;
        var others: std.ArrayList(*Node) = .empty;
        var at = root;
        for (0..5) |_| {
            if (at == body) return root;
            const around = at.parent orelse return root;
            var added: usize = 0;
            var is_before = true;
            var sibling = around.first_child;
            while (sibling) |node| : (sibling = node.next) {
                if (node == at) is_before = false;
                if (node == at or node.type != .element) continue;
                const stat = statOf(node) orelse continue;
                if (is_before and isIntroduction(stat)) {
                    added += stat.text;
                } else if (!(stat.has.h1 and stat.text < 300)) try others.append(self.arena, node);
            }
            if (added * 2 > own * 3) return root;
            if (added > 0) {
                for (others.items) |node| try self.drop(node);
                return around;
            }
            at = around;
        }
        return root;
    }

    fn isIntroduction(stat: *const Stat) bool {
        return stat.noise == .none and !stat.is_foreign and !stat.is_window and !stat.has.field and !stat.has.nav and
            stat.paragraphs >= 100 and stat.link * 2 < stat.text;
    }

    /// Hidden text may add to what the page shows, but not take its place: remove it
    /// when the content chosen because of it has less than half of the visible text.
    fn dropUsurpers(self: *Page) Error!void {
        const body = self.body orelse return;
        if (self.revealed.items.len == 0) return;
        const chosen = self.denseRoot();
        self.dropped.clearRetainingCapacity();
        for (self.revealed.items) |node| if (isKept(node, body)) try self.drop(node);
        const visible = if (isKept(chosen, body)) statOf(chosen).?.text else 0;
        if (visible * 2 < statOf(self.denseRoot()).?.text) return;
        while (self.dropped.pop()) |last| restore(last.node, last.stat);
    }

    /// Remove what pages of this kind have around their content, unless next to
    /// nothing would be left.
    fn dropForeign(self: *Page) Error!void {
        const body = self.body orelse return;
        const total = statOf(body).?;
        const before = total.text;
        self.dropped.clearRetainingCapacity();
        // The outermost of the last reviews.
        var reviews: ?*Node = null;
        var keeps_reviews = false;
        var i = self.foreign.items.len;
        while (i > 0) {
            i -= 1;
            const node = self.foreign.items[i];
            if (!isKept(node, body)) continue;
            const stat = statOf(node).?;
            const is_part = if (reviews) |around| isInside(node, around) else false;
            if (is_part and keeps_reviews) continue;
            if (!is_part and self.kind == .product and isNamed(node, .review)) {
                reviews = node;
                keeps_reviews = isMostlyReviews(node, stat, total);
                if (keeps_reviews) continue;
            }
            if (stat.has.h1 or stat.is_content or total.text - stat.text < min_article) continue;
            if (stat.has.content and total.prose < stat.prose * 2) continue;
            // The lower part of a long page may be called a footer too.
            if (stat.noise == .footer and stat.prose * 5 > total.prose and total.prose >= 2000) continue;
            try self.drop(node);
        }
        const is_repeated = switch (self.kind) {
            .forum, .service, .collection, .listing => true,
            .article, .documentation, .product => false,
        };
        if (is_repeated and total.text * 5 < before * 2) {
            // Names such as `teaser` were those of the content itself.
            while (self.dropped.pop()) |last| restore(last.node, last.stat);
        }
        self.dropped.clearRetainingCapacity();
    }

    /// Whether customers wrote more about the product than the shop did, and the page
    /// holds it as text: each review is an article, or the shop has picked them.
    /// Next to a form or a list of links, reviews are a tool to browse them.
    fn isMostlyReviews(node: *Node, stat: *const Stat, total: *const Stat) bool {
        if (stat.has.field or stat.link * 5 > stat.text or stat.paragraphs * 2 < total.paragraphs) return false;
        if (stat.has.content) return true;
        var at: ?*Node = node;
        while (at) |around| : (at = around.parent) {
            if (around.tag() == .body) return false;
            if (isNamed(around, .testimonial)) return true;
        }
        return false;
    }

    /// Whether the class or id of the element has one of the words.
    fn isNamed(node: *Node, set: vocabulary.Set) bool {
        const element = node.element() orelse return false;
        return vocabulary.of(element.attr("class") orelse "").has(set) or vocabulary.of(element.attr("id") orelse "").has(set);
    }

    /// Remove an element and what it adds to the elements around it.
    fn drop(self: *Page, node: *Node) Error!void {
        const stat = statOf(node).?;
        try self.dropped.append(self.arena, .{ .node = node, .stat = stat });
        node.user = null;
        var at = node.parent;
        while (at) |n| : (at = n.parent) {
            const around = statOf(n) orelse return;
            around.text -= stat.text;
            around.link -= stat.link;
            around.prose -= stat.prose;
            around.paragraphs -= stat.paragraphs;
            around.links -= stat.links;
        }
    }

    fn restore(node: *Node, stat: *Stat) void {
        node.user = stat;
        var at = node.parent;
        while (at) |n| : (at = n.parent) {
            const around = statOf(n) orelse return;
            around.text += stat.text;
            around.link += stat.link;
            around.prose += stat.prose;
            around.paragraphs += stat.paragraphs;
            around.links += stat.links;
        }
    }

    /// Whether what readers wrote is most of the page.
    fn isDiscussion(self: *Page) bool {
        const total = statOf(self.body orelse return false).?.paragraphs;
        for (self.comments.items) |node| {
            const stat = statOf(node) orelse continue;
            if (stat.noise == .comments and stat.paragraphs * 2 > total) return true;
        }
        return false;
    }

    /// Remove what readers wrote. False when hardly anything else would be left,
    /// because the comments are the content.
    fn dropComments(self: *Page) Error!bool {
        const body = self.body orelse return false;
        const total = statOf(body).?.paragraphs;
        var outermost: std.ArrayList(*Node) = .empty;
        var paragraphs: usize = 0;
        // The list has inner elements before outer ones.
        var i = self.comments.items.len;
        next: while (i > 0) {
            i -= 1;
            const node = self.comments.items[i];
            // `dropForeign` may have been here.
            const stat = statOf(node) orelse continue;
            // `page-footer` may also be the name of the lower part of the text.
            if (stat.has.h1 or stat.noise != .comments and stat.paragraphs * 3 > total * 2) continue;
            var at = node.parent;
            while (at) |around| : (at = around.parent) if ((statOf(around) orelse continue :next).is_counted) continue :next;
            stat.is_counted = true;
            paragraphs += stat.paragraphs;
            try outermost.append(self.arena, node);
        }
        if (paragraphs > 0 and total - paragraphs < min_article) return false;
        for (outermost.items) |node| try self.drop(node);
        return true;
    }

    /// The article that the page is about when there are others, such as cards of
    /// related ones: it has the title of the page, or comes first and is the longest.
    fn leadArticle(self: *Page, writer: *Writer) Error!?*Node {
        const body = self.body orelse return null;
        var first: ?*Node = null;
        var longest: ?*Node = null;
        var titled: ?*Node = null;
        var inside: usize = 0;
        for (self.articles.items) |node| {
            const stat = statOf(node) orelse continue;
            if (!isKept(node, body)) continue;
            const nested = isNested(node);
            if (!nested) inside += stat.prose;
            if (stat.has.content or stat.prose < min_article) continue;
            if (longest == null or stat.prose > statOf(longest.?).?.prose) longest = node;
            if (nested) continue;
            if (first == null) first = node;
            if (try writer.confirmedHeading(node) != null and
                (titled == null or stat.prose > statOf(titled.?).?.prose)) titled = node;
        }
        const most = longest orelse return null;
        const lead = titled orelse if (first == most and statOf(most).?.prose * 5 >= inside) most else return null;
        if (statOf(lead).?.prose * 2 < statOf(most).?.prose) return null;
        const outside = statOf(body).?.prose - inside;
        return if (statOf(lead).?.prose > outside) lead else null;
    }

    /// Whether the article is a part of another one.
    fn isNested(article: *Node) bool {
        var at = article.parent;
        while (at) |node| : (at = node.parent) if (node.tag() == .article) return true;
        return false;
    }

    /// The element whose parts are the paragraphs of the article, without the
    /// columns, cards and small print around it.
    fn textColumn(self: *Page, whole: *Node) *Node {
        const total = statOf(whole).?.paragraphs;
        var root = whole;
        if (total < min_article) return root;
        // The page itself may say where its text is.
        var named: ?*Node = null;
        var walk: Walk = .init(whole);
        while (walk.next()) |node| {
            if (node.type != .element) continue;
            const stat = statOf(node) orelse {
                walk.skip = true;
                continue;
            };
            if (stat.paragraphs * 4 < total * 3) {
                walk.skip = true;
            } else if (isTextBody(node) and (named == null or stat.paragraphs * 20 >= statOf(named.?).?.paragraphs * 19)) named = node;
        }
        if (named) |node| return node;
        // The body of the page has more around the text than an article has.
        const percent: usize = if (whole == self.body) 75 else 90;
        descend: while (true) {
            var before: usize = 0;
            var titled = false;
            var child = root.first_child;
            while (child) |node| : (child = node.next) {
                const stat = statOf(node) orelse continue;
                if (stat.paragraphs * 100 >= total * percent and isContainer(node.tag())) {
                    // An introduction under the title and further sections belong to the text.
                    if (titled and before * 20 >= total or hasTwin(node, total / 10)) return root;
                    root = node;
                    continue :descend;
                }
                before += stat.paragraphs;
                if (self.h1) |h1| if (stat.has.h1 or node == h1) {
                    titled = true;
                    before = 0;
                };
            }
            return root;
        }
    }

    /// Whether the markup names the element as the text of the article.
    fn isTextBody(node: *Node) bool {
        const element = node.element().?;
        if (std.mem.eql(u8, element.attr("itemprop") orelse "", "articleBody")) return true;
        return vocabulary.of(element.attr("class") orelse "").has(.text_body);
    }

    /// Whether a sibling with more than `least` in paragraphs has the same tag and class.
    fn hasTwin(node: *Node, least: usize) bool {
        const class = node.element().?.attr("class") orelse "";
        var sibling = node.parent.?.first_child;
        while (sibling) |other| : (sibling = other.next) {
            if (other == node or other.type != .element or other.tag() != node.tag()) continue;
            const stat = statOf(other) orelse continue;
            if (stat.paragraphs > least and std.mem.eql(u8, other.element().?.attr("class") orelse "", class)) return true;
        }
        return false;
    }

    /// Remove cards, buttons, captions and the like from the text.
    fn dropCompanions(self: *Page, root: *Node) Error!void {
        const total = statOf(root).?.prose;
        const whole = statOf(root).?.text;
        var farms: std.ArrayList(*Node) = .empty;
        var lines: std.ArrayList(*Node) = .empty;
        var linked: usize = 0;
        var walk: Walk = .init(root);
        while (walk.next()) |node| {
            if (node.type != .element) continue;
            const stat = statOf(node) orelse {
                walk.skip = true;
                continue;
            };
            if (stat.has.h1 or stat.is_content or stat.prose * 4 >= total) continue;
            const named = switch (stat.noise) {
                .companion, .share, .teasers => true,
                .none => node.tag() == .figcaption,
                else => false,
            };
            if (named and !stat.has.quote) {
                walk.skip = true;
                try self.drop(node);
            } else if (stat.text < 120 and (node.tag() == .time or vocabulary.of(node.element().?.attr("class") orelse "").has(.stamp))) {
                walk.skip = true;
                try self.drop(node);
            } else if (self.kind == .product and isCardGrid(node, stat)) {
                walk.skip = true;
                try self.drop(node);
            } else if (isLinkFarm(node, stat)) {
                walk.skip = true;
                if (self.isOffer(node, stat, whole) or namesSource(node)) continue;
                try farms.append(self.arena, node);
            } else if (isLinkLine(node, stat) and !(self.kind == .service and node.tag() == .li)) {
                walk.skip = true;
                if (namesSource(node)) continue;
                linked += stat.text;
                try lines.append(self.arena, node);
            }
        }
        // Many of them are what a list of sources or places is made of.
        if (linked * 4 <= statOf(root).?.text) for (lines.items) |node| try self.drop(node);
        // An article that has many of them is about what they link to.
        if (farms.items.len <= max_farms) for (farms.items) |node| try self.drop(node);
    }

    /// Whether the element links to a file to read or cites a work.
    fn namesSource(node: *Node) bool {
        var walk: Walk = .init(node);
        while (walk.next()) |inner| {
            if (inner.type != .element) continue;
            const element = inner.element().?;
            if (inner.tag() == .cite) return true;
            if (inner.tag() != .a) continue;
            const href = element.attr("href") orelse continue;
            const path = href[0 .. std.mem.findAny(u8, href, "?#") orelse href.len];
            const dot = std.mem.findScalarLast(u8, path, '.') orelse continue;
            for ([_][]const u8{ "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv" }) |extension|
                if (std.ascii.eqlIgnoreCase(path[dot + 1 ..], extension)) return true;
        }
        return false;
    }

    /// Whether the element is a line that is mostly a link to another page.
    fn isLinkLine(node: *Node, stat: *const Stat) bool {
        return switch (node.tag()) {
            // The items of a numbered list are what the article counts.
            .li, .p, .div => node.parent.?.tag() != .ol and !stat.has.block and stat.link * 2 > stat.text and stat.text < 600,
            else => false,
        };
    }

    /// Whether the element is a row of cards that lead to other pages.
    fn isCardGrid(node: *Node, stat: *const Stat) bool {
        if (!isBlock(node.tag()) or stat.has.pre or stat.has.table or stat.paragraphs * 5 > stat.text or stat.link * 5 < stat.text * 2) return false;
        var cards: usize = 0;
        var others: usize = 0;
        var child = node.first_child;
        while (child) |card| : (child = card.next) {
            if (card.type != .element) continue;
            const inner = statOf(card) orelse continue;
            if (inner.text == 0) continue;
            if (inner.links > 0 and inner.has.block and inner.link * 5 >= inner.text) cards += 1 else others += 1;
        }
        return cards >= 3 and others * 4 <= cards;
    }

    /// Whether the element is what a company offers, as a list of links to the
    /// details that is a good part of the text.
    fn isOffer(self: *Page, node: *Node, stat: *const Stat, whole: usize) bool {
        return self.kind == .service and stat.text * 5 >= whole and isLinkFarm(node, stat);
    }

    /// Whether the element is a list of short links without any paragraph.
    fn isLinkFarm(node: *Node, stat: *const Stat) bool {
        return isBlock(node.tag()) and stat.paragraphs == 0 and stat.links >= 5 and
            stat.link * 5 >= stat.text * 4 and stat.link < stat.links * 100;
    }

    /// Remove what stands before the first and after the last paragraph and is no text.
    fn dropEdges(self: *Page, writer: *Writer, root: *Node) Error!void {
        var first: ?*Node = null;
        var last: ?*Node = null;
        var walk: Walk = .init(root);
        while (walk.next()) |node| {
            if (node.type != .element) continue;
            const stat = statOf(node) orelse {
                walk.skip = true;
                continue;
            };
            if (!isBlock(node.tag()) or !isParagraph(stat) or isHeading(node.tag())) continue;
            if (first == null) first = node;
            last = node;
        }
        var at = first orelse return;
        while (at != root) : (at = at.parent.?) {
            var before = at.prev;
            while (before) |node| : (before = node.prev) try self.dropEdge(writer, root, node, .head);
        }
        // Notes of the editors close a text: all in italics, with a link.
        while (last.? != first.?) {
            const note = last.?;
            const stat = statOf(note).?;
            if (note.tag() != .p or stat.links == 0 or stat.text >= 600 or !isEmphasized(note)) break;
            var before = note.prev;
            while (before) |node| : (before = node.prev) if (node.type == .element and statOf(node) != null) break;
            last = before orelse break;
            try self.drop(note);
        }
        // From the end, so that a heading loses what follows it first.
        at = last.?;
        while (at != root) : (at = at.parent.?) {
            var after = at.next;
            while (after) |node| : (after = node.next) try self.dropEdge(writer, root, node, .tail);
        }
    }

    fn dropEdge(self: *Page, writer: *Writer, root: *Node, node: *Node, side: enum { head, tail }) Error!void {
        if (node.type != .element) return;
        const stat = statOf(node) orelse return;
        if (side == .head and stat.has.h1) {
            var child = node.last_child;
            while (child) |inner| : (child = inner.prev) try self.dropEdge(writer, root, inner, side);
            return;
        }
        if (stat.has.h1 or stat.text == 0) return;
        const is_heading = isHeading(node.tag());
        if (self.isOffer(node, stat, statOf(root).?.text)) return;
        if (side == .tail) {
            if (namesSource(node)) return;
            var next = if (is_heading) node.next else null;
            while (next) |after| : (next = after.next) {
                if (after.type != .element or statOf(after) == null) continue;
                if (namesSource(after)) return;
                break;
            }
        }
        if (stat.link * 2 >= stat.text or switch (side) {
            .tail => is_heading,
            .head => stat.text < 200 and isByline(node) or is_heading and try writer.repeatsDescription(node),
        }) try self.drop(node);
    }

    /// Whether all words of the element are in italics.
    fn isEmphasized(node: *Node) bool {
        var walk: Walk = .init(node);
        while (walk.next()) |inner| switch (inner.type) {
            .text => if (inner.textWeight().weight > 1) return false,
            .element => if (inner.tag() == .em or inner.tag() == .i) {
                walk.skip = true;
            },
            else => {},
        };
        return true;
    }

    /// Whether the element names the author or the date.
    fn isByline(node: *Node) bool {
        if (vocabulary.of(node.element().?.attr("class") orelse "").has(.byline)) return true;
        var is_first = true;
        var walk: Walk = .init(node);
        while (walk.next()) |inner| {
            if (inner.type == .element and inner.tag() == .time) return true;
            if (inner.type != .text or !is_first) continue;
            const words = std.mem.trimStart(u8, inner.data(), " \t\r\n");
            if (words.len == 0) continue;
            is_first = false;
            if (std.ascii.startsWithIgnoreCase(words, "by ") or std.ascii.eqlIgnoreCase(words, "by")) return true;
        }
        return false;
    }

    /// The part of the page to write out.
    fn contentRoot(self: *Page) Error!*Node {
        const root = self.denseRoot();
        try self.dropLeadingLinks(root);
        return switch (self.kind) {
            .service, .collection, .listing, .product => self.aroundHeading(root),
            .article, .documentation, .forum => root,
        };
    }

    /// Remove the menu that stands before the first heading.
    fn dropLeadingLinks(self: *Page, root: *Node) Error!void {
        const whole = statOf(root) orelse return;
        if (!whole.has.heading) return;
        var links: std.ArrayList(*Node) = .empty;
        var is_named = false;
        var walk: Walk = .init(root);
        while (walk.next()) |node| {
            if (node.type == .text and node.textWeight().weight > 0) return;
            if (node.type != .element) continue;
            const stat = statOf(node) orelse {
                walk.skip = true;
                continue;
            };
            if (isHeading(node.tag()) and stat.text > 0) {
                // The name of the site is often the first heading, with the menu below it.
                if (node.tag() != .h1 or stat.link < stat.text or is_named) break;
                is_named = true;
                walk.skip = true;
                continue;
            }
            if (stat.has.heading or stat.text == 0) continue;
            if (is_named and stat.links == 1 and stat.link == stat.text and stat.text <= 15) {
                walk.skip = true;
                try links.append(self.arena, node);
                continue;
            }
            if (is_named and !(stat.links >= 3 and stat.link == stat.text and stat.link <= stat.links * 15)) {
                if (stat.has.block and stat.link * 5 >= stat.text * 2) continue;
                break;
            }
            if (stat.link * 5 < stat.text * 4 or stat.link > stat.links * 40) {
                if (isBlock(node.tag()) and !stat.has.block) return;
                continue;
            }
            walk.skip = true;
            try links.append(self.arena, node);
        }
        for (links.items) |node| try self.drop(node);
    }

    fn denseRoot(self: *Page) *Node {
        const body = self.body orelse self.doc.root();
        const page = statOf(body) orelse return body;
        var scope = body;
        if (self.largest(self.mains.items, body)) |main| {
            const stat = statOf(main).?;
            if (stat.text >= 400 or stat.text * 3 >= page.text) scope = main;
        }
        const around = statOf(scope).?;
        if (self.largest(self.articles.items, scope)) |article| {
            const stat = statOf(article).?;
            const rest = around.text - stat.text;
            const rest_links = around.link - stat.link;
            // The cards of a shop have hardly any prose; the text above them is not the page.
            const is_part = self.kind == .collection and stat.text * 2 < around.text;
            const dominant = !is_part and stat.prose >= 200 and stat.prose * 2 > around.prose;
            if (dominant and (scope == body or rest_links * 2 >= rest)) return article;
        }
        if (scope != body and self.kind != .article and self.kind != .documentation) {
            const outside = page.paragraphs - around.paragraphs;
            if (outside >= 1000 and outside * 5 >= around.paragraphs * 3) return body;
        }
        if (scope != body) return scope;
        if (self.kind == .collection) return densestText(body, 75);
        const root = densest(body, 75);
        // The notes under a table of figures are prose, and the figures are not.
        const stat = statOf(root).?;
        const figures = page.text - @min(page.text, page.link + page.paragraphs);
        if (stat.text * 3 < page.text and figures * 2 > stat.text) if (self.h1) |h1| {
            if (isKept(h1, body) and !isKept(h1, root)) return densestText(body, 75);
        };
        // The summary of the first story on the page of a section.
        if (self.is_section and stat.prose < 2 * min_article and stat.text * 6 < page.text) return densestText(body, 75);
        return root;
    }

    fn firstHeading(root: *Node, only_h1: bool) ?*Node {
        var walk: Walk = .init(root);
        while (walk.next()) |node| {
            if (node.type != .element) continue;
            const stat = statOf(node) orelse {
                walk.skip = true;
                continue;
            };
            if (stat.text == 0) continue;
            switch (node.tag()) {
                .h1 => return node,
                .h2, .h3, .h4, .h5, .h6 => if (!only_h1) return node,
                else => {},
            }
        }
        return null;
    }

    fn largest(_: *Page, nodes: []const *Node, scope: *Node) ?*Node {
        var best: ?*Node = null;
        for (nodes) |node| {
            if (!isKept(node, scope)) continue;
            const size = statOf(node).?.text;
            if (size > 0 and (best == null or size > statOf(best.?).?.text)) best = node;
        }
        return best;
    }

    /// Whether `node` is under `scope` and no element between them was removed.
    fn isKept(node: *Node, scope: *Node) bool {
        var at: ?*Node = node;
        while (at) |n| : (at = n.parent) {
            if (n.user == null) return false;
            if (n == scope) return true;
        }
        return false;
    }

    /// The smallest element around the title of the page with half of the text.
    /// What follows it on a product page is about other products.
    fn aroundHeading(self: *Page, root: *Node) *Node {
        const h1 = self.h1 orelse return root;
        if (!isKept(h1, root)) return root;
        const whole = statOf(root).?;
        // Half of a short page may be its introduction, and the other half what the page is for.
        const percent: usize = if (self.kind != .product and whole.text < 1500) 75 else 50;
        var at = h1;
        while (at != root) : (at = at.parent.?) {
            const stat = statOf(at).?;
            if (stat.paragraphs * 2 >= whole.paragraphs and stat.text * 100 >= whole.text * percent and stat.prose >= min_article) return at;
        }
        return root;
    }

    /// The smallest element that still holds `percent` of the prose.
    fn densest(body: *Node, percent: usize) *Node {
        var root = body;
        const total = (statOf(body) orelse return root).prose;
        if (total < min_article) return root;
        descend: while (true) {
            var child = root.first_child;
            while (child) |node| : (child = node.next) {
                if (node.type != .element) continue;
                const stat = statOf(node) orelse continue;
                if (stat.prose * 100 >= total * percent and isContainer(node.tag())) {
                    root = node;
                    continue :descend;
                }
            }
            return root;
        }
    }

    /// The smallest element that still holds `percent` of the text, links included.
    fn densestText(body: *Node, percent: usize) *Node {
        var root = body;
        const total = (statOf(body) orelse return root).text;
        descend: while (true) {
            var child = root.first_child;
            while (child) |node| : (child = node.next) {
                if (node.type != .element) continue;
                const stat = statOf(node) orelse continue;
                if (stat.text * 100 >= total * percent and isContainer(node.tag())) {
                    root = node;
                    continue :descend;
                }
            }
            return root;
        }
    }

    fn isContainer(tag: Tag) bool {
        return switch (tag) {
            // A list or a table is written as a whole, and a paragraph alone is
            // not an article.
            .p, .pre, .ul, .ol, .dl, .table, .blockquote, .a, .h1, .h2, .h3, .h4, .h5, .h6 => false,
            else => true,
        };
    }
};

/// Letters of the text under a node that is not inside links or scripts.
fn proseOf(node: *Node) usize {
    var letters: usize = 0;
    var walk: Walk = .init(node);
    while (walk.next()) |n| switch (n.type) {
        .text => letters += n.textWeight().weight,
        .element => switch (n.tag()) {
            .a, .script, .style, .iframe, .svg => walk.skip = true,
            else => {},
        },
        else => {},
    };
    return letters;
}

fn noiseOf(named: vocabulary.Facts) Noise {
    if (named.has(.unseen)) return .unseen;
    // The strongest one counts.
    for ([_]struct { vocabulary.Set, Noise }{
        .{ .control, .control }, .{ .banner, .banner }, .{ .comments, .comments },   .{ .footer, .footer }, .{ .links, .links },
        .{ .teasers, .teasers }, .{ .share, .share },   .{ .companion, .companion },
    }) |pair| if (named.has(pair[0])) return pair[1];
    return .none;
}

/// Whether the script is the source of a formula.
fn isTex(element: *lxb.Element) bool {
    return std.ascii.startsWithIgnoreCase(element.attr("type") orelse "", "math/tex");
}

fn hidesElement(style: []const u8) bool {
    var rules = std.mem.tokenizeScalar(u8, style, ';');
    while (rules.next()) |rule| {
        const name, const value = std.mem.cutScalar(u8, rule, ':') orelse continue;
        const property = std.mem.trim(u8, name, " \t\r\n");
        const setting = std.mem.trim(u8, value, " \t\r\n");
        if (std.ascii.eqlIgnoreCase(property, "display") and std.ascii.startsWithIgnoreCase(setting, "none")) return true;
        if (std.ascii.eqlIgnoreCase(property, "visibility") and std.ascii.startsWithIgnoreCase(setting, "hidden")) return true;
    }
    return false;
}

/// Wikipedia hides the MathML of a formula and shows a picture.
fn holdsMath(node: *Node) bool {
    const child = node.first_child orelse return false;
    return child.type == .element and child.tag() == .math;
}

/// Whether the `<label>` holds a field or stands next to one.
fn labelsField(label: *Node) bool {
    var walk: Walk = .init(label);
    while (walk.next()) |inner| if (isField(inner.tag())) return true;
    var next = label.next;
    while (next) |node| : (next = node.next) {
        if (node.type != .element) continue;
        if (isField(node.tag())) return true;
        var inside: Walk = .init(node);
        for (0..12) |_| if (isField((inside.next() orelse return false).tag())) return true;
        return false;
    }
    return false;
}

fn isField(tag: Tag) bool {
    return tag == .input or tag == .select or tag == .textarea;
}

fn isHeading(tag: Tag) bool {
    return switch (tag) {
        .h1, .h2, .h3, .h4, .h5, .h6 => true,
        else => false,
    };
}

fn isBlock(tag: Tag) bool {
    return switch (tag) {
        .address, .article, .aside, .blockquote, .body, .caption, .center, .dd, .details, .div, .dl, .dt => true,
        .fieldset, .figcaption, .figure, .footer, .form, .h1, .h2, .h3, .h4, .h5, .h6, .header, .hgroup => true,
        .hr, .html, .li, .main, .menu, .ol, .p, .pre, .section, .summary, .table, .tbody, .tfoot, .thead => true,
        .tr, .ul => true,
        else => false,
    };
}

/// Words of all text that is not a script or a style sheet. Ideographs and kana
/// have no spaces between them; two of them count as a word.
fn wordsUnder(root: *Node) usize {
    var words: usize = 0;
    var walk: Walk = .init(root);
    while (walk.next()) |node| switch (node.type) {
        .text => words += wordCount(node.data()),
        .element => switch (node.tag()) {
            .script, .style, .noscript, .template, .svg => walk.skip = true,
            else => {},
        },
        else => {},
    };
    return words;
}

fn wordCount(text: []const u8) usize {
    var words: usize = 0;
    var ideographs: usize = 0;
    var in_word = false;
    const lanes = scan.lanes;
    const Block = @Vector(lanes, u8);
    var i: usize = 0;
    while (i + lanes <= text.len) : (i += lanes) {
        const block: Block = text[i..][0..lanes].*;
        const Mask = @Int(.unsigned, lanes);
        const wide: Mask = @bitCast(block >= @as(Block, @splat(0xE3)));
        const small = block | @as(Block, @splat(0x20));
        const are_letters: Mask = @as(Mask, @bitCast(block >= @as(Block, @splat(0x80)))) |
            @as(Mask, @bitCast(small -% @as(Block, @splat('a')) < @as(Block, @splat(26)))) |
            @as(Mask, @bitCast(block -% @as(Block, @splat('0')) < @as(Block, @splat(10))));
        const starts = are_letters & ~((are_letters << 1) | @intFromBool(in_word));
        ideographs += @popCount(wide);
        words += @popCount(starts & ~wide);
        in_word = are_letters >> (lanes - 1) != 0;
    }
    for (text[i..]) |c| {
        ideographs += @intFromBool(c >= 0xE3);
        const is_letter = std.ascii.isAlphanumeric(c) or c >= 0x80;
        words += @intFromBool(is_letter and !in_word and c < 0xE3);
        in_word = is_letter;
    }
    return words + ideographs / 2;
}

/// Words of Markdown without the addresses of its links. Stops counting at `enough`.
fn wordsOf(markdown: []const u8, enough: usize) usize {
    var words: usize = 0;
    var rest = markdown;
    while (scan.find(rest, "](")) |target| {
        words += wordCount(rest[0..target]);
        if (words >= enough) return words;
        rest = rest[std.mem.findScalarPos(u8, rest, target, ')') orelse rest.len ..];
    }
    return words + wordCount(rest);
}

pub const Size = struct { chars: usize = 0, weight: usize = 0 };

/// Visible text of Markdown: no white space, link targets or markup characters.
pub fn measure(markdown: []const u8) Size {
    var size: Size = .{};
    var i: usize = 0;
    while (scan.findPos(markdown, i, "](")) |link| {
        addLetters(&size, markdown[i..link]);
        // A picture may have its caption behind the address.
        i = link;
        const target = std.mem.findAnyPos(u8, markdown, i, ")\"\n") orelse i;
        if (markdown[target] == '"') i = scan.findPos(markdown, target, "\")") orelse i;
        i = (std.mem.findScalarPos(u8, markdown, i, ')') orelse i) + 1;
    }
    addLetters(&size, markdown[i..]);
    return size;
}

/// Marks of Markdown do not count.
fn addLetters(size: *Size, text: []const u8) void {
    const lanes = scan.lanes;
    const Block = @Vector(lanes, u8);
    const one: Block = @splat(1);
    const none: Block = @splat(0);
    var i: usize = 0;
    while (i + lanes <= text.len) : (i += lanes) {
        const block: Block = text[i..][0..lanes].*;
        const signed: @Vector(lanes, i8) = @bitCast(block);
        var chars = @select(u8, signed > @as(@Vector(lanes, i8), @splat(0x20)), one, none);
        inline for (marks_of_markdown) |mark| chars = @select(u8, block == @as(Block, @splat(mark)), none, chars);
        chars += @select(u8, block >= @as(Block, @splat(0xC0)), one, none);
        const count: usize = @reduce(.Add, chars);
        size.chars += count;
        size.weight += count + @reduce(.Add, @select(u8, block >= @as(Block, @splat(0xE3)), one, none));
    }
    for (text[i..]) |c| {
        if (c <= 0x20 or c >= 0x80 and c < 0xC0 or std.mem.findScalar(u8, marks_of_markdown, c) != null) continue;
        size.chars += 1;
        size.weight += if (c >= 0xE3) 2 else 1;
    }
}

const marks_of_markdown = "#*|`>[]!~\\";

// ---------------------------------------------------------------------------
// Markdown

const max_depth = 200;

extern "c" fn lxb_dom_element_local_name(element: *lxb.Element, len: *usize) ?[*]const u8;

const Writer = struct {
    arena: Allocator,
    page: *Page,
    base: Base,
    out: std.ArrayList(u8) = .empty,
    /// The paragraph, heading or cell being collected, white space collapsed.
    line: std.ArrayList(u8) = .empty,

    /// Written in front of every line: list indentation and quote marks.
    prefix: std.ArrayList(u8) = .empty,
    last_prefix: []const u8 = "",
    /// Prefix with the bullet of a list item that has not written a line yet.
    marker: ?[]const u8 = null,
    list_depth: usize = 0,
    quote_depth: usize = 0,
    /// The outermost list has not written an item yet.
    list_starts: bool = false,
    next_number: ?i64 = null,

    /// Above zero, block elements join `line` with a space instead of ending it.
    flat: usize = 0,
    in_heading: bool = false,
    in_code: bool = false,
    in_link: bool = false,
    /// Inline marks whose start in `line` is remembered; it must not be flushed.
    open_marks: usize = 0,
    /// Marks that surround the current text; repeating one would cancel it.
    active: struct { strong: bool = false, emphasis: bool = false, deleted: bool = false } = .{},
    /// Let an image stand for the missing text of its link or cell.
    alt_as_text: bool = false,
    card: ?Card = null,
    /// Bytes that `rowspan` copies and empty cells may still add to this page.
    /// A table that needs more is unfolded like a layout table.
    table_budget: usize = 16 << 20,

    /// Captions that a picture has already taken.
    used_captions: std.AutoHashMapUnmanaged(*Node, void) = .empty,

    /// The pictures left out because a link next to them says the same. They still tell a page with something on
    /// it from an empty one.
    repeated: struct { weight: usize = 0, words: usize = 0 } = .{},
    heading_count: usize = 0,
    /// Key of the last heading while nothing else has followed it.
    fresh_heading: ?[]const u8 = null,
    /// Keys of the headings that follow each other without any text between them.
    headings: std.StringHashMapUnmanaged(void) = .empty,
    only_headings: bool = false,
    /// Where the first of them starts.
    headings_start: usize = 0,
    first_h1: ?[]const u8 = null,
    /// The heading that is only given as `ExtractResult.title`.
    title_heading: ?*Node = null,
    /// The blocks that are written, by their weight.
    written: std.AutoHashMapUnmanaged(usize, *const Written) = .empty,
    /// Set while the last block is a paragraph without a bullet.
    last_paragraph: ?struct { key: []const u8, start: usize } = null,

    /// A link around blocks. Markdown links cannot hold blocks, so the first
    /// heading (or, without one, the first paragraph) becomes the link.
    const Card = struct { href: []const u8, wants_heading: bool };

    const Written = struct { said: Said, before: ?*const Written };

    fn init(arena: Allocator, page: *Page, url: []const u8) Error!Writer {
        const own: Base = .parse(url);
        const base = if (page.base_href.len > 0) try own.resolve(arena, page.base_href) orelse url else url;
        return .{ .arena = arena, .page = page, .base = .parse(base) };
    }

    fn size(self: *const Writer) Size {
        var written = measure(self.out.items);
        written.weight += self.repeated.weight;
        return written;
    }

    fn writeRoot(self: *Writer, root: *Node) Error!void {
        const stat = statOf(root) orelse return;
        self.page.root = root;
        if (stat.has.h1) {
            self.page.h1 = Page.firstHeading(root, true);
        } else if (try self.confirmedHeading(root)) |title_heading| {
            self.page.h1 = title_heading;
        } else if (self.page.h1) |h1| {
            // The title often stands above the article.
            if (self.page.keep_title) try self.heading(h1, 1, 0);
        }
        if (!self.page.keep_title) if (self.page.h1) |h1| {
            const name = try self.nodeText(h1);
            if (try self.namesPage(name)) {
                self.title_heading = h1;
                // The text may repeat it.
                self.first_h1 = try self.textKey(name);
                self.fresh_heading = self.first_h1;
            }
        };
        try self.children(root, 0);
        try self.flush();
        self.dropEmptySections();
        if (self.out.items.len > 0) try self.out.append(self.arena, '\n');
    }

    /// Remove the headings at the end that have nothing below them. A script fills
    /// such sections, or what was in them did not belong to the content.
    fn dropEmptySections(self: *Writer) void {
        if (!self.only_headings or self.headings.count() < 2) return;
        const tail = self.out.items[self.headings_start..];
        // Longer ones are the entries of a list or say something themselves.
        if (measure(tail).weight > self.headings.count() * 25) return;
        // Links are a list of what there is, and a page may be nothing but headings.
        if (scan.find(tail, "](") != null or measure(self.out.items[0..self.headings_start]).weight < min_article) return;
        self.out.shrinkRetainingCapacity(self.headings_start);
        self.heading_count -= self.headings.count();
    }

    /// The heading that opens `root`, if the document title repeats it. An `<h1>`
    /// elsewhere is then the name of the site.
    fn confirmedHeading(self: *Writer, root: *Node) Error!?*Node {
        const first = Page.firstHeading(root, false) orelse return null;
        return if (try self.inTitle(try self.nodeText(first))) first else null;
    }

    fn inTitle(self: *Writer, heading_text: []const u8) Error!bool {
        const key = try self.textKey(heading_text);
        return key.len > 0 and scan.find(try self.textKey(self.page.title), key) != null;
    }

    /// Whether the document title or the one meant for sharing repeats the heading.
    fn namesPage(self: *Writer, heading_text: []const u8) Error!bool {
        if (try self.inTitle(heading_text)) return true;
        const key = try self.textKey(heading_text);
        return key.len > 0 and std.mem.eql(u8, key, try self.textKey(self.page.og_title));
    }

    /// Whether the element says what is given as the description of the page.
    fn repeatsDescription(self: *Writer, node: *Node) Error!bool {
        const key = try self.textKey(try self.nodeText(node));
        return key.len > 0 and std.mem.eql(u8, key, try self.textKey(self.page.description));
    }

    /// The first heading when the document title confirms it, else the title
    /// meant for sharing, else the document title.
    fn pageTitle(self: *Writer) Error![]const u8 {
        const title = try self.plain(self.page.title);
        const heading_text = if (self.page.h1) |h1| try self.nodeText(h1) else "";
        if (try self.namesPage(heading_text)) return heading_text;
        const shared = try self.plain(self.page.og_title);
        if (shared.len > 0) return shared;
        return if (title.len > 0) title else heading_text;
    }

    fn plain(self: *Writer, raw: []const u8) Error![]const u8 {
        self.line.clearRetainingCapacity();
        self.flat += 1;
        defer self.flat -= 1;
        try self.text(raw);
        defer self.line.clearRetainingCapacity();
        return self.arena.dupe(u8, trimmed(self.line.items));
    }

    fn nodeText(self: *Writer, node: *Node) Error![]const u8 {
        self.line.clearRetainingCapacity();
        try self.allText(node);
        defer self.line.clearRetainingCapacity();
        return self.arena.dupe(u8, trimmed(self.line.items));
    }

    // Blocks

    fn children(self: *Writer, node: *Node, depth: usize) Error!void {
        var child = node.first_child;
        while (child) |c| : (child = c.next) try self.write(c, depth + 1);
    }

    fn write(self: *Writer, node: *Node, depth: usize) Error!void {
        if (node.type == .text or node.type == .cdata) return self.text(node.data());
        const element = node.element() orelse return;
        const stat = statOf(node) orelse return;
        if (depth > max_depth) return self.allText(node);
        if (self.isTwin(node, stat)) return self.flush();
        if (!self.canRepeat(node, stat)) return self.writeElement(node, element, stat, depth);
        var before = self.written.get(stat.said.weight);
        while (before) |one| : (before = one.before) if (one.said.isSame(stat.said, self.page.pieces.items)) return self.flush();
        try self.writeElement(node, element, stat, depth);
        const written = try self.arena.create(Written);
        const last = try self.written.getOrPut(self.arena, stat.said.weight);
        written.* = .{ .said = stat.said, .before = if (last.found_existing) last.value_ptr.* else null };
        last.value_ptr.* = written;
    }

    fn writeElement(self: *Writer, node: *Node, element: *lxb.Element, stat: *const Stat, depth: usize) Error!void {
        const tag = node.tag();
        switch (tag) {
            .br => if (self.flat > 0) {
                try self.space();
            } else if (std.mem.endsWith(u8, self.line.items, "\n") and self.open_marks == 0) {
                try self.flush();
            } else {
                while (std.mem.endsWith(u8, self.line.items, " ")) _ = self.line.pop();
                if (self.line.items.len > 0) try self.line.append(self.arena, '\n');
            },
            .hr => if (self.flat == 0) {
                try self.flush();
                if (self.out.items.len > 0 and self.marker == null and !std.mem.endsWith(u8, self.out.items, "\n---"))
                    try self.emit("---");
            },
            .img => try self.image(element),
            .a => try self.anchor(element, stat, depth),
            .strong, .b => try self.marked(node, stat, depth, "**", &self.active.strong),
            .em, .i => try self.marked(node, stat, depth, "*", &self.active.emphasis),
            .del, .s, .strike => try self.marked(node, stat, depth, "~~", &self.active.deleted),
            .code, .kbd, .samp, .tt => try self.inlineCode(node, stat, depth),
            .sup => try self.superscript(node, depth),
            .q => {
                try self.line.appendSlice(self.arena, "“");
                try self.children(node, depth);
                try self.line.appendSlice(self.arena, "”");
            },
            .rt => {
                try self.line.append(self.arena, '(');
                try self.children(node, depth);
                try self.line.append(self.arena, ')');
            },
            .math => try self.math(node),
            .script => if (node.first_child) |source|
                try self.formula(source.data(), scan.find(element.attr("type") orelse "", "mode=display") != null),
            .h1, .h2, .h3, .h4, .h5, .h6 => if (self.flat > 0) {
                try self.block(node, depth);
            } else try self.heading(node, @intCast(@backingInt(tag) - @backingInt(Tag.h1) + 1), depth),
            .pre => try self.codeBlock(node, depth),
            .ul, .ol, .menu => try self.list(element, depth),
            .li => try self.listItem(element, depth),
            .blockquote => try self.quote(node, depth),
            .table => try self.table(element, stat, depth),
            .td, .th => if (stat.has.block) {
                try self.block(node, depth);
            } else {
                try self.children(node, depth);
                try self.space();
            },
            else => if (isBlock(tag)) try self.block(node, depth) else try self.children(node, depth),
        }
    }

    /// Whether the element says the same as the one before it. Short values
    /// without a heading, such as `Yes` in two columns, may well be the same.
    fn isTwin(self: *Writer, node: *Node, stat: *const Stat) bool {
        if (self.page.keep_all or self.flat > 0 or stat.text == 0) return false;
        if (stat.text < 40 and !stat.has.heading and !isHeading(node.tag())) return false;
        switch (node.tag()) {
            .div, .section, .article, .h1, .h2, .h3, .h4, .h5, .h6 => {},
            else => return false,
        }
        var before = node.prev;
        while (before) |other| : (before = other.prev) {
            if (other.type != .element) continue;
            const twin = statOf(other) orelse return false;
            return twin.said.isSame(stat.said, self.page.pieces.items);
        }
        return false;
    }

    /// Whether the element is a text of some length that needs to be read only
    /// once. Pages show the same one again for narrow screens, in the next slide
    /// or as a quote. What several items of a list, functions of a manual or
    /// verses have in common is said about each of them.
    fn canRepeat(self: *Writer, node: *Node, stat: *const Stat) bool {
        if (self.page.keep_all or self.flat > 0 or self.page.kind == .documentation) return false;
        const least: usize = if (self.quote_depth > 0 or stat.has.heading) 40 else if (self.page.kind == .article) 200 else 80;
        if (stat.text < least) return false;
        const tag = node.tag();
        if (!isBlock(tag) or tag == .pre or tag == .li) return false;
        var child = node.first_child;
        while (child) |inner| : (child = inner.next) if (inner.type == .element and inner.tag() == .br) return false;
        return true;
    }

    fn block(self: *Writer, node: *Node, depth: usize) Error!void {
        if (self.flat > 0) {
            try self.space();
            try self.children(node, depth);
            try self.space();
        } else {
            try self.flush();
            try self.children(node, depth);
            try self.flush();
        }
    }

    /// End the current paragraph.
    fn flush(self: *Writer) Error!void {
        defer self.line.clearRetainingCapacity();
        var body = trimmed(self.line.items);
        if (!hasContent(body)) return;
        const key = try self.textKey(body);
        if (self.fresh_heading) |last| if (std.mem.eql(u8, last, key)) return;
        if (self.repeatsParagraph(key) or isControlText(key)) return;
        if (self.card) |card| if (!card.wants_heading) {
            body = try self.linkText(body, card.href);
            self.card = null;
        };
        if (std.mem.startsWith(u8, body, "# ")) body = try std.mem.concat(self.arena, u8, &.{ "\\", body });
        const has_bullet = self.marker != null;
        const start = self.out.items.len;
        try self.emit(body);
        if (!has_bullet) self.last_paragraph = .{ .key = key, .start = start };
    }

    /// Labels of buttons and ads that are lines of their own. `key` is a `textKey`.
    fn isControlText(key: []const u8) bool {
        return control_texts.has(key) or button_texts.has(key) or isCounter(key);
    }

    /// `Image 3 of 5`, the place of a picture in its gallery.
    fn isCounter(key: []const u8) bool {
        const rest = for ([_][]const u8{ "image", "photo", "picture", "slide" }) |name| {
            if (std.mem.startsWith(u8, key, name)) break key[name.len..];
        } else return false;
        const number, const total = std.mem.cut(u8, rest, "of") orelse return false;
        return number.len > 0 and total.len > 0 and std.mem.findNone(u8, number, "0123456789") == null and
            std.mem.findNone(u8, total, "0123456789") == null;
    }

    const control_texts = std.StaticStringMap(void).initComptime(.{
        .{"advertisement"},                    .{"advertisementcontinuereadingthemainstory"},
        .{"storycontinuesbelowadvertisement"}, .{"storycontinuesbelowadvertisment"},
        .{"clicktoexpand"},                    .{"noimage"},
        .{"toreadthefullstory"},               .{"thisslideshowrequiresjavascript"},
        .{"addacomment"},                      .{"sharethisonwhatsapp"},
        .{"facebooktwittergooglewhatsapp"},    .{"backtogallery"},
        .{"skiptomaincontent"},                .{"skiptocontent"},
        .{"広告"},
        .{"広告非表示"},
        .{"広告非表示×"},
        .{"広告を非表示"},
        .{"スポンサーリンク"},
        .{"前へ次へ"},
    });

    /// Buttons that say nothing without their place on the page.
    const button_texts = std.StaticStringMap(void).initComptime(.{
        .{"readmore"},       .{"learnmore"},   .{"seemore"},        .{"viewmore"},      .{"showmore"},     .{"loadmore"},
        .{"showless"},       .{"readless"},    .{"seeall"},         .{"viewall"},       .{"showall"},      .{"seedetails"},
        .{"viewdetails"},    .{"moredetails"}, .{"moreinfo"},       .{"shopnow"},       .{"shopall"},      .{"buynow"},
        .{"addtocart"},      .{"addtobag"},    .{"addtobasket"},    .{"addtowishlist"}, .{"addtocompare"}, .{"quickview"},
        .{"quickshop"},      .{"quickadd"},    .{"selectoptions"},  .{"chooseoptions"}, .{"findoutmore"},  .{"discovermore"},
        .{"exploremore"},    .{"bookmark"},    .{"copylink"},       .{"linkcopied"},    .{"share"},        .{"reply"},
        .{"previousslide"},  .{"nextslide"},   .{"replywithquote"}, .{"linktocomment"}, .{"linktopost"},   .{"shareonothersites"},
        .{"watchthistopic"}, .{"viewpost"},
        .{"続きを読む"},
        .{"もっと見る"},
        .{"詳細を見る"},
        .{"詳しく見る"},
        .{"カートに入れる"},
        .{"シェアする"},
        .{"閉じる"},
    });

    /// Whether the list is the numbers of the slides of a carousel.
    fn isSlideNumbers(node: *Node) bool {
        var expected: ?usize = null;
        var count: usize = 0;
        var child = node.first_child;
        while (child) |item| : (child = item.next) {
            if (item.type != .element or item.user == null) continue;
            var walk: Walk = .init(item);
            var number: ?usize = null;
            while (walk.next()) |inner| {
                if (inner.type != .text) continue;
                const label = std.mem.trim(u8, inner.data(), " \t\r\n");
                if (label.len == 0) continue;
                if (number != null) return false;
                number = std.fmt.parseInt(usize, label, 10) catch return false;
            }
            const found = number orelse return false;
            if (expected) |next| {
                if (found != next) return false;
            } else if (found > 1) return false;
            expected = found + 1;
            count += 1;
        }
        return count >= 3;
    }

    /// Pages often give a picture and a caption, or a wide and a narrow layout,
    /// the same text.
    fn repeatsParagraph(self: *Writer, key: []const u8) bool {
        const last = self.last_paragraph orelse return false;
        return self.marker == null and key.len >= 6 and std.mem.eql(u8, last.key, key);
    }

    /// Write one block, separated from the block before it.
    fn emit(self: *Writer, body: []const u8) Error!void {
        const prefix = self.prefix.items;
        if (self.out.items.len > 0) {
            try self.out.append(self.arena, '\n');
            // List items follow each other without an empty line.
            if (self.marker == null or self.list_starts) {
                const shared = std.mem.findDiff(u8, prefix, self.last_prefix) orelse prefix.len;
                try self.out.appendSlice(self.arena, std.mem.trimEnd(u8, prefix[0..shared], " "));
                try self.out.append(self.arena, '\n');
            }
        }
        var lines = std.mem.splitScalar(u8, body, '\n');
        var first = true;
        while (lines.next()) |content| {
            if (!first) try self.out.append(self.arena, '\n');
            const start = if (first) self.marker orelse prefix else prefix;
            try self.out.appendSlice(self.arena, if (content.len > 0) start else std.mem.trimEnd(u8, start, " "));
            try self.out.appendSlice(self.arena, content);
            first = false;
        }
        self.marker = null;
        self.list_starts = false;
        self.fresh_heading = null;
        self.only_headings = false;
        self.last_paragraph = null;
        if (!std.mem.eql(u8, self.last_prefix, prefix)) self.last_prefix = try self.arena.dupe(u8, prefix);
    }

    fn heading(self: *Writer, node: *Node, level: usize, depth: usize) Error!void {
        if (node == self.title_heading) return;
        try self.flush();
        self.flat += 1;
        self.in_heading = true;
        try self.children(node, depth);
        self.in_heading = false;
        self.flat -= 1;
        defer self.line.clearRetainingCapacity();
        var body = trimmed(self.line.items);
        if (!hasContent(body)) return;

        const key = try self.textKey(body);
        if (self.fresh_heading) |last| if (std.mem.eql(u8, last, key)) return;
        if (level == 1) {
            if (self.first_h1) |first| {
                if (std.mem.eql(u8, first, key)) return;
            } else self.first_h1 = key;
        }
        if (self.marker == null and self.prefix.items.len == 0) {
            if (!self.only_headings) {
                self.headings.clearRetainingCapacity();
                self.headings_start = self.out.items.len;
            }
            const entry = try self.headings.getOrPut(self.arena, key);
            if (entry.found_existing) return;
        }
        if (self.repeatsParagraph(key)) self.out.shrinkRetainingCapacity(self.last_paragraph.?.start);
        if (self.card) |card| {
            body = try self.linkText(body, card.href);
            self.card = null;
        }
        try self.emit(try std.mem.concat(self.arena, u8, &.{ "######"[0..level], " ", body }));
        self.heading_count += 1;
        self.fresh_heading = key;
        self.only_headings = true;
    }

    fn list(self: *Writer, element: *lxb.Element, depth: usize) Error!void {
        if (self.flat > 0) return self.block(&element.node, depth);
        try self.flush();
        if (isSlideNumbers(&element.node)) return;
        const number_before = self.next_number;
        defer self.next_number = number_before;
        self.next_number = if (element.node.tag() == .ol)
            std.fmt.parseInt(i64, element.attr("start") orelse "1", 10) catch 1
        else
            null;
        if (self.list_depth == 0) self.list_starts = true;
        self.list_depth += 1;
        try self.children(&element.node, depth);
        try self.flush();
        self.list_depth -= 1;
        if (self.list_depth == 0) self.list_starts = false;
    }

    fn listItem(self: *Writer, element: *lxb.Element, depth: usize) Error!void {
        if (self.flat > 0) return self.block(&element.node, depth);
        try self.flush();
        var bullet: []const u8 = "- ";
        if (self.next_number) |following| {
            const number = std.fmt.parseInt(i64, element.attr("value") orelse "", 10) catch following;
            bullet = try std.fmt.allocPrint(self.arena, "{d}. ", .{number});
            self.next_number = number +| 1;
        }
        try self.indented(&element.node, depth, bullet, true);
    }

    fn quote(self: *Writer, node: *Node, depth: usize) Error!void {
        if (self.flat > 0) return self.block(node, depth);
        try self.flush();
        self.quote_depth += 1;
        defer self.quote_depth -= 1;
        try self.indented(node, depth, "> ", false);
    }

    /// Write the children behind `mark`: on the first line only for a bullet, on
    /// every line for a quote.
    fn indented(self: *Writer, node: *Node, depth: usize, mark: []const u8, bullet: bool) Error!void {
        const marker_before = self.marker;
        const prefix_len = self.prefix.items.len;
        if (bullet or marker_before != null)
            self.marker = try std.mem.concat(self.arena, u8, &.{ marker_before orelse self.prefix.items, mark });
        if (bullet) {
            try self.prefix.appendNTimes(self.arena, ' ', mark.len);
        } else try self.prefix.appendSlice(self.arena, mark);
        try self.children(node, depth);
        try self.flush();
        self.prefix.shrinkRetainingCapacity(prefix_len);
        // Still set: nothing was written, so an enclosing item keeps its bullet.
        if (self.marker != null) self.marker = marker_before;
    }

    fn codeBlock(self: *Writer, node: *Node, depth: usize) Error!void {
        if (self.flat > 0) return self.inlineCode(node, statOf(node).?, depth);
        try self.flush();
        var code: std.ArrayList(u8) = .empty;
        try self.rawText(node, &code, 0);
        var body = std.mem.trimEnd(u8, code.items, " \t\r\n");
        while (std.mem.cutScalar(u8, body, '\n')) |parts| {
            if (std.mem.trim(u8, parts[0], " \t\r").len > 0) break;
            body = parts[1];
        }
        if (body.len == 0) return;

        var ticks: usize = 2;
        var run: usize = 0;
        for (body) |c| {
            run = if (c == '`') run + 1 else 0;
            ticks = @max(ticks, run);
        }
        const fence = try self.arena.alloc(u8, ticks + 1);
        @memset(fence, '`');
        try self.emit(try std.mem.concat(self.arena, u8, &.{ fence, codeLanguage(node), "\n", body, "\n", fence }));
    }

    /// Text with its white space. Blocks inside `<pre>` are lines.
    fn rawText(self: *Writer, node: *Node, code: *std.ArrayList(u8), depth: usize) Error!void {
        if (depth > max_depth) return;
        var child = node.first_child;
        while (child) |c| : (child = c.next) {
            if (c.type == .text or c.type == .cdata) {
                try code.appendSlice(self.arena, c.data());
                continue;
            }
            if (c.type != .element or c.user == null) continue;
            if (c.tag() == .br) {
                try code.append(self.arena, '\n');
                continue;
            }
            const own_line = isBlock(c.tag());
            if (own_line and code.items.len > 0 and code.items[code.items.len - 1] != '\n') try code.append(self.arena, '\n');
            const start = code.items.len;
            try self.rawText(c, code, depth + 1);
            if (own_line and (code.items.len == start or code.items[code.items.len - 1] != '\n')) try code.append(self.arena, '\n');
        }
    }

    // Tables

    fn table(self: *Writer, element: *lxb.Element, stat: *const Stat, depth: usize) Error!void {
        if (self.flat > 0) return self.block(&element.node, depth);
        try self.flush();
        const is_layout = stat.has.pre or stat.has.heading or (stat.has.table and !stat.has.th) or
            std.mem.eql(u8, element.attr("role") orelse "", "presentation");
        if (!is_layout) {
            var grid: Grid = .{ .writer = self };
            if (try grid.addRows(&element.node, depth) and try grid.emit(depth)) return;
        }
        try self.children(&element.node, depth);
        try self.flush();
    }

    const Grid = struct {
        writer: *Writer,
        rows: std.ArrayList(Row) = .empty,
        /// Cells that reach into the next row, by column.
        reaching: []const Cell = &.{},
        /// Columns that a cell starts in. The others exist only because of
        /// `colspan` and are left out.
        starts: std.AutoArrayHashMapUnmanaged(usize, void) = .empty,
        widest_cell: usize = 0,
        caption: ?*Node = null,

        const Cell = struct {
            text: []const u8,
            column: usize,
            width: usize,
            /// Rows that it still covers, this one included.
            rows: usize = 1,
        };

        const Row = struct {
            /// By column, without overlaps.
            cells: []const Cell,
            head: enum { none, all_th, thead },
            /// Cells of its own, not those from above.
            own: usize,

            fn covering(row: Row, column: usize) ?Cell {
                const after = std.sort.partitionPoint(Cell, row.cells, column, startsBy);
                if (after == 0) return null;
                const cell = row.cells[after - 1];
                return if (column < cell.column + cell.width) cell else null;
            }

            fn startsBy(column: usize, cell: Cell) bool {
                return cell.column <= column;
            }

            /// The text of a row whose first cell is alone or spans columns, with
            /// nothing beside it. Next to empty cells it is a column name.
            fn onlyText(row: Row) ?[]const u8 {
                if (row.cells[0].text.len == 0) return null;
                if (row.cells.len > 1 and row.cells[0].width == 1) return null;
                for (row.cells[1..]) |cell| if (cell.text.len > 0) return null;
                return row.cells[0].text;
            }
        };

        const max_header_rows = 4;

        /// Whether the table fits into `Writer.table_budget`.
        fn addRows(self: *Grid, parent: *Node, depth: usize) Error!bool {
            var child = parent.first_child;
            while (child) |node| : (child = node.next) {
                if (node.type != .element or node.user == null) continue;
                switch (node.tag()) {
                    .caption => self.caption = node,
                    .thead, .tbody, .tfoot => {
                        if (!try self.addRows(node, depth + 1)) return false;
                        self.reaching = &.{};
                    },
                    .tr => if (!try self.addRow(node, depth + 1)) return false,
                    else => {},
                }
            }
            return true;
        }

        fn addRow(self: *Grid, row: *Node, depth: usize) Error!bool {
            const arena = self.writer.arena;
            var cells: std.ArrayList(Cell) = .empty;
            var above = self.reaching;
            for (above) |cell| if (!self.charge(@sizeOf(Cell) + cell.text.len)) return false;
            var column: usize = 0;
            var own: usize = 0;
            var filled = false;
            var all_th = true;
            var child = row.first_child;
            while (child) |node| : (child = node.next) {
                if (node.type != .element or node.user == null) continue;
                if (node.tag() != .td and node.tag() != .th) continue;
                while (above.len > 0 and above[0].column <= column) : (above = above[1..]) {
                    column = @max(column, above[0].column + above[0].width);
                    try cells.append(arena, above[0]);
                }
                const text_of_cell = try self.cellText(node, depth + 1);
                self.widest_cell = @max(self.widest_cell, text_of_cell.len);
                own += 1;
                if (text_of_cell.len > 0) filled = true;
                if (node.tag() != .th) all_th = false;
                const span = @max(1, @min(spanOf(node, "colspan"), 1000));
                const width = if (above.len > 0) @min(span, above[0].column - column) else span;
                const rows = spanOf(node, "rowspan");
                try cells.append(arena, .{
                    .text = text_of_cell,
                    .column = column,
                    .width = width,
                    // Zero means the rest of the section.
                    .rows = if (rows == 0) std.math.maxInt(usize) else rows,
                });
                column += width;
            }
            try cells.appendSlice(arena, above);

            var reaching: std.ArrayList(Cell) = .empty;
            for (cells.items) |cell| if (cell.rows > 1) {
                var rest = cell;
                rest.rows -= 1;
                try reaching.append(arena, rest);
            };
            self.reaching = reaching.items;
            if (!filled) return true;
            for (cells.items) |cell| try self.starts.put(arena, cell.column, {});
            try self.rows.append(arena, .{
                .cells = cells.items,
                .head = if (row.parent.?.tag() == .thead) .thead else if (all_th) .all_th else .none,
                .own = own,
            });
            return true;
        }

        /// Leading digits, as browsers read them.
        fn spanOf(node: *Node, comptime name: []const u8) usize {
            const value = std.mem.trimStart(u8, node.element().?.attr(name) orelse return 1, " \t\r\n+");
            const digits = value[0 .. std.mem.findNone(u8, value, "0123456789") orelse value.len];
            return std.fmt.parseInt(usize, digits, 10) catch |err| switch (err) {
                error.Overflow => std.math.maxInt(usize),
                error.InvalidCharacter => 1,
            };
        }

        fn charge(self: *Grid, bytes: usize) bool {
            self.writer.table_budget = std.math.sub(usize, self.writer.table_budget, bytes) catch return false;
            return true;
        }

        fn cellText(self: *Grid, node: *Node, depth: usize) Error![]const u8 {
            const writer = self.writer;
            const alt_before = writer.alt_as_text;
            writer.alt_as_text = statOf(node).?.text == 0;
            writer.flat += 1;
            try writer.children(node, depth);
            writer.flat -= 1;
            writer.alt_as_text = alt_before;
            defer writer.line.clearRetainingCapacity();
            return std.mem.replaceOwned(u8, writer.arena, trimmed(writer.line.items), "|", "\\|");
        }

        /// How many of the first rows are the header.
        fn headerRows(rows: []const Row) usize {
            if (rows[0].head == .none) return 1;
            var count: usize = 1;
            while (count < rows.len) : (count += 1) {
                const joins = switch (rows[count].head) {
                    .none => false,
                    .thead => true,
                    // Also a group title in the body, unless it names the columns below a wide cell.
                    .all_th => rows[count].own > 1 and for (rows[count - 1].cells) |cell| {
                        if (cell.width > 1) break true;
                    } else false,
                };
                if (!joins) break;
            }
            // Some pages put the whole table into <thead>.
            return if (count == rows.len or count > max_header_rows) 1 else count;
        }

        /// One header row that names every column by all cells above it.
        fn joinHeader(self: *Grid, rows: []const Row, columns: []const usize) Error!?Row {
            const arena = self.writer.arena;
            const cells = try arena.alloc(Cell, columns.len);
            for (columns, cells) |column, *cell| {
                var name: std.ArrayList(u8) = .empty;
                var last: []const u8 = "";
                for (rows) |row| {
                    const part = (row.covering(column) orelse continue).text;
                    if (part.len == 0 or std.mem.eql(u8, part, last)) continue;
                    if (!self.charge(part.len)) return null;
                    if (name.items.len > 0) try name.appendSlice(arena, " / ");
                    try name.appendSlice(arena, part);
                    last = part;
                }
                cell.* = .{ .text = name.items, .column = column, .width = 1 };
            }
            return .{ .cells = cells, .head = .thead, .own = cells.len };
        }

        /// The columns without those that repeat the one before them in every row,
        /// the name included: one of the two is for narrow screens.
        fn withoutTwins(rows: []const Row, columns: []usize) []usize {
            var kept: usize = 1;
            for (columns[1..]) |column| {
                const is_twin = rows.len > 1 and for (rows) |row| {
                    const one = row.covering(columns[kept - 1]) orelse break false;
                    const other = row.covering(column) orelse break false;
                    if (one.column == other.column or one.text.len == 0 or !std.mem.eql(u8, one.text, other.text)) break false;
                } else true;
                if (is_twin) continue;
                columns[kept] = column;
                kept += 1;
            }
            return columns[0..if (kept > 1) kept else columns.len];
        }

        /// Whether it was written as a table. If not, nothing was written.
        fn emit(self: *Grid, depth: usize) Error!bool {
            const arena = self.writer.arena;
            var columns = self.starts.keys();
            if (columns.len < 2 or self.rows.items.len == 0 or self.widest_cell >= 2000) return false;
            if (!self.charge(self.rows.items.len *| columns.len *| "  |".len)) return false;
            std.mem.sortUnstable(usize, columns, {}, std.sort.asc(usize));

            columns = withoutTwins(self.rows.items, columns);

            var rows = self.rows.items;
            var title: ?[]const u8 = null;
            // One cell across the whole width is a title, not a header.
            if (rows.len > 2 and (columns.len > 2 or rows[1].head != .none)) {
                title = rows[0].onlyText();
                if (title != null) rows = rows[1..];
            }
            const header_rows = headerRows(rows);
            if (header_rows > 1) {
                const header = try self.joinHeader(rows[0..header_rows], columns) orelse return false;
                rows = rows[header_rows - 1 ..];
                rows[0] = header;
            }

            if (self.caption) |caption| {
                try self.writer.write(caption, depth);
                try self.writer.flush();
            }
            if (title) |body| try self.writer.emit(body);
            var body: std.ArrayList(u8) = .empty;
            for (rows, 0..) |row, i| {
                if (i > 0) try body.append(arena, '\n');
                try body.append(arena, '|');
                for (columns) |column| {
                    const cell = row.covering(column);
                    const content = if (cell != null and cell.?.column == column) cell.?.text else "";
                    try body.print(arena, " {s}{s}|", .{ content, if (content.len > 0) " " else "" });
                }
                if (i == 0) {
                    try body.appendSlice(arena, "\n|");
                    for (columns) |_| try body.appendSlice(arena, " --- |");
                }
            }
            try self.writer.emit(body.items);
            return true;
        }
    };

    // Inline content

    fn text(self: *Writer, raw: []const u8) Error!void {
        var data = raw;
        // Stack Exchange keeps the macros of a post apart with empty groups.
        if (raw.len > "endgroup".len and scan.find(raw, "group") != null) for ([_][]const u8{
            "\\$\\begingroup\\$", "\\$\\endgroup\\$", "$\\begingroup$", "$\\endgroup$",
        }) |mark| {
            data = try std.mem.replaceOwned(u8, self.arena, data, mark, "");
        };
        // Room for all of it, and for a whole block behind the last word.
        try self.line.ensureUnusedCapacity(self.arena, data.len + 1 + copy_block);
        var i: usize = 0;
        while (i < data.len) {
            const c = data[i];
            // White space, no-break and ideographic spaces, and characters without a shape
            // (soft hyphen, zero-width space, direction marks, byte order mark).
            const skipped: usize, const is_space = switch (c) {
                0...0x20 => .{ 1, true },
                0xC2 => if (at(data, i + 1) == 0xA0) .{ 2, true } else if (at(data, i + 1) == 0xAD) .{ 2, false } else .{ 0, false },
                0xE2 => if (at(data, i + 1) == 0x80 and (at(data, i + 2) == 0x8B or at(data, i + 2) == 0x8E or at(data, i + 2) == 0x8F))
                    .{ 3, false }
                else
                    .{ 0, false },
                0xE3 => if (at(data, i + 1) == 0x80 and at(data, i + 2) == 0x80) .{ 3, true } else .{ 0, false },
                0xEF => if (at(data, i + 1) == 0xBB and at(data, i + 2) == 0xBF) .{ 3, false } else .{ 0, false },
                else => .{ 0, false },
            };
            if (skipped > 0) {
                i += skipped;
                if (is_space and self.wantsSpace()) self.line.appendAssumeCapacity(' ');
                continue;
            }
            const start = i;
            i = scanWordEnd(data, i + 1);
            const word = data[start..i];
            if (word.len > max_word and !self.in_code and isMachineWord(word)) continue;
            const len = self.line.items.len;
            if (word.len <= copy_block and start + copy_block <= data.len) {
                self.line.items.ptr[len..][0..copy_block].* = data[start..][0..copy_block].*;
                self.line.items.len = len + word.len;
            } else self.line.appendSliceAssumeCapacity(word);
        }
    }

    const copy_block = 16;

    /// SIMD 1-pass scan for the end of a non-whitespace word (stopping at <= 0x20 or C2/E2/E3/EF).
    fn scanWordEnd(data: []const u8, from: usize) usize {
        var i = from;
        const Vec = @Vector(32, u8);
        const sp: Vec = @splat(0x20);
        const c2: Vec = @splat(0xC2);
        const e2: Vec = @splat(0xE2);
        const e3: Vec = @splat(0xE3);
        const ef: Vec = @splat(0xEF);
        while (i + 32 <= data.len) : (i += 32) {
            const v: Vec = data[i..][0..32].*;
            const stop = (v <= sp) | (v == c2) | (v == e2) | (v == e3) | (v == ef);
            const mask: u32 = @bitCast(stop);
            if (mask != 0) return i + @ctz(mask);
        }
        while (i < data.len) : (i += 1) {
            const b = data[i];
            if (b <= 0x20 or b == 0xC2 or b == 0xE2 or b == 0xE3 or b == 0xEF) break;
        }
        return i;
    }

    /// Longer than the words of any language that sets spaces.
    const max_word = 60;

    /// Identifiers and hashes that a page keeps in its text: digits and letters
    /// change places all the time. Addresses are kept.
    fn isMachineWord(word: []const u8) bool {
        var changes: usize = 0;
        for (word[1..], word[0 .. word.len - 1]) |c, before| {
            if (c >= 0x80 or c == '/') return false;
            changes += @intFromBool(std.ascii.isDigit(c) != std.ascii.isDigit(before));
        }
        return changes * 4 >= word.len;
    }

    fn at(data: []const u8, index: usize) u8 {
        return if (index < data.len) data[index] else 0;
    }

    fn space(self: *Writer) Error!void {
        if (self.wantsSpace()) try self.line.append(self.arena, ' ');
    }

    fn wantsSpace(self: *const Writer) bool {
        const items = self.line.items;
        return items.len > 0 and items[items.len - 1] != ' ' and items[items.len - 1] != '\n';
    }

    /// Text of a subtree without any structure.
    fn allText(self: *Writer, node: *Node) Error!void {
        var walk: Walk = .init(node);
        while (walk.next()) |n| switch (n.type) {
            .text, .cdata => try self.text(n.data()),
            .element => {
                if (n.user == null) walk.skip = true;
                if (isBlock(n.tag()) or n.tag() == .br) try self.space();
            },
            else => {},
        };
    }

    /// Put marks around what was collected since `start`, with the white space
    /// at its ends left outside.
    fn wrap(self: *Writer, start: usize, open: []const u8, close: []const u8) Error!void {
        const collected = self.line.items[start..];
        const body = try self.arena.dupe(u8, trimmed(collected));
        const leading = collected.len > 0 and std.ascii.isWhitespace(collected[0]);
        const trailing = collected.len > 0 and std.ascii.isWhitespace(collected[collected.len - 1]);
        self.line.shrinkRetainingCapacity(start);
        if (leading) try self.space();
        if (body.len == 0) return;
        try self.line.appendSlice(self.arena, open);
        try self.line.appendSlice(self.arena, body);
        try self.line.appendSlice(self.arena, close);
        if (trailing) try self.line.append(self.arena, ' ');
    }

    fn marked(self: *Writer, node: *Node, stat: *const Stat, depth: usize, mark: []const u8, active: *bool) Error!void {
        if (active.* or self.in_heading or self.in_code or stat.has.block) return self.children(node, depth);
        const start = self.line.items.len;
        self.open_marks += 1;
        active.* = true;
        try self.children(node, depth);
        active.* = false;
        self.open_marks -= 1;
        try self.wrap(start, mark, mark);
    }

    fn inlineCode(self: *Writer, node: *Node, stat: *const Stat, depth: usize) Error!void {
        if (self.in_code or (stat.has.block and self.flat == 0)) return self.children(node, depth);
        const start = self.line.items.len;
        self.flat += 1;
        self.in_code = true;
        try self.children(node, depth);
        self.in_code = false;
        self.flat -= 1;
        const has_tick = std.mem.findScalar(u8, self.line.items[start..], '`') != null;
        try self.wrap(start, if (has_tick) "`` " else "`", if (has_tick) " ``" else "`");
    }

    /// `10<sup>6</sup>` must not read as 106.
    fn superscript(self: *Writer, node: *Node, depth: usize) Error!void {
        const start = self.line.items.len;
        try self.children(node, depth);
        if (start == 0 or self.line.items.len <= start) return;
        const before = self.line.items[start - 1];
        if (!std.ascii.isAlphanumeric(before) and before != ')') return;
        const body = self.line.items[start..];
        for (body) |c| if (!std.ascii.isDigit(c) and c != '-' and c != '+') {
            if (body.len > 1) return;
        };
        try self.line.insert(self.arena, start, '^');
    }

    fn math(self: *Writer, node: *Node) Error!void {
        const element = node.element().?;
        var source = element.attr("alttext") orelse "";
        if (source.len == 0) {
            var walk: Walk = .init(node);
            while (walk.next()) |n| if (n.element()) |inner| {
                if (std.mem.eql(u8, inner.attr("encoding") orelse "", "application/x-tex"))
                    source = if (n.first_child) |child| child.data() else "";
            };
        }
        if (source.len == 0) {
            var tex: std.ArrayList(u8) = .empty;
            try self.mathToTex(node, &tex, 0);
            source = tex.items;
        }
        try self.formula(source, isDisplayMath(element));
    }

    /// Whether the formula stands on a line of its own.
    fn isDisplayMath(element: *lxb.Element) bool {
        if (std.mem.eql(u8, element.attr("display") orelse "", "block")) return true;
        var at_node = element.node.parent;
        for (0..4) |_| {
            const around = (at_node orelse return false).element() orelse return false;
            const class = around.attr("class") orelse "";
            if (scan.find(class, "katex-display") != null or scan.find(class, "MathJax_Display") != null) return true;
            if (std.mem.eql(u8, around.attr("display") orelse "", "true")) return true;
            at_node = around.node.parent;
        }
        return false;
    }

    /// Presentation MathML as TeX, for formulas that come without their source.
    fn mathToTex(self: *Writer, node: *Node, out: *std.ArrayList(u8), depth: usize) Error!void {
        if (depth > max_depth) return;
        if (node.type == .text or node.type == .cdata) {
            var words = std.mem.tokenizeAny(u8, node.data(), " \t\r\n");
            while (words.next()) |word| {
                // `\alpha x` and `sin x` need the space between them.
                if (out.items.len > 0 and std.ascii.isAlphanumeric(out.items[out.items.len - 1]) and std.ascii.isAlphanumeric(word[0]) and
                    word.len > 1) try out.append(self.arena, ' ');
                try out.appendSlice(self.arena, word);
            }
            return;
        }
        const element = node.element() orelse return;
        var length: usize = 0;
        const local = lxb_dom_element_local_name(element, &length) orelse return;
        const shape = math_shapes.get(local[0..length]) orelse {
            var child = node.first_child;
            while (child) |c| : (child = c.next) try self.mathToTex(c, out, depth + 1);
            return;
        };
        if (shape.len == 0) return;
        var child = node.first_child;
        for (shape) |part| {
            try out.appendSlice(self.arena, part);
            // Every part but the last stands before a child.
            while (child) |c| : (child = c.next) if (c.type == .element) break;
            const c = child orelse break;
            if (part.ptr == shape[shape.len - 1].ptr) break;
            try self.mathToTex(c, out, depth + 1);
            child = c.next;
        }
    }

    const math_shapes = std.StaticStringMap([]const []const u8).initComptime(.{
        .{ "annotation", &.{} },                       .{ "annotation-xml", &.{} },
        .{ "mfrac", &.{ "\\frac{", "}{", "}" } },      .{ "msup", &.{ "", "^{", "}" } },
        .{ "msub", &.{ "", "_{", "}" } },              .{ "msubsup", &.{ "", "_{", "}^{", "}" } },
        .{ "munder", &.{ "", "_{", "}" } },            .{ "mover", &.{ "", "^{", "}" } },
        .{ "munderover", &.{ "", "_{", "}^{", "}" } }, .{ "msqrt", &.{ "\\sqrt{", "}" } },
    });

    fn formula(self: *Writer, raw: []const u8, is_display: bool) Error!void {
        const source = std.mem.trim(u8, raw, " \t\r\n");
        if (source.len == 0) return;
        const start = self.line.items.len;
        var body = source;
        if (std.mem.cutPrefix(u8, source, "{\\displaystyle")) |inner| body = std.mem.trimEnd(u8, inner, "}");
        // Give back the braces that belong to the formula.
        const opened = std.mem.countScalar(u8, body, '{');
        const closed = std.mem.countScalar(u8, body, '}');
        if (body.len != source.len and opened > closed) body = source["{\\displaystyle".len..][0 .. body.len + opened - closed];
        if (is_display and self.flat == 0 and self.open_marks == 0 and !self.in_link) {
            try self.flush();
            return self.emit(try std.mem.concat(self.arena, u8, &.{ "$$\n", std.mem.trim(u8, body, " \t\r\n"), "\n$$" }));
        }
        try self.text(body);
        const mark = if (is_display) "$$" else "$";
        try self.wrap(start, mark, mark);
    }

    /// The caption of a picture that is not written as text of its own, because
    /// `Page.dropCompanions` took it out of the article.
    fn droppedCaption(self: *Writer, picture: *Node) Error![]const u8 {
        var at_node = picture.parent;
        for (0..5) |_| {
            const around = at_node orelse return "";
            const element = around.element() orelse return "";
            at_node = around.parent;
            if (around.tag() != .figure and !vocabulary.of(element.attr("class") orelse "").has(.caption)) continue;
            var walk: Walk = .init(around);
            while (walk.next()) |node| {
                const inner = node.element() orelse continue;
                if (node.user != null or node.tag() == .script or node.tag() == .style or node.tag() == .noscript) continue;
                if (node.tag() != .figcaption and !vocabulary.of(inner.attr("class") orelse "").has(.caption)) continue;
                const entry = try self.used_captions.getOrPut(self.arena, node);
                if (entry.found_existing) return "";
                var collected: std.ArrayList(u8) = .empty;
                std.mem.swap(std.ArrayList(u8), &collected, &self.line);
                defer std.mem.swap(std.ArrayList(u8), &collected, &self.line);
                try self.allText(node);
                return trimmed(self.line.items);
            }
        }
        return "";
    }

    /// `IMG_1234` or `spring-sale-2024-03`: nobody has described the picture.
    fn isFileName(alt: []const u8) bool {
        return std.mem.findAny(u8, alt, " \t\n") == null and std.mem.findAny(u8, alt, "0123456789") != null and
            (std.mem.findScalar(u8, alt, '_') != null or std.mem.countScalar(u8, alt, '-') >= 2);
    }

    fn image(self: *Writer, element: *lxb.Element) Error!void {
        const caption = if (self.flat == 0) try self.droppedCaption(&element.node) else "";
        const given = std.mem.trim(u8, element.attr("alt") orelse "", " \t\r\n");
        const alt = if (given.len > 0) given else caption;
        if (alt.len == 0 or isFileName(alt)) return;
        if (std.mem.startsWith(u8, alt, "{\\displaystyle")) {
            // The picture repeats the formula when its MathML is on the page.
            const previous = element.node.prev orelse element.node.parent.?;
            if (previous.type == .element and previous.user != null and previous.first_child != null and
                previous.first_child.?.tag() == .math) return;
            return self.formula(alt, false);
        }
        // Emoji pictures are part of the sentence.
        if (alt.len <= 8 and alt[0] >= 0xE2) return self.text(alt);
        if (self.flat > 0 or self.in_link) {
            if (!self.alt_as_text) return;
            // The other pictures of a link show the same thing.
            if (self.in_link) self.alt_as_text = false;
            return self.text(alt);
        }
        const target = try self.base.resolve(self.arena, element.attr("src") orelse "") orelse
            try self.base.resolve(self.arena, element.attr("data-src") orelse "") orelse return;
        const start = self.line.items.len;
        try self.text(alt);
        const label = try self.arena.dupe(u8, trimmed(self.line.items[start..]));
        self.line.shrinkRetainingCapacity(start);
        try self.line.append(self.arena, '!');
        const link = try self.linkText(label, target);
        if (caption.len == 0 or std.mem.eql(u8, caption, alt) or !std.mem.endsWith(u8, link, ")")) {
            try self.line.appendSlice(self.arena, link);
        } else {
            // The title of the picture in Markdown.
            const quoted = try std.mem.replaceOwned(u8, self.arena, caption, "\"", "\\\"");
            try self.line.print(self.arena, "{s} \"{s}\")", .{ link[0 .. link.len - 1], quoted });
        }
    }

    fn anchor(self: *Writer, element: *lxb.Element, stat: *const Stat, depth: usize) Error!void {
        const node = &element.node;
        if (stat.text == 0 and self.flat == 0 and !self.in_link) if (try self.captionedImage(node)) return;
        if (stat.text == 0 and !self.in_link) if (try self.isNamedBelow(element)) |alt| {
            self.repeated.weight += scan.weight(alt);
            self.repeated.words += wordCount(alt);
            return;
        };
        const href = if (self.in_link or stat.is_concealed) null else try self.base.resolve(self.arena, element.attr("href") orelse "");
        if (href == null) {
            if (stat.has.block and self.flat == 0) return self.block(node, depth);
            const start = self.line.items.len;
            self.open_marks += 1;
            try self.children(node, depth);
            self.open_marks -= 1;
            // Permalink signs such as `¶` and `#`.
            if (!hasContent(self.line.items[start..])) self.line.shrinkRetainingCapacity(start);
            return;
        }
        if (!stat.has.block or self.flat > 0) return self.inlineLink(node, stat, href.?, depth);

        try self.flush();
        const one_line = stat.text <= 240 and !stat.has.heading and !stat.has.pre and !stat.has.table;
        if (stat.text == 0 or one_line) {
            try self.inlineLink(node, stat, href.?, depth);
            return self.flush();
        }
        const card_before = self.card;
        self.card = .{ .href = href.?, .wants_heading = stat.has.heading };
        self.in_link = true;
        try self.children(node, depth);
        try self.flush();
        self.in_link = false;
        self.card = card_before;
    }

    /// What the picture in a link says when one of the next links says it in words and leads to the
    /// same place, as the picture and the title of a card do. Null when only the picture tells where the link leads.
    fn isNamedBelow(self: *Writer, link: *lxb.Element) Error!?[]const u8 {
        const href = link.attr("href") orelse return null;
        const alt = altIn(&link.node) orelse return null;
        var place = &link.node;
        var is_inside = false;
        var links: usize = 0;
        for (0..80) |_| {
            place = (if (is_inside) place.first_child else null) orelse next: {
                while (place.next == null) place = place.parent orelse return null;
                break :next place.next.?;
            };
            is_inside = false;
            if (place.type != .element) continue;
            // What was removed is not going to say it.
            const stat = statOf(place) orelse continue;
            is_inside = true;
            if (place.tag() != .a) continue;
            if (stat.text > 0 and std.mem.eql(u8, place.element().?.attr("href") orelse "", href)) {
                // `+15` and `Read more` are no names.
                if (stat.has.heading or stat.text >= 20) return alt;
                const said = try self.textKey(alt);
                const name = try self.textKey(try self.nodeText(place));
                if (name.len >= 4 and (scan.find(said, name) != null or scan.find(name, said) != null)) return alt;
            }
            links += 1;
            if (links == 3) return null;
        }
        return null;
    }

    fn altIn(link: *Node) ?[]const u8 {
        var walk: Walk = .init(link);
        while (walk.next()) |node| if (node.type == .element and node.tag() == .img) {
            const alt = std.mem.trim(u8, node.element().?.attr("alt") orelse "", " \t\r\n");
            if (alt.len > 0) return alt;
        };
        return null;
    }

    /// Write the picture of a link that leads to a larger one, when it has a
    /// caption: Markdown has no place for both the caption and the link.
    fn captionedImage(self: *Writer, link: *Node) Error!bool {
        var walk: Walk = .init(link);
        while (walk.next()) |node| {
            if (node.tag() != .img or node.user == null) continue;
            const before = self.used_captions.count();
            const line_before = self.line.items.len;
            try self.image(node.element().?);
            if (self.used_captions.count() > before) return true;
            self.line.shrinkRetainingCapacity(line_before);
            return false;
        }
        return false;
    }

    fn inlineLink(self: *Writer, node: *Node, stat: *const Stat, href: []const u8, depth: usize) Error!void {
        const start = self.line.items.len;
        const alt_before = self.alt_as_text;
        self.alt_as_text = stat.text == 0;
        self.in_link = true;
        self.flat += 1;
        try self.children(node, depth);
        self.flat -= 1;
        self.in_link = false;
        self.alt_as_text = alt_before;

        const collected = self.line.items[start..];
        if (!hasContent(collected)) {
            self.line.shrinkRetainingCapacity(start);
            return self.space();
        }
        const label = try self.linkText(try self.arena.dupe(u8, trimmed(collected)), href);
        const leading = collected[0] == ' ';
        const trailing = collected[collected.len - 1] == ' ';
        self.line.shrinkRetainingCapacity(start);
        // Links set apart by the layout alone would otherwise touch.
        if (leading or (start > 0 and std.mem.findScalar(u8, ")*", self.line.items[start - 1]) != null)) try self.space();
        try self.line.appendSlice(self.arena, label);
        if (trailing) try self.line.append(self.arena, ' ');
    }

    /// `[body](href)` on one line. A body that already holds a link stays as is.
    fn linkText(self: *Writer, body: []const u8, href: []const u8) Error![]const u8 {
        if (scan.find(body, "](") != null) return body;
        var label: std.ArrayList(u8) = try .initCapacity(self.arena, body.len + href.len + 4);
        const balanced = bracketsBalance(body);
        try label.append(self.arena, '[');
        for (body) |c| {
            if ((c == '[' or c == ']') and !balanced) try label.append(self.arena, '\\');
            try label.append(self.arena, if (c == '\n') ' ' else c);
        }
        try label.print(self.arena, "]({s})", .{href});
        return label.items;
    }

    /// The letters and digits of a text, for comparing headings.
    fn textKey(self: *Writer, body: []const u8) Error![]const u8 {
        const key = try self.arena.alloc(u8, body.len);
        var len: usize = 0;
        var i: usize = 0;
        while (i < body.len) : (i += 1) {
            const c = body[i];
            if (c == ']' and std.mem.startsWith(u8, body[i..], "](")) {
                i = std.mem.findScalarPos(u8, body, i, ')') orelse i;
                continue;
            }
            key[len] = key_letters[c];
            len += @intFromBool(key_letters[c] != 0);
        }
        return key[0..len];
    }
};

/// The letter that a byte is for a comparison, or 0.
const key_letters: [256]u8 = table: {
    var table: [256]u8 = @splat(0);
    for (0..256) |c| if (std.ascii.isAlphanumeric(c) or c >= 0x80) {
        table[c] = std.ascii.toLower(c);
    };
    break :table table;
};

fn trimmed(body: []const u8) []const u8 {
    return std.mem.trim(u8, body, " \n");
}

/// Whether there is a letter or digit, and not only separators and signs.
fn hasContent(body: []const u8) bool {
    for (body) |c| switch (c) {
        '0'...'9', 'A'...'Z', 'a'...'z', 0xC3...0xE1, 0xE3...0xEF => return true,
        else => {},
    };
    return false;
}

fn bracketsBalance(body: []const u8) bool {
    var depth: usize = 0;
    for (body) |c| switch (c) {
        '[' => depth += 1,
        ']' => {
            if (depth == 0) return false;
            depth -= 1;
        },
        else => {},
    };
    return depth == 0;
}

/// Language of a code block, named on the `<pre>`, its `<code>` or a wrapper.
fn codeLanguage(pre: *Node) []const u8 {
    var child = pre.first_child;
    while (child) |inner| : (child = inner.next) if (inner.element()) |code| {
        if (languageOf(code)) |name| return name;
        break;
    };
    var node: ?*Node = pre;
    for (0..3) |_| {
        const element = (node orelse return "").element() orelse return "";
        if (languageOf(element)) |name| return name;
        node = element.node.parent;
    }
    return "";
}

fn languageOf(element: *lxb.Element) ?[]const u8 {
    inline for (.{ "data-lang", "data-language" }) |name| {
        if (element.attr(name)) |value| if (validLanguage(value)) |language| return language;
    }
    // Old READMEs write `<pre lang="python">`; elsewhere it is the language of the reader.
    if (element.node.tag() == .pre or element.node.tag() == .code) if (element.attr("lang")) |value| {
        if (!human_languages.has(value)) if (validLanguage(value)) |language| return language;
    };
    var classes = std.mem.tokenizeAny(u8, element.attr("class") orelse return null, " \t\r\n");
    var after_marker = false;
    while (classes.next()) |class| {
        // `hljs python`, `highlight python` (Hexo), `sourceCode python` (Pandoc)
        if (after_marker and std.mem.findScalar(u8, class, '-') == null and !unnamed_code.has(class))
            if (validLanguage(class)) |language| return language;
        after_marker = std.mem.eql(u8, class, "hljs") or std.mem.eql(u8, class, "highlight") or std.mem.eql(u8, class, "sourceCode");
        if (std.mem.eql(u8, class, "brush:")) if (classes.next()) |name| if (validLanguage(name)) |language| return language;
        for ([_][]const u8{ "language-", "lang-", "highlight-source-", "highlight-" }) |prefix| {
            const name = std.mem.cutPrefix(u8, class, prefix) orelse continue;
            if (validLanguage(name)) |language| return language;
        }
    }
    return null;
}

const human_languages = std.StaticStringMap(void).initComptime(.{
    .{"en"}, .{"en-US"}, .{"en-GB"}, .{"ja"}, .{"ja-JP"}, .{"de"}, .{"fr"}, .{"es"}, .{"it"}, .{"pt"}, .{"pt-BR"},
    .{"zh"}, .{"zh-CN"}, .{"zh-TW"}, .{"ko"}, .{"ru"},    .{"nl"}, .{"pl"}, .{"tr"}, .{"sv"}, .{"cs"}, .{"und"},
});

const unnamed_code = std.StaticStringMap(void).initComptime(.{
    .{"code"}, .{"hljs"}, .{"highlight"}, .{"sourceCode"}, .{"numberLines"}, .{"wrap"}, .{"copy"}, .{"dark"}, .{"light"},
});

fn validLanguage(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len > 20) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "+#-._", c) == null) return null;
    for ([_][]const u8{ "none", "default", "plaintext", "text", "notranslate" }) |unnamed| {
        if (std.ascii.eqlIgnoreCase(name, unnamed)) return null;
    }
    return name;
}

// ---------------------------------------------------------------------------
// Addresses

/// The parts of the page address that relative links build on.
const Base = struct {
    scheme: []const u8 = "",
    /// `https://example.com`
    origin: []const u8 = "",
    path: []const u8 = "",

    fn parse(url: []const u8) Base {
        const scheme_end = scan.find(url, "://") orelse return .{};
        const host_start = scheme_end + 3;
        const host_end = std.mem.findAnyPos(u8, url, host_start, "/?#") orelse url.len;
        const path_end = std.mem.findAnyPos(u8, url, host_end, "?#") orelse url.len;
        return .{ .scheme = url[0..scheme_end], .origin = url[0..host_end], .path = url[host_end..path_end] };
    }

    /// Address of a link, fit for a Markdown target; null when it leads nowhere
    /// else (a place on the same page, a script, inline data).
    fn resolve(self: Base, arena: Allocator, reference: []const u8) Error!?[]const u8 {
        const href = std.mem.trim(u8, reference, " \t\r\n");
        if (href.len == 0 or href[0] == '#') return null;
        var out: std.ArrayList(u8) = .empty;
        if (schemeOf(href)) |scheme| {
            for ([_][]const u8{ "javascript", "data", "blob", "about", "vbscript" }) |unusable| {
                if (std.ascii.eqlIgnoreCase(scheme, unusable)) return null;
            }
        } else if (self.origin.len > 0) {
            if (std.mem.startsWith(u8, href, "//")) {
                try out.print(arena, "{s}:", .{self.scheme});
            } else {
                try out.appendSlice(arena, self.origin);
                const path_end = std.mem.findAny(u8, href, "?#") orelse href.len;
                const path = href[0..path_end];
                const directory = self.path[0..(std.mem.findScalarLast(u8, self.path, '/') orelse 0)];
                if (path.len == 0) {
                    try out.appendSlice(arena, if (self.path.len > 0) self.path else "/");
                } else {
                    try appendPath(arena, &out, if (path[0] == '/') "" else directory, path);
                }
                try appendTarget(arena, &out, href[path_end..]);
                return out.items;
            }
        }
        try appendTarget(arena, &out, href);
        return out.items;
    }

    fn schemeOf(href: []const u8) ?[]const u8 {
        const end = std.mem.findScalar(u8, href, ':') orelse return null;
        if (end == 0 or !std.ascii.isAlphabetic(href[0])) return null;
        for (href[0..end]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "+-.", c) == null) return null;
        return href[0..end];
    }

    /// Append `directory/path` with `.` and `..` segments resolved.
    fn appendPath(arena: Allocator, out: *std.ArrayList(u8), directory: []const u8, path: []const u8) Error!void {
        const root = out.items.len;
        var trailing_slash = false;
        for ([_][]const u8{ directory, path }) |part| {
            var segments = std.mem.tokenizeScalar(u8, part, '/');
            while (segments.next()) |segment| {
                trailing_slash = std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..");
                if (std.mem.eql(u8, segment, "..")) {
                    out.shrinkRetainingCapacity(root + (std.mem.findScalarLast(u8, out.items[root..], '/') orelse 0));
                } else if (!trailing_slash) {
                    try out.append(arena, '/');
                    try appendTarget(arena, out, segment);
                }
            }
        }
        if (trailing_slash or path[path.len - 1] == '/' or out.items.len == root) try out.append(arena, '/');
    }

    /// Characters that would end the Markdown target are percent-encoded.
    fn appendTarget(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Error!void {
        for (text) |c| switch (c) {
            ' ' => try out.appendSlice(arena, "%20"),
            '(' => try out.appendSlice(arena, "%28"),
            ')' => try out.appendSlice(arena, "%29"),
            '<' => try out.appendSlice(arena, "%3C"),
            '>' => try out.appendSlice(arena, "%3E"),
            0...0x1F => {},
            else => try out.append(arena, c),
        };
    }
};

// ---------------------------------------------------------------------------

const testing = std.testing;

test {
    _ = sns;
}

const test_url = "https://example.com/blog/post";

fn expectMarkdown(html: []const u8, expected: []const u8) !void {
    try expectMarkdownWith(.{ .url = test_url }, html, expected);
}

fn expectMarkdownWith(options: Options, html: []const u8, expected: []const u8) !void {
    const result = try extract(testing.allocator, html, options);
    defer deinit(testing.allocator, result);
    try testing.expectEqualStrings(expected, result.markdown);
}

test "a card link becomes a linked heading and plain blocks" {
    try expectMarkdown(
        \\<main><a href="/a?x=1"><div><img src="/a.jpg" alt="Photo"></div>
        \\  <h3>
        \\    First   story
        \\  </h3><p>What happened and why.</p><div>2 hours ago</div></a>
        \\<a href="b"><h3>Second</h3></a></main>
    ,
        \\### [First story](https://example.com/a?x=1)
        \\
        \\What happened and why.
        \\
        \\2 hours ago
        \\
        \\### [Second](https://example.com/blog/b)
        \\
    );
}

test "a short card without a heading becomes one line" {
    try expectMarkdown(
        "<main><a href='/p'>\n<div>USB cable</div>\n<div>2 m</div>\n<p>$5</p></a><ul><li><a href='/q'><p>One</p><p>two</p></a></li></ul></main>",
        "[USB cable 2 m $5](https://example.com/p)\n\n- [One two](https://example.com/q)\n",
    );
}

test "a long card without a heading links its first paragraph" {
    const filler: [30][10]u8 = @splat("long words".*);
    const html = try std.fmt.allocPrint(testing.allocator, "<main><a href='/p'><p>Lead</p><p>{s}</p></a></main>", .{@as([]const u8, @ptrCast(&filler))});
    defer testing.allocator.free(html);
    const expected = try std.fmt.allocPrint(testing.allocator, "[Lead](https://example.com/p)\n\n{s}\n", .{@as([]const u8, @ptrCast(&filler))});
    defer testing.allocator.free(expected);
    try expectMarkdown(html, expected);
}

test "picture links use the alternative text once" {
    try expectMarkdown(
        "<main><a href='/p'><div><img src='/i.png' alt='Red cup'></div></a><a href='/p'><h2>Red cup</h2></a>" ++
            "<a href='/q'><img src='/j.png'></a><a href='/r'></a><p>End [1</p><a href='/s'>a]b</a></main>",
        "## [Red cup](https://example.com/p)\n\nEnd [1\n\n[a\\]b](https://example.com/s)\n",
    );
}

test "the picture of a card is left out when the title below leads to the same place" {
    try expectMarkdown(
        "<main><div><a href='/p'><img src='/i.png' alt='Red cup, front view'></a><p>New</p><a href='/p'>Red cup</a></div>" ++
            // What the next link says is no name, or it leads elsewhere.
            "<div><a href='/q'><img src='/j.png' alt='Blue cup'></a><a href='/q'>+15</a></div>" ++
            "<div><a href='/r'><img src='/k.png' alt='Green cup'></a><a href='/s'>Green cup</a></div></main>",
        "New\n\n[Red cup](https://example.com/p)\n\n[Blue cup](https://example.com/q) [+15](https://example.com/q)\n\n" ++
            "[Green cup](https://example.com/r) [Green cup](https://example.com/s)\n",
    );
    const result = try extract(testing.allocator, "<main><a href='/p'><img src='/i.png' alt='Red cup, front view'></a><a href='/p'>Red cup</a></main>", .{ .url = test_url });
    defer deinit(testing.allocator, result);
    try testing.expectEqual(4, result.repeated_words);
}

test "empty and repeated headings are left out" {
    try expectMarkdownWith(.{ .url = test_url, .keep_title = true },
        \\<title>Tea | Site</title><main><h1>Tea</h1><h2></h2><h2><img src="x.png"></h2><h3> &nbsp; </h3><h2>Tea</h2><p>Tea</p>
        \\<p>Leaves.</p><h2>Brewing<a href="#brewing">¶</a></h2><h2><a href="#b">#</a>Brewing</h2><h1>Tea</h1><p>Water boils.</p><p>Water boils.</p></main>
    , "# Tea\n\nLeaves.\n\n## Brewing\n\nWater boils.\n");
}

test "the title above the article is found, a site name is not taken for it" {
    const prose = "<p>This paragraph is long enough to be the article, because it goes on for a while and says little. " ++
        "It has a second sentence, a third clause, and a closing remark that brings it over the limit for prose.</p>";
    try expectMarkdownWith(.{ .url = test_url, .keep_title = true }, "<title>Story - Site</title><header><h1>Story</h1></header><article>" ++ prose ++ "</article>", "# Story\n\n" ++ prose[3 .. prose.len - 4] ++ "\n");
    try expectMarkdownWith(.{ .url = test_url, .keep_title = true }, "<title>Story - Site</title><h1>Site</h1><main><h2>Story</h2>" ++ prose ++ "</main>", "## Story\n\n" ++ prose[3 .. prose.len - 4] ++ "\n");
}

test "site chrome is removed and the article is kept" {
    try expectMarkdown(
        \\<body class="has-sidebar nav-open"><header><a href="/">Site</a></header><nav><a href="/x">Menu</a></nav>
        \\<div class="breadcrumb"><a href="/">Home</a> / <a href="/blog">Blog</a></div>
        \\<div id="cookie-consent"><p>We use cookies to make this site better for you and for our partners.</p><button>OK</button></div>
        \\<div class="main-menu"><p>The word menu in a class does not remove a paragraph that has no links in it.</p></div>
        \\<p hidden>Hidden</p><p style="color: red; display:none">Unseen</p><span class="sr-only">Skip</span><div aria-hidden="true">Icon</div>
        \\<div role="navigation"><p>Pages</p></div><aside>Popular now</aside><aside class="note"><p>Take care.</p></aside>
        \\<script>var a = "<p>no</p>";</script><style>p{}</style><noscript>Turn on scripts</noscript><svg><title>x</title><text>y</text></svg>
        \\<footer>Copyright</footer></body>
    , "The word menu in a class does not remove a paragraph that has no links in it.\n\nTake care.\n");
}

test "main and article are preferred to the text around them" {
    const long = "Enough prose to be picked as the content of this page, with a number of words that no menu entry would ever have. " ++
        "The second sentence adds what is missing, so that the whole passes two hundred letters without any trouble, even when spaces are not counted at all.";
    try expectMarkdown("<div><p>Sale: everything must go this week, says a box next to the text.</p></div><main><p>" ++ long ++
        "</p></main><div>Other</div>", long ++ "\n");
    try expectMarkdown("<main><article><p>" ++ long ++ "</p></article><section><h2>Also read</h2><article><a href=/1>Another story</a></article>" ++
        "<article><a href=/2>Two</a></article></section></main>", long ++ "\n");
    try expectMarkdown("<div class=page><div class=col><a href=/1>Link one</a> <a href=/2>Link two</a></div><div class=col><p>" ++ long ++
        "</p></div></div>", long ++ "\n");
}

test "data tables keep rows, spans and escaped bars" {
    try expectMarkdown(
        \\<main><table><caption>Prices</caption><thead><tr><th>Item</th><th>Size</th><th>Price</th></tr></thead>
        \\<tbody><tr><td rowspan="2">Cup</td><td>S | M</td><td><b>1</b></td></tr><tr><td>L</td><td><a href="/l">2</a></td></tr>
        \\<tr><td colspan="2">Total</td><td><p>3</p><p>net</p></td></tr><tr><td></td></tr></tbody></table></main>
    ,
        \\Prices
        \\
        \\| Item | Size | Price |
        \\| --- | --- | --- |
        \\| Cup | S \| M | **1** |
        \\| Cup | L | [2](https://example.com/l) |
        \\| Total | | 3 net |
        \\
    );
}

test "nested tables: layout is unfolded, data stays in its cell" {
    try expectMarkdown(
        "<main><table><tr><td><p>Left</p></td><td><table><tr><th>A</th><th>B</th></tr><tr><td>1</td><td>2</td></tr></table></td></tr></table></main>",
        "Left\n\n| A | B |\n| --- | --- |\n| 1 | 2 |\n",
    );
    try expectMarkdown(
        "<main><table><tr><th>K</th><th>V</th></tr><tr><td>x</td><td><table><tr><td>1</td><td>2</td></tr></table></td></tr></table></main>",
        "| K | V |\n| --- | --- |\n| x | 1 2 |\n",
    );
}

test "two header rows become one, and a heading across the table stands above it" {
    try expectMarkdown(
        \\<main><table><thead><tr><th colspan="5">Results</th></tr><tr><th rowspan="2">Team</th><th colspan="2">Home</th><th colspan="2">Away</th></tr>
        \\<tr><th>Won</th><th>Lost</th><th>Won</th><th>Lost</th></tr></thead><tbody><tr><td>A</td><td>1</td><td>2</td><td>3</td><td>4</td></tr></tbody></table></main>
    ,
        \\Results
        \\
        \\| Team | Home / Won | Home / Lost | Away / Won | Away / Lost |
        \\| --- | --- | --- | --- | --- |
        \\| A | 1 | 2 | 3 | 4 |
        \\
    );
    // Without a <thead>, a row of <th> belongs to the header only below a spanning cell.
    try expectMarkdown(
        \\<main><table><tr><th rowspan=2>K</th><th colspan=2>V</th></tr><tr><th>x</th><th>y</th></tr><tr><th colspan=3>Group</th></tr><tr><td>1</td><td>2</td><td>3</td></tr></table></main>
    ,
        \\| K | V / x | V / y |
        \\| --- | --- | --- |
        \\| Group | | |
        \\| 1 | 2 | 3 |
        \\
    );
}

test "a cell spanning more columns than the header has loses nothing" {
    try expectMarkdown(
        \\<main><table><tr><th colspan="2">Quarter</th><th>Total</th></tr><tr><td>Q1</td><td>Q2</td><td>9</td></tr></table></main>
    , "| Quarter | | Total |\n| --- | --- | --- |\n| Q1 | Q2 | 9 |\n");
    try expectMarkdown(
        \\<main><table><tr><th>A</th></tr><tr><td>1</td><td>2</td><td>3</td></tr></table></main>
    , "| A | | |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n");
    // Columns that no cell starts in come from oversized spans alone.
    try expectMarkdown(
        \\<main><table><tr><td></td><td></td><td></td></tr><tr><th>A</th><th colspan="99999">B</th><th>C</th></tr><tr><td>1</td><td colspan="99999999999999999999999">2</td><td>3</td></tr></table></main>
    , "| A | B | C |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n");
}

test "a cell reaches down as far as its rowspan says" {
    // The last column of a row, a row that skips columns, and rowspan=0 for the rest of the section.
    try expectMarkdown(
        \\<main><table><thead><tr><th>A</th><th>B</th><th>C</th></tr></thead><tbody><tr><td>1</td><td>2</td><td rowspan="2">c</td></tr><tr><td>3</td></tr>
        \\<tr><td>4</td><td>5</td><td>6</td></tr><tr><td rowspan="0">z</td><td>7</td><td>8</td></tr><tr><td>9</td></tr><tr><td>10</td><td>11</td></tr></tbody>
        \\<tfoot><tr><td>f</td><td>g</td><td>h</td></tr></tfoot></table></main>
    ,
        \\| A | B | C |
        \\| --- | --- | --- |
        \\| 1 | 2 | c |
        \\| 3 | | c |
        \\| 4 | 5 | 6 |
        \\| z | 7 | 8 |
        \\| z | 9 | |
        \\| z | 10 | 11 |
        \\| f | g | h |
        \\
    );
    // A colspan that runs into a cell from above.
    try expectMarkdown(
        \\<main><table><tr><th>A</th><th>B</th><th>C</th></tr><tr><td>1</td><td rowspan=2>2</td><td>3</td></tr><tr><td colspan=2>4</td><td>5</td></tr><tr><td>6</td><td>7</td><td>8</td></tr></table></main>
    , "| A | B | C |\n| --- | --- | --- |\n| 1 | 2 | 3 |\n| 4 | 2 | 5 |\n| 6 | 7 | 8 |\n");
}

test "a cell cut short by a cell from above does not push the next ones away" {
    try expectMarkdown(
        \\<main><table><tr><th>A</th><th>B</th><th>C</th><th>D</th></tr><tr><td>1</td><td rowspan=2>2</td><td>3</td><td>4</td></tr>
        \\<tr><td colspan=3>5</td><td>6</td><td>7</td></tr></table></main>
    , "| A | B | C | D |\n| --- | --- | --- | --- |\n| 1 | 2 | 3 | 4 |\n| 5 | 2 | 6 | 7 |\n");
}

test "a header that names only its first column stays the header" {
    try expectMarkdown(
        \\<main><table><tr><th>項目</th><th></th><th></th></tr><tr><td>a</td><td>1</td><td>2</td></tr><tr><td>b</td><td>3</td><td>4</td></tr></table></main>
    , "| 項目 | | |\n| --- | --- | --- |\n| a | 1 | 2 |\n| b | 3 | 4 |\n");
    // Alone in its row, or across several columns, it is a title.
    for ([_][]const u8{ "<th>項目</th>", "<th colspan=3>項目</th>", "<th colspan=2>項目</th><th></th>" }) |first| {
        const html = try std.mem.concat(testing.allocator, u8, &.{
            "<main><table><tr>", first, "</tr><tr><th>K</th><th>V</th><th>W</th></tr><tr><td>a</td><td>1</td><td>2</td></tr></table></main>",
        });
        defer testing.allocator.free(html);
        try expectMarkdown(html, "項目\n\n| K | V | W |\n| --- | --- | --- |\n| a | 1 | 2 |\n");
    }
}

test "a cell stays on one line" {
    try expectMarkdown(
        \\<main><table><tr><th>First<br>name</th><th>a|b</th></tr><tr><td>x<br><br/>y
        \\ z</td><td><ul><li>one</li><li>two</li></ul><code>p|q</code></td></tr>
        \\<tr><td>n</td><td>in <table><caption>Cap</caption><tr><th colspan=2>k|l</th></tr><tr><td>1<br>2</td><td><p>3</p><table><tr><td>deep</td></tr></table></td></tr></table> out</td></tr></table></main>
    ,
        \\| First name | a\|b |
        \\| --- | --- |
        \\| x y z | one two `p\|q` |
        \\| n | in Cap k\|l 1 2 3 deep out |
        \\
    );
}

test "wide tables keep every cell, hostile spans stay small" {
    var html: std.ArrayList(u8) = .empty;
    defer html.deinit(testing.allocator);
    try html.appendSlice(testing.allocator, "<main><table><tr>");
    for (0..300) |i| try html.print(testing.allocator, "<th>h{d}</th>", .{i});
    try html.appendSlice(testing.allocator, "</tr><tr>");
    for (0..300) |i| try html.print(testing.allocator, "<td>d{d}</td>", .{i});
    try html.appendSlice(testing.allocator, "</tr></table></main>");
    const wide = try extract(testing.allocator, html.items, .{ .url = test_url });
    defer deinit(testing.allocator, wide);
    try testing.expect(scan.find(wide.markdown, "| h299 |\n") != null);
    try testing.expect(scan.find(wide.markdown, "| d299 |\n") != null);

    html.clearRetainingCapacity();
    try html.appendSlice(testing.allocator, "<main><table><tr>");
    for (0..3000) |i| try html.print(testing.allocator, "<td rowspan=65534 colspan=1000>s{d}</td>", .{i});
    try html.appendSlice(testing.allocator, "</tr>");
    for (0..3000) |i| try html.print(testing.allocator, "<tr><td>r{d}</td></tr>", .{i});
    try html.appendSlice(testing.allocator, "</table></main>");
    const hostile = try extract(testing.allocator, html.items, .{ .url = test_url });
    defer deinit(testing.allocator, hostile);
    try testing.expect(hostile.markdown.len < html.items.len);
    for ([_][]const u8{ "s0", "s2999", "r0", "r2999" }) |cell| try testing.expect(scan.find(hostile.markdown, cell) != null);
}

test "code blocks keep white space, language and fences" {
    try expectMarkdown(
        "<main><pre><code class=\"hljs language-zig\"><span>fn</span> f() {\n\n    return;\n}\n</code></pre>" ++
            "<div class=\"highlight-python3\"><div><pre>a<br>b</pre></div></div><pre>```\nx</pre>" ++
            "<pre class='brush: http notranslate'>GET /</pre><pre data-lang=sh><div>one</div><div></div><div>two</div></pre>" ++
            "<p>Use <code>a  *b*</code> or <code>`c`</code>.</p></main>",
        "```zig\nfn f() {\n\n    return;\n}\n```\n\n```python3\na\nb\n```\n\n````\n```\nx\n````\n\n" ++
            "```http\nGET /\n```\n\n```sh\none\n\ntwo\n```\n\nUse `a *b*` or `` `c` ``.\n",
    );
}

test "lists nest, number and hold blocks" {
    try expectMarkdown(
        \\<main><p>Before</p><ul><li>One<ul><li>Inner</li><li></li></ul></li><li><p>Two</p><p>More</p></li>
        \\<li><pre>x
        \\y</pre></li></ul><p>Between</p><ol start="9"><li>Nine</li><li>Ten<blockquote>Said</blockquote></li></ol>
        \\<blockquote><p>Q1</p><ul><li>L</li></ul><p>Q2</p></blockquote></main>
    ,
        \\Before
        \\
        \\- One
        \\  - Inner
        \\- Two
        \\
        \\  More
        \\- ```
        \\  x
        \\  y
        \\  ```
        \\
        \\Between
        \\
        \\9. Nine
        \\10. Ten
        \\
        \\    > Said
        \\
        \\> Q1
        \\>
        \\> - L
        \\>
        \\> Q2
        \\
    );
}

test "inline marks stay valid" {
    try expectMarkdown(
        "<main><p>a<b> bold </b>b <i>x<i>y</i></i> <b></b>10<sup>6</sup> 1<sup>st</sup> <ruby>猫<rp>(</rp><rt>ねこ</rt><rp>)</rp></ruby>" ++
            "　終<br>line&nbsp;two<br><br>next</p><p>·</p><hr><p># not a heading</p>" ++
            "<p><a href='#top'>Top</a> <a href='javascript:x()'>js</a> <a href='/a (1)'>paren</a><a href='//cdn.example/x/../y'>cdn</a></p></main>",
        "a **bold** b *xy* 10^6 1st 猫(ねこ) 終\nline two\n\nnext\n\n---\n\n\\# not a heading\n\n" ++
            "Top js [paren](https://example.com/a%20%281%29) [cdn](https://cdn.example/x/../y)\n",
    );
}

test "relative links follow the page address and <base>" {
    const base: Base = .parse("https://example.com/a/b/c.html?q=1#f");
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "d", "https://example.com/a/b/d" },
        .{ "./d/", "https://example.com/a/b/d/" },
        .{ "../../../d?x=../y", "https://example.com/d?x=../y" },
        .{ "..", "https://example.com/a/" },
        .{ "/", "https://example.com/" },
        .{ "?p=2", "https://example.com/a/b/c.html?p=2" },
        .{ "mailto:a@b.example", "mailto:a@b.example" },
        .{ " http://other.example/x y ", "http://other.example/x%20y" },
    }) |case| try testing.expectEqualStrings(case[1], (try base.resolve(arena.allocator(), case[0])).?);
    try testing.expectEqual(null, try base.resolve(arena.allocator(), "data:image/png;base64,AA"));
    try testing.expectEqualStrings("x/y", (try Base.parse("").resolve(arena.allocator(), "x/y")).?);
    try expectMarkdown("<base href='/docs/'><main><a href='x'>X</a></main>", "[X](https://example.com/docs/x)\n");
}

test "the App Router stream replaces an empty shell" {
    const result = try extract(testing.allocator,
        \\<!doctype html><title>Loading</title><body><div id="__next"><p>Loading...</p></div>
        \\<script>(self.__next_f=self.__next_f||[]).push([0])</script>
        \\<script>self.__next_f.push([1,"0:{\"f\":[[\"\",{\"children\":[\"blog\",{}]}],[\"$\",\"$L1\",null,{\"children\":\"$L2\"}]]}\n2:[\"$\",\"main\",null,{\"children\":[[\"$\",\"nav\",null,{\"children\":\"Menu of the site\"}],"])</script>
        \\<script>self.__next_f.push([1,"[\"$\",\"h1\",null,{\"children\":\"Tea \\u0026 cups\"}],[\"$\",\"p\",null,{\"children\":[\"Pour \",[\"$\",\"$L3\",null,{\"href\":\"/water\",\"children\":\"hot water\"}],\" over the leaves and wait for three minutes.\"]}]]}]\n"])</script>
    , .{ .url = test_url });
    defer deinit(testing.allocator, result);
    try testing.expectEqualStrings("# Tea & cups\n\nPour [hot water](https://example.com/water) over the leaves and wait for three minutes.\n", result.markdown);
    try testing.expect(result.used_rsc);
    try testing.expectEqual(1, result.heading_count);
    try testing.expectEqual(types.FailKind.none, result.defect);
}

test "JSON-LD and __NEXT_DATA__ replace a teaser" {
    const body = "The first sentence of the story is here, and it goes on. The rest of the story follows, with all of its details and names. " ++
        "A closing remark ends it, after which there is nothing more to say about any of this, however long one looks.";
    const pages = [_][]const u8{
        "<script type='application/ld+json'>{\"@type\":\"NewsArticle\",\"headline\":\"Rain\",\"articleBody\":\"" ++ body ++ "\"}</script>",
        "<script id='__NEXT_DATA__' type='application/json'>{\"props\":{\"pageProps\":{\"post\":{\"title\":\"Rain\",\"content\":\"<p>" ++ body ++ "</p>\"}}}}</script>",
    };
    inline for (pages) |script| {
        const result = try extract(testing.allocator, script ++ "<main><p>The first sentence of the story is here ...</p></main>", .{});
        defer deinit(testing.allocator, result);
        try testing.expectEqualStrings("# Rain\n\n" ++ body ++ "\n", result.markdown);
        try testing.expectEqualStrings("Rain", result.title);
        try testing.expect(result.used_rsc);
    }
}

test "JSON-LD tells a paywalled page, whose articleBody is still the content" {
    const body = "The first sentence of the story is here, and it goes on. The rest of the story follows, with all of its details and names. " ++
        "A closing remark ends it, after which there is nothing more to say about any of this, however long one looks.";
    const teaser = "The first sentence of the story is here ...";
    const with_body = ",\"articleBody\":\"" ++ body ++ "\"";
    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ ",\"isAccessibleForFree\":false" ++ with_body, "# Rain\n\n" ++ body ++ "\n", true },
        .{ ",\"isAccessibleForFree\" : \"False\"" ++ with_body, "# Rain\n\n" ++ body ++ "\n", true },
        .{ ",\"isAccessibleForFree\":true,\"hasPart\":{\"isAccessibleForFree\":false}" ++ with_body, "# Rain\n\n" ++ body ++ "\n", true },
        .{ ",\"isAccessibleForFree\":true" ++ with_body, "# Rain\n\n" ++ body ++ "\n", false },
        .{ with_body, "# Rain\n\n" ++ body ++ "\n", false },
        .{ ",\"isAccessibleForFree\":false", teaser ++ "\n", true },
    };
    inline for (cases) |case| {
        const result = try extract(testing.allocator, "<script type='application/ld+json'>{\"@type\":\"NewsArticle\",\"headline\":\"Rain\"" ++ case[0] ++ "}</script><main><p>" ++ teaser ++ "</p></main>", .{});
        defer deinit(testing.allocator, result);
        try testing.expectEqualStrings(case[1], result.markdown);
        try testing.expectEqual(case[2], result.paywalled);
    }
}

test "markup wins when it already holds the article" {
    const text = "Words of the article that the server has rendered into the page.";
    const result = try extract(testing.allocator, "<script type='application/ld+json'>{\"articleBody\":\"" ++ text ++ "\"}</script><main><h1>A</h1><p>" ++ text ++ "</p></main>", .{});
    defer deinit(testing.allocator, result);
    try testing.expect(!result.used_rsc);
}

test "streamed Suspense segments are put in place" {
    try expectMarkdown(
        \\<main><p>Start.</p><!--$?--><template id="B:0"></template><p>Loading...</p><!--/$--><p>End.</p></main>
        \\<div hidden id="S:0"><p>Middle one.</p><template id="P:1"></template></div><div hidden id="S:1"><p>Middle two.</p></div>
        \\<script>$RS("S:1","P:1")</script><script>$RC=function(a,b){};$RC("B:0","S:0")</script><script>$RC("B:7","S:0")</script>
    , "Start.\n\nMiddle one.\n\nMiddle two.\n\nEnd.\n");
}

test "defects tell empty and thin pages from short ones" {
    const cases = [_]struct { []const u8, types.FailKind }{
        .{ "", .empty },
        .{ "<html><body><div id=root></div><script src=app.js></script>", .empty },
        .{ "<p>Not found</p>", .thin },
        .{ "<title>Example</title><h1>Example</h1><p>This short page is complete and has all it needs.</p><script src=/s.js></script>", .none },
        .{ "<body><p>JavaScript is disabled in your browser. Please enable it to go on.</p><script>" ++ " " ++ ("var configuration = 1; " ++ "var configuration = 2; " ++ "var configuration = 3; ") ++
            "var a = 'a long inline script that boots the application'; var b = 'which would then load the text that is missing here'; " ++
            "var c = 'and which makes the page much larger than what it shows'; var d = 'so that the page counts as a shell'; " ++
            "var e = 'more of the same, because the ratio between the two is what decides'; var f = 'and even more of it';</script>", .thin },
    };
    for (cases) |case| {
        const result = try extract(testing.allocator, case[0], .{});
        defer deinit(testing.allocator, result);
        try testing.expectEqual(case[1], result.defect);
    }
}

test "the files and works at the end of an article stay, other links do not" {
    const long = "<p>" ++ comptime repeat("The office explains the new rule and who has to follow it. ", 12) ++ "</p>";
    const page = "<title>The rule - Office</title><meta property=og:type content=article><main><h1>The rule</h1>" ++ long;
    try expectMarkdownWith(.{ .url = "https://office.example/rule" }, page ++
        "<h2>Material</h2><ul><li><a href=/a/report.pdf?v=2>Report of the committee [PDF: 3.0MB]</a></li></ul>" ++
        "<section><h2>Books</h2><ul><li><cite><a href=/w/x>A long history of rules</a> (2004)</cite></li></ul></section>" ++
        "<ul><li><a href=/news/1>Another page of this office</a></li></ul></main>", comptime blk: {
        const text = std.mem.trimEnd(u8, repeat("The office explains the new rule and who has to follow it. ", 12), " ");
        break :blk text ++ "\n\n## Material\n\n- [Report of the committee [PDF: 3.0MB]](https://office.example/a/report.pdf?v=2)\n\n## Books\n\n- [A long history of rules](https://office.example/w/x) (2004)\n";
    });
}

test "a short entry is whole when the page names it as the text of an article" {
    const head = "<title>Good morning - Diary</title><meta property=og:type content=article>";
    const scripts = "<script>" ++ comptime repeat("var configuration = 1; ", 200) ++ "</script>";
    const links = "<ul>" ++ comptime repeat("<li><a href=/x>Another entry of this diary</a></li>", 20) ++ "</ul>";
    const entry = "<article><h1>Good morning</h1><div class=skin-entryBody>" ++
        "<div>We practised again today, so there was hardly any rest.</div><div>I hope that it will be a good day for all of you.</div></div></article>";
    const text = "We practised again today, so there was hardly any rest.\n\nI hope that it will be a good day for all of you.\n";
    for ([_]struct { []const u8, types.FailKind }{
        .{ head ++ entry ++ "<div class=list>" ++ links ++ "</div>" ++ scripts, .none },
        // Nothing says that this is an article, or that these words are its text.
        .{ "<title>Good morning</title>" ++ entry ++ scripts, .thin },
        .{ head ++ "<h1>Good morning</h1><div><p>We practised again today, so there was hardly any rest.</p><p>I hope that it will be a good day for all of you.</p></div>" ++ scripts, .thin },
        .{ head ++ "<h1>Good morning</h1><div class=article-body><p>Loading the article</p></div>" ++ scripts, .thin },
    }) |case| {
        const result = try extract(testing.allocator, case[0], .{ .url = "https://blog.example/diary/1" });
        defer deinit(testing.allocator, result);
        try testing.expectEqual(case[1], result.defect);
        if (case[1] == .none) try testing.expectEqualStrings(text, result.markdown);
    }
}

test "the frame of a list in the page data is thin, a short text in it is not" {
    const bundle: [16 * 1024]u8 = @splat('x');
    const frame = "<title>デザイン - note</title><main id=main></main><script>self.__next_f.push([1,\"0:[[\\\"$\\\",\\\"a\\\",null,{\\\"href\\\":\\\"#main\\\",\\\"children\\\":\\\"メインコンテンツへスキップ\\\"}]," ++
        "[\\\"$\\\",\\\"h1\\\",null,{\\\"children\\\":\\\"デザインの言語化\\\"}]";
    const end = "]\\n\"])</script><script>" ++ bundle ++ "</script>";
    const text = ",[\\\"$\\\",\\\"p\\\",null,{\\\"children\\\":\\\"毎日ひとつずつ、見たものを言葉にして残しています。今日は喫茶店の看板について。\\\"}]";
    for ([_]struct { []const u8, types.FailKind }{ .{ frame ++ end, .thin }, .{ frame ++ text ++ end, .none } }) |case| {
        const result = try extract(testing.allocator, case[0], .{ .url = "https://note.example/tag/design" });
        defer deinit(testing.allocator, result);
        try testing.expect(result.used_rsc);
        try testing.expectEqual(case[1], result.defect);
    }
}

test "a short page is a failure over HTTP and content once a browser has drawn it" {
    const judge = @import("judge.zig");
    const bundle: [68 * 1024]u8 = @splat('x');
    const medium = "<title>Medium: Read and write stories.</title><main><h2>Human stories &amp; ideas</h2>" ++
        "<p>A place to read, write, and deepen your understanding</p><p>Millions of readers come here every month to learn something new.</p><a href=/m/signin>Start reading</a></main>";
    const nowsecure = "<title>nowsecure.nl</title><main><div class=content><h2 class=content__title>NOWSECURE</h2><h3 class=subtitle>by <span>nodriver</span></h3>" ++
        "<form><div class=cf-turnstile data-sitekey=3x></div></form></div></main><script src=https://challenges.cloudflare.com/turnstile/v0/api.js></script>";
    const x_wall = "<title>X</title><h1>Log in to X</h1><p>See what is happening.</p>";
    const reddit_wall = "<main><h2>Please log in</h2><p>To see this community.</p></main>";
    const cases = [_]struct { []const u8, u16, []const u8, types.FailKind, types.FailKind }{
        .{ "https://medium.com/", 200, medium, .thin, .none },
        .{ "https://nowsecure.nl/", 200, nowsecure, .thin, .none },
        .{ test_url, 200, "<title>App</title><div id=root></div>", .empty, .empty },
        .{ test_url, 200, "<title>App</title><div id=root><p>Loading...</p></div>", .thin, .thin },
        .{ test_url, 200, "<title>App</title><h1>App</h1><noscript>x</noscript><p>Please enable JavaScript to continue.</p>", .thin, .thin },
        .{ test_url, 403, "<h1>Hello</h1><p>There is nothing for you here.</p>", .blocked, .blocked },
        .{ "https://x.com/jack", 200, x_wall, .blocked, .blocked },
        .{ "https://www.reddit.com/r/zig/", 200, reddit_wall, .blocked, .blocked },
    };
    for (cases) |case| {
        const url, const status, const page, const over_http, const drawn = case;
        const html = try std.mem.concat(testing.allocator, u8, &.{ page, "<script>", &bundle, "</script>" });
        defer testing.allocator.free(html);
        const result = try extract(testing.allocator, html, .{ .url = url });
        defer deinit(testing.allocator, result);
        errdefer std.debug.print("{s} {t}: {s}\n", .{ url, result.defect, result.markdown });
        for ([_]types.Tier{ .http, .browser, .headed }, [_]types.FailKind{ over_http, drawn, drawn }) |tier, expected| {
            const decision = judge.decide(.{
                .tier = tier,
                .outcome = .{ .page = .{
                    .response = .{ .status = status, .final_url = url, .content_type = "text/html", .headers_raw = "", .body = html, .elapsed_ms = 1 },
                    .extract = result,
                } },
                .remaining_ms = 0,
            });
            try testing.expectEqual(expected, decision.attempt.defect);
        }
    }
}

test "a wall on X or Reddit is blocked, a post with a login button is not" {
    const x_landing = "<title>X。今⽇も何かが起きている / X</title><main><h1>すべての話題が、ここに。</h1><p>Google で続ける</p><p>メールアドレスまたはユーザー名</p></main>";
    const x_post = "<title>jack on X: \"just setting up my twttr\" / X</title><main><a href=/login>Log in to X</a><article><p>jack @jack</p>" ++
        "<p>just setting up my twttr, and here is a little more text for the test</p></article></main>";
    const old_reddit = "<title>Reddit にようこそ</title><main><h1>オールド Reddit を使用するにはログインしてください</h1>" ++
        "<p>Reddit の安全性を維持するため、オールド Reddit へのアクセスにはアカウントが必要です。</p></main>";
    const refused = "<body><p>You've been blocked by network security.</p><p>If you think you've been blocked by mistake, file a ticket below and we'll look into it.</p></body>";
    const log_in = "<main><h2>Please log in</h2><p>You need to log in to your Reddit account to see this community and what is in it.</p></main>";
    const cases = [_]struct { []const u8, []const u8, types.FailKind }{
        .{ "https://x.com/", x_landing, .blocked },
        .{ "https://x.com/jack/status/20", "<title>X</title><h1>Log in to X</h1><p>See what is happening in the world right now. Sign up today.</p>", .blocked },
        .{ "https://x.com/jack/status/20", "<title>X</title><p>Something went wrong. Try reloading.</p><p>Retry this page after some time has passed.</p>", .blocked },
        .{ "https://x.com/jack/status/20", x_post, .none },
        .{ "https://x.com/i/flow/login?redirect_after_login=%2Fjack", "<p>Any text that is long enough to look like the content of a page.</p>", .blocked },
        .{ "https://x.com:443/login", "<p>Any text that is long enough to look like the content of a page.</p>", .blocked },
        .{ "https://user@x.com/login", "<p>Any text that is long enough to look like the content of a page.</p>", .blocked },
        .{ "https://user:pw@www.reddit.com:443/r/programming/", refused, .blocked },
        .{ "https://x.com@example.com/login", x_landing, .none },
        .{ "https://old.reddit.com/login/?reason=lor2&dest=x", old_reddit, .blocked },
        .{ "https://old.reddit.com/r/programming/", old_reddit, .blocked },
        .{ "https://www.reddit.com/r/programming/", refused, .blocked },
        .{ "https://www.reddit.com/r/programming/", log_in, .blocked },
        .{ "https://consent.youtube.com/m?continue=x", "<h1>Before you continue to YouTube</h1><p>We use cookies and data to deliver Google services.</p>", .blocked },
        // The same words elsewhere are about a wall, not one.
        .{ "https://notreddit.com/", refused, .none },
        .{ "https://example.com/?u=https://x.com/", x_landing, .none },
    };
    for (cases) |case| {
        const result = try extract(testing.allocator, case[1], .{ .url = case[0] });
        defer deinit(testing.allocator, result);
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], result.markdown });
        try testing.expectEqual(case[2], result.defect);
    }
}

test "sections of a portal are kept, related links of an article are not" {
    // The structure of the NHK top page.
    try expectMarkdown(
        \\<main class="main" id="main"><section class="section topNotice"><h2>お知らせ</h2><p>偽のメールにご注意ください</p></section>
        \\<div class="gridContainer"><div class="grid__item -recommend"><section class="section -recommend"><h2>第77回NHK紅白歌合戦</h2>
        \\<h3>曲順決定！</h3><p><a href="/kouhaku/">今年のテーマは「こえていこう、歌とともに。」</a></p></section>
        \\<section><h2>最新ニュース</h2><p><a href="/news/">北海道・三陸沖後発地震注意情報はこちら</a></p></section></div>
        \\<div class="recommend"><a href="/a">見出しのないリンク</a></div></div></main>
    ,
        \\## お知らせ
        \\
        \\偽のメールにご注意ください
        \\
        \\## 第77回NHK紅白歌合戦
        \\
        \\### 曲順決定！
        \\
        \\[今年のテーマは「こえていこう、歌とともに。」](https://example.com/kouhaku/)
        \\
        \\## 最新ニュース
        \\
        \\[北海道・三陸沖後発地震注意情報はこちら](https://example.com/news/)
        \\
    );

    const result = try extract(testing.allocator, "<main><h1>Title</h1>" ++
        "<p>The first paragraph of the article is long enough to be counted as prose by the analysis.</p>" ++
        "<p>A second one follows, because an article seldom has only one, and says something different.</p>" ++
        "<p>With the third the page has clearly more sentences than links, which is what makes it an article.</p>" ++
        "<div class=recommended><h2>Recommended</h2><a href=/1>Another article with a long title</a> <a href=/2>And one more of them</a></div></main>", .{});
    defer deinit(testing.allocator, result);
    try testing.expect(scan.find(result.markdown, "Recommended") == null);
    try testing.expect(scan.find(result.markdown, "With the third") != null);
}

fn repeat(comptime text: []const u8, comptime times: usize) *const [text.len * times]u8 {
    const all: [times][text.len]u8 = @splat(text[0..text.len].*);
    return @ptrCast(&all);
}

/// `{d}` in `text` counts, as no two cards of a page say the same.
fn numbered(comptime text: []const u8, comptime times: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(times * 4000);
        var all: []const u8 = "";
        for (0..times) |i| all = all ++ std.fmt.comptimePrint(text, .{i});
        return all;
    }
}

const test_article = "<p>The first paragraph of the article is long enough to be counted as prose by the analysis.</p>" ++
    "<p>A second one follows, because an article seldom has only one, and says something different.</p>" ++
    "<p>With the third the page has clearly more sentences than links, which is what makes it an article.</p>";
const test_article_text = "The first paragraph of the article is long enough to be counted as prose by the analysis.\n\n" ++
    "A second one follows, because an article seldom has only one, and says something different.\n\n" ++
    "With the third the page has clearly more sentences than links, which is what makes it an article.\n";
const og_article = "<title>Tea - Site</title><meta property=og:type content=article>";

test "the lead article is chosen among many cards" {
    const card = "<article><h2><a href=/x>Another story</a></h2><p>A teaser that has a whole sentence of its own, and then some more words.</p></article>";
    try expectMarkdown(og_article ++ "<article><h1>Tea</h1>" ++ test_article ++ "</article><section>" ++ (comptime repeat(card, 40)) ++ "</section>", test_article_text);
    // Without a heading of its own, before a list that is an article itself.
    try expectMarkdown(og_article ++ "<div><article>" ++ test_article ++ "</article><article>" ++ (comptime repeat(card, 8)) ++ "</article></div>", test_article_text);

    // A list of cards stays whole, whatever it calls itself.
    const list = try extract(testing.allocator, og_article ++ "<main><h1>Tea</h1>" ++ comptime numbered("<article><h2><a href=/x{d}>Another story</a></h2><p>A teaser that has a whole sentence of its own, and then some more words.</p></article>", 12) ++ "</main>", .{ .url = test_url });
    defer deinit(testing.allocator, list);
    try testing.expectEqual(12, std.mem.count(u8, list.markdown, "https://example.com/x"));
}

test "the front page of a site is not trimmed like an article" {
    const html = og_article ++ "<main><h2><a href=/picks>Picks of the day</a></h2>" ++ test_article ++ "<h2><a href=/contests>Contests</a></h2></main>";
    for ([_]struct { []const u8, bool }{ .{ "https://example.com/", true }, .{ "https://example.com", true }, .{ "https://example.com/tea", false }, .{ "https://example.com/?p=1", false } }) |case| {
        const url, const kept = case;
        const result = try extract(testing.allocator, html, .{ .url = url });
        defer deinit(testing.allocator, result);
        for ([_][]const u8{ "Picks of the day", "Contests" }) |heading| {
            try testing.expectEqual(kept, scan.find(result.markdown, heading) != null);
        }
    }
}

test "comments leave an article but not a discussion" {
    const comment = "<li class=comment><p>I have read this with pleasure, and I would like to add a remark of my own to it.</p></li>";
    const comments = "<div id=comments><h2>Replies</h2><ol class=comment-list>" ++ (comptime repeat(comment, 30)) ++ "</ol></div>";
    const post = "<main><h1>Tea</h1><div class=text>" ++ test_article ++ "</div>" ++ comments ++ "</main>";
    try expectMarkdown(og_article ++ post, test_article_text);

    const submission = "<div>A link to a story about tea on example.com</div><div>Sent by a user with twelve points in May</div>" ++
        "<div>Filed under drinks, cups and hot water</div><div>Seen by hundreds of people this week</div>" ++
        "<div>Found by the editors on the front page</div><div>Moved here from another section of it</div><div>Pinned until the end of next month</div>" ++
        "<div>Kept by nine of them for later reading</div><div>Not yet closed to new replies from users</div>";
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ test_url, "<title>Tea</title>" ++ post },
        .{ "https://forum.example.com/t/1", og_article ++ post },
        .{ test_url, og_article ++ "<script type='application/ld+json'>{\"@type\":\"DiscussionForumPosting\"}</script>" ++ post },
        .{ test_url, og_article ++ "<div itemscope itemtype='https://schema.org/QAPage'>" ++ post ++ "</div>" },
        .{ test_url, og_article ++ "<body class='Vanilla Discussion isDesktop'>" ++ post },
        // Only links and short lines stand above the comments.
        .{ test_url, og_article ++ "<main><h1>Tea</h1>" ++ submission ++ comments ++ "</main>" },
    }) |case| {
        const result = try extract(testing.allocator, case[1], .{ .url = case[0] });
        defer deinit(testing.allocator, result);
        errdefer std.debug.print("{s}: {s}\n", .{ case[0], result.markdown });
        try testing.expect(std.mem.count(u8, result.markdown, "I have read this") == 30);
    }
}

test "what surrounds the text of an article is removed" {
    const links = "<ul><li><a href=/1>One more story</a></li><li><a href=/2>Two more stories</a></li><li><a href=/3>Three of them</a></li>" ++
        "<li><a href=/4>Four of them</a></li><li><a href=/5>Five of them</a></li></ul>";
    try expectMarkdown(og_article ++ "<main><h1>Tea</h1><div class=article-body><div><a href=/news>News</a></div><div class=share-buttons>Share this with a friend</div>" ++
        test_article ++ "<figure><img src=/i.png alt=Cup><figcaption>A cup on a table, seen from the side.</figcaption></figure><h3>Read next</h3>" ++ links ++
        "</div><div class=author-bio><p>The author has written about tea for as long as anyone can remember, and lives nearby.</p></div>" ++
        "<div class=footer><p>All rights are reserved by the owner of this site, who can be reached at any time of the day.</p></div></main>", test_article_text ++ "\n![Cup](https://example.com/i.png \"A cup on a table, seen from the side.\")\n");
}

test "links, quotes and sections inside the text of an article are kept" {
    const quote = "<div class=social-embed><blockquote>Just had some tea.</blockquote></div>";
    const callout = "<div>You can <a href=/shop>buy the cup</a> that is used in the pictures.</div><div><a href=/more>Another story</a></div>";
    const result = try extract(testing.allocator, og_article ++ "<main><h1>Tea</h1><p>An introduction stands above the sections, and it belongs to the text as much as they do.</p><section>" ++
        test_article ++ quote ++ callout ++ test_article ++ "</section><section><p>The last section has a different subject, but it is still a part of the same article.</p></section></main>", .{ .url = test_url });
    defer deinit(testing.allocator, result);
    for ([_][]const u8{ "An introduction", "> Just had some tea.", "[buy the cup]", "The last section" }) |kept| {
        errdefer std.debug.print("{s} is not in {s}\n", .{ kept, result.markdown });
        try testing.expect(scan.find(result.markdown, kept) != null);
    }
    // A line that is only a link leads away from the article.
    try testing.expect(scan.find(result.markdown, "Another story") == null);
}

test "trimming that takes too much is undone" {
    const venue = "<div class=caption><p>Place {d} with good tea, long tables and a view of the harbour that nobody forgets.</p><p>It is open from morning to night, and nobody has to book a table in advance.</p></div>";
    const result = try extract(testing.allocator, og_article ++ "<main><h1>Tea</h1>" ++ test_article ++ comptime numbered(venue, 20) ++ "</main>", .{ .url = test_url });
    defer deinit(testing.allocator, result);
    errdefer std.debug.print("{s}\n", .{result.markdown});
    try testing.expectEqual(20, std.mem.count(u8, result.markdown, "good tea"));
}

test "a block that the page shows twice is written once" {
    const quote = "<div><p>Nobody in this town makes better tea, and I have been to every place there is. The leaves are fresh, the water is right, the cups are warm, and the people who pour it know when to talk and when to leave you with your book. I come here every week with my sister.</p></div>";
    const page = "<title>Tea</title><main><h1>Tea</h1><p>We make tea.</p>" ++ quote ++ "<p>It is good.</p>" ++ quote ++ "</main>";
    try expectMarkdown(page, "We make tea.\n\nNobody in this town makes better tea, and I have been to every place there is. The leaves are fresh, the water is right, the cups are warm, and the people who pour it know when to talk and when to leave you with your book. I come here every week with my sister.\n\nIt is good.\n");
    // The same words that lead elsewhere, or that a list says of each item, are no copies.
    const card = "<div><a href=/tea{d}><h3>Tea</h3></a><p>Leaves of the first harvest, dried in the sun and packed by hand in the village.</p></div>";
    const item = "<li>Leaves of the first harvest, dried in the sun and packed by hand in the village.</li>";
    for ([_][]const u8{ comptime numbered(card, 4), "<ul>" ++ (comptime repeat(item, 4)) ++ "</ul>" }) |body| {
        const html = try std.mem.concat(testing.allocator, u8, &.{ "<title>Tea</title><main><h1>Tea</h1>", body, "</main>" });
        defer testing.allocator.free(html);
        const result = try extract(testing.allocator, html, .{ .url = test_url });
        defer deinit(testing.allocator, result);
        try testing.expectEqual(4, std.mem.count(u8, result.markdown, "first harvest"));
    }
}

test "headings that repeat with nothing between them are written once" {
    try expectMarkdown("<title>x</title><h2>Tea</h2><h3>by hand</h3><h2>Tea</h2><h3>by hand</h3><p>Text</p>", "## Tea\n\n### by hand\n\nText\n");
    // With text below each, they are two sections.
    try expectMarkdown("<title>x</title><h2>Tea</h2><p>One</p><h2>Tea</h2><p>Two</p>", "## Tea\n\nOne\n\n## Tea\n\nTwo\n");
}

test "the menu before the first heading is removed, links below it are kept" {
    const html = "<title>x</title><div><a href=/map>Sitemap</a></div><div><a href=/story>Our story</a><a href=/write>Write</a></div>" ++
        "<h2>Human stories</h2><p>A place to read and write.</p><div><a href=/about>About</a></div>";
    try expectMarkdownWith(.{ .url = "https://example.com/" }, html, "## Human stories\n\nA place to read and write.\n\n[About](https://example.com/about)\n");
    // Without a heading the links may be all there is.
    try expectMarkdown("<title>x</title><div><a href=/a>One</a></div><p>Text</p>", "[One](https://example.com/a)\n\nText\n");
}

test "buttons, gallery counters and names of picture files are no text" {
    try expectMarkdown(
        "<title>x</title><p>Good tea.</p><a href=/a>Read more</a><p>Image 3 of 5</p><img src=/a.jpg alt=IMG_2041><img src=/b.jpg alt=COVID-19><div>Yes</div><div>Yes</div>",
        "Good tea.\n\n![COVID-19](https://example.com/b.jpg)\n\nYes\n\nYes\n",
    );
}

test "the labels of fields are removed, other labels stay" {
    try expectMarkdown(
        "<title>x</title><p>Good tea.</p><form><label for=a>First name</label><input id=a><label><input type=checkbox> Green (12)</label></form><label>Open daily</label>",
        "Good tea.\n\nOpen daily\n",
    );
}

const service_text = "<h1>Roof repair</h1><p>We repair roofs of every kind in the whole county, from the first call to the last tile, and we clean up after us.</p>" ++
    "<p>Our people have done this work for thirty years, and each of them knows what a storm does to an old roof in the winter.</p>" ++
    "<p>Call us in the morning and somebody will look at the damage on the same day, whatever the weather may be like.</p>";

test "a service page is trimmed like an article and keeps what readers say" {
    const html = "<title>Roof repair</title><main>" ++ service_text ++
        "<p><a href=/other>Gutters and drains</a></p><div class=comments><p>They came at once and the roof has been dry ever since, thank you very much.</p></div>" ++
        "<div class=footer><p>Some words about the company in the footer, which every page of the site has at its end.</p></div></main>";
    const result = try extract(testing.allocator, html, .{ .url = "https://example.com/services" });
    defer deinit(testing.allocator, result);
    try testing.expect(scan.find(result.markdown, "thirty years") != null);
    try testing.expect(scan.find(result.markdown, "dry ever since") != null);
    try testing.expect(scan.find(result.markdown, "Gutters") == null);
    try testing.expect(scan.find(result.markdown, "in the footer") == null);
}

test "text beside the main element of a list belongs to it when there is more of it" {
    const cards = comptime numbered("<div><a href=/p{d}><h3>Green tea of the first harvest from the hills</h3></a><span>$5</span></div>", 12);
    const about = comptime numbered("<p>Paragraph {d} says how the tea is picked, dried, packed and sent, and what to look for when you buy it.</p>", 15);
    const page = "<title>Tea</title><main><h1>All our teas</h1>" ++ cards ++ "</main><section>";
    for ([_]struct { []const u8, bool }{ .{ about, true }, .{ about[0 .. about.len / 5], false } }) |case| {
        const text, const kept = case;
        const html = try std.mem.concat(testing.allocator, u8, &.{ page, text, "</section>" });
        defer testing.allocator.free(html);
        const result = try extract(testing.allocator, html, .{ .url = "https://example.com/collections/tea" });
        defer deinit(testing.allocator, result);
        try testing.expect(scan.find(result.markdown, "https://example.com/p11") != null);
        try testing.expectEqual(kept, scan.find(result.markdown, "Paragraph 0 says") != null);
    }
}

test "hidden text does not take the place of what the page shows" {
    const cards = comptime numbered("<div><a href=/items>Teapot number {d} with a lid and a handle of bamboo</a></div>", 20);
    const hidden = "<section><div hidden>" ++ (comptime repeat("<p>This text about tea is in the page, but nobody who opens the page can see it.</p>", 8)) ++ "</div></section>";
    const result = try extract(testing.allocator, "<body><section><h2>Ranking</h2>" ++ cards ++ "</section>" ++ hidden, .{ .url = "https://example.com/" });
    defer deinit(testing.allocator, result);
    try testing.expect(scan.find(result.markdown, "Ranking") != null);
    try testing.expect(scan.find(result.markdown, "Teapot number 19") != null);
}

test "a product page keeps its hidden details and drops other products" {
    const details = "Each box holds a hundred grams of whole leaves from one garden in the hills. ";
    const others = "<div>" ++ comptime numbered("<div><a href=/p{d}><h3>Another tea with a long name</h3></a><span>$5</span></div>", 6) ++ "</div>";
    const html = "<title>Green tea</title><main><h1>Green tea</h1>" ++ service_text[service_text.len - 230 ..] ++
        "<div hidden><p>" ++ (comptime repeat(details, 4)) ++ "</p></div><div hidden class=modal><p>" ++ (comptime repeat("Sign in to see your points and your orders. ", 6)) ++ "</p></div>" ++ others ++ "</main>";
    const result = try extract(testing.allocator, html, .{ .url = "https://example.com/products/green-tea" });
    defer deinit(testing.allocator, result);
    try testing.expect(scan.find(result.markdown, "a hundred grams") != null);
    try testing.expect(scan.find(result.markdown, "your points") == null);
    try testing.expect(scan.find(result.markdown, "Another tea") == null);
}

test "a YouTube page gives its video, an article about YouTube stays an article" {
    const script = "<script>var ytInitialPlayerResponse = {\"videoDetails\":{\"title\":\"A video\",\"author\":\"Someone\"}};</script>";
    const html = "<title>YouTube</title>" ++ script ++ "<body><p>The page of a player shows no text of its own without scripts.</p>";
    const video = try extract(testing.allocator, html, .{ .url = "https://www.youtube.com/watch?v=dQw4w9WgXcQ" });
    defer deinit(testing.allocator, video);
    try testing.expectEqualStrings("A video", video.title);
    try testing.expectEqual(.none, video.defect);
    const article = try extract(testing.allocator, html, .{ .url = "https://example.com/how-youtube-works" });
    defer deinit(testing.allocator, article);
    try testing.expect(std.mem.startsWith(u8, article.markdown, "The page of a player"));
}

test "JSON is passed on as data" {
    const cases = [_]struct { []const u8, []const u8, []const u8, types.FailKind }{
        .{ "application/json; charset=utf-8", " {\"a\":\"<b>1</b>\"}\n", "```json\n{\"a\":\"<b>1</b>\"}\n```\n", .none },
        .{ "application/activity+json", "[1]", "```json\n[1]\n```\n", .none },
        .{ "application/json", "{}", "", .empty },
        .{ "application/json", " \n", "", .empty },
    };
    for (cases) |case| {
        const result = try extract(testing.allocator, case[1], .{ .content_type = case[0] });
        defer deinit(testing.allocator, result);
        try testing.expectEqualStrings(case[2], result.markdown);
        try testing.expectEqual(case[3], result.defect);
    }
}

test "broken html and deep nesting are survived" {
    try expectMarkdown("<main><p>One<p><b>Two</main></div></b><table><tr><td>", "One\n\n**Two**\n");
    try expectMarkdown("<main><a href='/x'>open <p>inside</main>", "[open inside](https://example.com/x)\n");

    const depth = 20_000;
    const html = try testing.allocator.alloc(u8, depth * 5 + 4);
    defer testing.allocator.free(html);
    for (0..depth) |i| html[i * 5 ..][0..5].* = "<div>".*;
    html[depth * 5 ..][0..4].* = "deep".*;
    try expectMarkdown(html, "deep\n");
}

test "legacy encodings and counts" {
    const result = try extract(testing.allocator, "<meta charset=Shift_JIS><title>\x93\xfa\x96\x7b</title><h1>\x93\xfa\x96\x7b</h1><p>a b</p>", .{});
    defer deinit(testing.allocator, result);
    try testing.expectEqualStrings("日本", result.title);
    try testing.expectEqualStrings("# 日本\n\na b\n", result.markdown);
    try testing.expectEqual(4, result.text_len);
    try testing.expectEqual(1, result.heading_count);
}

fn expectParts(url: []const u8, html: []const u8, kept: []const []const u8, dropped: []const []const u8) !void {
    const result = try extract(testing.allocator, html, .{ .url = url });
    defer deinit(testing.allocator, result);
    errdefer std.debug.print("{s}\n", .{result.markdown});
    for (kept) |part| try testing.expect(scan.find(result.markdown, part) != null);
    for (dropped) |part| try testing.expect(scan.find(result.markdown, part) == null);
}

test "the source of a program that lies bare in the page is no text" {
    const program = "(function(w,d,s,l,i){w[l]=w[l]||[];w[l].push({'start':new Date().getTime()});})(window,document,'script','layer','ID-1');";
    try expectMarkdown(
        "<title>Tea</title><main><h1>Tea</h1>" ++ program ++ "<p>We make tea in a small town.</p><pre>" ++ program ++ "</pre></main>",
        "We make tea in a small town.\n\n```\n" ++ program ++ "\n```\n",
    );
    // The page data holds a component that writes a script, and nothing else.
    const result = try extract(testing.allocator, "<title>Tea</title><div id=__next></div>" ++ program, .{ .url = test_url });
    defer deinit(testing.allocator, result);
    try testing.expectEqualStrings("", result.markdown);
    try testing.expect(result.defect != .none);

    try testing.expect(isProgram("@media (max-width: 600px) { .menu { display: none; } .box { margin: 0; } }"));
    // Prose about programs is prose.
    try testing.expect(!isProgram("In JavaScript you write var name = {} when you want an object that is empty, and you fill it afterwards."));
    try testing.expect(!isProgram("The set {a; b; c} (see [1]) has three members; each of them is a letter."));
}

test "a class that hides an advertisement is not one" {
    try expectMarkdown("<title>Tea</title><article class=hide-read-more-ad><h1>Tea</h1><p>We make tea in a small town.</p></article>", "We make tea in a small town.\n");
}

const collection_head = "<title>All teas</title><script type=application/ld+json>{\"@type\":\"CollectionPage\"}</script>";

test "a list behind a window that asks for the address is read" {
    const goods = comptime repeat("<li><div><a href=/itm/1>A used laptop with a new battery and a charger</a></div><div>$120.00</div></li>", 60);
    const page = "<div class=results aria-hidden=true><ul>" ++ goods ++ "</ul></div><div role=dialog aria-modal=true>Where to?</div><div>Prices are shown in dollars of the United States.</div>";
    try expectParts("https://example.com/s?q=laptop", collection_head ++ page, &.{ "A used laptop", "$120.00" }, &.{});
    try expectParts("https://example.com/s?q=laptop", collection_head ++ "<div hidden" ++ page["<div class=results".len..], &.{"dollars"}, &.{"A used laptop"});
}

test "goods named after the pager are the list" {
    const card = "<li class='card card--pagination-below'><div><a href=/itm/1>A used laptop with a new battery</a></div><div>$120.00</div><div>Free delivery from Osaka</div></li>";
    const more = "<li class=more><h2>Hand-picked used goods</h2><div><a href=/itm/9>Another laptop of the same make with a charger and a bag, sold by a shop in Kyoto that has been in the business for more than twenty years</a></div><div>$90.00</div><div>The price has been lowered by the shop since last week, and delivery is free for members who order two of them.</div></li>";
    const goods = comptime repeat(card, 8);
    try expectParts("https://example.com/s?q=laptop", collection_head ++ "<main><ul>" ++ goods ++ more ++ goods ++ "</ul></main>", &.{ "A used laptop", "$120.00", "Another laptop" }, &.{});
}

test "the summary that a list hides from screen readers is written without its link" {
    const summary = "The leaves of the first harvest are dried in the sun and packed by hand in the village where they grew.";
    const entry = "<li><h3><a href=/tea{d}>Tea number {0d}</a></h3><a href=/tea{0d} aria-hidden=true>" ++ summary ++ "</a></li>";
    const html = "<title>All teas</title><main><h1>All teas</h1><ul>" ++ comptime numbered(entry, 6) ++ "</ul></main>";
    const result = try extract(testing.allocator, html, .{ .url = "https://example.com/category/tea" });
    defer deinit(testing.allocator, result);
    try testing.expectEqual(6, std.mem.count(u8, result.markdown, summary));
    try testing.expect(scan.find(result.markdown, "[The leaves") == null);
    // In an article such a link repeats something, and elsewhere it may be hidden from all.
    try expectParts(test_url, "<title>Tea</title><article>" ++ service_text ++ "<a href=/x aria-hidden=true>" ++ summary ++ "</a></article>", &.{"thirty years"}, &.{"first harvest"});
    try expectParts("https://example.com/category/tea", "<title>All teas</title><main><h1>All teas</h1>" ++ comptime numbered("<p><a href=/tea{d}>Tea number {0d}</a> grows in the hills.</p>", 6) ++ "<a href=/x aria-hidden=true style='display: none'>" ++ summary ++ "</a></main>", &.{"Tea number 5"}, &.{"first harvest"});
}

test "a column that repeats the one before it is written once" {
    try expectMarkdown(
        "<title>Files</title><main><table><tr><th>Name</th><th>Name</th><th>Date</th></tr><tr><td>src</td><td>src</td><td>May</td></tr><tr><td>lib</td><td>lib</td><td>May</td></tr></table></main>",
        "| Name | Date |\n| --- | --- |\n| src | May |\n| lib | May |\n",
    );
    // One cell or one name that differs makes it another column.
    try expectMarkdown(
        "<title>Files</title><main><table><tr><th>Old</th><th>New</th></tr><tr><td>src</td><td>src</td></tr><tr><td>lib</td><td>lib</td></tr></table></main>",
        "| Old | New |\n| --- | --- |\n| src | src |\n| lib | lib |\n",
    );
}

test "a short block with a heading is written once" {
    const card = "<div><h3>Who we are</h3><p>Two people and a dog who like tea and rain.</p></div>";
    const result = try extract(testing.allocator, "<title>Tea</title><article>" ++ service_text ++ card ++ "<p>Between the two there is a text of some length, which is not repeated.</p>" ++ card ++ "</article>", .{ .url = test_url });
    defer deinit(testing.allocator, result);
    try testing.expectEqual(1, std.mem.count(u8, result.markdown, "a dog who like tea and rain"));
}

test "a short page of a company is more than its introduction" {
    const mission = "<div><h1>Our mission</h1><p>We save the dogs and cats of our county, find each of them a home, and teach their new owners how to look after them. " ++
        "All of us are volunteers, and every gift goes to the animals, for food, for medicine and for the shelter. Nobody here is paid, and nobody has ever asked to be.</p></div>";
    const help = "<div><h2>Volunteer</h2><p>Walk a dog on Saturday, drive a cat to the vet, or answer the phone for an hour.</p><p>Write to us, and we will find a day that suits you.</p></div>";
    try expectParts("https://example.com/about", "<title>Our mission</title><main>" ++ mission ++ help ++ "</main>", &.{ "every gift", "Walk a dog", "suits you" }, &.{});
}

test "the sections that a company or a shop puts forward are content" {
    const promo = "<div class=promo><h2 class=promo__title>Gutters</h2><p class=promo__text>We clean the gutters of your house twice a year, before the leaves fall and after the snow has gone, at a fixed price.</p></div>";
    const bar = "<div class=promo-bar><h2>Sale</h2><p>Only this week you save a tenth of the price on every order, so do not wait until the next storm comes to town.</p></div>";
    try expectParts("https://example.com/services", "<title>Roof repair</title><main>" ++ service_text ++ promo ++ bar ++ service_text ++ "</main>", &.{ "Gutters", "twice a year" }, &.{"Only this week"});
    try expectParts(test_url, "<title>Roof repair</title><article>" ++ service_text ++ promo ++ service_text ++ "</article>", &.{"thirty years"}, &.{"twice a year"});
}

test "reviews are read when customers wrote more about the product than the shop did" {
    const url = "https://example.com/products/green-tea";
    const head = "<title>Green tea</title><script type=application/ld+json>{\"@type\":\"Product\",\"name\":\"Green tea\"}</script><div><h1>Green tea</h1><div class=pane><p>" ++
        comptime repeat("Whole leaves from one garden in the hills, picked in May. ", 6) ++ "</p></div>";
    const review = "<{s} class=review-item><h5>Fresh and mild</h5><p class=review-body>I drink it every morning, and it never turns bitter, even when I forget the pot.</p></{s}>";
    const articles = comptime repeat(std.fmt.comptimePrint(review, .{ "article", "article" }), 8);
    const blocks = comptime repeat(std.fmt.comptimePrint(review, .{ "div", "div" }), 8);
    const kept: []const []const u8 = &.{ "picked in May", "Fresh and mild", "forget the pot" };
    try expectParts(url, head ++ "<div class=pane id=write_review>" ++ articles ++ "</div></div>", kept, &.{});
    try expectParts(url, head ++ "<div class=testimonial-list><div class=home-review>" ++ blocks ++ "</div></div></div>", kept, &.{});
    // A tool to browse reviews, a few of them, and reviews that nothing marks as text of the page.
    for ([_][]const u8{
        "<div class=pane id=reviews><select><option>Newest</select><div class=review-list>" ++ articles ++ "</div></div></div>",
        "<div class=pane id=reviews>" ++ comptime repeat(std.fmt.comptimePrint(review, .{ "article", "article" }), 2) ++ "</div></div>",
        "<div class=pane id=reviews>" ++ blocks ++ "</div></div>",
    }) |tail| {
        const html = try std.mem.concat(testing.allocator, u8, &.{ head, tail });
        defer testing.allocator.free(html);
        try expectParts(url, html, &.{"picked in May"}, &.{"forget the pot"});
    }
}

test "the links behind a tab of a service page are read" {
    const forms = "<ul>" ++ comptime numbered("<li><a href=/f{d}>Application form for roof type {0d}</a></li>", 12) ++ "</ul>";
    const tabs = "<title>Roof repair</title><main>" ++ service_text ++ "<div><div class='tab open'><p>We answer every call on the same day.</p></div><div class=tab hidden><h2>Forms</h2>" ++ forms;
    try expectParts("https://example.com/services", tabs ++ "</div></div></main>", &.{ "same day", "roof type 11" }, &.{});
    try expectParts("https://example.com/services", tabs ++ "<input name=q></div></div></main>", &.{"same day"}, &.{"roof type 11"});
    try expectParts(test_url, tabs ++ "</div></div></main>", &.{"same day"}, &.{"roof type 11"});
}

test "a service page keeps the list of what is offered" {
    const offers = "<ul>" ++ comptime numbered("<li><a href=/s{d}>Repair of roof type {0d}</a></li>", 12) ++ "</ul>";
    try expectParts("https://example.com/services", "<title>Roof repair</title><main>" ++ service_text ++ offers ++ "</main>", &.{ "thirty years", "roof type 11" }, &.{});
}

test "the hidden tab next to an open one is read, and a hidden form is not" {
    const more = "<h2>Delivery</h2><p>" ++ comptime repeat("We send every order within a day, and it takes two more to reach you. ", 6) ++ "</p>";
    const tabs = "<title>Green tea</title><main>" ++ service_text ++ "<div><div class='pane on'><p>Whole leaves from one garden in the hills, picked in May.</p></div><div class=pane hidden>" ++ more;
    const url = "https://example.com/products/green-tea";
    try expectParts(url, tabs ++ "</div></div></main>", &.{ "picked in May", "two more to reach you" }, &.{});
    const short = collection_head ++ "<main><h1>All teas</h1><div><div class=shelf>" ++ comptime numbered("<h3><a href=/tea{d}>Tea number {0d}</a></h3><p>Leaves of harvest {0d}, dried in the sun.</p>", 6) ++
        "</div><div class=shelf hidden>" ++ numbered("<h3><a href=/cup{d}>Cup number {0d}</a></h3><p>Made of clay {0d}, by hand and with care.</p>", 6);
    try expectParts("https://example.com/collections/tea", short ++ "</div></div></main>", &.{ "Tea number 5", "Cup number 5" }, &.{});
    try expectParts("https://example.com/collections/tea", short ++ "<select><option>1</select></div></div></main>", &.{"Tea number 5"}, &.{"Cup number 5"});
}

test "the introduction above the entries of a list belongs to it" {
    const entries = "<div class=grid>" ++ comptime numbered("<article><h3><a href=/tea{d}>Tea number {0d}</a></h3><p>Leaves of harvest {0d}, dried in the sun and packed by hand in the village.</p></article>", 8) ++ "</div>";
    const introduction = "<div><p>Green tea is made of leaves that are heated soon after the harvest, so that they keep their colour. It is lighter than black tea, and it wants cooler water.</p></div>";
    try expectParts("https://example.com/collections/tea", collection_head ++ "<h1>All teas</h1>" ++ introduction ++ "<div><a href=/a>Sort by price</a></div>" ++ entries, &.{ "wants cooler water", "Tea number 7" }, &.{"Sort by price"});
}

test "a few words that are left of a long page are no content" {
    const labels = "<select>" ++ comptime numbered("<option>Choose the garden number {d} in the list of all gardens", 60) ++ "</select>";
    const cases = [_]struct { []const u8, types.FailKind }{
        .{ "<title>Tea</title><main><h1>Tea</h1><p>The list of our teas is on its way to you, one moment please.</p></main>" ++ labels, .thin },
        .{ "<title>Tea</title><main><h1>Tea</h1><p>The list of our teas is on its way to you, one moment please.</p></main>", .none },
        .{ "<title>Tea</title><div class=overlay><div><p>Are you old enough to read about tea? Tell us in which year you were born, and we will let you in at once. " ++ "We ask this because the law of some countries does not allow us to speak of it with the young, and we keep to the law wherever our readers are.</p></div></div>" ++
            "<p>Copyright of the tea house</p>", .thin },
        .{ "<title>Tea</title><div class=overlay><div><h1>Tea</h1><p>We make tea in a small town, and we have done so for as long as anybody who lives here can remember.</p></div></div>", .none },
    };
    for (cases) |case| {
        const result = try extract(testing.allocator, case[0], .{ .url = "https://example.com/" });
        defer deinit(testing.allocator, result);
        errdefer std.debug.print("{s}\n", .{result.markdown});
        try testing.expectEqual(case[1], result.defect);
    }
    try testing.expectEqual(4, wordsOf("[Green tea](https://example.com/a/b/c) is good\n", 100));
    try testing.expectEqual(3, wordCount("緑茶の話です"));
}

test "headings at the end with nothing below them are not written" {
    const text = "<title>Tea</title><article>" ++ service_text ++ service_text[service_text.len - 118 ..] ++ "<h2>Seasons</h2>";
    try expectParts(test_url, text ++ "<h2>Used by</h2><h2>Languages</h2></article>", &.{"on the same day"}, &.{ "Seasons", "Used by", "Languages" });
    try expectParts(test_url, text ++ "<p>In the summer we work from six in the morning, and in the winter we begin when the sun is up.</p></article>", &.{"## Seasons"}, &.{});
}

test "large scripts stay out of the tree and change nothing" {
    const before = "<!doctype html><title>Tea</title><style>p{color:red}</style><!-- <script> --><p>First words of the text.</p><script data-a='1>0' data-b=c\"d>";
    const after = "</script><p>Words after the script.</p><SCRIPT type=application/ld+json>{\"@type\":\"Article\",\"headline\":\"Tea\"}</SCRIPT ><p>The last words.</p>";
    const large = comptime repeat("var a = '<p>no</p>'; ", 4000);
    for ([_][]const u8{ large, large ++ "<!-- <script>x</script> -->" }) |source| {
        const html = try std.mem.concat(testing.allocator, u8, &.{ before, source, after });
        defer testing.allocator.free(html);
        const result = try extract(testing.allocator, html, .{ .url = test_url });
        defer deinit(testing.allocator, result);
        try testing.expectEqualStrings("First words of the text.\n\nWords after the script.\n\nThe last words.\n", result.markdown);
    }
    const html = before ++ large ++ after;
    const lean = try parseLean(html);
    defer lean.deinit();
    var scripts: usize = 0;
    var walk: Walk = .init(lean.root());
    while (walk.next()) |node| if (node.type == .element and node.tag() == .script) {
        const source = if (node.first_child) |text| text.data() else "";
        try testing.expectEqualStrings(if (scripts == 0) "" else "{\"@type\":\"Article\",\"headline\":\"Tea\"}", source);
        scripts += 1;
    };
    try testing.expectEqual(2, scripts);
}

test "running out of memory leaks nothing" {
    const Run = struct {
        fn run(gpa: Allocator) !void {
            const result = try extract(gpa,
                \\<title>T</title><script>self.__next_f.push([1,"0:[\"$\",\"p\",null,{\"children\":\"Text that comes from the stream of the server, and not from the page.\"}]\n"])</script>
                \\<script type="application/ld+json">{"articleBody":"short"}</script>
                \\<main><h1>T</h1><ul><li><a href="/x">x</a></li></ul><table><tr><th rowspan=2>a</th><th colspan=2>b</th></tr><tr><th>c</th><th>d</th></tr><tr><td>1</td></tr></table><pre>c</pre></main>
            , .{ .url = test_url });
            deinit(gpa, result);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "formulas keep their source, and their own line when they had one" {
    try expectMarkdown(
        \\<main><p>Energy <script type="math/tex">E = mc^2</script><span class="MathJax">E=mc2</span> is known.</p>
        \\<script type="math/tex; mode=display">
        \\\int_0^1 x\,dx
        \\</script>
        \\<p><span class="katex-display"><span class="katex"><span class="katex-mathml"><math><semantics><mrow><mi>a</mi></mrow>
        \\<annotation encoding="application/x-tex">a^2</annotation></semantics></math></span><span class="katex-html" aria-hidden="true">a2</span></span></span></p>
        \\<p>Half <mjx-container><mjx-assistive-mml><math><mfrac><mn>1</mn><mn>2</mn></mfrac><msup><mi>x</mi><mn>3</mn></msup></math></mjx-assistive-mml></mjx-container> left</p></main>
    ,
        \\Energy $E = mc^2$ is known.
        \\
        \\$$
        \\\int_0^1 x\,dx
        \\$$
        \\
        \\$$
        \\a^2
        \\$$
        \\
        \\Half $\frac{1}{2}x^{3}$ left
        \\
    );
}

test "the language of a code block is found in the styles of several highlighters" {
    for ([_][]const u8{
        "<pre><code class='hljs python'>x</code></pre>",
        "<figure class='highlight python'><pre>x</pre></figure>",
        "<pre class='sourceCode python'>x</pre>",
        "<pre lang=python>x</pre>",
        "<pre>\n<code data-lang=python>x</code></pre>",
    }) |html| {
        errdefer std.debug.print("{s}\n", .{html});
        try expectMarkdown(html, "```python\nx\n```\n");
    }
    try expectMarkdown("<pre lang=en class='hljs copy'>x</pre>", "```\nx\n```\n");
}

test "a caption stays with its picture in an article" {
    const picture = "<figure><a href=/big.jpg><img src=/a.jpg alt=Boat></a><figcaption>A \"red\" boat (1950)</figcaption></figure>";
    const result = try extract(testing.allocator, og_article ++ "<article><h1>Tea</h1>" ++ test_article ++ picture ++ test_article ++ "</article>", .{ .url = test_url });
    defer deinit(testing.allocator, result);
    try testing.expect(scan.find(result.markdown, "![Boat](https://example.com/a.jpg \"A \\\"red\\\" boat (1950)\")") != null);
}

test "the title is only repeated above the text on request" {
    const html = og_article ++ "<article><header><h1>Tea</h1><h2>What it is</h2><p class=byline>By A. Writer</p></header>" ++ test_article ++ "</article>" ++
        "<meta property=og:description content='What it is'>";
    const without = try extract(testing.allocator, html, .{ .url = test_url });
    defer deinit(testing.allocator, without);
    try testing.expectEqualStrings("Tea", without.title);
    try testing.expect(std.mem.startsWith(u8, without.markdown, "The first paragraph"));
    const with = try extract(testing.allocator, html, .{ .url = test_url, .keep_title = true });
    defer deinit(testing.allocator, with);
    try testing.expect(std.mem.startsWith(u8, with.markdown, "# Tea\n\n"));
}

test "labels of controls, slide numbers and identifiers are no text" {
    try expectMarkdown(
        \\<main><p>広告非表示×</p><ul><li>0</li><li>1</li><li>2</li><li>3</li></ul>
        \\<div role=tooltip>This question shows research effort</div><p>Text</p>
        \\<p>S0d48abc0-6602-4407-a05b-e5f87e8f229cp4b75a245-1d18-4cd6-a8bb-c003e1120f4c</p>
        \\<ul><li>7</li><li>9</li><li>12</li></ul></main>
    , "Text\n\n- 7\n- 9\n- 12\n");
}

test "a segment whose call was cut off still finds its place" {
    try expectMarkdown(
        "<main><p>First</p><template id=\"B:1\"></template><p>Last</p></main><div hidden id=\"S:1\"><p>Middle</p></div>",
        "First\n\nMiddle\n\nLast\n",
    );
}

test "asked for elements are written with everything in them" {
    const doc = try lxb.Document.parse("<body><nav class=menu><a href=/a>A</a></nav><aside><p>One <b>two</b></p></aside>");
    defer doc.deinit();
    var nodes: [3]*Node = undefined;
    var count: usize = 0;
    var walk: Walk = .init(doc.root());
    while (walk.next()) |node| switch (node.tag()) {
        .nav, .aside, .p => {
            nodes[count] = node;
            count += 1;
        },
        else => {},
    };
    const markdown = try renderNodes(testing.allocator, doc, nodes[0..count], test_url);
    defer testing.allocator.free(markdown);
    try testing.expectEqualStrings("[A](https://example.com/a)\n\nOne **two**\n", markdown);
}

test "parseLean strips inline SVG bodies and metadata_out reuses the same DOM without leaks" {
    const paths = comptime repeat("<path d='M0 0 L10 10'/>", 20);
    const html = "<!doctype html><html lang='en'><head><title>Tea</title><meta name='description' content='Leaf notes'></head><body>" ++
        "<svg viewBox='0 0 1 1'/><svg><svg>" ++ paths ++ "</svg><title>icon</title></svg>" ++
        "<main><p>First words of the text with a <a href='/more'>link</a>.</p></main></body></html>";
    const lean = try parseLean(html);
    defer lean.deinit();
    var paths_in_dom: usize = 0;
    var walk: Walk = .init(lean.root());
    while (walk.next()) |node| if (node.type == .element and node.tag() == .svg) {
        if (node.first_child != null) paths_in_dom += 1;
    };
    try testing.expectEqual(@as(usize, 0), paths_in_dom);

    const Run = struct {
        fn run(gpa: Allocator) !void {
            var meta: ?metadata.Metadata = null;
            defer if (meta) |m| m.deinit();
            const result = try extract(gpa, html, .{ .url = test_url, .metadata_out = &meta });
            defer deinit(gpa, result);
            try testing.expect(meta != null);
            try testing.expectEqualStrings("Leaf notes", meta.?.description.?);
            try testing.expectEqual(@as(usize, 1), meta.?.links_count);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Run.run, .{});
}

test "a frame that noscript leaves open does not hold the rest of the page" {
    const before = "<!doctype html><html><head><title>T</title></head><body><noscript><iframe src=x /></noscript><main><p>" ++ comptime repeat("Words of the page. ", 20) ++ "</p>";
    // The second page is not well-formed, so lexbor reads it.
    for ([_][]const u8{ before ++ "</main></body></html>", before ++ "<ruby>x</ruby></main></body></html>" }) |html| {
        const result = try extract(testing.allocator, html, .{ .url = test_url });
        defer deinit(testing.allocator, result);
        try testing.expect(scan.find(result.markdown, "Words of the page.") != null);
    }
}

test "a shop page leaves out other goods, and keeps what comes after them" {
    const goods = comptime repeat("<li><a href=/o><h3>Another cup of a similar kind</h3></a><span>$ 7.00</span></li>", 5);
    const html = "<!doctype html><html><head><title>Cup</title><meta property='og:type' content='product'></head><body><div>" ++
        "<div><h2>People who viewed this item also viewed</h2><ul>" ++ goods ++ "</ul></div>" ++
        "<h1>Cup</h1><p>" ++ comptime repeat("A cup for tea with a handle. ", 12) ++ "</p><p>$ 12.00</p></div></body></html>";
    const result = try extract(testing.allocator, html, .{ .url = "https://example.com/product/cup" });
    defer deinit(testing.allocator, result);
    try testing.expect(scan.find(result.markdown, "A cup for tea") != null);
    try testing.expect(scan.find(result.markdown, "$ 12.00") != null);
    try testing.expect(scan.find(result.markdown, "Another cup") == null);
}

test "a list of goods is found under a misleading name or hidden, a menu is not" {
    const goods = comptime repeat("<li><a href=/a><h3>Cup of blue glass</h3></a><span> $ 12.00 </span></li>", 12);
    const menu = comptime repeat("<li><a href=/a>Cups of blue glass and more</a></li>", 12);
    const page = "<!doctype html><html><head><title>Cups</title></head><body><main><h1>Cups</h1>{s}</main></body></html>";
    for ([_][]const u8{
        "<section class=related-product><ul>" ++ goods ++ "</ul></section>",
        "<div style='display:none'><ul>" ++ goods ++ "</ul></div>",
        "<div style='display:none'><ul>" ++ menu ++ "</ul></div>",
    }, [_]bool{ true, true, false }) |content, is_found| {
        const html = try std.fmt.allocPrint(testing.allocator, page, .{content});
        defer testing.allocator.free(html);
        const result = try extract(testing.allocator, html, .{ .url = "https://example.com/category/cups" });
        defer deinit(testing.allocator, result);
        try testing.expectEqual(is_found, scan.find(result.markdown, "blue glass") != null);
    }
}

test "figures and lists are not lost to the one piece of prose beside them" {
    const row = "<tr><td>Net sales of the year</td><td>480,367</td><td>506,849</td></tr>";
    const figures = "<div><h1>Example Motor (7203)</h1><table>" ++ comptime repeat(row, 40) ++ "</table></div>";
    const note = "<div><p>" ++ comptime repeat("The figures come from the reports of the company, and nobody promises that they are right. ", 4) ++ "</p></div>";
    const stock = try extract(testing.allocator, "<body>" ++ figures ++ note, .{ .url = "https://example.com/stock/7203" });
    defer deinit(testing.allocator, stock);
    try testing.expect(scan.find(stock.markdown, "506,849") != null);

    const lead = "<div class=lead><p>" ++ comptime repeat("Shooting stars will be seen from the early morning of the fourth. ", 4) ++ "</p></div>";
    const more = "<ul>" ++ comptime repeat("<li><h3><a href=/science/2>A prize winner speaks to the students of a school</a></h3><time>12:27</time></li>", 40) ++ "</ul>";
    inline for (.{ .{ "https://example.com/science/", true }, .{ "https://example.com/science/20261227-star/", false } }) |case| {
        const list = try extract(testing.allocator, "<body>" ++ lead ++ more, .{ .url = case[0] });
        defer deinit(testing.allocator, list);
        try testing.expectEqual(case[1], scan.find(list.markdown, "prize winner") != null);
    }
}

test "words are counted sixteen bytes at a time as one by one" {
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    var buffer: [70]u8 = undefined;
    for (0..20_000) |_| {
        const text = buffer[0..r.uintAtMost(usize, buffer.len)];
        for (text) |*c| c.* = switch (r.uintLessThan(u8, 4)) {
            0 => r.int(u8),
            1 => ' ',
            else => r.intRangeAtMost(u8, '0', 'z'),
        };
        var words: usize = 0;
        var ideographs: usize = 0;
        var in_word = false;
        for (text) |c| {
            const is_letter = std.ascii.isAlphanumeric(c) or c >= 0x80;
            ideographs += @intFromBool(c >= 0xE3);
            words += @intFromBool(is_letter and !in_word and c < 0xE3);
            in_word = is_letter;
        }
        try testing.expectEqual(words + ideographs / 2, wordCount(text));
    }
}

test "the plain tree is the tree of lexbor" {
    const pieces = [_][]const u8{
        "text",       " ",          "\n",             "a & b",                             "&amp;",                               "&copy;",                         "&copy 1",               "&bogus;",                  "&#8217;",                       "&#x1F600;",                      "1 < 2",                   "\r\n",
        "<p>",        "</p>",       "<div>",          "</div>",                            "<b>",                                 "</b>",                           "<a href=/x>",           "</a>",                     "<span>",                        "</span>",                        "<ul>",                    "</ul>",
        "<ol>",       "</ol>",      "<li>",           "</li>",                             "<dl>",                                "</dl>",                          "<dt>",                  "<dd>",                     "</dd>",                         "<h2>",                           "</h2>",                   "</h3>",
        "<pre>",      "</pre>",     "<form>",         "</form>",                           "<button>",                            "</button>",                      "<select>",              "</select>",                "<option>",                      "</option>",                      "<optgroup>",              "<br>",
        "</br>",      "<hr>",       "<table>",        "</table>",                          "<tbody>",                             "</tbody>",                       "<tr>",                  "</tr>",                    "<td>",                          "</td>",                          "<th>",                    "</th>",
        "<thead>",    "<caption>",  "</caption>",     "<colgroup>",                        "<col>",                               "</colgroup>",                    "<article>",             "</article>",               "<x-y>",                         "</x-y>",                         "<noscript>",              "</noscript>",
        "<svg>",      "</svg>",     "<path d='M0'/>", "<g>",                               "</g>",                                "<svg/>",                         "<title>t&amp;</title>", "<textarea>a<b</textarea>", "<template><p>t</template>",     "<script>if (a < b) {}</script>", "<style>p > a {}</style>", "<iframe><p></iframe>",
        "<!-- c -->", "<![endif]>", "<?xml?>",        "<img src=a.png alt=\"A &quot;B\">", "<div class=A id='b' class=c HIDDEN>", "<p title='a&b=c&amp;d' data-x>", "<input type=hidden />", "</head>",                  "<body class=x lang=en>",        "</body>",                        "</html>",                 "<meta name=a>",
        "<label>",    "</label>",   "<i>",            "</i>",                              "<section>",                           "</section>",                     "<address>",             "</address>",               "<use xlink:href=#a href=#b />", "<ruby>",                         "</ruby>",                 "<rt>",
        "</rt>",      "<rp>",       "<rtc>",          "<nobr>",                            "</nobr>",                             "<object>",                       "</object>",             "<head>",                   "<html class=y>",                "</>",                            "</ x>",                   "</div class>",
        "&#65 b",     "&#",         "<a href=>",      "<a title='&copy=1&ampx'>",          "<textarea>\r\nx</textarea >",         "<!doctype html>",                "<![CDATA[x]]>",         "<code>",                   "</code>",                       "&notit",
    };
    const before = [_][]const u8{ "<!DOCTYPE html><html lang=en><head>", "<!doctype html>\n<html>\n<head>\n<title>T</title></head>\n<body>", "<!doctype html><html><head></head><body><main>", "<!doctype html><html><head></head><body><table><tr><td>", "", "<!-- old page --><html><body>" };
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    var plain: usize = 0;
    var different: usize = 0;
    for (0..runs) |_| {
        var buffer: [15][]const u8 = undefined;
        buffer[0] = before[r.uintLessThan(usize, before.len)];
        var parts: std.ArrayList([]const u8) = .initBuffer(&buffer);
        parts.items.len = 1 + r.intRangeAtMost(usize, 1, 14);
        for (parts.items[1..]) |*part| part.* = pieces[r.uintLessThan(usize, pieces.len)];
        switch (try sameTreesOf(parts.items)) {
            .same => plain += 1,
            .no_plain => {},
            .different => {
                // Leave out what makes no difference.
                var i: usize = parts.items.len;
                while (i > 1) {
                    i -= 1;
                    const part = parts.orderedRemove(i);
                    if (try sameTreesOf(parts.items) != .different) parts.insertAssumeCapacity(i, part);
                }
                for (parts.items) |part| std.debug.print("{s}", .{part});
                std.debug.print("\n", .{});
                different += 1;
                if (different == 12) break;
            },
        }
    }
    try testing.expectEqual(0, different);
    // Giving up on everything would pass too.
    try testing.expect(plain * 4 > runs * 3);
}

fn sameTreesOf(parts: []const []const u8) !Likeness {
    const html = try std.mem.concat(testing.allocator, u8, parts);
    defer testing.allocator.free(html);
    return sameTrees(html);
}
const runs = 20_000;
