//! Derived from zpdf (https://github.com/Lulzx/zpdf, commit 7ea3458), CC0-1.0.
//!
//! Turns the character codes of one font into Unicode and widths. A code whose
//! meaning the file does not give is reported as unmapped, never guessed.

const std = @import("std");
const agl = @import("agl.zig");
const cff = @import("cff.zig");
const encodings = @import("encodings.zig");
const parser = @import("parser.zig");
const standard_widths = @import("standard_widths.zig");
const documents = @import("document.zig");

const Allocator = std.mem.Allocator;
const Document = documents.Document;
const Object = parser.Object;
const Dict = Object.Dict;
const asNumber = documents.asNumber;

pub const Glyph = struct {
    /// UTF-8 that comes before `codepoint` when one code means several characters.
    prefix: []const u8 = "",
    /// Null when the file does not say what the code means.
    codepoint: ?u21,
    /// Advance as a fraction of the font size.
    width: f64,
    /// Single-byte code 32, the only one word spacing applies to.
    word_space: bool,
};

const Mapping = struct { first: u32, last: u32, prefix: []const u8, codepoint: u21 };
const WidthRange = struct { first: u32, last: u32, width: f64 };

pub const Font = struct {
    /// Bytes per code, by first byte.
    code_len: [256]u8 = @splat(1),
    /// Type0: codes select glyphs through a CMap.
    composite: bool = false,
    /// The CMap is a Unicode one, so codes are UTF-16.
    utf16_codes: bool = false,
    vertical: bool = false,
    /// Sorted by `first`.
    to_unicode: []const Mapping = &.{},
    /// Simple fonts: code point by code, 0 if unknown.
    simple: [256]u21 = @splat(0),
    glyph_names: ?cff.CffParser = null,
    /// Sorted by `first`.
    widths: []const WidthRange = &.{},
    default_width: f64 = 0.5,
    /// Size of the em in units of the font size. Not 1 only in Type3 fonts.
    em: f64 = 1,

    pub const fallback: Font = .{ .simple = encodings.win_ansi };

    /// Takes the next code off the front of `text`, which must not be empty.
    pub fn next(self: *const Font, text: *[]const u8) Glyph {
        const len = @min(self.code_len[text.*[0]], text.len);
        const code = std.mem.readVarInt(u32, text.*[0..len], .big);
        text.* = text.*[len..];
        var glyph: Glyph = .{
            .codepoint = null,
            .width = if (find(WidthRange, self.widths, code)) |range| range.width else self.default_width,
            .word_space = len == 1 and code == ' ',
        };
        if (find(Mapping, self.to_unicode, code)) |mapping| {
            glyph.prefix = mapping.prefix;
            glyph.codepoint = std.math.cast(u21, mapping.codepoint + (code - mapping.first));
        } else if (!self.composite) {
            glyph.codepoint = if (self.simple[@intCast(code)] == 0) null else self.simple[@intCast(code)];
        } else if (self.utf16_codes) {
            glyph.codepoint = @intCast(code);
            if (std.unicode.utf16IsHighSurrogate(@intCast(code)) and text.len >= 2) {
                const units = [2]u16{ @intCast(code), std.mem.readInt(u16, text.*[0..2], .big) };
                glyph.codepoint = std.unicode.utf16DecodeSurrogatePair(&units) catch null;
                text.* = text.*[2..];
            }
        } else if (len == 1) {
            // The multi-byte CJK encodings all keep ASCII.
            glyph.codepoint = if (code >= ' ' and code < 0x7f) @intCast(code) else null;
        } else if (self.glyph_names) |*names| {
            if (names.getGlyphName(@truncate(code))) |name| glyph.codepoint = agl.glyphNameToUnicode(name);
        }
        return glyph;
    }
};

fn find(comptime Range: type, ranges: []const Range, code: u32) ?Range {
    const after = std.sort.upperBound(Range, ranges, code, struct {
        fn order(wanted: u32, range: Range) std.math.Order {
            return std.math.order(wanted, range.first);
        }
    }.order);
    if (after == 0 or code > ranges[after - 1].last) return null;
    return ranges[after - 1];
}

fn sort(comptime Range: type, ranges: []Range) void {
    std.mem.sort(Range, ranges, {}, struct {
        fn lessThan(_: void, a: Range, b: Range) bool {
            return a.first < b.first;
        }
    }.lessThan);
}

/// Everything the font points at lives in the document's arena.
pub fn load(doc: *Document, dict: Dict) documents.Error!Font {
    const subtype = dict.getName("Subtype") orelse "";
    var font: Font = .{};
    if (std.mem.eql(u8, subtype, "Type0")) {
        try loadComposite(doc, dict, &font);
    } else {
        try loadSimple(doc, dict, subtype, &font);
    }
    switch (try doc.get(dict, "ToUnicode")) {
        .stream => |stream| if (try fontStream(doc, stream)) |data| {
            const cmap = try readCMap(doc.arena, data);
            font.to_unicode = cmap.mappings;
        },
        .name => |name| if (std.mem.startsWith(u8, name, "Identity")) {
            font.utf16_codes = font.composite;
        },
        else => {},
    }
    return font;
}

fn loadComposite(doc: *Document, dict: Dict, font: *Font) documents.Error!void {
    font.composite = true;
    font.code_len = @splat(2);
    font.default_width = 1;
    switch (try doc.get(dict, "Encoding")) {
        .name => |name| {
            font.vertical = std.mem.endsWith(u8, name, "-V") or std.mem.eql(u8, name, "V");
            if (contains(name, "UCS2") or contains(name, "UTF16")) {
                font.utf16_codes = true;
            } else if (contains(name, "RKSJ")) {
                font.code_len = @splat(1);
                @memset(font.code_len[0x81..0xA0], 2);
                @memset(font.code_len[0xE0..0xFD], 2);
            } else if (!std.mem.startsWith(u8, name, "Identity") and !std.mem.eql(u8, name, "H") and !std.mem.eql(u8, name, "V")) {
                // The EUC, GBK, Big5 and KSC families.
                @memset(font.code_len[0..0x81], 1);
            }
        },
        .stream => |stream| if (try fontStream(doc, stream)) |data| {
            const cmap = try readCMap(doc.arena, data);
            font.vertical = cmap.vertical;
            if (cmap.code_len) |code_len| font.code_len = code_len;
        },
        else => {},
    }

    const descendants = try doc.getArray(dict, "DescendantFonts") orelse return;
    if (descendants.len == 0) return;
    const descendant = try doc.resolve(descendants[0]);
    if (descendant != .dict) return;
    if (try doc.getNumber(descendant.dict, "DW")) |width| font.default_width = width / 1000;
    if (try doc.getArray(descendant.dict, "W")) |widths| font.widths = try readCidWidths(doc, widths);
    font.glyph_names = try embeddedCff(doc, descendant.dict);
}

fn readCidWidths(doc: *Document, items: []const Object) documents.Error![]const WidthRange {
    var ranges: std.ArrayList(WidthRange) = .empty;
    var i: usize = 0;
    while (i + 1 < items.len) {
        const first = asCode(try doc.resolve(items[i])) orelse return ranges.items;
        const second = try doc.resolve(items[i + 1]);
        if (second == .array) {
            for (second.array, 0..) |item, offset| {
                const width = asNumber(try doc.resolve(item)) orelse continue;
                const code = first +| @as(u32, @truncate(offset));
                try ranges.append(doc.arena, .{ .first = code, .last = code, .width = width / 1000 });
            }
            i += 2;
        } else {
            if (i + 2 >= items.len) break;
            const last = asCode(second) orelse break;
            const width = asNumber(try doc.resolve(items[i + 2])) orelse break;
            try ranges.append(doc.arena, .{ .first = first, .last = last, .width = width / 1000 });
            i += 3;
        }
    }
    sort(WidthRange, ranges.items);
    return ranges.items;
}

fn asCode(object: Object) ?u32 {
    return if (object == .integer) std.math.cast(u32, object.integer) else null;
}

fn loadSimple(doc: *Document, dict: Dict, subtype: []const u8, font: *Font) documents.Error!void {
    var base: ?[256]u21 = null;
    var differences: []const Object = &.{};
    switch (try doc.get(dict, "Encoding")) {
        .name => |name| base = named(name),
        .dict => |encoding| {
            if (encoding.getName("BaseEncoding")) |name| base = named(name);
            differences = try doc.getArray(encoding, "Differences") orelse &.{};
        },
        else => {},
    }
    font.simple = base orelse try builtinEncoding(doc, dict) orelse encodings.win_ansi;
    var code: usize = 0;
    for (differences) |item| switch (try doc.resolve(item)) {
        .integer => |i| code = std.math.cast(usize, i) orelse 256,
        .name => |name| {
            if (code < 256) font.simple[code] = agl.glyphNameToUnicode(name) orelse 0;
            code +|= 1;
        },
        else => {},
    };

    var scale: f64 = 0.001;
    if (std.mem.eql(u8, subtype, "Type3")) if (try doc.getArray(dict, "FontMatrix")) |matrix| {
        if (matrix.len == 6) scale = @abs(asNumber(try doc.resolve(matrix[0])) orelse scale);
        font.em = scale * 1000;
    };
    const widths = try doc.getArray(dict, "Widths") orelse {
        const known = standard_widths.table(dict.getName("BaseFont") orelse "") orelse return;
        const ranges = try doc.arena.alloc(WidthRange, 256);
        for (ranges, font.simple, 0..) |*range, codepoint, at| range.* = .{
            .first = @intCast(at),
            .last = @intCast(at),
            .width = if (codepoint >= ' ' and codepoint < 0x7f) @as(f64, @floatFromInt(known[codepoint - ' '])) / 1000 else font.default_width,
        };
        font.widths = ranges;
        return;
    };
    const first = asCode(try doc.get(dict, "FirstChar")) orelse 0;
    if (first > 255) return;
    const ranges = try doc.arena.alloc(WidthRange, @min(widths.len, 256 - first));
    for (ranges, widths[0..ranges.len], first..) |*range, item, at| range.* = .{
        .first = @intCast(at),
        .last = @intCast(at),
        .width = (asNumber(try doc.resolve(item)) orelse 0) * scale,
    };
    font.widths = ranges;
}

fn named(name: []const u8) ?[256]u21 {
    if (std.mem.eql(u8, name, "WinAnsiEncoding")) return encodings.win_ansi;
    if (std.mem.eql(u8, name, "MacRomanEncoding")) return encodings.mac_roman;
    if (std.mem.eql(u8, name, "StandardEncoding")) return encodings.standard;
    return null;
}

/// The encoding inside the font program, for fonts whose dictionary has none.
fn builtinEncoding(doc: *Document, dict: Dict) documents.Error!?[256]u21 {
    const descriptor = try doc.getDict(dict, "FontDescriptor") orelse return null;
    var table: [256]u21 = @splat(0);
    if (try embeddedCff(doc, dict)) |program| {
        var names: [256]?[]const u8 = @splat(null);
        if (!program.builtinEncoding(&names)) return encodings.standard;
        for (&table, names) |*codepoint, name| if (name) |n| {
            codepoint.* = agl.glyphNameToUnicode(n) orelse 0;
        };
        return table;
    }

    const file = try doc.get(descriptor, "FontFile");
    if (file != .stream) return null;
    const program = try fontStream(doc, file.stream) orelse return null;
    const clear = program[0 .. std.mem.indexOf(u8, program, "eexec") orelse program.len];
    const start = std.mem.indexOf(u8, clear, "/Encoding") orelse return null;
    var p = parser.Parser.initAt(doc.arena, clear, start + "/Encoding".len);
    p.references = false;
    p.skipWhitespaceAndComments();
    if (p.matchKeyword("StandardEncoding")) return encodings.standard;
    // "dup 11 /ff put" for each code, ended by "def".
    while (p.pos < clear.len) {
        p.skipWhitespaceAndComments();
        if (p.matchKeyword("def")) break;
        if (!p.matchKeyword("dup")) {
            skipToken(&p);
            continue;
        }
        const code = p.parseObject() catch continue;
        const name = p.parseObject() catch continue;
        if (code == .integer and code.integer >= 0 and code.integer < 256 and name == .name)
            table[@intCast(code.integer)] = agl.glyphNameToUnicode(name.name) orelse 0;
    }
    return table;
}

fn embeddedCff(doc: *Document, dict: Dict) documents.Error!?cff.CffParser {
    const descriptor = try doc.getDict(dict, "FontDescriptor") orelse return null;
    const file = try doc.get(descriptor, "FontFile3");
    if (file != .stream) return null;
    const subtype = file.stream.dict.getName("Subtype") orelse "";
    if (std.mem.eql(u8, subtype, "OpenType")) return null;
    const data = try fontStream(doc, file.stream) orelse return null;
    return cff.CffParser.init(doc.arena, data) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// A broken font stream leaves codes unmapped, which the caller counts.
fn fontStream(doc: *Document, stream: Object.Stream) documents.Error!?[]const u8 {
    return doc.streamData(doc.arena, stream) catch |err| switch (err) {
        error.BadStream => null,
        else => |e| e,
    };
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

const CMap = struct {
    mappings: []const Mapping = &.{},
    code_len: ?[256]u8 = null,
    vertical: bool = false,
};

fn readCMap(arena: Allocator, data: []const u8) error{OutOfMemory}!CMap {
    var cmap: CMap = .{};
    var mappings: std.ArrayList(Mapping) = .empty;
    var p = parser.Parser.init(arena, data);
    p.references = false;
    while (true) {
        p.skipWhitespaceAndComments();
        if (p.pos >= data.len) break;
        if (p.matchKeyword("/WMode")) {
            const mode = p.parseObject() catch continue;
            cmap.vertical = mode == .integer and mode.integer == 1;
        } else if (p.matchKeyword("begincodespacerange")) {
            while (hexString(&p)) |first| {
                const last = hexString(&p) orelse break;
                if (first.len == 0 or first.len > 4 or last.len != first.len or first[0] > last[0]) continue;
                if (cmap.code_len == null) cmap.code_len = @splat(@intCast(first.len));
                @memset(cmap.code_len.?[first[0] .. @as(usize, last[0]) + 1], @intCast(first.len));
            }
        } else if (p.matchKeyword("beginbfchar")) {
            while (hexString(&p)) |source| {
                const code = codeOf(source) orelse continue;
                const target = p.parseObject() catch break;
                if (target == .hex_string) try addMapping(arena, &mappings, code, code, target.hex_string);
            }
        } else if (p.matchKeyword("beginbfrange")) {
            while (hexString(&p)) |source| {
                const last_code = hexString(&p) orelse break;
                const target = p.parseObject() catch break;
                const first = codeOf(source) orelse continue;
                const last = codeOf(last_code) orelse continue;
                switch (target) {
                    .hex_string => |text| if (first <= last) try addMapping(arena, &mappings, first, last, text),
                    .array => |items| for (items, 0..) |item, i| {
                        const code = first +| @as(u32, @truncate(i));
                        if (item == .hex_string and code <= last)
                            try addMapping(arena, &mappings, code, code, item.hex_string);
                    },
                    else => {},
                }
            }
        } else skipToken(&p);
    }
    sort(Mapping, mappings.items);
    cmap.mappings = mappings.items;
    return cmap;
}

fn hexString(p: *parser.Parser) ?[]const u8 {
    const before = p.pos;
    const object = p.parseObject() catch return null;
    if (object == .hex_string) return object.hex_string;
    p.pos = before;
    return null;
}

fn codeOf(bytes: []const u8) ?u32 {
    return if (bytes.len == 0 or bytes.len > 4) null else std.mem.readVarInt(u32, bytes, .big);
}

fn skipToken(p: *parser.Parser) void {
    p.pos += 1;
    while (p.pos < p.data.len and !parser.isWhitespace(p.data[p.pos]) and !parser.isDelimiter(p.data[p.pos])) p.pos += 1;
}

/// `text` is UTF-16BE. In a range the last character counts up.
fn addMapping(arena: Allocator, mappings: *std.ArrayList(Mapping), first: u32, last: u32, text: []const u8) error{OutOfMemory}!void {
    var all: std.ArrayList(u8) = .empty;
    var tail: u21 = 0;
    var tail_start: usize = 0;
    if (text.len == 1) {
        tail = text[0];
    } else {
        var i: usize = 0;
        while (i + 1 < text.len) {
            const unit = std.mem.readInt(u16, text[i..][0..2], .big);
            i += 2;
            tail = unit;
            if (std.unicode.utf16IsHighSurrogate(unit) and i + 1 < text.len) {
                const pair = [2]u16{ unit, std.mem.readInt(u16, text[i..][0..2], .big) };
                tail = std.unicode.utf16DecodeSurrogatePair(&pair) catch return;
                i += 2;
            }
            tail_start = all.items.len;
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(tail, &utf8) catch return;
            try all.appendSlice(arena, utf8[0..len]);
        }
    }
    // Writers use U+0000 for "no Unicode value".
    if (tail == 0 or last - first > 0xFFFF) return;
    try mappings.append(arena, .{ .first = first, .last = last, .prefix = all.items[0..tail_start], .codepoint = tail });
}

fn expectText(expected: []const u8, font: *const Font, codes: []const u8) !void {
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    var rest = codes;
    while (rest.len > 0) {
        const glyph = font.next(&rest);
        try writer.writeAll(glyph.prefix);
        try writer.print("{u}", .{glyph.codepoint orelse '?'});
    }
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "ToUnicode: characters, ranges, arrays, ligatures and surrogates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cmap = try readCMap(arena.allocator(),
        \\/CMapName /X def 1 begincodespacerange <0000> <FFFF> endcodespacerange
        \\3 beginbfchar <0001> <65E5> <0002> <00660069> <0003> <D83DDE00> endbfchar
        \\2 beginbfrange <0010><0012><0041> <0020> <0021> [<672C> <8A9E>] endbfrange
        \\endcmap
    );
    const font: Font = .{ .composite = true, .code_len = cmap.code_len.?, .to_unicode = cmap.mappings };
    try expectText("日fi😀AC本語?", &font, &.{ 0, 1, 0, 2, 0, 3, 0, 0x10, 0, 0x12, 0, 0x20, 0, 0x21, 0, 0x99 });
}

test "a code is UTF-16 only under a Unicode CMap" {
    var font: Font = .{ .composite = true, .code_len = @splat(2) };
    try expectText("??", &font, &.{ 0x65, 0xE5, 0, 0x41 });
    font.utf16_codes = true;
    try expectText("日A😀", &font, &.{ 0x65, 0xE5, 0, 0x41, 0xD8, 0x3D, 0xDE, 0x00 });
}
