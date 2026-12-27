//! Hand-written declarations for the part of lexbor 3.0.0 that the extractor
//! uses (`@cImport` no longer exists in Zig 0.17).
//!
//! The node structs mirror `lexbor/dom/interfaces/*.h` so that a tree walk reads
//! links and tag ids without a call per node. The test at the end compares them
//! with lexbor's own accessors, so a library update that moves a field fails there.

const std = @import("std");
const text_scan = @import("scan.zig");
const vocabulary = @import("vocabulary.zig");
const plain_tree = @import("plain_tree.zig");

pub const Status = c_uint;
pub const status_ok: Status = 0;
pub const status_no_memory: Status = 0x02;
pub const status_stop: Status = 0x13;

pub const NodeType = enum(c_uint) {
    undef = 0,
    element = 1,
    attribute = 2,
    text = 3,
    cdata = 4,
    processing_instruction = 7,
    comment = 8,
    document = 9,
    document_type = 10,
    document_fragment = 11,
    _,
};

/// `lxb_tag_id_enum_t`, limited to the tags the extractor tells apart.
pub const Tag = enum(usize) {
    a = 0x06,
    address = 0x09,
    area = 0x12,
    article = 0x13,
    aside = 0x14,
    audio = 0x15,
    b = 0x16,
    base = 0x17,
    blockquote = 0x1e,
    body = 0x1f,
    br = 0x20,
    button = 0x21,
    canvas = 0x22,
    caption = 0x23,
    center = 0x24,
    cite = 0x25,
    code = 0x27,
    datalist = 0x2b,
    dd = 0x2c,
    del = 0x2d,
    details = 0x2f,
    dialog = 0x31,
    div = 0x33,
    dl = 0x34,
    dt = 0x35,
    em = 0x36,
    embed = 0x37,
    fieldset = 0x51,
    figcaption = 0x52,
    figure = 0x53,
    footer = 0x55,
    form = 0x57,
    h1 = 0x5b,
    h2 = 0x5c,
    h3 = 0x5d,
    h4 = 0x5e,
    h5 = 0x5f,
    h6 = 0x60,
    head = 0x61,
    header = 0x62,
    hgroup = 0x63,
    hr = 0x64,
    html = 0x65,
    i = 0x66,
    iframe = 0x67,
    img = 0x69,
    input = 0x6a,
    kbd = 0x6d,
    li = 0x71,
    link = 0x73,
    main = 0x75,
    math = 0x7a,
    menu = 0x7b,
    meta = 0x7c,
    nav = 0x86,
    noscript = 0x8b,
    object = 0x8c,
    ol = 0x8d,
    option = 0x8f,
    p = 0x91,
    pre = 0x96,
    q = 0x98,
    rp = 0x9b,
    rt = 0x9c,
    s = 0x9f,
    samp = 0xa0,
    script = 0xa1,
    search = 0xa2,
    section = 0xa3,
    select = 0xa4,
    strike = 0xab,
    strong = 0xac,
    style = 0xad,
    summary = 0xaf,
    sup = 0xb0,
    svg = 0xb1,
    table = 0xb2,
    tbody = 0xb3,
    td = 0xb4,
    template = 0xb5,
    textarea = 0xb6,
    tfoot = 0xb8,
    th = 0xb9,
    thead = 0xba,
    time = 0xbb,
    title = 0xbc,
    tr = 0xbd,
    tt = 0xbf,
    ul = 0xc1,
    video = 0xc3,
    _,
};

/// Attribute ids that are fixed at build time. Every other name gets its id per
/// document; see `Document.attrId`.
pub const attr_alt: usize = 0x02;
pub const attr_class: usize = 0x05;
pub const attr_href: usize = 0x0f;
pub const attr_id: usize = 0x12;
pub const attr_style: usize = 0x20;

pub const Str = extern struct {
    data: ?[*]u8,
    length: usize,

    pub fn slice(self: Str) []const u8 {
        return if (self.data) |p| p[0..self.length] else "";
    }
};

pub const Node = extern struct {
    events: ?*anyopaque,
    local_name: usize,
    prefix: usize,
    ns: usize,
    owner_document: ?*DomDocument,
    next: ?*Node,
    prev: ?*Node,
    parent: ?*Node,
    first_child: ?*Node,
    last_child: ?*Node,
    /// Not used by lexbor.
    user: ?*anyopaque,
    type: NodeType,

    pub fn tag(self: *const Node) Tag {
        return @fromBackingInt(@intCast(self.local_name));
    }

    pub fn element(self: *Node) ?*Element {
        return if (self.type == .element) @ptrCast(self) else null;
    }

    /// See `scan.zig`. `plain_tree.zig` weighs a text while it is at hand. Its nodes belong to no document of
    /// lexbor and have neither prefix nor name space.
    pub fn textWeight(self: *const Node) text_scan.Weight {
        if (self.owner_document != null or self.type != .text or self.ns == not_weighed) return text_scan.weigh(self.data());
        return .{ .letters = self.ns, .weight = self.prefix };
    }

    pub const not_weighed = std.math.maxInt(usize);

    pub fn keepWeight(self: *Node, weighed: text_scan.Weight) void {
        self.ns = weighed.letters;
        self.prefix = weighed.weight;
    }

    /// Text of a text, CDATA or comment node.
    pub fn data(self: *const Node) []const u8 {
        return switch (self.type) {
            .text, .cdata, .comment => @as(*const CharacterData, @ptrCast(self)).data.slice(),
            else => "",
        };
    }
};

pub const CharacterData = extern struct { node: Node, data: Str };

pub const Element = extern struct {
    node: Node,
    upper_name: usize,
    /// On an element of `plain_tree.zig` the marks of its attributes, see `mayHave`.
    qualified_name: usize,
    is_value: ?*Str,
    first_attr: ?*Attr,
    last_attr: ?*Attr,

    /// `name` is in lower case.
    /// `plain_tree.zig` keeps only the attributes that somebody reads, so `name` must be on its list.
    pub fn attr(self: *Element, comptime name: []const u8) ?[]const u8 {
        const id = comptime plain_tree.attrId(name) orelse @compileError("add this name to `attr_ids` in plain_tree.zig: " ++ name);
        // An element of `plain_tree.zig` belongs to no document of lexbor.
        if (self.node.owner_document == null) {
            if (!self.mayHave(id)) return null;
            var at = self.plainAttrs();
            while (at) |a| : (at = a.next) if (a.id == id) return a.value;
            return null;
        }
        return self.anyAttr(name);
    }

    /// The ids of the attributes that somebody reads are below 0x40 or a few from 0x1000 on.
    pub fn markOf(id: usize) usize {
        return @as(usize, 1) << @intCast(if (id >= 0x1000) id - 0x1000 + 0x21 else id);
    }

    /// Whether an element of `plain_tree.zig` has the attribute. Most have none that is asked for.
    pub fn mayHave(self: *const Element, id: usize) bool {
        return self.qualified_name & markOf(id) != 0;
    }

    /// The attributes of an element that `plain_tree.zig` made.
    pub fn plainAttrs(self: *Element) ?*PlainAttr {
        std.debug.assert(self.node.owner_document == null);
        return @ptrCast(@alignCast(self.first_attr));
    }

    pub fn attrs(self: *Element) Attrs {
        return if (self.node.owner_document == null) .{ .plain = self.plainAttrs() } else .{ .full = self.first_attr };
    }

    pub const Attrs = struct {
        plain: ?*PlainAttr = null,
        full: ?*Attr = null,

        pub fn next(self: *Attrs) ?struct { id: usize, value: []const u8, facts: ?vocabulary.Facts = null, keep: ?*?vocabulary.Facts = null } {
            if (self.plain) |a| {
                self.plain = a.next;
                return .{ .id = a.id, .value = a.value, .facts = a.facts, .keep = &a.facts };
            }
            const a = self.full orelse return null;
            self.full = a.next;
            return .{ .id = a.node.local_name, .value = a.value() };
        }
    };

    /// Any name, but only on an element of lexbor.
    pub fn anyAttr(self: *Element, name: []const u8) ?[]const u8 {
        std.debug.assert(self.node.owner_document != null);
        var len: usize = 0;
        const value = lxb_dom_element_get_attribute(self, name.ptr, name.len, &len) orelse {
            return if (lxb_dom_element_has_attribute(self, name.ptr, name.len)) "" else null;
        };
        return value[0..len];
    }
};

pub const Attr = extern struct {
    node: Node,
    upper_name: usize,
    qualified_name: usize,
    str: ?*Str,
    owner: ?*Element,
    next: ?*Attr,
    prev: ?*Attr,

    pub fn value(self: *const Attr) []const u8 {
        return if (self.str) |s| s.slice() else "";
    }
};

/// A third of the size of lexbor's. `Element.first_attr` points to one in a tree of `plain_tree.zig`.
pub const PlainAttr = struct {
    id: usize,
    name: []const u8,
    value: []const u8,
    next: ?*PlainAttr = null,
    /// What the vocabularies say about a class or an id, once somebody has asked.
    facts: ?vocabulary.Facts = null,
};

const Hash = opaque {};
const AttrData = opaque {};

const DomDocument = extern struct {
    node: Node,
    compat_mode: c_uint,
    type: c_uint,
    doctype: ?*anyopaque,
    element: ?*Element,
    create_interface: ?*const anyopaque,
    clone_interface: ?*const anyopaque,
    destroy_interface: ?*const anyopaque,
    mutation: ?*const anyopaque,
    attr_mutation: ?*const anyopaque,
    mraw: ?*anyopaque,
    text: ?*anyopaque,
    tags: ?*Hash,
    attrs: ?*Hash,
};

const HtmlDocument = opaque {};

const without_events: u32 = 1;

pub const Document = struct {
    raw: *HtmlDocument,
    /// Holds the nodes when `plain_tree.zig` made them; `raw` is then just the root.
    plain: ?*std.heap.ArenaAllocator = null,
    notes: plain_tree.Notes = .{},

    pub const Error = error{ OutOfMemory, ParseFailed };

    pub fn parse(html: []const u8) Error!Document {
        const raw = lxb_html_document_create() orelse return error.OutOfMemory;
        errdefer _ = lxb_html_document_destroy(raw);
        lxb_dom_document_opt_set_noi(@ptrCast(@alignCast(raw)), without_events);
        if (lxb_html_document_parse(raw, html.ptr, html.len) != status_ok) return error.ParseFailed;
        return .{ .raw = raw };
    }

    pub fn deinit(self: Document) void {
        if (self.plain) |arena| {
            const gpa = arena.child_allocator;
            arena.deinit();
            gpa.destroy(arena);
        } else _ = lxb_html_document_destroy(self.raw);
    }

    fn dom(self: Document) *DomDocument {
        return @ptrCast(@alignCast(self.raw));
    }

    pub fn root(self: Document) *Node {
        return &self.dom().node;
    }

    /// Id that `Attr.node.local_name` holds for a name without a fixed id, or
    /// null when no element of the document carries that attribute.
    pub fn attrId(self: Document, name: []const u8) ?usize {
        if (self.plain != null) return plain_tree.attrId(name);
        const attrs = self.dom().attrs orelse return null;
        const entry = lxb_dom_attr_data_by_local_name(attrs, name.ptr, name.len) orelse return null;
        return @intFromPtr(entry);
    }
};

pub fn detach(node: *Node) void {
    lxb_dom_node_remove_wo_events(node);
}

/// `node` must be detached.
pub fn insertBefore(target: *Node, node: *Node) void {
    lxb_dom_node_insert_before_wo_events(target, node);
}

extern "c" fn lxb_html_document_create() ?*HtmlDocument;
extern "c" fn lxb_html_document_destroy(document: *HtmlDocument) ?*HtmlDocument;
extern "c" fn lxb_html_document_parse(document: *HtmlDocument, html: [*]const u8, size: usize) Status;
extern "c" fn lxb_dom_document_opt_set_noi(document: *DomDocument, opt: u32) void;
extern "c" fn lxb_dom_attr_data_by_local_name(hash: *Hash, name: [*]const u8, length: usize) ?*const AttrData;
extern "c" fn lxb_dom_element_get_attribute(element: *Element, name: [*]const u8, len: usize, value_len: *usize) ?[*]const u8;
extern "c" fn lxb_dom_element_has_attribute(element: *Element, name: [*]const u8, len: usize) bool;
extern "c" fn lxb_dom_node_remove_wo_events(node: *Node) void;
extern "c" fn lxb_dom_node_insert_before_wo_events(to: *Node, node: *Node) void;
extern "c" fn lxb_dom_node_tag_id_noi(node: *Node) usize;
extern "c" fn lxb_dom_node_next_noi(node: *Node) ?*Node;
extern "c" fn lxb_dom_node_parent_noi(node: *Node) ?*Node;
extern "c" fn lxb_dom_node_first_child_noi(node: *Node) ?*Node;
extern "c" fn lxb_dom_node_type_noi(node: *Node) NodeType;

// Character encodings.

const EncodingData = opaque {};
const HtmlEncoding = opaque {};

/// `lxb_encoding_decode_t`. The trailing union is private to lexbor; its largest
/// member (`iso_2022_jp`) takes 16 bytes.
const Decoder = extern struct {
    encoding_data: ?*const EncodingData,
    buffer_out: ?[*]u32,
    buffer_length: usize,
    buffer_used: usize,
    replace_to: ?[*]const u32,
    replace_len: usize,
    codepoint: u32,
    second_codepoint: u32,
    prepend: bool,
    have_error: bool,
    status: Status,
    state: [4]u32,
};

const status_small_buffer: Status = 0x0f;
const replacement = [1]u32{0xFFFD};

/// Bytes in the encoding named by the Content-Type header, else by the page's
/// `<meta>`, else UTF-8, converted to UTF-8. Undecodable bytes become U+FFFD.
pub fn decodeToUtf8(allocator: std.mem.Allocator, bytes: []const u8, content_type: []const u8) Document.Error![]u8 {
    const guess = guessEncoding(bytes);
    const encoding = headerEncoding(content_type) orelse metaEncoding(bytes) orelse
        lxb_encoding_data_by_pre_name(guess.ptr, guess.len) orelse return error.ParseFailed;

    var buffer: [4096]u32 = undefined;
    var decoder = std.mem.zeroes(Decoder);
    if (lxb_encoding_decode_init_noi(&decoder, encoding, &buffer, buffer.len) != status_ok or
        lxb_encoding_decode_replace_set_noi(&decoder, &replacement, replacement.len) != status_ok)
        return error.ParseFailed;

    var out: std.ArrayList(u8) = try .initCapacity(allocator, bytes.len + bytes.len / 2);
    errdefer out.deinit(allocator);
    var at: [*]const u8 = bytes.ptr;
    const end = bytes.ptr + bytes.len;
    while (true) {
        const before = at;
        const status = lxb_encoding_data_call_decode_noi(encoding, &decoder, &at, end);
        const used = decoder.buffer_used;
        try appendCodepoints(allocator, &out, buffer[0..used]);
        decoder.buffer_used = 0;
        if (status != status_small_buffer) break;
        if (at == before and used == 0) return error.ParseFailed;
    }
    _ = lxb_encoding_decode_finish_noi(&decoder);
    try appendCodepoints(allocator, &out, buffer[0..decoder.buffer_used]);
    return out.toOwnedSlice(allocator);
}

fn appendCodepoints(allocator: std.mem.Allocator, out: *std.ArrayList(u8), codepoints: []const u32) !void {
    for (codepoints) |cp| {
        var utf8: [4]u8 = undefined;
        const scalar = std.math.cast(u21, cp) orelse 0xFFFD;
        const len = std.unicode.utf8Encode(scalar, &utf8) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            continue;
        };
        try out.appendSlice(allocator, utf8[0..len]);
    }
}

fn headerEncoding(content_type: []const u8) ?*const EncodingData {
    if (content_type.len == 0) return null;
    var name_end: ?[*]const u8 = null;
    const name = lxb_html_encoding_content(content_type.ptr, content_type.ptr + content_type.len, &name_end) orelse return null;
    return lxb_encoding_data_by_pre_name(name, @intFromPtr(name_end orelse return null) - @intFromPtr(name));
}

/// The encoding of bytes that declare none. Text files and old Japanese pages often leave it out, and
/// reading them as UTF-8 would turn every character into U+FFFD.
fn guessEncoding(bytes: []const u8) []const u8 {
    if (std.mem.find(u8, bytes, "\x1b$") != null) return "iso-2022-jp";
    var valid: usize = 0;
    var broken: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (len > 0 and i + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i..][0..len])) {
            valid += @intFromBool(len > 1);
            i += len;
        } else {
            broken += 1;
            i += 1;
        }
    }
    // A page in UTF-8 with a few damaged characters.
    if (valid > broken or broken == 0) return "utf-8";
    if (isDoubleByte(bytes, .euc_jp)) return "euc-jp";
    return if (isDoubleByte(bytes, .shift_jis)) "shift_jis" else "windows-1252";
}

fn isDoubleByte(bytes: []const u8, encoding: enum { euc_jp, shift_jis }) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        const lead = bytes[i];
        const trail: u8 = if (i + 1 < bytes.len) bytes[i + 1] else 0;
        i += switch (encoding) {
            .euc_jp => switch (lead) {
                0...0x7f => 1,
                0x8e => if (trail >= 0xa1 and trail <= 0xdf) 2 else return false,
                0x8f => if (trail >= 0xa1 and i + 2 < bytes.len and bytes[i + 2] >= 0xa1) 3 else return false,
                0xa1...0xfe => if (trail >= 0xa1 and trail <= 0xfe) 2 else return false,
                else => return false,
            },
            .shift_jis => switch (lead) {
                0...0x7f, 0xa1...0xdf => 1,
                0x81...0x9f, 0xe0...0xfc => if (trail >= 0x40 and trail != 0x7f and trail <= 0xfc) 2 else return false,
                else => return false,
            },
        };
    }
    return true;
}

fn metaEncoding(bytes: []const u8) ?*const EncodingData {
    const scan = lxb_html_encoding_create_noi() orelse return null;
    defer _ = lxb_html_encoding_destroy(scan, true);
    if (lxb_html_encoding_init(scan) != status_ok) return null;
    var len: usize = 0;
    const name = lxb_html_encoding_prescan(scan, bytes.ptr, bytes.ptr + @min(bytes.len, 4096), &len) orelse return null;
    return lxb_encoding_data_by_pre_name(name, len);
}

extern "c" fn lxb_encoding_data_by_pre_name(name: [*]const u8, length: usize) ?*const EncodingData;
extern "c" fn lxb_encoding_decode_init_noi(decode: *Decoder, data: *const EncodingData, out: [*]u32, len: usize) Status;
extern "c" fn lxb_encoding_decode_replace_set_noi(decode: *Decoder, replace: [*]const u32, len: usize) Status;
extern "c" fn lxb_encoding_decode_finish_noi(decode: *Decoder) Status;
extern "c" fn lxb_encoding_data_call_decode_noi(data: *const EncodingData, ctx: *Decoder, at: *[*]const u8, end: [*]const u8) Status;
extern "c" fn lxb_html_encoding_create_noi() ?*HtmlEncoding;
extern "c" fn lxb_html_encoding_init(em: *HtmlEncoding) Status;
extern "c" fn lxb_html_encoding_destroy(em: *HtmlEncoding, self_destroy: bool) ?*HtmlEncoding;
extern "c" fn lxb_html_encoding_prescan(em: *HtmlEncoding, data: [*]const u8, end: [*]const u8, len: *usize) ?[*]const u8;
extern "c" fn lxb_html_encoding_content(data: [*]const u8, end: [*]const u8, name_end: *?[*]const u8) ?[*]const u8;

// CSS selectors.

pub const CssParser = opaque {};
pub const CssSyntaxTokenizer = opaque {};
pub const CssSelectors = opaque {};
pub const CssSelectorList = opaque {};
pub const Selectors = opaque {};

pub const Specificity = u32;

pub const selectors_opt_default: c_uint = 0x00;
pub const selectors_opt_match_root: c_uint = 1 << 1;
pub const selectors_opt_match_first: c_uint = 1 << 2;

pub const SelectorsCallback = *const fn (node: *Node, spec: Specificity, ctx: ?*anyopaque) callconv(.c) Status;

pub const SelectorError = error{ OutOfMemory, InvalidSelector };

pub extern "c" fn lxb_css_parser_create() ?*CssParser;
pub extern "c" fn lxb_css_parser_init(parser: *CssParser, tkz: ?*CssSyntaxTokenizer) Status;
pub extern "c" fn lxb_css_parser_clean(parser: *CssParser) void;
pub extern "c" fn lxb_css_parser_destroy(parser: *CssParser, self_destroy: bool) ?*CssParser;
pub extern "c" fn lxb_css_parser_status_noi(parser: *CssParser) Status;
pub extern "c" fn lxb_css_parser_is_failed_noi(parser: *CssParser) bool;

pub extern "c" fn lxb_css_selectors_create() ?*CssSelectors;
pub extern "c" fn lxb_css_selectors_init(selectors: *CssSelectors) Status;
pub extern "c" fn lxb_css_selectors_clean(selectors: *CssSelectors) void;
pub extern "c" fn lxb_css_selectors_destroy(selectors: *CssSelectors, self_destroy: bool) ?*CssSelectors;
pub extern "c" fn lxb_css_selectors_parse(parser: *CssParser, data: [*]const u8, length: usize) ?*CssSelectorList;
pub extern "c" fn lxb_css_selector_list_destroy_memory(list: *CssSelectorList) void;

pub extern "c" fn lxb_selectors_create() ?*Selectors;
pub extern "c" fn lxb_selectors_init(selectors: *Selectors) Status;
pub extern "c" fn lxb_selectors_clean(selectors: *Selectors) void;
pub extern "c" fn lxb_selectors_destroy(selectors: *Selectors, self_destroy: bool) ?*Selectors;
pub extern "c" fn lxb_selectors_opt_set_noi(selectors: *Selectors, opt: c_uint) void;
pub extern "c" fn lxb_selectors_find(
    selectors: *Selectors,
    root: *Node,
    list: *const CssSelectorList,
    cb: SelectorsCallback,
    ctx: ?*anyopaque,
) Status;
pub extern "c" fn lxb_selectors_match_node(
    selectors: *Selectors,
    node: *Node,
    list: *const CssSelectorList,
    cb: SelectorsCallback,
    ctx: ?*anyopaque,
) Status;

/// Find elements matching a CSS selector list under `root`, deduplicating nodes
/// that match multiple selectors via `LXB_SELECTORS_OPT_MATCH_FIRST`.
/// Returned slice belongs to `allocator`.
pub fn findSelectors(allocator: std.mem.Allocator, root: *Node, css: []const u8, max_matches: usize) SelectorError![]*Node {
    const trimmed_css = std.mem.trim(u8, css, " \t\r\n");
    if (trimmed_css.len == 0) return error.InvalidSelector;

    const parser = lxb_css_parser_create() orelse return error.OutOfMemory;
    defer _ = lxb_css_parser_destroy(parser, true);
    if (lxb_css_parser_init(parser, null) != status_ok) return error.OutOfMemory;

    const list = lxb_css_selectors_parse(parser, trimmed_css.ptr, trimmed_css.len);
    defer if (list) |l| lxb_css_selector_list_destroy_memory(l);
    if (lxb_css_parser_status_noi(parser) == status_no_memory) return error.OutOfMemory;
    if (list == null or lxb_css_parser_status_noi(parser) != status_ok) return error.InvalidSelector;

    const engine = lxb_selectors_create() orelse return error.OutOfMemory;
    defer _ = lxb_selectors_destroy(engine, true);
    if (lxb_selectors_init(engine) != status_ok) return error.OutOfMemory;
    lxb_selectors_opt_set_noi(engine, selectors_opt_match_first);

    const Collect = struct {
        allocator: std.mem.Allocator,
        nodes: std.ArrayList(*Node) = .empty,
        max: usize,
        oom: bool = false,

        fn onMatch(node: *Node, _: Specificity, raw_ctx: ?*anyopaque) callconv(.c) Status {
            const self: *@This() = @ptrCast(@alignCast(raw_ctx.?));
            if (self.nodes.items.len >= self.max) return status_stop;
            self.nodes.append(self.allocator, node) catch {
                self.oom = true;
                return status_stop;
            };
            return status_ok;
        }
    };

    var ctx: Collect = .{ .allocator = allocator, .max = max_matches };
    errdefer ctx.nodes.deinit(allocator);
    // Running out of memory is the only way to fail; reaching `max` counts as success.
    if (lxb_selectors_find(engine, root, list.?, Collect.onMatch, &ctx) != status_ok or ctx.oom) return error.OutOfMemory;
    return ctx.nodes.toOwnedSlice(allocator);
}

test "CSS selectors match, deduplicate with MATCH_FIRST, and reject invalid input" {
    const t = std.testing;
    const doc = try Document.parse("<!doctype html><body><div id='ok' class='card'><p>one</p><p class='hi'>two</p></div><em data-k='v'>three</em></body>");
    defer doc.deinit();

    // Multiple matching selectors hit the same node only once thanks to _MATCH_FIRST.
    const dedup = try findSelectors(t.allocator, doc.root(), "div, div#ok, div.card", 100);
    defer t.allocator.free(dedup);
    try t.expectEqual(@as(usize, 1), dedup.len);
    try t.expectEqual(Tag.div, dedup[0].tag());

    const attr_hits = try findSelectors(t.allocator, doc.root(), "[data-k=\"v\"], p.hi", 100);
    defer t.allocator.free(attr_hits);
    try t.expectEqual(@as(usize, 2), attr_hits.len);
    try t.expectEqual(Tag.p, attr_hits[0].tag());
    try t.expectEqual(Tag.em, attr_hits[1].tag());

    // Respect max_matches cap.
    const capped = try findSelectors(t.allocator, doc.root(), "p", 1);
    defer t.allocator.free(capped);
    try t.expectEqual(@as(usize, 1), capped.len);

    try t.checkAllAllocationFailures(t.allocator, struct {
        fn run(allocator: std.mem.Allocator, root: *Node) !void {
            allocator.free(try findSelectors(allocator, root, "p, div, em", 100));
        }
    }.run, .{doc.root()});

    // Invalid and empty selectors return InvalidSelector.
    try t.expectError(error.InvalidSelector, findSelectors(t.allocator, doc.root(), "", 100));
    try t.expectError(error.InvalidSelector, findSelectors(t.allocator, doc.root(), "   ", 100));
    try t.expectError(error.InvalidSelector, findSelectors(t.allocator, doc.root(), "div[", 100));
    try t.expectError(error.InvalidSelector, findSelectors(t.allocator, doc.root(), "p, >>", 100));
    try t.expectError(error.InvalidSelector, findSelectors(t.allocator, doc.root(), ">>", 100));
}

test "struct layouts agree with lexbor's accessors" {
    const t = std.testing;
    const doc = try Document.parse("<!doctype html><body><p role=note class='a b' hidden>x<!--c--><b>y</b></p>");
    defer doc.deinit();

    const html: *Node = &doc.dom().element.?.node;
    try t.expectEqual(Tag.html, html.tag());
    var p = html.last_child.?.first_child.?;
    try t.expectEqual(Tag.p, p.tag());
    try t.expectEqual(lxb_dom_node_tag_id_noi(p), p.local_name);
    try t.expectEqual(lxb_dom_node_parent_noi(p), p.parent);
    try t.expectEqual(lxb_dom_node_first_child_noi(p), p.first_child);
    try t.expectEqual(lxb_dom_node_type_noi(p), p.type);
    const text = p.first_child.?;
    try t.expectEqual(lxb_dom_node_next_noi(text), text.next);
    try t.expectEqualStrings("x", text.data());
    try t.expectEqualStrings("c", text.next.?.data());

    const element = p.element().?;
    try t.expectEqualStrings("a b", element.attr("class").?);
    try t.expectEqualStrings("", element.attr("hidden").?);
    try t.expectEqual(null, element.attr("alt"));
    const role = element.first_attr.?;
    try t.expectEqual(doc.attrId("role").?, role.node.local_name);
    try t.expectEqualStrings("note", role.value());
    try t.expectEqual(attr_class, role.next.?.node.local_name);
    try t.expectEqual(null, doc.attrId("aria-hidden"));
}

test "legacy encodings become UTF-8" {
    const t = std.testing;
    const sjis = "<meta charset=\"Shift_JIS\"><p>\x93\xfa\x96\x7b";
    const from_meta = try decodeToUtf8(t.allocator, sjis, "");
    defer t.allocator.free(from_meta);
    try t.expect(std.mem.endsWith(u8, from_meta, "<p>日本"));

    const long: [9000][2]u8 = @splat("\xc6\xfc".*);
    const expected: [9000][3]u8 = @splat("日".*);
    const from_header = try decodeToUtf8(t.allocator, @ptrCast(&long), "text/html; charset=EUC-JP");
    defer t.allocator.free(from_header);
    try t.expectEqualStrings(@ptrCast(&expected), from_header);

    const broken = try decodeToUtf8(t.allocator, "ok \xff end \xe3\x81", "text/html; charset=utf-8");
    defer t.allocator.free(broken);
    try t.expectEqualStrings("ok \u{FFFD} end \u{FFFD}", broken);
}
