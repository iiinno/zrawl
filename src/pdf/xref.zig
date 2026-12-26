//! Derived from zpdf (https://github.com/Lulzx/zpdf, commit 7ea3458), CC0-1.0.
//!
//! Finds where each object is: classic tables, cross-reference streams, hybrid
//! files that have both, and a scan of the whole file when those are broken.

const std = @import("std");
const parser = @import("parser.zig");
const decompress = @import("decompress.zig");

const Allocator = std.mem.Allocator;
const Object = parser.Object;
const Dict = Object.Dict;

pub const Entry = union(enum) {
    free,
    /// Byte offset of "N G obj".
    offset: usize,
    compressed: struct { stream: u32, index: usize },
};

pub const Error = error{ OutOfMemory, TooLarge, InvalidXref };

const max_sections = 1024;
/// ISO 32000-1, annex C.
const max_object_number = 8_388_607;

pub const Table = struct {
    entries: std.AutoHashMapUnmanaged(u32, Entry) = .empty,
    trailer: Dict = .{ .entries = &.{} },

    /// The newest section is read first, so the first entry for a number wins.
    fn add(self: *Table, arena: Allocator, object: u64, entry: Entry) Error!void {
        if (object > max_object_number) return;
        const slot = try self.entries.getOrPut(arena, @intCast(object));
        if (!slot.found_existing) slot.value_ptr.* = entry;
    }
};

/// The last "startxref", which only the end of a file has.
fn endKeyword(data: []const u8) ?usize {
    const from = data.len -| 2048;
    return from + (std.mem.lastIndexOf(u8, data[from..], "startxref") orelse return null);
}

pub fn hasEnd(data: []const u8) bool {
    return endKeyword(data) != null;
}

/// Follows the chain that starts at the last "startxref".
pub fn read(arena: Allocator, budget: *decompress.Budget, data: []const u8) Error!Table {
    const keyword = endKeyword(data) orelse return error.InvalidXref;
    var p = parser.Parser.initAt(arena, data, keyword + "startxref".len);
    var next: ?usize = try number(&p);

    var table: Table = .{};
    var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
    while (next) |offset| {
        if (offset >= data.len or seen.count() >= max_sections) return error.InvalidXref;
        if ((try seen.getOrPut(arena, offset)).found_existing) return error.InvalidXref;

        const trailer = try readSection(arena, budget, data, offset, &table);
        if (table.trailer.entries.len == 0) table.trailer = trailer;
        // A hybrid file keeps the objects old readers cannot see in a stream.
        if (trailer.getInt("XRefStm")) |hybrid| {
            const at = std.math.cast(usize, hybrid) orelse return error.InvalidXref;
            if (at < data.len and !(try seen.getOrPut(arena, at)).found_existing)
                _ = try readStream(arena, budget, data, at, &table);
        }
        next = if (trailer.getInt("Prev")) |prev| std.math.cast(usize, prev) orelse return error.InvalidXref else null;
    }
    return table;
}

fn number(p: *parser.Parser) Error!usize {
    const object = p.parseObject() catch |err| return narrow(err);
    if (object != .integer) return error.InvalidXref;
    return std.math.cast(usize, object.integer) orelse error.InvalidXref;
}

fn narrow(err: parser.ParseError) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidXref;
}

fn readSection(arena: Allocator, budget: *decompress.Budget, data: []const u8, offset: usize, table: *Table) Error!Dict {
    var p = parser.Parser.initAt(arena, data, offset);
    p.references = false;
    p.skipWhitespaceAndComments();
    if (!p.matchKeyword("xref")) return readStream(arena, budget, data, offset, table);

    while (true) {
        p.skipWhitespaceAndComments();
        if (p.matchKeyword("trailer")) {
            p.references = true;
            const trailer = p.parseObject() catch |err| return narrow(err);
            return if (trailer == .dict) trailer.dict else error.InvalidXref;
        }
        const first = try number(&p);
        const count = try number(&p);
        for (0..count) |i| {
            const at = try number(&p);
            _ = try number(&p); // generation
            p.skipWhitespaceAndComments();
            const in_use = p.matchKeyword("n");
            if (!in_use and !p.matchKeyword("f")) return error.InvalidXref;
            try table.add(arena, first +| i, if (in_use) .{ .offset = at } else .free);
        }
    }
}

fn readStream(arena: Allocator, budget: *decompress.Budget, data: []const u8, offset: usize, table: *Table) Error!Dict {
    var p = parser.Parser.initAt(arena, data, offset);
    const indirect = p.parseIndirectObject() catch |err| return narrow(err);
    if (indirect.obj != .stream) return error.InvalidXref;
    const stream = indirect.obj.stream;
    const dict = stream.dict;
    if (!std.mem.eql(u8, dict.getName("Type") orelse "", "XRef")) return error.InvalidXref;

    var widths: [3]usize = undefined;
    const w = dict.getArray("W") orelse return error.InvalidXref;
    if (w.len != 3) return error.InvalidXref;
    for (&widths, w) |*width, object| {
        if (object != .integer or object.integer < 0 or object.integer > 8) return error.InvalidXref;
        width.* = @intCast(object.integer);
    }

    // The table is needed to follow references, so these must be direct.
    var filters: [2]decompress.Filter = undefined;
    const rows = decompress.decode(arena, budget, stream.data, try directFilters(dict, &filters)) catch |err| switch (err) {
        error.BadStream => return error.InvalidXref,
        else => |e| return e,
    };
    var rest: []const u8 = rows;

    const whole = [_]Object{ .{ .integer = 0 }, .{ .integer = std.math.maxInt(u32) } };
    const index: []const Object = dict.getArray("Index") orelse &whole;
    const row_len = widths[0] + widths[1] + widths[2];
    if (row_len == 0 or index.len % 2 != 0) return error.InvalidXref;
    var i: usize = 0;
    while (i < index.len) : (i += 2) {
        if (index[i] != .integer or index[i + 1] != .integer) return error.InvalidXref;
        const first = std.math.cast(u64, index[i].integer) orelse return error.InvalidXref;
        const count = std.math.cast(u64, index[i + 1].integer) orelse return error.InvalidXref;
        var n: u64 = 0;
        while (n < count and rest.len >= row_len) : (n += 1) {
            const kind = if (widths[0] == 0) 1 else std.mem.readVarInt(u64, rest[0..widths[0]], .big);
            const a = std.mem.readVarInt(u64, rest[widths[0]..][0..widths[1]], .big);
            const b = std.mem.readVarInt(u64, rest[widths[0] + widths[1] ..][0..widths[2]], .big);
            rest = rest[row_len..];
            try table.add(arena, first +| n, switch (kind) {
                1 => .{ .offset = a },
                2 => if (a > max_object_number) .free else .{ .compressed = .{ .stream = @intCast(a), .index = b } },
                else => .free,
            });
        }
    }
    return dict;
}

fn directFilters(dict: Dict, buffer: []decompress.Filter) Error![]const decompress.Filter {
    const filter = dict.get("Filter") orelse return &.{};
    const params = dict.get("DecodeParms") orelse Object.null;
    const names: []const Object = switch (filter) {
        .name => &.{filter},
        .array => |items| items,
        else => return error.InvalidXref,
    };
    if (names.len > buffer.len) return error.InvalidXref;
    for (names, 0..) |name, i| {
        if (name != .name) return error.InvalidXref;
        const own = switch (params) {
            .array => |items| if (i < items.len) items[i] else Object.null,
            else => params,
        };
        buffer[i] = .{ .name = name.name, .params = if (own == .dict) own.dict else null };
    }
    return buffer[0..names.len];
}

/// Rebuilds the table from the "N G obj" headers in the file.
/// Object streams are returned in `object_streams`; the caller lists what is in them.
pub fn scan(arena: Allocator, budget: *decompress.Budget, data: []const u8, object_streams: *std.ArrayList(u32)) Error!Table {
    var table: Table = .{};
    var catalog: ?parser.ObjRef = null;
    // The key depends on both, and only the newest trailer must have them.
    var security = [_]Dict.Entry{ .{ .key = "Encrypt", .value = .null }, .{ .key = "ID", .value = .null } };

    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, "obj")) |at| {
        pos = at + 3;
        const start = objectHeader(data, at) orelse continue;
        var p = parser.Parser.initAt(arena, data, start);
        const parsed = p.parseIndirectObject();
        // Broken objects can each run to the end of the file.
        try budget.charge(p.pos - start);
        const indirect = parsed catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        if (indirect.num > max_object_number) continue;
        // The file was cut off here, so this may be only the first part of a value.
        if (p.pos >= data.len and !std.mem.endsWith(u8, data, "endobj")) continue;
        // Later definitions are newer.
        try table.entries.put(arena, indirect.num, .{ .offset = start });
        const dict = switch (indirect.obj) {
            .dict => |d| d,
            .stream => |s| s.dict,
            else => continue,
        };
        // Skip stream contents: they may hold a whole PDF.
        if (indirect.obj == .stream) pos = @max(pos, p.pos);
        const kind = dict.getName("Type") orelse continue;
        if (std.mem.eql(u8, kind, "Catalog")) {
            catalog = .{ .num = indirect.num, .gen = indirect.gen };
        } else if (std.mem.eql(u8, kind, "ObjStm")) {
            try object_streams.append(arena, indirect.num);
        } else if (std.mem.eql(u8, kind, "XRef")) {
            if (dict.get("Root") != null) table.trailer = dict;
            keepFirst(&security, dict);
        }
    }

    pos = 0;
    while (std.mem.indexOfPos(u8, data, pos, "trailer")) |at| {
        pos = at + "trailer".len;
        var p = parser.Parser.initAt(arena, data, pos);
        const parsed = p.parseObject();
        try budget.charge(p.pos - pos);
        const object = parsed catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        if (object != .dict) continue;
        if (object.dict.get("Root") != null) table.trailer = object.dict;
        keepFirst(&security, object.dict);
    }

    if (table.trailer.get("Root") == null) {
        const entries = try arena.alloc(Dict.Entry, 1);
        // The catalog may still turn up inside an object stream.
        entries[0] = .{ .key = "Root", .value = if (catalog) |ref| .{ .reference = ref } else .null };
        table.trailer = .{ .entries = entries };
    }
    for (security) |entry| {
        if (entry.value == .null or table.trailer.get(entry.key) != null) continue;
        table.trailer = .{ .entries = try std.mem.concat(arena, Dict.Entry, &.{ table.trailer.entries, &.{entry} }) };
    }
    return table;
}

fn keepFirst(entries: []Dict.Entry, dict: Dict) void {
    for (entries) |*entry| if (entry.value == .null) {
        entry.value = dict.get(entry.key) orelse .null;
    };
}

/// Where "N G " before "obj" at `at` starts.
fn objectHeader(data: []const u8, at: usize) ?usize {
    var i = at;
    for (0..2) |_| {
        const spaces = i;
        while (i > 0 and parser.isWhitespace(data[i - 1])) i -= 1;
        if (i == spaces) return null;
        const digits = i;
        while (i > 0 and std.ascii.isDigit(data[i - 1])) i -= 1;
        if (i == digits) return null;
    }
    return i;
}

test "classic table: the newest section wins and /Prev is followed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const old = "xref\n0 2\n0000000000 65535 f \n0000000009 00000 n \ntrailer\n<< /Size 2 /Root 1 0 R >>\n";
    const data = old ++ std.fmt.comptimePrint(
        "xref\n1 1\n0000000077 00000 n \ntrailer\n<< /Root 9 0 R /Prev 0 >>\nstartxref\n{d}\n%%EOF",
        .{old.len},
    );
    var budget: decompress.Budget = .{ .remaining = 0 };
    const table = try read(arena.allocator(), &budget, data);
    try std.testing.expectEqual(Entry{ .offset = 77 }, table.entries.get(1).?);
    try std.testing.expectEqual(Entry.free, table.entries.get(0).?);
    try std.testing.expectEqual(9, table.trailer.get("Root").?.reference.num);
}

test "circular and out of range chains are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var budget: decompress.Budget = .{ .remaining = 0 };
    for ([_][]const u8{
        "xref\n0 0\ntrailer\n<< /Prev 0 >>\nstartxref\n0\n%%EOF",
        "startxref\n18446744073709551616\n%%EOF",
        "startxref\n5000\n%%EOF",
        "no table",
    }) |data| try std.testing.expectError(error.InvalidXref, read(arena.allocator(), &budget, data));
}

test "scan finds objects, the newest first, and /Encrypt and /ID in any trailer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "1 0 obj\n<</Type/Catalog>>\nendobj\n2 0 obj 5 endobj\n2 0 obj 6 endobj\n" ++
        "trailer <</Encrypt 9 0 R/ID[(a)(b)]>>";
    var streams: std.ArrayList(u32) = .empty;
    var budget: decompress.Budget = .{ .remaining = 1000 };
    const table = try scan(arena.allocator(), &budget, data, &streams);
    try std.testing.expectEqual(std.mem.lastIndexOf(u8, data, "2 0 obj").?, table.entries.get(2).?.offset);
    try std.testing.expectEqual(1, table.trailer.get("Root").?.reference.num);
    try std.testing.expect(table.trailer.get("Encrypt") != null);
    try std.testing.expectEqualStrings("a", table.trailer.get("ID").?.array[0].string);
}
