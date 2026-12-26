//! Derived from zpdf (https://github.com/Lulzx/zpdf, commit 7ea3458), CC0-1.0.
//!
//! Stream filters. Every byte they produce, and every byte of the file that is
//! parsed, is charged to one `Budget` for the whole document, so neither one
//! bomb nor many small pieces of work can run away.
//! Image filters are refused: an image is never text.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Dict = @import("parser.zig").Object.Dict;

pub const Error = error{ OutOfMemory, TooLarge, BadStream };

/// A stream may always grow to this size, whatever its ratio.
const free_stream_bytes = 16 * 1024 * 1024;
/// Above `free_stream_bytes`, text and fonts never compress this well.
const max_ratio = 200;

pub const Budget = struct {
    remaining: usize,

    pub fn charge(self: *Budget, bytes: usize) error{TooLarge}!void {
        if (bytes > self.remaining) return error.TooLarge;
        self.remaining -= bytes;
    }

    fn streamLimit(self: Budget, input_len: usize) usize {
        return @min(self.remaining, @max(free_stream_bytes, input_len *| max_ratio));
    }
};

pub const Filter = struct {
    name: []const u8,
    params: ?Dict = null,
};

/// Result is owned by the caller, also when there is no filter.
pub fn decode(allocator: Allocator, budget: *Budget, data: []const u8, filters: []const Filter) Error![]u8 {
    if (filters.len == 0) {
        try budget.charge(data.len);
        return allocator.dupe(u8, data);
    }
    var current = data;
    var owned: ?[]u8 = null;
    errdefer if (owned) |o| allocator.free(o);
    for (filters) |filter| {
        const next = try apply(allocator, budget.streamLimit(current.len), current, filter);
        if (owned) |o| allocator.free(o);
        owned = next;
        current = next;
        try budget.charge(next.len);
    }
    return owned.?;
}

const Kind = enum { flate, lzw, ascii85, ascii_hex, run_length };

const kinds = std.StaticStringMap(Kind).initComptime(.{
    .{ "FlateDecode", .flate },          .{ "Fl", .flate },
    .{ "LZWDecode", .lzw },              .{ "LZW", .lzw },
    .{ "ASCII85Decode", .ascii85 },      .{ "A85", .ascii85 },
    .{ "ASCIIHexDecode", .ascii_hex },   .{ "AHx", .ascii_hex },
    .{ "RunLengthDecode", .run_length }, .{ "RL", .run_length },
});

fn apply(allocator: Allocator, limit: usize, data: []const u8, filter: Filter) Error![]u8 {
    const kind = kinds.get(filter.name) orelse return error.BadStream;
    var out: Output = .{ .allocator = allocator, .limit = limit };
    errdefer out.list.deinit(allocator);
    switch (kind) {
        .flate => try flate(&out, data),
        .lzw => try lzw(&out, data, if (filter.params) |p| p.getInt("EarlyChange") orelse 1 else 1),
        .ascii85 => try ascii85(&out, data),
        .ascii_hex => try asciiHex(&out, data),
        .run_length => try runLength(&out, data),
    }
    if (kind == .flate or kind == .lzw) if (filter.params) |params| {
        const len = try unpredict(out.list.items, params);
        out.list.shrinkRetainingCapacity(len);
    };
    return out.list.toOwnedSlice(allocator);
}

const Output = struct {
    allocator: Allocator,
    limit: usize,
    list: std.ArrayList(u8) = .empty,

    fn reserve(self: *Output, len: usize) Error!void {
        if (len > self.limit - self.list.items.len) return error.TooLarge;
        try self.list.ensureUnusedCapacity(self.allocator, len);
    }

    fn write(self: *Output, bytes: []const u8) Error!void {
        try self.reserve(bytes.len);
        self.list.appendSliceAssumeCapacity(bytes);
    }
};

fn flate(out: *Output, data: []const u8) Error!void {
    if (data.len < 2 or data[0] & 0x0f != 8) return error.BadStream;
    // Read as raw deflate: writers that get the trailing checksum wrong are
    // common, and every reader accepts them.
    var input: std.Io.Reader = .fixed(data[2..]);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&input, .raw, &window);
    var chunk: [16 * 1024]u8 = undefined;
    while (true) {
        const n = inflate.reader.readSliceShort(&chunk) catch return error.BadStream;
        try out.write(chunk[0..n]);
        if (n < chunk.len) return;
    }
}

fn lzw(out: *Output, data: []const u8, early_change: i64) Error!void {
    const clear = 256;
    const end = 257;
    const first_free = 258;
    // Entry `code` is a run already in the output, so no string is stored.
    var starts: [4096]usize = undefined;
    var lens: [4096]usize = undefined;
    const early: usize = if (early_change == 0) 0 else 1;

    var size: usize = first_free;
    var width: u5 = 9;
    var prev: ?struct { start: usize, len: usize } = null;
    var bits: u32 = 0;
    var bit_count: u5 = 0;

    for (data) |byte| {
        bits = (bits << 8) | byte;
        bit_count += 8;
        if (bit_count < width) continue;
        bit_count -= width;
        const code: usize = (bits >> bit_count) & ((@as(u32, 1) << width) - 1);
        bits &= (@as(u32, 1) << bit_count) - 1;

        if (code == end) return;
        if (code == clear) {
            size = first_free;
            width = 9;
            prev = null;
            continue;
        }

        const start = out.list.items.len;
        if (code < 256) {
            try out.write(&.{@intCast(code)});
        } else {
            const run_start, const run_len = if (code < size)
                .{ starts[code], lens[code] }
            else if (code == size and prev != null)
                .{ prev.?.start, prev.?.len + 1 }
            else
                return error.BadStream;
            try out.reserve(run_len);
            // Byte by byte: the run may reach into what is being written.
            for (0..run_len) |i| out.list.appendAssumeCapacity(out.list.items[run_start + i]);
        }
        if (prev) |p| if (size < starts.len) {
            starts[size] = p.start;
            lens[size] = p.len + 1;
            size += 1;
        };
        prev = .{ .start = start, .len = out.list.items.len - start };
        if (width < 12 and size + early >= @as(usize, 1) << width) width += 1;
    }
}

fn ascii85(out: *Output, data: []const u8) Error!void {
    var tuple: u32 = 0;
    var count: usize = 0;
    for (data) |c| switch (c) {
        '~' => break,
        'z' => if (count == 0) try out.write(&.{ 0, 0, 0, 0 }) else return error.BadStream,
        '!'...'u' => {
            tuple = tuple *% 85 +% (c - '!');
            count += 1;
            if (count < 5) continue;
            try out.write(&std.mem.toBytes(std.mem.nativeToBig(u32, tuple)));
            tuple = 0;
            count = 0;
        },
        else => {},
    };
    if (count < 2) return;
    for (count..5) |_| tuple = tuple *% 85 +% 84;
    try out.write(std.mem.toBytes(std.mem.nativeToBig(u32, tuple))[0 .. count - 1]);
}

fn asciiHex(out: *Output, data: []const u8) Error!void {
    var high: ?u8 = null;
    for (data) |c| {
        if (c == '>') break;
        const nibble = std.fmt.charToDigit(c, 16) catch continue;
        if (high) |h| {
            try out.write(&.{h << 4 | nibble});
            high = null;
        } else high = nibble;
    }
    if (high) |h| try out.write(&.{h << 4});
}

fn runLength(out: *Output, data: []const u8) Error!void {
    var i: usize = 0;
    while (i < data.len and data[i] != 128) {
        const n: usize = data[i];
        i += 1;
        if (n < 128) {
            if (n + 1 > data.len - i) return error.BadStream;
            try out.write(data[i..][0 .. n + 1]);
            i += n + 1;
        } else {
            if (i >= data.len) return error.BadStream;
            try out.reserve(257 - n);
            out.list.appendNTimesAssumeCapacity(data[i], 257 - n);
            i += 1;
        }
    }
}

/// Undoes /Predictor in place and returns the new length.
fn unpredict(data: []u8, params: Dict) Error!usize {
    const predictor = params.getInt("Predictor") orelse 1;
    if (predictor == 1) return data.len;
    const colors = try dimension(params, "Colors", 1);
    const bits = try dimension(params, "BitsPerComponent", 8);
    const columns = try dimension(params, "Columns", 1);
    const pixel_bytes = @max(1, (colors * bits + 7) / 8);
    const row_bytes = (columns * colors * bits + 7) / 8;

    if (predictor == 2) {
        if (bits != 8) return error.BadStream;
        var rows = std.mem.window(u8, data, row_bytes, row_bytes);
        while (rows.next()) |row| {
            const start = row.ptr - data.ptr;
            for (start + pixel_bytes..start + @max(row.len, pixel_bytes)) |i| data[i] +%= data[i - pixel_bytes];
        }
        return data.len;
    }
    if (predictor < 10 or predictor > 15) return error.BadStream;

    const rows = data.len / (row_bytes + 1);
    for (0..rows) |row| {
        // The filter bytes drop out, so each row moves left over what was read.
        const src = row * (row_bytes + 1);
        const dst = row * row_bytes;
        const filter = data[src];
        for (0..row_bytes) |i| {
            const left: u8 = if (i >= pixel_bytes) data[dst + i - pixel_bytes] else 0;
            const up: u8 = if (row > 0) data[dst + i - row_bytes] else 0;
            const corner: u8 = if (row > 0 and i >= pixel_bytes) data[dst + i - row_bytes - pixel_bytes] else 0;
            data[dst + i] = data[src + 1 + i] +% switch (filter) {
                0 => 0,
                1 => left,
                2 => up,
                3 => @as(u8, @intCast((@as(u16, left) + up) / 2)),
                4 => paeth(left, up, corner),
                else => return error.BadStream,
            };
        }
    }
    return rows * row_bytes;
}

fn dimension(params: Dict, key: []const u8, default: usize) Error!usize {
    const value = params.getInt(key) orelse return default;
    if (value < 1 or value > 1 << 20) return error.BadStream;
    return @intCast(value);
}

fn paeth(left: u8, up: u8, corner: u8) u8 {
    const p = @as(i16, left) + up - corner;
    const to_left = @abs(p - left);
    const to_up = @abs(p - up);
    const to_corner = @abs(p - corner);
    if (to_left <= to_up and to_left <= to_corner) return left;
    return if (to_up <= to_corner) up else corner;
}

fn expectDecoded(expected: []const u8, name: []const u8, params: ?Dict, data: []const u8) !void {
    var budget: Budget = .{ .remaining = 1 << 20 };
    const out = try decode(std.testing.allocator, &budget, data, &.{.{ .name = name, .params = params }});
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualSlices(u8, expected, out);
    try std.testing.expectEqual((1 << 20) - out.len, budget.remaining);
}

test "text filters" {
    try expectDecoded("Hello", "ASCIIHexDecode", null, "48 65 6C\n6c 6F>");
    try expectDecoded("Hello World", "A85", null, "87cURD]i,\"Ebo7~>");
    try expectDecoded("abcaaaa", "RL", null, &.{ 2, 'a', 'b', 'c', 253, 'a', 128 });
    // Example of ISO 32000-1, 7.4.4.2.
    try expectDecoded(
        &.{ 45, 45, 45, 45, 45, 65, 45, 45, 45, 66 },
        "LZWDecode",
        null,
        &.{ 0x80, 0x0B, 0x60, 0x50, 0x22, 0x0C, 0x0C, 0x85, 0x01 },
    );
}

test "PNG and TIFF predictors" {
    const Entry = Dict.Entry;
    var png = [_]Entry{
        .{ .key = "Predictor", .value = .{ .integer = 12 } },
        .{ .key = "Columns", .value = .{ .integer = 3 } },
    };
    var rows = [_]u8{ 0, 1, 2, 3, 2, 1, 1, 1, 1, 5, 1, 1, 4, 1, 1, 1 };
    const len = try unpredict(&rows, .{ .entries = &png });
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3, 2, 3, 4, 5, 6, 7, 6, 7, 8 }, rows[0..len]);

    var tiff = [_]Entry{
        .{ .key = "Predictor", .value = .{ .integer = 2 } },
        .{ .key = "Columns", .value = .{ .integer = 2 } },
    };
    var pairs = [_]u8{ 1, 1, 5, 1 };
    try std.testing.expectEqual(4, try unpredict(&pairs, .{ .entries = &tiff }));
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 5, 6 }, &pairs);

    png[1].value = .{ .integer = -1 };
    try std.testing.expectError(error.BadStream, unpredict(&rows, .{ .entries = &png }));
}

test "image and unknown filters are refused" {
    var budget: Budget = .{ .remaining = 100 };
    for ([_][]const u8{ "DCTDecode", "JBIG2Decode", "Crypt" }) |name|
        try std.testing.expectError(error.BadStream, decode(std.testing.allocator, &budget, "x", &.{.{ .name = name }}));
}
