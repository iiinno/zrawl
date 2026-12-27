//! Trees of well-formed pages without a run of lexbor.
//!
//! The nodes have the layout of lexbor's, so the extractor reads both alike.
//! Text and values point into the page. The builder knows the tree rules that
//! ordinary pages need and gives up at anything else: `parse` returns null and
//! the caller asks lexbor. A tree that it does return is the one lexbor builds;
//! the tests compare the two.

const std = @import("std");
const lxb = @import("c_lexbor.zig");
const scan = @import("scan.zig");

const Allocator = std.mem.Allocator;
const Node = lxb.Node;
const Element = lxb.Element;
const Error = error{ OutOfMemory, NotPlain };

/// What a start tag does to the tree. Tags that are not here only nest.
const Rule = enum {
    /// Only nests.
    plain,
    /// Closes an open paragraph. Its end tag closes what is open inside.
    block,
    heading,
    pre,
    item,
    definition,
    paragraph,
    /// Misnested, lexbor would open it again: `</b>` must find it innermost.
    formatting,
    empty,
    rule,
    raw,
    rcdata,
    form,
    button,
    select,
    option,
    optgroup,
    table,
    caption,
    colgroup,
    col,
    rows,
    row,
    cell,
    svg,
    template,
    html,
    head,
    body,
    unsupported,
};

const Kind = struct {
    id: usize,
    rule: Rule = .plain,
    /// The search for an open element to close stops here.
    special: bool = false,
};

fn known(id: usize, rule: Rule, special: bool) Kind {
    return .{ .id = id, .rule = rule, .special = special };
}

const kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "a", known(0x06, .formatting, false) },                .{ "abbr", known(0x07, .plain, false) },
    .{ "acronym", known(0x08, .plain, false) },               .{ "address", known(0x09, .block, true) },
    .{ "applet", known(0x11, .unsupported, true) },           .{ "area", known(0x12, .empty, true) },
    .{ "article", known(0x13, .block, true) },                .{ "aside", known(0x14, .block, true) },
    .{ "audio", known(0x15, .plain, false) },                 .{ "b", known(0x16, .formatting, false) },
    .{ "base", known(0x17, .empty, true) },                   .{ "basefont", known(0x18, .unsupported, true) },
    .{ "bdi", known(0x19, .plain, false) },                   .{ "bdo", known(0x1a, .plain, false) },
    .{ "bgsound", known(0x1b, .unsupported, true) },          .{ "big", known(0x1c, .formatting, false) },
    .{ "blink", known(0x1d, .plain, false) },                 .{ "blockquote", known(0x1e, .block, true) },
    .{ "body", known(0x1f, .body, true) },                    .{ "br", known(0x20, .empty, true) },
    .{ "button", known(0x21, .button, true) },                .{ "canvas", known(0x22, .plain, false) },
    .{ "caption", known(0x23, .caption, true) },              .{ "center", known(0x24, .block, true) },
    .{ "cite", known(0x25, .plain, false) },                  .{ "code", known(0x27, .formatting, false) },
    .{ "col", known(0x28, .col, true) },                      .{ "colgroup", known(0x29, .colgroup, true) },
    .{ "data", known(0x2a, .plain, false) },                  .{ "datalist", known(0x2b, .plain, false) },
    .{ "dd", known(0x2c, .definition, true) },                .{ "del", known(0x2d, .plain, false) },
    .{ "details", known(0x2f, .block, true) },                .{ "dfn", known(0x30, .plain, false) },
    .{ "dialog", known(0x31, .block, false) },                .{ "dir", known(0x32, .block, true) },
    .{ "div", known(0x33, .block, true) },                    .{ "dl", known(0x34, .block, true) },
    .{ "dt", known(0x35, .definition, true) },                .{ "em", known(0x36, .formatting, false) },
    .{ "embed", known(0x37, .empty, true) },                  .{ "fieldset", known(0x51, .block, true) },
    .{ "figcaption", known(0x52, .block, true) },             .{ "figure", known(0x53, .block, true) },
    .{ "font", known(0x54, .formatting, false) },             .{ "footer", known(0x55, .block, true) },
    .{ "form", known(0x57, .form, true) },                    .{ "frame", known(0x58, .unsupported, true) },
    .{ "frameset", known(0x59, .unsupported, true) },         .{ "h1", known(0x5b, .heading, true) },
    .{ "h2", known(0x5c, .heading, true) },                   .{ "h3", known(0x5d, .heading, true) },
    .{ "h4", known(0x5e, .heading, true) },                   .{ "h5", known(0x5f, .heading, true) },
    .{ "h6", known(0x60, .heading, true) },                   .{ "head", known(0x61, .head, true) },
    .{ "header", known(0x62, .block, true) },                 .{ "hgroup", known(0x63, .block, true) },
    .{ "hr", known(0x64, .rule, true) },                      .{ "html", known(0x65, .html, true) },
    .{ "i", known(0x66, .formatting, false) },                .{ "iframe", known(0x67, .raw, true) },
    .{ "image", known(0x68, .unsupported, true) },            .{ "img", known(0x69, .empty, true) },
    .{ "input", known(0x6a, .empty, true) },                  .{ "ins", known(0x6b, .plain, false) },
    .{ "isindex", known(0x6c, .unsupported, true) },          .{ "kbd", known(0x6d, .plain, false) },
    .{ "keygen", known(0x6e, .unsupported, true) },           .{ "label", known(0x6f, .plain, false) },
    .{ "legend", known(0x70, .plain, false) },                .{ "li", known(0x71, .item, true) },
    .{ "link", known(0x73, .empty, true) },                   .{ "listing", known(0x74, .unsupported, true) },
    .{ "main", known(0x75, .block, true) },                   .{ "map", known(0x77, .plain, false) },
    .{ "mark", known(0x78, .plain, false) },                  .{ "marquee", known(0x79, .unsupported, true) },
    .{ "math", known(0x7a, .unsupported, false) },            .{ "menu", known(0x7b, .block, true) },
    .{ "meta", known(0x7c, .empty, true) },                   .{ "meter", known(0x7d, .plain, false) },
    .{ "nav", known(0x86, .block, true) },                    .{ "nobr", known(0x88, .unsupported, false) },
    .{ "noembed", known(0x89, .unsupported, true) },          .{ "noframes", known(0x8a, .unsupported, true) },
    .{ "noscript", known(0x8b, .plain, true) },               .{ "object", known(0x8c, .unsupported, true) },
    .{ "ol", known(0x8d, .block, true) },                     .{ "optgroup", known(0x8e, .optgroup, false) },
    .{ "option", known(0x8f, .option, false) },               .{ "output", known(0x90, .plain, false) },
    .{ "p", known(0x91, .paragraph, true) },                  .{ "param", known(0x92, .empty, true) },
    .{ "picture", known(0x94, .plain, false) },               .{ "plaintext", known(0x95, .unsupported, true) },
    .{ "pre", known(0x96, .pre, true) },                      .{ "progress", known(0x97, .plain, false) },
    .{ "q", known(0x98, .plain, false) },                     .{ "rb", known(0x9a, .unsupported, false) },
    .{ "rp", known(0x9b, .unsupported, false) },              .{ "rt", known(0x9c, .unsupported, false) },
    .{ "rtc", known(0x9d, .unsupported, false) },             .{ "ruby", known(0x9e, .unsupported, false) },
    .{ "s", known(0x9f, .formatting, false) },                .{ "samp", known(0xa0, .plain, false) },
    .{ "script", known(0xa1, .raw, true) },                   .{ "search", known(0xa2, .block, true) },
    .{ "section", known(0xa3, .block, true) },                .{ "select", known(0xa4, .select, true) },
    .{ "selectedcontent", known(0xa5, .unsupported, false) }, .{ "slot", known(0xa6, .plain, false) },
    .{ "small", known(0xa7, .formatting, false) },            .{ "source", known(0xa8, .empty, true) },
    .{ "spacer", known(0xa9, .plain, false) },                .{ "span", known(0xaa, .plain, false) },
    .{ "strike", known(0xab, .formatting, false) },           .{ "strong", known(0xac, .formatting, false) },
    .{ "style", known(0xad, .raw, true) },                    .{ "sub", known(0xae, .plain, false) },
    .{ "summary", known(0xaf, .block, true) },                .{ "sup", known(0xb0, .plain, false) },
    .{ "svg", known(0xb1, .svg, false) },                     .{ "table", known(0xb2, .table, true) },
    .{ "tbody", known(0xb3, .rows, true) },                   .{ "td", known(0xb4, .cell, true) },
    .{ "template", known(0xb5, .template, true) },            .{ "textarea", known(0xb6, .rcdata, true) },
    .{ "tfoot", known(0xb8, .rows, true) },                   .{ "th", known(0xb9, .cell, true) },
    .{ "thead", known(0xba, .rows, true) },                   .{ "time", known(0xbb, .plain, false) },
    .{ "title", known(0xbc, .rcdata, true) },                 .{ "tr", known(0xbd, .row, true) },
    .{ "track", known(0xbe, .empty, true) },                  .{ "tt", known(0xbf, .formatting, false) },
    .{ "u", known(0xc0, .formatting, false) },                .{ "ul", known(0xc1, .block, true) },
    .{ "var", known(0xc2, .plain, false) },                   .{ "video", known(0xc3, .plain, false) },
    .{ "wbr", known(0xc4, .empty, true) },                    .{ "xmp", known(0xc5, .unsupported, true) },
});

/// Start tags that end an inline SVG.
const leaves_svg = std.StaticStringMap(void).initComptime(.{
    .{"b"},      .{"big"},           .{"blockquote"}, .{"body"},  .{"br"},  .{"center"}, .{"code"}, .{"dd"},   .{"div"},
    .{"dl"},     .{"dt"},            .{"em"},         .{"embed"}, .{"h1"},  .{"h2"},     .{"h3"},   .{"h4"},   .{"h5"},
    .{"h6"},     .{"head"},          .{"hr"},         .{"i"},     .{"img"}, .{"li"},     .{"menu"}, .{"meta"}, .{"nobr"},
    .{"ol"},     .{"p"},             .{"pre"},        .{"ruby"},  .{"s"},   .{"small"},  .{"span"}, .{"sub"},  .{"sup"},
    .{"strong"}, .{"strike"},        .{"table"},      .{"tt"},    .{"u"},   .{"ul"},     .{"var"},  .{"font"}, .{"listing"},
    // Lexbor reads these by other rules.
    .{"script"}, .{"foreignobject"}, .{"math"},       .{"a"},
});

const entities = std.StaticStringMap([]const u8).initComptime(.{
    .{ "amp", "&" },          .{ "lt", "<" },           .{ "gt", ">" },            .{ "quot", "\"" },
    .{ "apos", "'" },         .{ "nbsp", "\u{a0}" },    .{ "copy", "\u{a9}" },     .{ "reg", "\u{ae}" },
    .{ "trade", "\u{2122}" }, .{ "mdash", "\u{2014}" }, .{ "ndash", "\u{2013}" },  .{ "hellip", "\u{2026}" },
    .{ "lsquo", "\u{2018}" }, .{ "rsquo", "\u{2019}" }, .{ "ldquo", "\u{201c}" },  .{ "rdquo", "\u{201d}" },
    .{ "sbquo", "\u{201a}" }, .{ "bdquo", "\u{201e}" }, .{ "bull", "\u{2022}" },   .{ "middot", "\u{b7}" },
    .{ "laquo", "\u{ab}" },   .{ "raquo", "\u{bb}" },   .{ "lsaquo", "\u{2039}" }, .{ "rsaquo", "\u{203a}" },
    .{ "times", "\u{d7}" },   .{ "divide", "\u{f7}" },  .{ "deg", "\u{b0}" },      .{ "plusmn", "\u{b1}" },
    .{ "euro", "\u{20ac}" },  .{ "pound", "\u{a3}" },   .{ "yen", "\u{a5}" },      .{ "cent", "\u{a2}" },
    .{ "sect", "\u{a7}" },    .{ "para", "\u{b6}" },    .{ "shy", "\u{ad}" },      .{ "frac12", "\u{bd}" },
    .{ "frac14", "\u{bc}" },  .{ "frac34", "\u{be}" },  .{ "sup2", "\u{b2}" },     .{ "sup3", "\u{b3}" },
    .{ "larr", "\u{2190}" },  .{ "rarr", "\u{2192}" },  .{ "uarr", "\u{2191}" },   .{ "darr", "\u{2193}" },
    .{ "ensp", "\u{2002}" },  .{ "emsp", "\u{2003}" },  .{ "thinsp", "\u{2009}" }, .{ "zwnj", "\u{200c}" },
    .{ "zwj", "\u{200d}" },   .{ "lrm", "\u{200e}" },   .{ "rlm", "\u{200f}" },    .{ "minus", "\u{2212}" },
    .{ "agrave", "\u{e0}" },  .{ "aacute", "\u{e1}" },  .{ "acirc", "\u{e2}" },    .{ "atilde", "\u{e3}" },
    .{ "auml", "\u{e4}" },    .{ "aring", "\u{e5}" },   .{ "aelig", "\u{e6}" },    .{ "ccedil", "\u{e7}" },
    .{ "egrave", "\u{e8}" },  .{ "eacute", "\u{e9}" },  .{ "ecirc", "\u{ea}" },    .{ "euml", "\u{eb}" },
    .{ "igrave", "\u{ec}" },  .{ "iacute", "\u{ed}" },  .{ "icirc", "\u{ee}" },    .{ "iuml", "\u{ef}" },
    .{ "ntilde", "\u{f1}" },  .{ "ograve", "\u{f2}" },  .{ "oacute", "\u{f3}" },   .{ "ocirc", "\u{f4}" },
    .{ "otilde", "\u{f5}" },  .{ "ouml", "\u{f6}" },    .{ "oslash", "\u{f8}" },   .{ "ugrave", "\u{f9}" },
    .{ "uacute", "\u{fa}" },  .{ "ucirc", "\u{fb}" },   .{ "uuml", "\u{fc}" },     .{ "szlig", "\u{df}" },
    .{ "Auml", "\u{c4}" },    .{ "Ouml", "\u{d6}" },    .{ "Uuml", "\u{dc}" },     .{ "Eacute", "\u{c9}" },
    .{ "Agrave", "\u{c0}" },  .{ "Ccedil", "\u{c7}" },  .{ "oelig", "\u{153}" },   .{ "iexcl", "\u{a1}" },
    .{ "iquest", "\u{bf}" },  .{ "ordf", "\u{aa}" },    .{ "ordm", "\u{ba}" },     .{ "not", "\u{ac}" },
    .{ "check", "\u{2713}" }, .{ "lbrace", "{" },       .{ "rbrace", "}" },        .{ "lsqb", "[" },
    .{ "rsqb", "]" },         .{ "num", "#" },          .{ "colon", ":" },         .{ "comma", "," },
});

/// The names that also count without the semicolon.
const old_entities = [_][]const u8{
    "AElig",  "AMP",    "Aacute", "Acirc",  "Agrave", "Aring",  "Atilde", "Auml",   "COPY",   "Ccedil", "ETH",
    "Eacute", "Ecirc",  "Egrave", "Euml",   "GT",     "Iacute", "Icirc",  "Igrave", "Iuml",   "LT",     "Ntilde",
    "Oacute", "Ocirc",  "Ograve", "Oslash", "Otilde", "Ouml",   "QUOT",   "REG",    "THORN",  "Uacute", "Ucirc",
    "Ugrave", "Uuml",   "Yacute", "aacute", "acirc",  "acute",  "aelig",  "agrave", "amp",    "aring",  "atilde",
    "auml",   "brvbar", "ccedil", "cedil",  "cent",   "copy",   "curren", "deg",    "divide", "eacute", "ecirc",
    "egrave", "eth",    "euml",   "frac12", "frac14", "frac34", "gt",     "iacute", "icirc",  "iexcl",  "igrave",
    "iquest", "iuml",   "laquo",  "lt",     "macr",   "micro",  "middot", "nbsp",   "not",    "ntilde", "oacute",
    "ocirc",  "ograve", "ordf",   "ordm",   "oslash", "otilde", "ouml",   "para",   "plusmn", "pound",  "quot",
    "raquo",  "reg",    "sect",   "shy",    "sup1",   "sup2",   "sup3",   "szlig",  "thorn",  "times",  "uacute",
    "ucirc",  "ugrave", "uml",    "uuml",   "yacute", "yen",    "yuml",
};

/// The attributes that somebody reads. One takes 160 bytes in the tree, and most of a page's are for its
/// scripts, so the others are left out.
const attr_ids = std.StaticStringMap(usize).initComptime(ids: {
    const own = [_][]const u8{
        "hidden", "aria-hidden", "role",    "itemprop", "itemtype",  "property",      "name",       "content", "type",
        "start",  "value",       "alttext", "encoding", "display",   "src",           "data-src",   "lang",    "xml:lang",
        "rel",    "datetime",    "colspan", "rowspan",  "data-lang", "data-language", "http-equiv",
    };
    var list: [own.len + 5]struct { []const u8, usize } = undefined;
    for (list[0..own.len], own, 0x1000..) |*entry, name, id| entry.* = .{ name, id };
    list[own.len..].* = .{
        .{ "class", lxb.attr_class }, .{ "id", lxb.attr_id }, .{ "style", lxb.attr_style }, .{ "href", lxb.attr_href }, .{ "alt", lxb.attr_alt },
    };
    break :ids list;
});

pub fn attrId(name: []const u8) ?usize {
    return attr_ids.get(name);
}

const Mode = enum { before_html, before_head, in_head, head_noscript, after_head, in_body, after_body, after_html };

const Open = struct { node: *Node, name: []const u8, kind: Kind, in_svg: bool = false };

const max_open = 512;

/// The tree with its nodes in `arena`, or null when the page needs lexbor.
/// `skipped` says which scripts, styles and SVGs to leave empty (`extract.RawTexts`).
pub fn parse(arena: Allocator, html: []const u8, comptime skipped: type) error{OutOfMemory}!?*Node {
    if (std.mem.findScalar(u8, html, 0) != null) return null;
    var builder: Builder = .{ .arena = arena, .html = html, .document = undefined };
    const document = try arena.create(Node);
    document.* = emptyNode(.document, 0x03);
    builder.document = document;
    builder.run(skipped) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotPlain => return null,
    };
    return document;
}

fn emptyNode(kind: lxb.NodeType, id: usize) Node {
    var node = std.mem.zeroes(Node);
    node.type = kind;
    node.local_name = id;
    return node;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\n' or c == '\t' or c == '\r' or c == 0x0c;
}

fn isBlank(text: []const u8) bool {
    for (text) |c| if (!isSpace(c)) return false;
    return true;
}

const Builder = struct {
    arena: Allocator,
    html: []const u8,
    at: usize = 0,
    document: *Node,
    root: ?*Node = null,
    mode: Mode = .before_html,
    open: [max_open]Open = undefined,
    depth: usize = 0,
    has_form: bool = false,

    fn run(self: *Builder, comptime skipped: type) Error!void {
        const html = self.html;
        if (std.mem.startsWith(u8, html, "\xef\xbb\xbf")) self.at = 3;
        while (self.at < html.len) {
            if (html[self.at] != '<') {
                try self.text(try self.textEnd());
                continue;
            }
            const rest = html[self.at + 1 ..];
            if (rest.len == 0) return error.NotPlain;
            switch (rest[0]) {
                'a'...'z', 'A'...'Z' => try self.startTag(skipped),
                '/' => try self.endTag(),
                '!' => try self.markup(rest),
                '?' => try self.bogusComment(self.at + 1),
                else => try self.text(try self.textEnd()),
            }
        }
        switch (self.mode) {
            .in_body, .after_body, .after_html => {},
            else => return error.NotPlain,
        }
    }

    /// The first `<` that begins a tag or a comment.
    fn textEnd(self: *Builder) Error!usize {
        const html = self.html;
        var from = self.at;
        while (std.mem.findScalarPos(u8, html, from, '<')) |lt| {
            if (lt + 1 == html.len) return error.NotPlain;
            switch (html[lt + 1]) {
                'a'...'z', 'A'...'Z', '/', '!', '?' => return lt,
                else => from = lt + 1,
            }
        }
        return html.len;
    }

    fn markup(self: *Builder, rest: []const u8) Error!void {
        if (std.mem.startsWith(u8, rest, "!--")) {
            const start = self.at + 4;
            const end = scan.findPos(self.html, start, "-->") orelse return error.NotPlain;
            const body = self.html[start..end];
            if (std.mem.startsWith(u8, self.html[start..], ">") or std.mem.startsWith(u8, self.html[start..], "->") or
                scan.find(body, "--!>") != null) return error.NotPlain;
            self.at = end + 3;
            return self.comment(body);
        }
        if (rest.len > 7 and std.ascii.eqlIgnoreCase(rest[0..8], "!doctype")) {
            if (self.mode != .before_html) return error.NotPlain;
            self.at = (std.mem.findScalarPos(u8, self.html, self.at, '>') orelse return error.NotPlain) + 1;
        } else if (std.mem.startsWith(u8, rest, "![CDATA[")) return error.NotPlain else try self.bogusComment(self.at + 2);
    }

    /// `<?xml …>` and `<![endif]>` count as comments.
    fn bogusComment(self: *Builder, start: usize) Error!void {
        const end = std.mem.findScalarPos(u8, self.html, start, '>') orelse return error.NotPlain;
        self.at = end + 1;
        try self.comment(self.html[start..end]);
    }

    fn comment(self: *Builder, body: []const u8) Error!void {
        const parent = switch (self.mode) {
            .before_html, .after_html => self.document,
            .after_body => self.root.?,
            else => self.current().node,
        };
        const node = try self.arena.create(lxb.CharacterData);
        node.* = .{ .node = emptyNode(.comment, 0x04), .data = string(try self.newlines(body)) };
        append(parent, &node.node);
    }

    fn current(self: *Builder) *Open {
        return &self.open[self.depth - 1];
    }

    // -- Text ---------------------------------------------------------------

    fn text(self: *Builder, end: usize) Error!void {
        const raw = self.html[self.at..end];
        self.at = end;
        switch (self.mode) {
            .before_html, .before_head => return if (!isBlank(raw)) error.NotPlain,
            .in_head, .head_noscript, .after_head => if (!isBlank(raw)) return error.NotPlain,
            .in_body => {},
            .after_body, .after_html => if (!isBlank(raw)) {
                self.mode = .in_body;
            },
        }
        switch (self.current().kind.rule) {
            .table, .rows, .row, .colgroup => if (!isBlank(raw)) return error.NotPlain,
            else => {},
        }
        try self.addText(self.current().node, try self.decoded(raw, false));
    }

    fn addText(self: *Builder, parent: *Node, value: []const u8) Error!void {
        if (value.len == 0) return;
        // An end tag that closes nothing does not divide the text around it.
        if (parent.last_child) |last| if (last.type == .text) {
            const before: *lxb.CharacterData = @ptrCast(last);
            before.data = string(try std.mem.concat(self.arena, u8, &.{ before.data.slice(), value }));
            return;
        };
        const node = try self.arena.create(lxb.CharacterData);
        node.* = .{ .node = emptyNode(.text, 0x02), .data = string(value) };
        append(parent, &node.node);
    }

    fn newlines(self: *Builder, raw: []const u8) Error![]const u8 {
        const first = std.mem.findScalar(u8, raw, '\r') orelse return raw;
        var out: std.ArrayList(u8) = try .initCapacity(self.arena, raw.len);
        out.appendSliceAssumeCapacity(raw[0..first]);
        for (raw[first..], first..) |c, i| {
            if (c != '\r') out.appendAssumeCapacity(c) else if (i + 1 == raw.len or raw[i + 1] != '\n') out.appendAssumeCapacity('\n');
        }
        return out.items;
    }

    fn decoded(self: *Builder, raw: []const u8, in_attribute: bool) Error![]const u8 {
        const value = try self.newlines(raw);
        var mark = std.mem.findScalar(u8, value, '&') orelse return value;
        // No reference is shorter than the text it stands for.
        var out: std.ArrayList(u8) = try .initCapacity(self.arena, value.len);
        var copied: usize = 0;
        while (true) {
            out.appendSliceAssumeCapacity(value[copied..mark]);
            copied = mark;
            const rest = value[mark + 1 ..];
            if (rest.len > 0 and rest[0] == '#') {
                const end = std.mem.findScalar(u8, rest[0..@min(rest.len, 10)], ';') orelse return error.NotPlain;
                const is_hex = end > 1 and (rest[1] == 'x' or rest[1] == 'X');
                const digits = rest[if (is_hex) 2 else 1..end];
                for (digits) |c| if (!std.ascii.isHex(c)) return error.NotPlain;
                const code = std.fmt.parseInt(u21, digits, if (is_hex) 16 else 10) catch return error.NotPlain;
                if (code < 0x20 and code != '\n' and code != '\t' or code >= 0x7f and code < 0xa0) return error.NotPlain;
                var buffer: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(code, &buffer) catch return error.NotPlain;
                out.appendSliceAssumeCapacity(buffer[0..len]);
                copied = mark + 1 + end + 1;
            } else {
                var end: usize = 0;
                while (end < rest.len and std.ascii.isAlphanumeric(rest[end])) end += 1;
                if (end == 0 or in_attribute and end < rest.len and rest[end] == '=') {
                    out.appendAssumeCapacity('&');
                    copied = mark + 1;
                } else {
                    if (end == rest.len or rest[end] != ';') {
                        // `&copy 2026` has a sign in it, `R&D` has none.
                        for (old_entities) |old| if (std.mem.startsWith(u8, rest, old)) return error.NotPlain;
                        out.appendAssumeCapacity('&');
                        copied = mark + 1;
                    } else {
                        out.appendSliceAssumeCapacity(entities.get(rest[0..end]) orelse return error.NotPlain);
                        copied = mark + 1 + end + 1;
                    }
                }
            }
            mark = std.mem.findScalarPos(u8, value, copied, '&') orelse break;
        }
        out.appendSliceAssumeCapacity(value[copied..]);
        return out.items;
    }

    // -- Tags ---------------------------------------------------------------

    fn nameEnd(self: *Builder, from: usize) usize {
        var i = from;
        while (i < self.html.len and !isSpace(self.html[i]) and self.html[i] != '/' and self.html[i] != '>') i += 1;
        return i;
    }

    fn lower(self: *Builder, name: []const u8) Error![]const u8 {
        for (name) |c| if (std.ascii.isUpper(c)) return std.ascii.allocLowerString(self.arena, name);
        return name;
    }

    const Tag = struct { name: []const u8, kind: Kind, element: *Element, closes_itself: bool };

    fn readTag(self: *Builder) Error!Tag {
        const html = self.html;
        const name_end = self.nameEnd(self.at + 1);
        const name = try self.lower(html[self.at + 1 .. name_end]);
        // Custom elements only have to differ from each other.
        const kind = kinds.get(name) orelse Kind{ .id = std.hash.Wyhash.hash(0, name) | 1 << 63 };
        const element = try self.arena.create(Element);
        element.* = std.mem.zeroes(Element);
        element.node = emptyNode(.element, kind.id);

        var i = name_end;
        while (true) {
            while (i < html.len and isSpace(html[i])) i += 1;
            if (i >= html.len) return error.NotPlain;
            if (html[i] == '>') {
                self.at = i + 1;
                return .{ .name = name, .kind = kind, .element = element, .closes_itself = false };
            }
            if (html[i] == '/') {
                i += 1;
                if (i < html.len and html[i] == '>') {
                    self.at = i + 1;
                    return .{ .name = name, .kind = kind, .element = element, .closes_itself = true };
                }
                continue;
            }
            const start = i;
            while (i < html.len and !isSpace(html[i]) and html[i] != '/' and html[i] != '>' and html[i] != '=') i += 1;
            if (i == start) return error.NotPlain;
            const attribute = try self.lower(html[start..i]);
            while (i < html.len and isSpace(html[i])) i += 1;
            var value: []const u8 = "";
            if (i < html.len and html[i] == '=') {
                i += 1;
                while (i < html.len and isSpace(html[i])) i += 1;
                if (i >= html.len or html[i] == '>') return error.NotPlain;
                const is_quoted = html[i] == '"' or html[i] == '\'';
                const from, const to = if (is_quoted) .{ i + 1, std.mem.findScalarPos(u8, html, i + 1, html[i]) orelse return error.NotPlain } else unquoted: {
                    var end = i;
                    while (end < html.len and !isSpace(html[end]) and html[end] != '>') end += 1;
                    break :unquoted .{ i, end };
                };
                value = try self.decoded(html[from..to], true);
                i = if (is_quoted) to + 1 else to;
            }
            const in_svg = kind.rule == .svg or self.depth > 0 and self.current().in_svg;
            try self.addAttr(element, attribute, value, in_svg);
        }
    }

    fn addAttr(self: *Builder, element: *Element, written: []const u8, value: []const u8, in_svg: bool) Error!void {
        // `href` and `xlink:href` are two attributes with one local name.
        const linked = if (in_svg) std.mem.cutPrefix(u8, written, "xlink:") else null;
        const name = linked orelse written;
        const id = attr_ids.get(name) orelse return;
        // The first one of a name counts.
        var at = element.first_attr;
        while (at) |a| : (at = a.next) if (linked == null and a.node.local_name == id) return;
        const Stored = extern struct { attr: lxb.Attr, value: lxb.Str };
        const stored = try self.arena.create(Stored);
        stored.attr = std.mem.zeroes(lxb.Attr);
        stored.value = string(value);
        const attr = &stored.attr;
        attr.node = emptyNode(.attribute, id);
        attr.upper_name = @intFromPtr(name.ptr);
        attr.qualified_name = name.len;
        attr.str = &stored.value;
        attr.owner = element;
        attr.prev = element.last_attr;
        if (element.last_attr) |last| last.next = attr else element.first_attr = attr;
        element.last_attr = attr;
    }

    fn insert(self: *Builder, tag: Tag) Error!void {
        append(self.current().node, &tag.element.node);
    }

    fn push(self: *Builder, tag: Tag) Error!void {
        if (self.depth > 0) append(self.current().node, &tag.element.node);
        if (self.depth == max_open) return error.NotPlain;
        self.open[self.depth] = .{ .node = &tag.element.node, .name = tag.name, .kind = tag.kind };
        self.depth += 1;
    }

    fn pushImplied(self: *Builder, name: []const u8) Error!void {
        const kind = kinds.get(name).?;
        const element = try self.arena.create(Element);
        element.* = std.mem.zeroes(Element);
        element.node = emptyNode(.element, kind.id);
        try self.push(.{ .name = name, .kind = kind, .element = element, .closes_itself = false });
    }

    fn startTag(self: *Builder, comptime skipped: type) Error!void {
        const tag_start = self.at;
        const tag = try self.readTag();
        const rule = tag.kind.rule;
        if (rule == .unsupported) return error.NotPlain;
        switch (self.mode) {
            .before_html => {
                if (rule != .html) return error.NotPlain;
                try self.push(tag);
                append(self.document, &tag.element.node);
                self.root = &tag.element.node;
                self.mode = .before_head;
                return;
            },
            .before_head => {
                if (rule != .head) return error.NotPlain;
                try self.push(tag);
                self.mode = .in_head;
                return;
            },
            .in_head, .head_noscript => {
                if (self.mode == .head_noscript and !isOne(tag.name, &.{ "meta", "link", "style" })) {
                    if (rule == .head or std.mem.eql(u8, tag.name, "noscript")) return error.NotPlain;
                    self.depth -= 1;
                    self.mode = .in_head;
                }
                if (self.mode == .in_head and !isOne(tag.name, &.{ "meta", "link", "base", "title", "style", "script", "template", "noscript" })) {
                    // The body begins here, and its tag comes too late.
                    if (rule == .head or rule == .body or rule == .html) return error.NotPlain;
                    self.depth = 1;
                    try self.pushImplied("body");
                    self.mode = .in_body;
                } else if (std.mem.eql(u8, tag.name, "noscript")) self.mode = .head_noscript;
            },
            .after_head => {
                if (rule != .body) return error.NotPlain;
                try self.push(tag);
                self.mode = .in_body;
                return;
            },
            .in_body => {},
            .after_body, .after_html => self.mode = .in_body,
        }

        const around = self.current();
        if (around.in_svg) return self.svgTag(tag);
        switch (around.kind.rule) {
            .table, .rows, .row, .colgroup => switch (rule) {
                .caption, .colgroup, .col, .rows, .row, .cell => {},
                .raw => if (around.kind.rule == .colgroup or std.mem.eql(u8, tag.name, "iframe")) return error.NotPlain,
                .template => {},
                else => return error.NotPlain,
            },
            .select, .option, .optgroup => switch (rule) {
                .option, .optgroup => {},
                else => return error.NotPlain,
            },
            else => {},
        }
        switch (rule) {
            .plain => try self.push(tag),
            .block => {
                try self.closeParagraph();
                try self.push(tag);
            },
            .paragraph => {
                try self.closeParagraph();
                try self.push(tag);
            },
            .heading => {
                try self.closeParagraph();
                if (self.current().kind.rule == .heading) return error.NotPlain;
                try self.push(tag);
            },
            .pre => {
                try self.closeParagraph();
                try self.push(tag);
                self.skipNewline();
            },
            .form => {
                if (self.has_form) return error.NotPlain;
                try self.closeParagraph();
                try self.push(tag);
                self.has_form = true;
            },
            .item, .definition => {
                var i = self.depth;
                while (i > 0) {
                    i -= 1;
                    const open = self.open[i];
                    if (open.kind.rule == rule) {
                        try self.popTo(i);
                        break;
                    }
                    if (open.kind.special and !isOne(open.name, &.{ "address", "div", "p" })) break;
                }
                try self.closeParagraph();
                try self.push(tag);
            },
            .formatting => {
                if (tag.name.len == 1 and tag.name[0] == 'a' and self.isOpen("a")) return error.NotPlain;
                try self.push(tag);
            },
            .button => {
                if (self.isOpen("button")) return error.NotPlain;
                try self.push(tag);
            },
            .select => {
                if (self.isOpen("select")) return error.NotPlain;
                try self.push(tag);
            },
            .option => {
                if (self.current().kind.rule == .option) self.depth -= 1;
                try self.push(tag);
            },
            .optgroup => {
                if (self.current().kind.rule == .option) self.depth -= 1;
                if (self.current().kind.rule == .optgroup and self.isOpen("select")) self.depth -= 1;
                try self.push(tag);
            },
            .empty => try self.insert(tag),
            .rule => {
                try self.closeParagraph();
                try self.insert(tag);
            },
            .raw, .rcdata => {
                try self.insert(tag);
                if (tag.closes_itself and std.mem.eql(u8, tag.name, "iframe") and skipped.isUnclosedFrame(self.html[self.at..])) return;
                try self.rawText(tag, tag_start, rule == .rcdata, skipped);
            },
            .table => {
                // Whether it closes a paragraph depends on the doctype.
                if (self.paragraph() != null) return error.NotPlain;
                try self.push(tag);
            },
            .caption, .colgroup, .col, .rows, .row, .cell => try self.tablePart(tag),
            .svg => {
                try self.insert(tag);
                if (tag.closes_itself) return;
                const end = skipped.findSvgEnd(self.html, self.at) orelse return error.NotPlain;
                if (skipped.isDropped(.{ .tag = "", .start = self.at, .end = end, .is_script = false }, self.html)) {
                    self.at = end;
                    self.at = (std.mem.findScalarPos(u8, self.html, end, '>') orelse return error.NotPlain) + 1;
                    return;
                }
                if (self.depth == max_open) return error.NotPlain;
                self.open[self.depth] = .{ .node = &tag.element.node, .name = tag.name, .kind = tag.kind, .in_svg = true };
                self.depth += 1;
            },
            .template => {
                try self.insert(tag);
                try self.skipTemplate();
            },
            .body => {
                // It only adds what the one that is open does not have.
                const body: *Element = @ptrCast(self.open[1].node);
                var at = tag.element.first_attr;
                while (at) |a| : (at = a.next) try self.addAttr(body, a.plainName(), a.value(), false);
            },
            .html, .head, .unsupported => return error.NotPlain,
        }
    }

    /// What is in a template is no part of the page.
    fn skipTemplate(self: *Builder) Error!void {
        const html = self.html;
        var depth: usize = 1;
        while (std.mem.findScalarPos(u8, html, self.at, '<')) |lt| {
            self.at = lt;
            const rest = html[lt + 1 ..];
            if (std.mem.startsWith(u8, rest, "!--")) {
                self.at = (scan.findPos(html, lt + 4, "-->") orelse return error.NotPlain) + 3;
            } else if (rest.len > 0 and std.ascii.isAlphabetic(rest[0])) {
                const tag = try self.readTag();
                switch (tag.kind.rule) {
                    .template => depth += 1,
                    .raw, .rcdata => {
                        const close = try std.mem.concat(self.arena, u8, &.{ "</", tag.name });
                        self.at = std.ascii.findIgnoreCasePos(html, self.at, close) orelse return error.NotPlain;
                    },
                    // Its elements with these names hold tags.
                    .svg => return error.NotPlain,
                    .unsupported => return error.NotPlain,
                    else => {},
                }
            } else if (rest.len > 8 and std.ascii.startsWithIgnoreCase(rest, "/template")) {
                self.at = (std.mem.findScalarPos(u8, html, lt, '>') orelse return error.NotPlain) + 1;
                depth -= 1;
                if (depth == 0) return;
            } else self.at = lt + 1;
        }
        return error.NotPlain;
    }

    fn svgTag(self: *Builder, tag: Tag) Error!void {
        // Text is the same in them, elements are HTML again.
        if (leaves_svg.has(tag.name) or isOne(self.current().name, &.{ "title", "desc" })) return error.NotPlain;
        try self.insert(tag);
        if (tag.closes_itself) return;
        if (self.depth == max_open) return error.NotPlain;
        self.open[self.depth] = .{ .node = &tag.element.node, .name = tag.name, .kind = .{ .id = tag.kind.id }, .in_svg = true };
        self.depth += 1;
    }

    fn skipNewline(self: *Builder) void {
        const rest = self.html[self.at..];
        if (std.mem.startsWith(u8, rest, "\r\n")) self.at += 2 else if (rest.len > 0 and (rest[0] == '\n' or rest[0] == '\r')) self.at += 1;
    }

    fn rawText(self: *Builder, tag: Tag, tag_start: usize, has_references: bool, comptime skipped: type) Error!void {
        const html = self.html;
        const start = self.at;
        const end = while (scan.findPos(html, self.at, "</")) |close| : (self.at = close + 2) {
            if (std.ascii.startsWithIgnoreCase(html[close + 2 ..], tag.name)) break close;
        } else return error.NotPlain;
        const after = end + 2 + tag.name.len;
        if (after >= html.len or html[after] != '>') return error.NotPlain;
        self.at = after + 1;
        const raw = html[start..end];
        if (raw.len == 0) return;
        if (has_references) {
            if (std.mem.eql(u8, tag.name, "textarea") and (raw[0] == '\n' or raw[0] == '\r')) return error.NotPlain;
            return self.addText(&tag.element.node, try self.decoded(raw, false));
        }
        const is_script = std.mem.eql(u8, tag.name, "script");
        if (is_script or std.mem.eql(u8, tag.name, "style")) {
            if (skipped.isDropped(.{ .tag = html[tag_start..start], .start = start, .end = end, .is_script = is_script }, html)) return;
            // A script inside a comment inside a script does not end at its end tag.
            if (is_script and scan.find(raw, "<!--") != null and std.ascii.findIgnoreCase(raw, "<script") != null) return error.NotPlain;
        }
        try self.addText(&tag.element.node, try self.newlines(raw));
    }

    // -- What closes what ---------------------------------------------------

    fn isOpen(self: *Builder, name: []const u8) bool {
        for (self.open[0..self.depth]) |open| if (std.mem.eql(u8, open.name, name)) return true;
        return false;
    }

    /// Close the elements from `index` inwards.
    fn popTo(self: *Builder, index: usize) Error!void {
        for (self.open[index + 1 .. self.depth]) |open| if (open.kind.rule == .formatting) return error.NotPlain;
        for (self.open[index..self.depth]) |open| if (open.kind.rule == .form) return error.NotPlain;
        self.depth = index;
    }

    fn bounds(rule: Rule) bool {
        return switch (rule) {
            .html, .table, .caption, .cell, .select => true,
            else => false,
        };
    }

    fn paragraph(self: *Builder) ?usize {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            const rule = self.open[i].kind.rule;
            if (rule == .paragraph) return i;
            if (rule == .button or bounds(rule)) return null;
        }
        return null;
    }

    fn closeParagraph(self: *Builder) Error!void {
        if (self.paragraph()) |i| try self.popTo(i);
    }

    fn tablePart(self: *Builder, tag: Tag) Error!void {
        const rule = tag.kind.rule;
        // Leave the cell; what is open in it closes with it.
        switch (self.current().kind.rule) {
            .table, .rows, .row, .colgroup => {},
            else => self.depth = self.openCell() orelse return error.NotPlain,
        }
        if (self.current().kind.rule == .colgroup) {
            if (rule == .col) return self.insert(tag);
            self.depth -= 1;
        }
        if (rule != .cell and self.current().kind.rule == .row) self.depth -= 1;
        if (rule != .cell and rule != .row and self.current().kind.rule == .rows) self.depth -= 1;
        const around = self.current().kind.rule;
        switch (rule) {
            .caption, .colgroup, .rows => if (around != .table) return error.NotPlain,
            .row => if (around == .table) try self.pushImplied("tbody"),
            .cell => {
                if (around == .table) try self.pushImplied("tbody");
                if (self.current().kind.rule == .rows) try self.pushImplied("tr");
            },
            else => return error.NotPlain,
        }
        try self.push(tag);
    }

    fn openCell(self: *Builder) ?usize {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            switch (self.open[i].kind.rule) {
                .cell => return i,
                .table, .html, .caption => return null,
                // The end tag of the form finds nothing to close any more.
                .form => return null,
                else => {},
            }
        }
        return null;
    }

    fn endTag(self: *Builder) Error!void {
        const html = self.html;
        const start = self.at + 2;
        if (start >= html.len or !std.ascii.isAlphabetic(html[start])) return error.NotPlain;
        const end = self.nameEnd(start);
        const name = try self.lower(html[start..end]);
        var i = end;
        while (i < html.len and isSpace(html[i])) i += 1;
        if (i >= html.len or html[i] != '>') return error.NotPlain;
        self.at = i + 1;
        const kind = kinds.get(name) orelse Kind{ .id = 0 };
        const rule = kind.rule;
        if (rule == .unsupported) return error.NotPlain;

        switch (self.mode) {
            .before_html, .before_head, .after_head => return error.NotPlain,
            .in_head => {
                if (rule != .head) return error.NotPlain;
                self.depth -= 1;
                self.mode = .after_head;
                return;
            },
            .head_noscript => {
                if (!std.mem.eql(u8, name, "noscript")) return error.NotPlain;
                self.depth -= 1;
                self.mode = .in_head;
                return;
            },
            .in_body => if (rule == .body) {
                if (self.isOpen("table") or self.isOpen("select") or self.current().in_svg) return error.NotPlain;
                self.mode = .after_body;
                return;
            },
            .after_body => if (rule == .html) {
                self.mode = .after_html;
                return;
            } else {
                self.mode = .in_body;
            },
            .after_html => self.mode = .in_body,
        }
        const around = self.current();
        if (around.in_svg) {
            if (!std.mem.eql(u8, around.name, name)) return error.NotPlain;
            self.depth -= 1;
            return;
        }
        switch (around.kind.rule) {
            .table, .rows, .row, .colgroup => switch (rule) {
                .table, .rows, .row => {},
                .colgroup => {},
                else => return error.NotPlain,
            },
            .select, .option, .optgroup => switch (rule) {
                .select, .option, .optgroup => {},
                else => return error.NotPlain,
            },
            else => {},
        }
        switch (rule) {
            .formatting => return self.closeInline(name, true),
            .plain, .option, .optgroup => return self.closeInline(name, false),
            .paragraph => {
                // Alone it makes an empty one.
                if (self.paragraph() == null) try self.pushImplied("p");
                return self.popTo(self.paragraph().?);
            },
            .heading => {
                if (self.current().kind.rule != .heading or !std.mem.eql(u8, self.current().name, name)) return error.NotPlain;
                self.depth -= 1;
            },
            .form => {
                if (self.current().kind.rule != .form) return error.NotPlain;
                self.depth -= 1;
                self.has_form = false;
            },
            .table, .rows, .row => {
                if (rule != .table and self.isInnermost(.table, name)) return error.NotPlain;
                while (true) {
                    const inner = self.current().*;
                    switch (inner.kind.rule) {
                        .table, .rows, .row, .colgroup => {
                            self.depth -= 1;
                            if (std.mem.eql(u8, inner.name, name)) return;
                            if (inner.kind.rule == .table) return error.NotPlain;
                        },
                        else => self.depth = self.openCell() orelse return error.NotPlain,
                    }
                }
            },
            .cell => {
                const cell = self.openCell() orelse return error.NotPlain;
                if (!std.mem.eql(u8, self.open[cell].name, name)) return error.NotPlain;
                self.depth = cell;
            },
            .colgroup => {
                if (around.kind.rule != .colgroup) return error.NotPlain;
                self.depth -= 1;
            },
            .caption => {
                if (self.current().kind.rule != .caption) return error.NotPlain;
                self.depth -= 1;
            },
            .block, .pre, .item, .definition, .button, .select => {
                var at = self.depth;
                while (at > 0) {
                    at -= 1;
                    const open = self.open[at];
                    if (std.mem.eql(u8, open.name, name)) return self.popTo(at);
                    if (bounds(open.kind.rule)) return;
                    if (rule == .item and isOne(open.name, &.{ "ol", "ul" })) return;
                }
            },
            // They are never open.
            .empty, .rule, .raw, .rcdata, .head, .template => if (std.mem.eql(u8, name, "br")) return error.NotPlain,
            .col, .svg => return error.NotPlain,
            .html, .body, .unsupported => return error.NotPlain,
        }
    }

    /// Whether the innermost table has no open part of this name.
    fn isInnermost(self: *Builder, rule: Rule, name: []const u8) bool {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.open[i].name, name)) return false;
            if (self.open[i].kind.rule == rule) return true;
        }
        return true;
    }

    fn closeInline(self: *Builder, name: []const u8, is_formatting: bool) Error!void {
        var i = self.depth;
        while (i > 0) {
            i -= 1;
            const open = self.open[i];
            if (std.mem.eql(u8, open.name, name)) return self.popTo(i);
            if (open.kind.special) {
                // The end tag of a formatting element also reaches through blocks.
                if (is_formatting and self.isOpen(name)) return error.NotPlain;
                return;
            }
        }
    }
};

fn isOne(name: []const u8, names: []const []const u8) bool {
    for (names) |other| if (std.mem.eql(u8, name, other)) return true;
    return false;
}

fn string(value: []const u8) lxb.Str {
    return .{ .data = @constCast(value.ptr), .length = value.len };
}

fn append(parent: *Node, node: *Node) void {
    node.parent = parent;
    node.prev = parent.last_child;
    if (parent.last_child) |last| last.next = node else parent.first_child = node;
    parent.last_child = node;
}
