//! Turns DOCX, XLSX and PPTX files (ECMA-376) into Markdown. Pure: bytes in,
//! text out.
//!
//! A file that cannot be read in full is a typed failure, never an empty or a
//! partial success. Element names are matched without their namespace, since
//! the strict and the transitional variants only differ there.

const std = @import("std");
const Budget = @import("pdf/decompress.zig").Budget;
const markdown = @import("pdf/markdown.zig");

const Allocator = std.mem.Allocator;

pub const Kind = enum { docx, xlsx, pptx };

pub const OfficeError = error{
    OutOfMemory,
    /// The file, what it unpacks to, or the Markdown is too large.
    TooLarge,
    /// It needs a password.
    EncryptedOffice,
    /// There is no text.
    EmptyOffice,
    /// Not a file of this kind, or damaged.
    InvalidOffice,
};

pub const OfficeResult = struct {
    /// Not empty.
    markdown: []u8,
    title: ?[]u8 = null,
    author: ?[]u8 = null,

    pub fn deinit(self: *OfficeResult, gpa: Allocator) void {
        gpa.free(self.markdown);
        if (self.title) |s| gpa.free(s);
        if (self.author) |s| gpa.free(s);
        self.* = undefined;
    }
};

const max_file_bytes = 50 * 1024 * 1024;
/// Everything unpacked and written for one file.
const max_total_bytes = 256 * 1024 * 1024;
/// One part may always unpack to this size, and beyond it to `max_ratio` times
/// its packed size.
const free_part_bytes = 16 * 1024 * 1024;
const max_ratio = 200;
const max_entries = 10_000;
const max_depth = 256;
/// Limits of Excel and Word.
const max_sheet_columns = 16_384;
const max_word_columns = 63;

const ole2_magic = "\xD0\xCF\x11\xE0\xA1\xB1\x1A\xE1";
/// UTF-16, as OLE2 directories spell it.
const encrypted_package = "E\x00n\x00c\x00r\x00y\x00p\x00t\x00e\x00d\x00P\x00a\x00c\x00k\x00a\x00g\x00e\x00";

/// The kind of file, or null for anything else. The body decides, since servers
/// send these files as `application/zip` or `application/octet-stream` too. With
/// an empty `body` the type alone decides, for use before the download.
pub fn isOffice(content_type: ?[]const u8, body: []const u8) ?Kind {
    const declared = if (content_type) |value| kindOfType(value) else null;
    if (body.len == 0) return declared;
    // A package with a password is an OLE2 file. `extract` says so for any kind.
    if (std.mem.startsWith(u8, body, ole2_magic))
        return declared orelse if (std.mem.indexOf(u8, body, encrypted_package) != null) .docx else null;
    if (!std.mem.startsWith(u8, body, "PK\x03\x04")) return null;

    var it = Entries.init(body) catch return declared;
    while (it.next() catch return declared) |entry| {
        const kinds = [_]struct { []const u8, Kind }{
            .{ "word/document", .docx }, .{ "xl/workbook", .xlsx }, .{ "ppt/presentation", .pptx },
        };
        for (kinds) |kind| if (std.ascii.startsWithIgnoreCase(entry.name, kind[0]) and
            std.ascii.endsWithIgnoreCase(entry.name, ".xml")) return kind[1];
    }
    return declared;
}

fn kindOfType(content_type: []const u8) ?Kind {
    const essence = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " \t");
    const types = [_]struct { []const u8, Kind }{
        .{ "application/vnd.openxmlformats-officedocument.wordprocessingml.document", .docx },
        .{ "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", .xlsx },
        .{ "application/vnd.openxmlformats-officedocument.presentationml.presentation", .pptx },
        .{ "application/vnd.openxmlformats-officedocument.presentationml.slideshow", .pptx },
        .{ "application/vnd.ms-word.document.macroenabled.12", .docx },
        .{ "application/vnd.ms-excel.sheet.macroenabled.12", .xlsx },
        .{ "application/vnd.ms-powerpoint.presentation.macroenabled.12", .pptx },
    };
    for (types) |entry| if (std.ascii.eqlIgnoreCase(essence, entry[0])) return entry[1];
    return null;
}

pub fn extract(gpa: Allocator, body: []const u8, kind: Kind) OfficeError!OfficeResult {
    return extractWithin(gpa, body, kind, max_total_bytes);
}

fn extractWithin(gpa: Allocator, body: []const u8, kind: Kind, total: usize) OfficeError!OfficeResult {
    if (body.len > max_file_bytes) return error.TooLarge;
    if (std.mem.startsWith(u8, body, ole2_magic))
        return if (std.mem.indexOf(u8, body, encrypted_package) != null) error.EncryptedOffice else error.InvalidOffice;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var budget: Budget = .{ .remaining = total };
    var package: Package = .{ .gpa = gpa, .arena = arena, .budget = &budget, .body = body };
    try package.open();
    var out: Output = .{ .gpa = gpa, .budget = &budget };
    defer out.list.deinit(gpa);

    const main = try package.related("", "officedocument") orelse switch (kind) {
        .docx => "word/document.xml",
        .xlsx => "xl/workbook.xml",
        .pptx => "ppt/presentation.xml",
    };
    switch (kind) {
        .docx => try document(&package, main, &out),
        .xlsx => try workbook(&package, main, &out),
        .pptx => try presentation(&package, main, &out),
    }
    if (!out.has_text) return error.EmptyOffice;
    try out.add("\n");

    var result: OfficeResult = .{ .markdown = try out.list.toOwnedSlice(gpa) };
    errdefer result.deinit(gpa);
    if (try package.related("", "core-properties")) |path| if (try package.part(path)) |xml| {
        defer gpa.free(xml);
        var x: Xml = .{ .data = xml };
        while (try x.next()) |event| {
            const slot = if (event != .start) continue else if (x.is("title")) &result.title else if (x.is("creator")) &result.author else continue;
            const value = std.mem.trim(u8, try textOf(arena, &x), " \t\r\n");
            if (value.len > 0 and slot.* == null) slot.* = try gpa.dupe(u8, value);
        }
    };
    return result;
}

// The package: a ZIP file (APPNOTE.TXT 6.3.10), read by its central directory.

const Entry = struct {
    name: []const u8,
    method: u16,
    encrypted: bool,
    crc: u32,
    packed_size: usize,
    offset: usize,
};

const Entries = struct {
    body: []const u8,
    pos: usize,
    remaining: usize,

    fn init(body: []const u8) error{ InvalidOffice, TooLarge }!Entries {
        const end = std.mem.lastIndexOf(u8, body[body.len -| (22 + 65535)..], "PK\x05\x06") orelse return error.InvalidOffice;
        const record = body[body.len -| (22 + 65535) + end ..];
        if (record.len < 22) return error.InvalidOffice;
        var count: u64 = int(u16, record, 10);
        var start: u64 = int(u32, record, 16);
        if (count == 0xFFFF or start == 0xFFFF_FFFF) {
            const at = body.len - record.len;
            if (at < 20 or !std.mem.eql(u8, body[at - 20 ..][0..4], "PK\x06\x07")) return error.InvalidOffice;
            const record_64 = std.math.cast(usize, int(u64, body[at - 20 ..], 8)) orelse return error.InvalidOffice;
            if (record_64 > at - 20 or at - 20 - record_64 < 56 or !std.mem.eql(u8, body[record_64..][0..4], "PK\x06\x06")) return error.InvalidOffice;
            count = int(u64, body[record_64..], 32);
            start = int(u64, body[record_64..], 48);
        }
        if (count > max_entries) return error.TooLarge;
        if (start > body.len) return error.InvalidOffice;
        return .{ .body = body, .pos = @intCast(start), .remaining = @intCast(count) };
    }

    fn next(self: *Entries) error{InvalidOffice}!?Entry {
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const head = self.body[self.pos..];
        if (head.len < 46 or !std.mem.eql(u8, head[0..4], "PK\x01\x02")) return error.InvalidOffice;
        const name_len: usize = int(u16, head, 28);
        const extra_len: usize = int(u16, head, 30);
        const len = 46 + name_len + extra_len + int(u16, head, 32);
        if (head.len < len) return error.InvalidOffice;
        self.pos += len;

        var sizes = [_]u64{ int(u32, head, 24), int(u32, head, 20), int(u32, head, 42) };
        var extra = head[46 + name_len ..][0..extra_len];
        while (extra.len >= 4) {
            const size = int(u16, extra, 2);
            if (extra.len - 4 < size) break;
            if (int(u16, extra, 0) == 1) {
                var field = extra[4..][0..size];
                // Holds only the values that do not fit, in this order.
                for (&sizes) |*value| if (value.* == 0xFFFF_FFFF and field.len >= 8) {
                    value.* = int(u64, field, 0);
                    field = field[8..];
                };
            }
            extra = extra[4 + size ..];
        }
        return .{
            .name = head[46..][0..name_len],
            .method = int(u16, head, 10),
            .encrypted = head[8] & 1 != 0,
            .crc = int(u32, head, 16),
            .packed_size = std.math.cast(usize, sizes[1]) orelse return error.InvalidOffice,
            .offset = std.math.cast(usize, sizes[2]) orelse return error.InvalidOffice,
        };
    }
};

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

const Package = struct {
    gpa: Allocator,
    arena: Allocator,
    budget: *Budget,
    body: []const u8,
    /// By lower-case name, since part names ignore case.
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    fn open(self: *Package) OfficeError!void {
        var it: Entries = try .init(self.body);
        while (try it.next()) |entry|
            try self.entries.put(self.arena, try std.ascii.allocLowerString(self.arena, entry.name), entry);
    }

    /// The unpacked part, or null when there is none. The caller frees it.
    fn part(self: *Package, path: []const u8) OfficeError!?[]u8 {
        const entry = self.entries.get(try std.ascii.allocLowerString(self.arena, path)) orelse return null;
        if (entry.encrypted) return error.EncryptedOffice;
        if (entry.offset > self.body.len) return error.InvalidOffice;
        const head = self.body[entry.offset..];
        if (head.len < 30 or !std.mem.eql(u8, head[0..4], "PK\x03\x04")) return error.InvalidOffice;
        const start = 30 + @as(usize, int(u16, head, 26)) + int(u16, head, 28);
        if (head.len < start or head.len - start < entry.packed_size) return error.InvalidOffice;
        const data = head[start..][0..entry.packed_size];

        const unpacked = switch (entry.method) {
            0 => blk: {
                try self.budget.charge(data.len);
                break :blk try self.gpa.dupe(u8, data);
            },
            8 => try self.inflate(data),
            // Word, Excel and PowerPoint read no other method either.
            else => return error.InvalidOffice,
        };
        errdefer self.gpa.free(unpacked);
        // Damaged data often still unpacks, to something else.
        if (std.hash.Crc32.hash(unpacked) != entry.crc) return error.InvalidOffice;
        // Allowed by the format but written by nobody. Read as UTF-8 it would look empty.
        if (std.mem.startsWith(u8, unpacked, "\xFF\xFE") or std.mem.startsWith(u8, unpacked, "\xFE\xFF")) return error.InvalidOffice;
        return unpacked;
    }

    fn inflate(self: *Package, data: []const u8) OfficeError![]u8 {
        const limit = @max(free_part_bytes, data.len * max_ratio);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        var input: std.Io.Reader = .fixed(data);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var stream: std.compress.flate.Decompress = .init(&input, .raw, &window);
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            const n = stream.reader.readSliceShort(&chunk) catch return error.InvalidOffice;
            if (n > limit - out.items.len) return error.TooLarge;
            try self.budget.charge(n);
            try out.appendSlice(self.gpa, chunk[0..n]);
            if (n < chunk.len) return out.toOwnedSlice(self.gpa);
        }
    }

    /// Where the relationships of `source` lead, by their id.
    fn relationships(self: *Package, source: []const u8) OfficeError!std.StringHashMapUnmanaged(Relationship) {
        var map: std.StringHashMapUnmanaged(Relationship) = .empty;
        const slash = if (std.mem.lastIndexOfScalar(u8, source, '/')) |at| at + 1 else 0;
        const path = try std.fmt.allocPrint(self.arena, "{s}_rels/{s}.rels", .{ source[0..slash], source[slash..] });
        const xml = try self.part(path) orelse return map;
        defer self.gpa.free(xml);
        var x: Xml = .{ .data = xml };
        while (try x.next()) |event| {
            if (event != .start or !x.is("Relationship")) continue;
            const id = try x.attribute(self.arena, "Id") orelse continue;
            const target = try x.attribute(self.arena, "Target") orelse continue;
            const kind = try x.attribute(self.arena, "Type") orelse continue;
            if (std.mem.eql(u8, x.rawAttribute("TargetMode") orelse "", "External")) continue;
            try map.put(self.arena, id, .{
                .kind = kind[if (std.mem.lastIndexOfScalar(u8, kind, '/')) |at| at + 1 else 0..],
                .path = try resolve(self.arena, source[0..slash], target),
            });
        }
        return map;
    }

    /// The part a relationship of this kind leads to.
    fn related(self: *Package, source: []const u8, kind: []const u8) OfficeError!?[]const u8 {
        const map = try self.relationships(source);
        var it = map.valueIterator();
        while (it.next()) |relationship| if (std.ascii.eqlIgnoreCase(relationship.kind, kind)) return relationship.path;
        return null;
    }
};

const Relationship = struct { kind: []const u8, path: []const u8 };

fn resolve(arena: Allocator, folder: []const u8, target: []const u8) error{OutOfMemory}![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ if (std.mem.startsWith(u8, target, "/")) "" else folder, target }) |path| {
        var it = std.mem.tokenizeAny(u8, path, "/\\");
        while (it.next()) |segment| {
            if (std.mem.eql(u8, segment, ".")) continue;
            if (std.mem.eql(u8, segment, "..")) _ = parts.pop() else try parts.append(arena, segment);
        }
    }
    return std.mem.join(arena, "/", parts.items);
}

// XML, one event at a time.

const Xml = struct {
    data: []const u8,
    pos: usize = 0,
    /// Without its namespace prefix.
    name: []const u8 = "",
    attributes: []const u8 = "",
    /// Of the text event.
    text: []const u8 = "",
    cdata: bool = false,
    depth: usize = 0,
    /// An end event is due for `<a/>`.
    closing: bool = false,

    const Event = enum { start, end, text };

    /// Null at the end of the document. Text is raw; see `appendText`.
    fn next(self: *Xml) error{InvalidOffice}!?Event {
        if (self.closing) {
            self.closing = false;
            self.depth -= 1;
            return .end;
        }
        while (self.pos < self.data.len) {
            const rest = self.data[self.pos..];
            if (rest[0] != '<') {
                const len = std.mem.indexOfScalar(u8, rest, '<') orelse rest.len;
                self.pos += len;
                self.text = rest[0..len];
                self.cdata = false;
                return .text;
            }
            if (std.mem.startsWith(u8, rest, "<!--")) {
                try self.skipPast("-->");
            } else if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
                try self.skipPast("]]>");
                self.text = rest["<![CDATA[".len .. self.pos - (self.data.len - rest.len) - "]]>".len];
                self.cdata = true;
                return .text;
            } else if (std.mem.startsWith(u8, rest, "<?")) {
                try self.skipPast("?>");
            } else if (std.mem.startsWith(u8, rest, "<!")) {
                try self.skipPast(">");
            } else return try self.tag(rest);
        }
        return if (self.depth == 0) null else error.InvalidOffice;
    }

    fn skipPast(self: *Xml, end: []const u8) error{InvalidOffice}!void {
        self.pos = (std.mem.indexOfPos(u8, self.data, self.pos, end) orelse return error.InvalidOffice) + end.len;
    }

    fn tag(self: *Xml, rest: []const u8) error{InvalidOffice}!Event {
        // A ">" may be part of an attribute.
        var quote: u8 = 0;
        const len = for (rest, 0..) |c, i| {
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else switch (c) {
                '"', '\'' => quote = c,
                '>' => break i,
                else => {},
            }
        } else return error.InvalidOffice;
        self.pos += len + 1;
        const is_end = rest[1] == '/';
        var inner = rest[1 + @as(usize, @intFromBool(is_end)) .. len];
        const is_empty = !is_end and std.mem.endsWith(u8, inner, "/");
        if (is_empty) inner = inner[0 .. inner.len - 1];
        const name_len = std.mem.indexOfAny(u8, inner, " \t\r\n") orelse inner.len;
        const name = inner[0..name_len];
        self.name = name[if (std.mem.indexOfScalar(u8, name, ':')) |at| at + 1 else 0..];
        self.attributes = inner[name_len..];
        if (is_end) {
            if (self.depth == 0) return error.InvalidOffice;
            self.depth -= 1;
            return .end;
        }
        self.depth += 1;
        if (self.depth > max_depth) return error.InvalidOffice;
        self.closing = is_empty;
        return .start;
    }

    fn is(self: *const Xml, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }

    /// Moves behind the end of the element that just started.
    fn skip(self: *Xml) error{InvalidOffice}!void {
        const outside = self.depth - 1;
        while (self.depth > outside) _ = try self.next() orelse return;
    }

    /// Of the element that just started, by its name without a prefix.
    fn rawAttribute(self: *const Xml, name: []const u8) ?[]const u8 {
        return self.findAttribute(name, false);
    }

    /// `r:id`, which can stand next to a plain `id`.
    fn relationshipId(self: *const Xml, arena: Allocator) OfficeError!?[]const u8 {
        return try decoded(arena, self.findAttribute("id", true) orelse return null);
    }

    fn attribute(self: *const Xml, arena: Allocator, name: []const u8) OfficeError!?[]const u8 {
        return try decoded(arena, self.rawAttribute(name) orelse return null);
    }

    fn number(self: *const Xml, name: []const u8) ?u32 {
        return std.fmt.parseInt(u32, self.rawAttribute(name) orelse return null, 10) catch null;
    }

    fn findAttribute(self: *const Xml, name: []const u8, prefixed: bool) ?[]const u8 {
        var rest = self.attributes;
        while (std.mem.indexOfScalar(u8, rest, '=')) |equals| {
            const key = std.mem.trim(u8, rest[0..equals], " \t\r\n");
            const value = std.mem.trimStart(u8, rest[equals + 1 ..], " \t\r\n");
            if (value.len == 0) return null;
            const end = std.mem.indexOfScalarPos(u8, value, 1, value[0]) orelse return null;
            const colon = std.mem.indexOfScalar(u8, key, ':');
            if (std.mem.eql(u8, key[if (colon) |at| at + 1 else 0..], name) and (colon != null or !prefixed)) return value[1..end];
            rest = value[end + 1 ..];
        }
        return null;
    }
};

fn decoded(arena: Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) return arena.dupe(u8, raw);
    var out: std.ArrayList(u8) = .empty;
    try appendDecoded(arena, &out, raw);
    return out.items;
}

fn appendText(gpa: Allocator, out: *std.ArrayList(u8), x: *const Xml) error{OutOfMemory}!void {
    if (x.cdata) try out.appendSlice(gpa, x.text) else try appendDecoded(gpa, out, x.text);
}

fn appendDecoded(gpa: Allocator, out: *std.ArrayList(u8), raw: []const u8) error{OutOfMemory}!void {
    var rest = raw;
    while (std.mem.indexOfScalar(u8, rest, '&')) |at| {
        try out.appendSlice(gpa, rest[0..at]);
        rest = rest[at..];
        const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, 12)], ';');
        const c = if (end) |e| entity(rest[1..e]) else null;
        if (c) |codepoint| {
            var utf8: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(codepoint, &utf8) catch
                std.unicode.utf8Encode(std.unicode.replacement_character, &utf8) catch unreachable;
            try out.appendSlice(gpa, utf8[0..len]);
            rest = rest[end.? + 1 ..];
        } else {
            try out.append(gpa, '&');
            rest = rest[1..];
        }
    }
    try out.appendSlice(gpa, rest);
}

fn entity(name: []const u8) ?u21 {
    const known = std.StaticStringMap(u21).initComptime(.{
        .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' },
    });
    if (known.get(name)) |c| return c;
    if (name.len < 2 or name[0] != '#') return null;
    const c = if (name[1] == 'x' or name[1] == 'X')
        std.fmt.parseInt(u21, name[2..], 16)
    else
        std.fmt.parseInt(u21, name[1..], 10);
    return c catch null;
}

/// All text inside the element that just started.
fn textOf(arena: Allocator, x: *Xml) OfficeError![]const u8 {
    const outside = x.depth - 1;
    var out: std.ArrayList(u8) = .empty;
    while (x.depth > outside) {
        if (try x.next() orelse break == .text) try appendText(arena, &out, x);
    }
    return out.items;
}

// Markdown.

const Output = struct {
    gpa: Allocator,
    budget: *Budget,
    list: std.ArrayList(u8) = .empty,
    has_text: bool = false,

    /// One shared string can fill many cells, and one far cell can make every
    /// row wide, so what is written counts as well.
    fn add(self: *Output, bytes: []const u8) OfficeError!void {
        try self.budget.charge(bytes.len);
        try self.list.appendSlice(self.gpa, bytes);
    }

    /// Starts a block of its own.
    fn block(self: *Output, bytes: []const u8) OfficeError!void {
        if (self.list.items.len > 0) try self.add("\n\n");
        try self.add(bytes);
    }

    fn cell(self: *Output, content: []const u8) OfficeError!void {
        const before = self.list.items.len;
        try self.list.appendSlice(self.gpa, "| ");
        try markdown.appendTableWords(self.gpa, &self.list, content);
        try self.budget.charge(self.list.items.len - before);
        if (self.list.items.len > before + 2) self.has_text = true;
    }

    fn endRow(self: *Output, first: bool, columns: usize) OfficeError!void {
        try self.add("|");
        if (!first) return;
        try self.budget.charge(4 * columns + 2);
        try markdown.appendTableRule(self.gpa, &self.list, columns);
    }

    fn table(self: *Output, rows: []const []const []const u8) OfficeError!void {
        var columns: usize = 0;
        for (rows) |row| columns = @max(columns, row.len);
        if (columns == 1) {
            // A box around text.
            for (rows) |row| if (!blank(row[0])) {
                try self.block(std.mem.trim(u8, row[0], " \t\r\n"));
                self.has_text = true;
            };
            return;
        }
        var first = true;
        for (rows) |row| {
            for (row) |content| {
                if (!blank(content)) break;
            } else continue;
            if (first) try self.block("") else try self.add("\n");
            for (0..columns) |i| try self.cell(if (i < row.len) row[i] else "");
            try self.endRow(first, columns);
            first = false;
        }
    }
};

fn blank(content: []const u8) bool {
    return std.mem.trim(u8, content, " \t\r\n").len == 0;
}

// WordprocessingML. DrawingML, inside slides, uses the same names for
// paragraphs, runs and tables.

const Style = struct {
    /// 1 to 6, or 0 for body text.
    level: usize = 0,
    list: bool = false,
    based_on: []const u8 = "",
};

const Styles = std.StringHashMapUnmanaged(Style);

fn document(package: *Package, path: []const u8, out: *Output) OfficeError!void {
    const xml = try package.part(path) orelse return error.InvalidOffice;
    defer package.gpa.free(xml);
    const styles = try readStyles(package, path);
    var x: Xml = .{ .data = xml };
    var blocks: Blocks = .{ .arena = package.arena, .x = &x, .styles = &styles, .out = out };
    while (try x.next()) |event| {
        if (event == .start and x.is("body")) try blocks.read(null);
    }
}

/// Headings are told by the name of their style, since the ids are localized.
fn readStyles(package: *Package, path: []const u8) OfficeError!Styles {
    var styles: Styles = .empty;
    const xml = try package.part(try package.related(path, "styles") orelse return styles) orelse return styles;
    defer package.gpa.free(xml);
    const arena = package.arena;
    var x: Xml = .{ .data = xml };
    while (try x.next()) |event| {
        if (event != .start or !x.is("style")) continue;
        const id = try x.attribute(arena, "styleId") orelse continue;
        var style: Style = .{};
        const outside = x.depth - 1;
        while (x.depth > outside) {
            if (try x.next() orelse break != .start) continue;
            if (x.is("name")) {
                style.level = headingLevel(x.rawAttribute("val") orelse "");
            } else if (x.is("basedOn")) {
                style.based_on = try x.attribute(arena, "val") orelse "";
            } else if (x.is("outlineLvl")) {
                if (outlineLevel(&x)) |level| style.level = level;
            } else if (x.is("numPr")) style.list = true;
        }
        try styles.put(arena, id, style);
    }
    return styles;
}

/// "heading 2" is a name, "Heading2" an id.
fn headingLevel(name: []const u8) usize {
    if (std.ascii.eqlIgnoreCase(name, "title")) return 1;
    if (!std.ascii.startsWithIgnoreCase(name, "heading")) return 0;
    const level = std.fmt.parseInt(usize, std.mem.trim(u8, name["heading".len..], " "), 10) catch return 0;
    return @min(level, 6);
}

fn outlineLevel(x: *const Xml) ?usize {
    const level = x.number("val") orelse return null;
    // 9 is body text.
    return if (level >= 9) 0 else @min(level + 1, 6);
}

fn resolveStyle(styles: *const Styles, id: []const u8) Style {
    var result: Style = .{ .level = if (styles.get(id) == null) headingLevel(id) else 0 };
    var next = id;
    // Ends also when styles are based on each other.
    for (0..16) |_| {
        const style = styles.get(next) orelse break;
        if (result.level == 0) result.level = style.level;
        result.list = result.list or style.list;
        next = style.based_on;
    }
    return result;
}

/// Reads paragraphs and tables, in the order they appear.
const Blocks = struct {
    arena: Allocator,
    x: *Xml,
    styles: *const Styles,
    out: *Output,
    after_list: bool = false,

    /// Up to the end of the element that just started. Inside a table cell all
    /// text goes to `cell`, one paragraph per line.
    fn read(self: *Blocks, cell: ?*std.ArrayList(u8)) OfficeError!void {
        const x = self.x;
        const outside = x.depth - 1;
        while (x.depth > outside) {
            if (try x.next() orelse return != .start) continue;
            if (x.is("p")) {
                try self.paragraph(cell);
            } else if (x.is("tbl")) {
                try self.table(cell);
            } else if (isHidden(x)) try x.skip();
        }
    }

    fn paragraph(self: *Blocks, cell: ?*std.ArrayList(u8)) OfficeError!void {
        const x = self.x;
        const outside = x.depth - 1;
        var style: Style = .{};
        var indent: usize = 0;
        var content: std.ArrayList(u8) = .empty;
        // Text boxes are anchored in a paragraph but stand on their own.
        var boxes: std.ArrayList(u8) = .empty;
        while (x.depth > outside) {
            if (try x.next() orelse break != .start) continue;
            if (x.is("t")) {
                try content.appendSlice(self.arena, try textOf(self.arena, x));
            } else if (x.is("tab")) {
                try content.append(self.arena, ' ');
            } else if (x.is("br") or x.is("cr")) {
                try content.append(self.arena, '\n');
            } else if (x.is("noBreakHyphen")) {
                try content.append(self.arena, '-');
            } else if (x.is("pPr")) {
                try self.properties(&style, &indent);
            } else if (x.is("txbxContent")) {
                try self.read(&boxes);
            } else if (isHidden(x)) try x.skip();
        }

        if (cell) |target| {
            for ([_][]const u8{ content.items, boxes.items }) |text| if (!blank(text)) {
                if (target.items.len > 0) try target.append(self.arena, '\n');
                try target.appendSlice(self.arena, text);
            };
            return;
        }
        const text = std.mem.trim(u8, content.items, " \t\r\n");
        if (text.len > 0) {
            self.out.has_text = true;
            const is_list = style.list and style.level == 0;
            if (is_list and self.after_list) try self.out.add("\n") else try self.out.block("");
            self.after_list = is_list;
            if (is_list) {
                for (0..indent) |_| try self.out.add("  ");
                try self.out.add("- ");
            }
            if (style.level > 0) {
                try self.out.add(("######")[0..style.level]);
                try self.out.add(" ");
                // A heading is one line in Markdown.
                std.mem.replaceScalar(u8, content.items, '\n', ' ');
            }
            try self.out.add(text);
        }
        if (!blank(boxes.items)) {
            self.out.has_text = true;
            self.after_list = false;
            try self.out.block(std.mem.trim(u8, boxes.items, " \t\r\n"));
        }
    }

    fn properties(self: *Blocks, style: *Style, indent: *usize) OfficeError!void {
        const x = self.x;
        const outside = x.depth - 1;
        var own_level: ?usize = null;
        while (x.depth > outside) {
            if (try x.next() orelse return != .start) continue;
            if (x.is("pStyle")) {
                style.* = resolveStyle(self.styles, try x.attribute(self.arena, "val") orelse "");
            } else if (x.is("outlineLvl")) {
                own_level = outlineLevel(x);
            } else if (x.is("numPr")) {
                style.list = true;
            } else if (x.is("numId")) {
                // 0 takes the paragraph out of the list of its style.
                style.list = x.number("val") != 0;
            } else if (x.is("ilvl")) {
                indent.* = @min(x.number("val") orelse 0, 8);
            } else if (x.is("pPrChange")) try x.skip();
        }
        if (own_level) |level| style.level = level;
    }

    fn table(self: *Blocks, outer: ?*std.ArrayList(u8)) OfficeError!void {
        const x = self.x;
        const outside = x.depth - 1;
        var rows: std.ArrayList([]const []const u8) = .empty;
        var row: std.ArrayList([]const u8) = .empty;
        while (x.depth > outside) {
            switch (try x.next() orelse break) {
                .start => if (x.is("tc")) {
                    const cell, const span = try self.tableCell();
                    try row.append(self.arena, cell);
                    try row.appendNTimes(self.arena, "", span - 1);
                } else if (isHidden(x)) try x.skip(),
                .end => if (x.is("tr") and row.items.len > 0) try rows.append(self.arena, try row.toOwnedSlice(self.arena)),
                .text => {},
            }
        }
        if (outer) |target| {
            // Markdown has no tables inside cells.
            for (rows.items) |cells| for (cells) |cell| if (!blank(cell)) {
                if (target.items.len > 0) try target.append(self.arena, '\n');
                try target.appendSlice(self.arena, cell);
            };
            return;
        }
        self.after_list = false;
        try self.out.table(rows.items);
    }

    fn tableCell(self: *Blocks) OfficeError!struct { []const u8, usize } {
        const x = self.x;
        const outside = x.depth - 1;
        var content: std.ArrayList(u8) = .empty;
        var span: usize = 1;
        while (x.depth > outside) {
            if (try x.next() orelse break != .start) continue;
            if (x.is("gridSpan")) {
                // Slides write the covered cells out, so they do not use this element.
                span = std.math.clamp(x.number("val") orelse 1, 1, max_word_columns);
            } else if (x.is("p")) {
                try self.paragraph(&content);
            } else if (x.is("tbl")) {
                try self.table(&content);
            } else if (isHidden(x)) try x.skip();
        }
        return .{ content.items, span };
    }
};

/// What repeats other text or is not shown: the old form of a drawing, moved
/// text at its old place, and the reading above a word.
fn isHidden(x: *const Xml) bool {
    return x.is("Fallback") or x.is("moveFrom") or x.is("rt") or x.is("sectPr");
}

// PresentationML.

fn presentation(package: *Package, path: []const u8, out: *Output) OfficeError!void {
    const arena = package.arena;
    const xml = try package.part(path) orelse return error.InvalidOffice;
    defer package.gpa.free(xml);
    const targets = try package.relationships(path);
    var x: Xml = .{ .data = xml };
    var number: usize = 0;
    // This list has the order of the slides. File names do not.
    while (try x.next()) |event| {
        if (event != .start or !x.is("sldId")) continue;
        const id = try x.relationshipId(arena) orelse return error.InvalidOffice;
        const target = targets.get(id) orelse return error.InvalidOffice;
        number += 1;
        try out.block(try std.fmt.allocPrint(arena, "## Slide {d}", .{number}));
        try slide(package, target.path, out);
    }
}

fn slide(package: *Package, path: []const u8, out: *Output) OfficeError!void {
    const xml = try package.part(path) orelse return error.InvalidOffice;
    defer package.gpa.free(xml);
    // The title comes first, wherever it is drawn.
    for ([_]bool{ true, false }) |titles| {
        var x: Xml = .{ .data = xml };
        var blocks: Blocks = .{ .arena = package.arena, .x = &x, .styles = &.empty, .out = out };
        while (try x.next()) |event| {
            if (event != .start) continue;
            if (x.is("sp")) {
                try shape(&blocks, titles);
            } else if (x.is("tbl") and !titles) {
                try blocks.table(null);
            } else if (isHidden(&x)) try x.skip();
        }
    }
}

fn shape(blocks: *Blocks, titles: bool) OfficeError!void {
    const x = blocks.x;
    const outside = x.depth - 1;
    var role: enum { body, title, furniture } = .body;
    while (x.depth > outside) {
        if (try x.next() orelse return != .start) continue;
        if (x.is("ph")) {
            const kind = x.rawAttribute("type") orelse "";
            if (std.mem.eql(u8, kind, "title") or std.mem.eql(u8, kind, "ctrTitle")) role = .title;
            // Date, footer and slide number.
            for ([_][]const u8{ "dt", "ftr", "sldNum" }) |name| if (std.mem.eql(u8, kind, name)) {
                role = .furniture;
            };
        } else if (x.is("txBody")) {
            if (role == .furniture or (role == .title) != titles) {
                try x.skip();
                continue;
            }
            var content: std.ArrayList(u8) = .empty;
            try blocks.read(&content);
            const text = std.mem.trim(u8, content.items, " \t\r\n");
            if (text.len == 0) continue;
            if (titles) std.mem.replaceScalar(u8, content.items, '\n', ' ');
            blocks.out.has_text = true;
            try blocks.out.block(if (titles) "### " else "");
            try blocks.out.add(text);
        }
    }
}

// SpreadsheetML.

const DateFormat = enum { none, date, time, date_time };

const Workbook = struct {
    strings: []const []const u8 = &.{},
    /// By the style of a cell.
    formats: []const DateFormat = &.{},
    /// Dates count from 1904 instead of 1900.
    from_1904: bool = false,
};

fn workbook(package: *Package, path: []const u8, out: *Output) OfficeError!void {
    const arena = package.arena;
    const xml = try package.part(path) orelse return error.InvalidOffice;
    defer package.gpa.free(xml);
    const targets = try package.relationships(path);
    var book: Workbook = .{};
    var it = targets.valueIterator();
    while (it.next()) |target| {
        if (std.mem.eql(u8, target.kind, "sharedStrings")) book.strings = try sharedStrings(package, target.path);
        if (std.mem.eql(u8, target.kind, "styles")) book.formats = try dateFormats(package, target.path);
    }

    var x: Xml = .{ .data = xml };
    while (try x.next()) |event| {
        if (event != .start) continue;
        if (x.is("workbookPr")) {
            const value = x.rawAttribute("date1904") orelse "0";
            book.from_1904 = std.mem.eql(u8, value, "1") or std.mem.eql(u8, value, "true");
        } else if (x.is("sheet")) {
            const target = targets.get(try x.relationshipId(arena) orelse return error.InvalidOffice) orelse return error.InvalidOffice;
            // Charts and macros can be sheets as well.
            if (!std.mem.eql(u8, target.kind, "worksheet")) continue;
            try worksheet(package, target.path, &book, try x.attribute(arena, "name") orelse "", out);
        }
    }
}

fn sharedStrings(package: *Package, path: []const u8) OfficeError![]const []const u8 {
    const xml = try package.part(path) orelse return error.InvalidOffice;
    defer package.gpa.free(xml);
    var strings: std.ArrayList([]const u8) = .empty;
    var x: Xml = .{ .data = xml };
    while (try x.next()) |event| {
        if (event == .start and x.is("si")) try strings.append(package.arena, try richText(package.arena, &x));
    }
    return strings.items;
}

/// The text of `si` or `is`: runs with formatting, without the reading `rPh`.
fn richText(arena: Allocator, x: *Xml) OfficeError![]const u8 {
    const outside = x.depth - 1;
    var out: std.ArrayList(u8) = .empty;
    while (x.depth > outside) {
        if (try x.next() orelse break != .start) continue;
        if (x.is("t")) try out.appendSlice(arena, try textOf(arena, x)) else if (x.is("rPh")) try x.skip();
    }
    return out.toOwnedSlice(arena);
}

/// A date is stored as a number, and only the format of its cell tells.
fn dateFormats(package: *Package, path: []const u8) OfficeError![]const DateFormat {
    const xml = try package.part(path) orelse return &.{};
    defer package.gpa.free(xml);
    const arena = package.arena;
    var custom: std.AutoHashMapUnmanaged(u32, DateFormat) = .empty;
    var formats: std.ArrayList(DateFormat) = .empty;
    var x: Xml = .{ .data = xml };
    var in_cells = false;
    while (try x.next()) |event| {
        if (event == .text) continue;
        if (x.is("cellXfs")) in_cells = event == .start;
        if (event == .end) continue;
        if (x.is("numFmt")) {
            const id = x.number("numFmtId") orelse continue;
            try custom.put(arena, id, dateFormat(try x.attribute(arena, "formatCode") orelse ""));
        } else if (in_cells and x.is("xf")) {
            const id = x.number("numFmtId") orelse 0;
            try formats.append(arena, custom.get(id) orelse switch (id) {
                // Of these, 27 to 36 and 50 to 58 are the East Asian ones.
                14...17, 27...31, 36, 50...54, 57, 58 => .date,
                18...21, 32...35, 45...47, 55, 56 => .time,
                22 => .date_time,
                else => .none,
            });
        }
    }
    return formats.items;
}

fn dateFormat(code: []const u8) DateFormat {
    var date = false;
    var time = false;
    var i: usize = 0;
    while (i < code.len) : (i += 1) switch (code[i]) {
        // Only the first section, for positive numbers, matters.
        ';' => break,
        '\\', '_', '*' => i += 1,
        '"' => i = std.mem.indexOfScalarPos(u8, code, i + 1, '"') orelse break,
        '[' => {
            // A color or a locale, or "[h]" for hours beyond 24.
            const end = std.mem.indexOfScalarPos(u8, code, i, ']') orelse break;
            if (end == i + 2 and std.mem.indexOfScalar(u8, "hHmMsS", code[i + 1]) != null) return .none;
            i = end;
        },
        // "General" has an "e", which is also the Japanese year.
        'G', 'g' => if (std.ascii.startsWithIgnoreCase(code[i..], "general")) return .none,
        'y', 'Y', 'd', 'D' => date = true,
        'h', 'H', 's', 'S' => time = true,
        else => {},
    };
    return if (date and time) .date_time else if (date) .date else if (time) .time else .none;
}

const SheetCell = struct { row: usize, column: usize, text: []const u8 };

fn worksheet(package: *Package, path: []const u8, book: *const Workbook, name: []const u8, out: *Output) OfficeError!void {
    const xml = try package.part(path) orelse return error.InvalidOffice;
    defer package.gpa.free(xml);
    // Freed with each sheet.
    var arena_state = std.heap.ArenaAllocator.init(package.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cells: std.ArrayList(SheetCell) = .empty;
    var used: std.StaticBitSet(max_sheet_columns) = .empty;
    var x: Xml = .{ .data = xml };
    var row: usize = 0;
    var next_column: usize = 0;
    while (try x.next()) |event| {
        if (event != .start) continue;
        if (x.is("row")) {
            row += 1;
            next_column = 0;
        } else if (x.is("c")) {
            const column = if (x.rawAttribute("r")) |reference| columnOf(reference) orelse return error.InvalidOffice else next_column;
            if (column >= max_sheet_columns or column < next_column) return error.InvalidOffice;
            next_column = column + 1;
            const text = try cellText(arena, &x, book);
            if (blank(text)) continue;
            used.set(column);
            try cells.append(arena, .{ .row = row, .column = column, .text = text });
        }
    }
    if (cells.items.len == 0) return;

    try out.block("## ");
    try out.add(name);
    try out.add("\n");
    const columns = used.count();
    var i: usize = 0;
    while (i < cells.items.len) {
        const first = i == 0;
        const current = cells.items[i].row;
        try out.add("\n");
        var it = used.iterator(.{});
        while (it.next()) |column| {
            const here = i < cells.items.len and cells.items[i].row == current and cells.items[i].column == column;
            try out.cell(if (here) cells.items[i].text else "");
            if (here) i += 1;
        }
        try out.endRow(first, columns);
    }
}

/// "AB12" is in column 27.
fn columnOf(reference: []const u8) ?usize {
    var column: usize = 0;
    for (reference, 0..) |c, i| {
        if (!std.ascii.isAlphabetic(c)) return if (i == 0) null else column - 1;
        if (i == 3) return null;
        column = column * 26 + (std.ascii.toUpper(c) - 'A' + 1);
    }
    return null;
}

/// Of the `c` element that just started.
fn cellText(arena: Allocator, x: *Xml, book: *const Workbook) OfficeError![]const u8 {
    const kind = x.rawAttribute("t") orelse "n";
    const style = x.number("s") orelse 0;
    const outside = x.depth - 1;
    var value: []const u8 = "";
    var formula: []const u8 = "";
    while (x.depth > outside) {
        if (try x.next() orelse break != .start) continue;
        if (x.is("v")) {
            value = try textOf(arena, x);
        } else if (x.is("is")) {
            value = try richText(arena, x);
        } else if (x.is("f")) formula = try textOf(arena, x);
    }
    // Libraries write formulas that nothing has calculated yet. A blank cell would hide that.
    if (value.len == 0 and formula.len > 0) return std.mem.concat(arena, u8, &.{ "=", formula });
    if (std.mem.eql(u8, kind, "s")) {
        if (value.len == 0) return "";
        const index = std.fmt.parseInt(usize, std.mem.trim(u8, value, " \t\r\n"), 10) catch return error.InvalidOffice;
        return if (index < book.strings.len) book.strings[index] else error.InvalidOffice;
    }
    if (std.mem.eql(u8, kind, "b")) return if (std.mem.eql(u8, value, "1")) "TRUE" else "FALSE";
    if (std.mem.eql(u8, kind, "n") and style < book.formats.len and book.formats[style] != .none) {
        const serial = std.fmt.parseFloat(f64, value) catch return value;
        return try dateText(arena, serial, book.formats[style], book.from_1904) orelse value;
    }
    return value;
}

/// Null when it is not a date that Excel can show.
fn dateText(arena: Allocator, serial: f64, format: DateFormat, from_1904: bool) error{OutOfMemory}!?[]const u8 {
    if (!(serial >= 0 and serial < 2_958_466)) return null;
    const total: u64 = @intFromFloat(@round(serial * std.time.s_per_day));
    const seconds: std.time.epoch.DaySeconds = .{ .secs = @intCast(total % std.time.s_per_day) };
    const clock = .{ seconds.getHoursIntoDay(), seconds.getMinutesIntoHour(), seconds.getSecondsIntoMinute() };
    if (format == .time) return try std.fmt.allocPrint(arena, "{d:0>2}:{d:0>2}:{d:0>2}", clock);

    // Excel has a February 29 in 1900, so day 0 differs before and after it.
    const days = total / std.time.s_per_day;
    const unix_days: i64 = @as(i64, @intCast(days)) - @as(i64, if (from_1904) 24_107 else if (days < 60) 25_568 else 25_569);
    const year, const month, const day = civil(unix_days);
    const date = try std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ year, month, day });
    if (format == .date) return date;
    return try std.fmt.allocPrint(arena, "{s} {d:0>2}:{d:0>2}:{d:0>2}", .{date} ++ clock);
}

/// Year, month and day, counted from 1970-01-01. `std.time.epoch` cannot go
/// further back.
fn civil(unix_days: i64) struct { u32, u32, u32 } {
    // Counted in 400 year cycles that begin on March 1 of year 0.
    const z: u32 = @intCast(unix_days + 719_468);
    const cycle = z / 146_097;
    const day_of_cycle = z % 146_097;
    const year_of_cycle = (day_of_cycle - day_of_cycle / 1460 + day_of_cycle / 36_524 - day_of_cycle / 146_096) / 365;
    const day_of_year = day_of_cycle - (365 * year_of_cycle + year_of_cycle / 4 - year_of_cycle / 100);
    const shifted = (5 * day_of_year + 2) / 153;
    const month = if (shifted < 10) shifted + 3 else shifted - 9;
    return .{ year_of_cycle + cycle * 400 + @intFromBool(month <= 2), month, day_of_year - (153 * shifted + 2) / 5 + 1 };
}

// Tests. Each one builds the file it needs.

const testing = std.testing;

const TestPart = struct { name: []const u8, data: []const u8, method: u16 = 8, flags: u16 = 0 };

const TestZip = struct {
    zip64: bool = false,
    /// Added to every CRC.
    crc_error: u32 = 0,

    fn build(self: TestZip, parts: []const TestPart) ![]u8 {
        const gpa = testing.allocator;
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var directory: std.Io.Writer.Allocating = .init(gpa);
        defer directory.deinit();
        const w = &out.writer;
        for (parts) |part| {
            const deflated = try deflate(part.data);
            defer gpa.free(deflated);
            const data = if (part.method == 8) deflated else part.data;
            const crc = std.hash.Crc32.hash(part.data) +% self.crc_error;
            const offset: u32 = @intCast(w.end);
            // Sizes are left out here, as writers that stream do.
            try w.writeAll("PK\x03\x04");
            for ([_]u16{ 20, part.flags | 8, part.method, 0, 0, 0, 0, 0, 0, 0, 0, @intCast(part.name.len), 3 }) |value| try w.writeInt(u16, value, .little);
            try w.print("{s}...{s}", .{ part.name, data });
            const d = &directory.writer;
            try d.writeAll("PK\x01\x02");
            for ([_]u16{ 20, 20, part.flags | 8, part.method, 0, 0 }) |value| try d.writeInt(u16, value, .little);
            for ([_]u32{ crc, @intCast(data.len), @intCast(part.data.len) }) |value| try d.writeInt(u32, value, .little);
            for ([_]u16{ @intCast(part.name.len), 0, 0, 0, 0, 0, 0 }) |value| try d.writeInt(u16, value, .little);
            try d.writeInt(u32, offset, .little);
            try d.writeAll(part.name);
        }
        const start = w.end;
        try w.writeAll(directory.written());
        if (self.zip64) {
            const end = w.end;
            try w.writeAll("PK\x06\x06");
            try w.writeInt(u64, 44, .little);
            try w.splatByteAll(0, 12);
            for ([_]u64{ parts.len, parts.len, directory.written().len, start }) |value| try w.writeInt(u64, value, .little);
            try w.writeAll("PK\x06\x07\x00\x00\x00\x00");
            try w.writeInt(u64, end, .little);
            try w.writeInt(u32, 1, .little);
        }
        const count: u16 = if (self.zip64) 0xFFFF else @intCast(parts.len);
        try w.writeAll("PK\x05\x06");
        for ([_]u16{ 0, 0, count, count }) |value| try w.writeInt(u16, value, .little);
        try w.writeInt(u32, @intCast(directory.written().len), .little);
        try w.writeInt(u32, if (self.zip64) 0xFFFF_FFFF else @intCast(start), .little);
        try w.writeInt(u16, 0, .little);
        return out.toOwnedSlice();
    }
};

fn deflate(data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 1024);
    defer out.deinit();
    const window = try testing.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer testing.allocator.free(window);
    var compress = try std.compress.flate.Compress.init(&out.writer, window, .raw, .default);
    try compress.writer.writeAll(data);
    try compress.finish();
    return out.toOwnedSlice();
}

/// Relationships given as id, kind and target.
fn rels(comptime list: []const [3][]const u8) []const u8 {
    comptime var xml: []const u8 = "<?xml version=\"1.0\"?><Relationships>";
    inline for (list) |r| xml = xml ++ "<Relationship Id=\"" ++ r[0] ++ "\" Type=\"http://x/relationships/" ++ r[1] ++ "\" Target=\"" ++ r[2] ++ "\"/>";
    return xml ++ "</Relationships>";
}

fn expectMarkdown(expected: []const u8, kind: Kind, parts: []const TestPart) !void {
    const file = try (TestZip{}).build(parts);
    defer testing.allocator.free(file);
    try testing.expectEqual(kind, isOffice("application/octet-stream", file).?);
    var result = try extract(testing.allocator, file, kind);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings(expected, result.markdown);
}

fn expectFailure(expected: OfficeError, kind: Kind, file: []const u8, total: usize) !void {
    if (extractWithin(testing.allocator, file, kind, total)) |success| {
        var result = success;
        defer result.deinit(testing.allocator);
        std.debug.print("unexpected text: {s}\n", .{result.markdown[0..@min(200, result.markdown.len)]});
        return error.TestUnexpectedSuccess;
    } else |err| try testing.expectEqual(expected, err);
}

const docx_rels: TestPart = .{ .name = "_rels/.rels", .data = rels(&.{
    .{ "rId1", "officeDocument", "/word/document.xml" },
    .{ "rId2", "metadata/core-properties", "docProps/core.xml" },
}) };

fn docx(comptime body: []const u8) TestPart {
    return .{ .name = "word/document.xml", .data = "<?xml version=\"1.0\"?><w:document><w:body>" ++ body ++ "</w:body></w:document>" };
}

test "DOCX: headings by localized styles, lists, runs, entities and properties" {
    const parts = [_]TestPart{
        docx_rels,
        docx("<w:p><w:pPr><w:pStyle w:val=\"1\"/></w:pPr><w:r><w:t>Top</w:t></w:r></w:p>" ++
            "<w:p><w:pPr><w:tabs><w:tab w:val=\"left\"/></w:tabs></w:pPr><w:r><w:t xml:space=\"preserve\">A &amp; </w:t></w:r><w:r><w:t>B&#x3042;</w:t><w:tab/><w:t>C</w:t><w:br/><w:t>D</w:t></w:r></w:p>" ++
            "<w:p><w:pPr><w:pStyle w:val=\"derived\"/></w:pPr><w:r><w:t>Sub</w:t></w:r></w:p>" ++
            "<w:p><w:pPr><w:outlineLvl w:val=\"2\"/></w:pPr><w:r><w:t>Deep</w:t></w:r></w:p>" ++
            "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"3\"/></w:numPr></w:pPr><w:r><w:t>one</w:t></w:r></w:p>" ++
            "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"1\"/><w:numId w:val=\"3\"/></w:numPr></w:pPr><w:r><w:t>two</w:t></w:r></w:p>" ++
            "<w:p/><w:sdt><w:sdtContent><w:p><w:del><w:r><w:delText>gone</w:delText></w:r></w:del><w:moveFrom><w:r><w:t>gone</w:t></w:r></w:moveFrom><w:r><w:t>end</w:t></w:r></w:p></w:sdtContent></w:sdt>"),
        .{ .name = "word/_rels/document.xml.rels", .data = rels(&.{.{ "rId1", "styles", "styles.xml" }}) },
        .{ .name = "word/styles.xml", .data = "<w:styles><w:style w:styleId=\"1\"><w:name w:val=\"heading 1\"/></w:style>" ++
            "<w:style w:styleId=\"2\"><w:name w:val=\"heading 2\"/></w:style>" ++
            "<w:style w:styleId=\"derived\"><w:name w:val=\"mine\"/><w:basedOn w:val=\"2\"/></w:style></w:styles>", .method = 0 },
        .{ .name = "docProps/core.xml", .data = "<cp:coreProperties><dc:title>The &lt;title&gt;</dc:title><dc:creator> </dc:creator></cp:coreProperties>" },
    };
    try expectMarkdown("# Top\n\nA & Bあ C\nD\n\n## Sub\n\n### Deep\n\n- one\n  - two\n\nend\n", .docx, &parts);

    const file = try (TestZip{ .zip64 = true }).build(&parts);
    defer testing.allocator.free(file);
    var result = try extract(testing.allocator, file, .docx);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("The <title>", result.title.?);
    try testing.expectEqual(null, result.author);
}

test "DOCX: tables with merged cells, a table inside a cell, a box and a text box" {
    const cell = struct {
        fn of(comptime text: []const u8) []const u8 {
            return "<w:tc><w:p><w:r><w:t>" ++ text ++ "</w:t></w:r></w:p></w:tc>";
        }
    }.of;
    try expectMarkdown(
        \\| a\|b | c | |
        \\|---|---|---|
        \\| 1 first second | in ner | 3 |
        \\
        \\only a box
        \\
        \\anchor
        \\
        \\in a text box
        \\
    , .docx, &.{ docx_rels, docx("<w:tbl><w:tr>" ++ cell("a|b") ++ "<w:tc><w:tcPr><w:gridSpan w:val=\"2\"/></w:tcPr><w:p><w:r><w:t>c</w:t></w:r></w:p></w:tc></w:tr>" ++
        "<w:tr>" ++ cell("") ++ "</w:tr>" ++
        "<w:tr><w:tc><w:p><w:r><w:t>1 first</w:t></w:r></w:p><w:p><w:r><w:t>second</w:t></w:r></w:p></w:tc><w:tc><w:tbl><w:tr>" ++ cell("in") ++ cell("ner") ++ "</w:tr></w:tbl><w:p/></w:tc>" ++ cell("3") ++ "</w:tr></w:tbl>" ++
        "<w:tbl><w:tr>" ++ cell("only a box") ++ "</w:tr></w:tbl>" ++
        "<w:p><w:r><mc:AlternateContent><mc:Choice><w:txbxContent><w:p><w:r><w:t>in a text box</w:t></w:r></w:p></w:txbxContent></mc:Choice>" ++
        "<mc:Fallback><w:txbxContent><w:p><w:r><w:t>in a text box</w:t></w:r></w:p></w:txbxContent></mc:Fallback></mc:AlternateContent></w:r><w:r><w:t>anchor</w:t></w:r></w:p>") });
}

const xlsx_parts = [_]TestPart{
    .{ .name = "xl/workbook.xml", .data = "<workbook><sheets><sheet name=\"Sales &amp; more\" sheetId=\"7\" r:id=\"rId2\"/><sheet name=\"Empty\" sheetId=\"8\" r:id=\"rId5\"/><sheet name=\"Second\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>" },
    .{ .name = "xl/_rels/workbook.xml.rels", .data = rels(&.{
        .{ "rId1", "worksheet", "worksheets/sheet1.xml" }, .{ "rId2", "worksheet", "/xl/worksheets/sheet2.xml" },
        .{ "rId3", "sharedStrings", "sharedStrings.xml" }, .{ "rId4", "styles", "styles.xml" },
        .{ "rId5", "worksheet", "worksheets/sheet3.xml" },
    }) },
    // The case of names does not matter.
    .{ .name = "xl/SharedStrings.xml", .data = "<sst><si><t>Item</t></si><si><r><t>Pri</t></r><r><t>ce</t></r><rPh><t>reading</t></rPh></si></sst>" },
    .{ .name = "xl/styles.xml", .data = "<styleSheet><numFmts><numFmt numFmtId=\"164\" formatCode=\"[$-411]yyyy&quot;s&quot;m/d;@\"/><numFmt numFmtId=\"165\" formatCode=\"0.0&quot;days&quot;\"/></numFmts>" ++
        "<cellStyleXfs><xf numFmtId=\"14\"/></cellStyleXfs><cellXfs> <xf numFmtId=\"0\"/><xf numFmtId=\"164\"/><xf numFmtId=\"22\"/><xf numFmtId=\"165\"/><xf numFmtId=\"20\"/></cellXfs></styleSheet>" },
    .{ .name = "xl/worksheets/sheet2.xml", .data = "<worksheet><sheetData>" ++
        "<row r=\"2\"><c r=\"B2\" t=\"s\"><v>0</v></c><c r=\"D2\" t=\"s\"><v>1</v></c><c r=\"AA2\" t=\"inlineStr\"><is><t>Note</t></is></c></row>" ++
        "<row r=\"3\"><c r=\"B3\" s=\"1\"/></row>" ++
        "<row r=\"4\"><c r=\"B4\" t=\"str\"><f>A1</f><v>x|y</v></c><c r=\"C4\"/><c r=\"D4\"><f>1+1</f><v/></c></row>" ++
        "<row r=\"5\"><c r=\"B5\" s=\"1\"><v>45292</v></c><c r=\"D5\" s=\"2\"><v>45351.75</v></c><c r=\"AA5\" t=\"b\"><v>1</v></c></row>" ++
        "<row r=\"6\"><c r=\"B6\" s=\"3\"><v>2</v></c><c r=\"D6\" s=\"4\"><v>0.5</v></c><c r=\"AA6\" t=\"e\"><v>#N/A</v></c></row></sheetData></worksheet>" },
    .{ .name = "xl/worksheets/sheet1.xml", .data = "<x:worksheet><x:sheetData><x:row><x:c t=\"s\"><x:v>0</x:v></x:c><x:c><x:v>7</x:v></x:c></x:row></x:sheetData></x:worksheet>" },
    .{ .name = "xl/worksheets/sheet3.xml", .data = "<worksheet><sheetData/></worksheet>" },
};

test "XLSX: sheets in order, shared strings, far columns, dates" {
    try expectMarkdown(
        \\## Sales & more
        \\
        \\| Item | Price | Note |
        \\|---|---|---|
        \\| x\|y | =1+1 | |
        \\| 2024-01-01 | 2024-02-29 18:00:00 | TRUE |
        \\| 2 | 12:00:00 | #N/A |
        \\
        \\## Second
        \\
        \\| Item | 7 |
        \\|---|---|
        \\
    , .xlsx, &xlsx_parts);
}

test "XLSX dates: both epochs, the day 1900 did not have, and nonsense" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { f64, bool, []const u8 }{
        .{ 1, false, "1900-01-01" },      .{ 59, false, "1900-02-28" },        .{ 61, false, "1900-03-01" },
        .{ 0, true, "1904-01-01" },       .{ 25_569, false, "1970-01-01" },    .{ 36_585, false, "2000-02-29" },
        .{ 73_109, false, "2100-02-28" }, .{ 2_958_465, false, "9999-12-31" },
    }) |case| try testing.expectEqualStrings(case[2], (try dateText(arena.allocator(), case[0], .date, case[1])).?);
    for ([_]f64{ -1, 2_958_466, std.math.nan(f64), std.math.inf(f64) }) |serial|
        try testing.expectEqual(null, try dateText(arena.allocator(), serial, .date, false));
    try testing.expectEqual(DateFormat.none, dateFormat("General"));
    try testing.expectEqual(DateFormat.none, dateFormat("#,##0;[Red]-#,##0\\d"));
    try testing.expectEqual(DateFormat.date, dateFormat("ggge\"年\"m\"月\"d\"日\""));
}

test "PPTX: slides in the order of the list, the title first, tables" {
    const slide_rels = rels(&.{ .{ "rId1", "slide", "slides/slide1.xml" }, .{ "rId2", "slide", "slides/slide2.xml" }, .{ "rId3", "slide", "slides/slide3.xml" } });
    const text = struct {
        fn of(comptime role: []const u8, comptime content: []const u8) []const u8 {
            return "<p:sp><p:nvSpPr><p:nvPr><p:ph type=\"" ++ role ++ "\"/></p:nvPr></p:nvSpPr><p:txBody><a:bodyPr/>" ++ content ++ "</p:txBody></p:sp>";
        }
    }.of;
    try expectMarkdown(
        \\## Slide 1
        \\
        \\### Third file
        \\
        \\first
        \\second
        \\
        \\## Slide 2
        \\
        \\| h1 | h2 |
        \\|---|---|
        \\| 1 | 2 |
        \\
        \\## Slide 3
        \\
    , .pptx, &.{
        .{ .name = "ppt/presentation.xml", .data = "<p:presentation><p:sldIdLst><p:sldId id=\"256\" r:id=\"rId3\"/><p:sldId id=\"257\" r:id=\"rId1\"/><p:sldId id=\"258\" r:id=\"rId2\"/></p:sldIdLst></p:presentation>" },
        .{ .name = "ppt/_rels/presentation.xml.rels", .data = slide_rels },
        .{ .name = "ppt/slides/slide1.xml", .data = "<p:sld><p:graphicFrame><a:tbl><a:tr><a:tc><a:txBody><a:p><a:r><a:t>h1</a:t></a:r></a:p></a:txBody></a:tc><a:tc><a:txBody><a:p><a:r><a:t>h2</a:t></a:r></a:p></a:txBody></a:tc></a:tr>" ++
            "<a:tr><a:tc><a:txBody><a:p><a:r><a:t>1</a:t></a:r></a:p></a:txBody></a:tc><a:tc><a:txBody><a:p><a:r><a:t>2</a:t></a:r></a:p></a:txBody></a:tc></a:tr></a:tbl></p:graphicFrame></p:sld>" },
        .{ .name = "ppt/slides/slide2.xml", .data = "<p:sld>" ++ comptime text("sldNum", "<a:p><a:fld><a:t>3</a:t></a:fld></a:p>") ++ "</p:sld>" },
        .{ .name = "ppt/slides/slide3.xml", .data = "<p:sld>" ++ comptime text("body", "<a:p><a:r><a:t>first</a:t></a:r></a:p><a:p><a:r><a:t>second</a:t></a:r></a:p>") ++
            text("title", "<a:p><a:r><a:t>Third</a:t></a:r><a:br/><a:r><a:t>file</a:t></a:r></a:p>") ++ "</p:sld>" },
    });
}

test "isOffice goes by the content first" {
    const type_docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document";
    try testing.expectEqual(Kind.docx, isOffice(type_docx ++ "; charset=binary", "").?);
    try testing.expectEqual(null, isOffice(type_docx, "<html>please log in</html>"));
    try testing.expectEqual(Kind.docx, isOffice(type_docx, "PK\x03\x04 cut off").?);
    try testing.expectEqual(null, isOffice("application/zip", "PK\x03\x04 cut off"));
    try testing.expectEqual(null, isOffice("text/html", ""));
    try testing.expectEqual(null, isOffice("application/msword", ole2_magic ++ "a legacy file"));
    try testing.expectEqual(Kind.docx, isOffice(null, ole2_magic ++ encrypted_package).?);

    const workbook_file = try (TestZip{}).build(&xlsx_parts);
    defer testing.allocator.free(workbook_file);
    try testing.expectEqual(Kind.xlsx, isOffice(type_docx, workbook_file).?);
    const other = try (TestZip{}).build(&.{.{ .name = "readme.txt", .data = "x" }});
    defer testing.allocator.free(other);
    try testing.expectEqual(null, isOffice("application/zip", other));
}

test "damaged, encrypted and empty files are typed failures" {
    const one = docx("<w:p><w:r><w:t>some text</w:t></w:r></w:p>");
    const all = max_total_bytes;
    const nested: [max_depth + 1][3]u8 = @splat("<a>".*);
    try expectFailure(error.InvalidOffice, .docx, "not a zip", all);
    try expectFailure(error.InvalidOffice, .docx, "PK\x03\x04", all);
    try expectFailure(error.InvalidOffice, .docx, ole2_magic ++ "a legacy file", all);
    try expectFailure(error.EncryptedOffice, .docx, ole2_magic ++ encrypted_package, all);

    const cases = [_]struct { OfficeError, Kind, TestZip, []const TestPart }{
        .{ error.InvalidOffice, .docx, .{ .crc_error = 1 }, &.{one} },
        .{ error.InvalidOffice, .xlsx, .{}, &.{one} },
        .{ error.EncryptedOffice, .docx, .{}, &.{.{ .name = one.name, .data = one.data, .flags = 1 }} },
        // Method 12 is bzip2.
        .{ error.InvalidOffice, .docx, .{}, &.{.{ .name = one.name, .data = one.data, .method = 12 }} },
        .{ error.InvalidOffice, .docx, .{}, &.{.{ .name = one.name, .data = "<w:document><w:body><w:p><w:r><w:t>cut o" }} },
        .{ error.InvalidOffice, .docx, .{}, &.{.{ .name = one.name, .data = "\xFF\xFE<\x00" }} },
        .{ error.InvalidOffice, .docx, .{}, &.{.{ .name = one.name, .data = std.mem.asBytes(&nested) }} },
        .{ error.EmptyOffice, .docx, .{}, &.{docx("<w:p/><w:tbl><w:tr><w:tc><w:p/></w:tc><w:tc><w:p/></w:tc></w:tr></w:tbl>")} },
        // A slide or a shared string that is not there.
        .{ error.InvalidOffice, .pptx, .{}, &.{.{ .name = "ppt/presentation.xml", .data = "<p><sldId id=\"1\" r:id=\"rId1\"/></p>" }} },
        .{ error.InvalidOffice, .xlsx, .{}, xlsx_parts[0..2] },
    };
    for (cases) |case| {
        const file = try case[2].build(case[3]);
        defer testing.allocator.free(file);
        try expectFailure(case[0], case[1], file, all);
    }

    // No byte that is cut off or changed may crash it.
    const file = try (TestZip{}).build(&xlsx_parts);
    defer testing.allocator.free(file);
    for (0..file.len) |i| {
        if (extract(testing.allocator, file[0..i], .xlsx)) |success| {
            var result = success;
            result.deinit(testing.allocator);
            return error.TestUnexpectedSuccess;
        } else |_| {}
        file[i] ^= 0xFF;
        defer file[i] ^= 0xFF;
        var result = extract(testing.allocator, file, .xlsx) catch continue;
        result.deinit(testing.allocator);
    }
}

test "bombs: one part, the total, many entries, and little input with much output" {
    const gpa = testing.allocator;
    const spaces = try gpa.alloc(u8, free_part_bytes + 1);
    defer gpa.free(spaces);
    @memset(spaces, ' ');
    const single = try (TestZip{}).build(&.{.{ .name = "word/document.xml", .data = spaces }});
    defer gpa.free(single);
    try testing.expect(single.len < 100_000);
    try expectFailure(error.TooLarge, .docx, single, max_total_bytes);

    const book = try (TestZip{}).build(&xlsx_parts);
    defer gpa.free(book);
    try expectFailure(error.TooLarge, .xlsx, book, 1000);

    const many = try gpa.alloc(TestPart, max_entries + 1);
    defer gpa.free(many);
    @memset(many, .{ .name = "a", .data = "", .method = 0 });
    const entries = try (TestZip{}).build(many);
    defer gpa.free(entries);
    try expectFailure(error.TooLarge, .docx, entries, max_total_bytes);

    // Every row is as wide as the one cell far to the right.
    var sheet: std.ArrayList(u8) = .empty;
    defer sheet.deinit(gpa);
    try sheet.appendSlice(gpa, "<worksheet><row>");
    for (0..2000) |_| try sheet.appendSlice(gpa, "<c><v>1</v></c>");
    try sheet.appendSlice(gpa, "</row>");
    for (0..2000) |_| try sheet.appendSlice(gpa, "<row><c><v>1</v></c></row>");
    try sheet.appendSlice(gpa, "</worksheet>");
    var parts = xlsx_parts;
    parts[4].data = sheet.items;
    const wide = try (TestZip{}).build(&parts);
    defer gpa.free(wide);
    try expectFailure(error.TooLarge, .xlsx, wide, 1024 * 1024);
}

test "running out of memory anywhere leaks nothing" {
    const file = try (TestZip{}).build(&xlsx_parts);
    defer testing.allocator.free(file);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, body: []const u8) !void {
            var result = try extract(gpa, body, .xlsx);
            result.deinit(gpa);
        }
    }.run, .{file});
}
