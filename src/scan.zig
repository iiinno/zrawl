//! Searching and counting in whole pages. `std.mem.find` steps through the text
//! byte by byte; it took a third of the CPU time of a batch.

const std = @import("std");
const builtin = @import("builtin");
const names = @import("names.zig");

/// The portable build has SSE2 only, one for x86-64-v3 has AVX2.
pub const lanes = if (builtin.cpu.arch == .x86_64 and builtin.cpu.has(.x86, .avx2)) 32 else 16;
/// Most texts of a page are short: what is left after the wide blocks goes in one of 16 bytes where it can.
const widths = if (lanes == 16) [_]usize{16} else [_]usize{ lanes, 16 };
const Block = @Vector(lanes, u8);
const Mask = @Int(.unsigned, lanes);

/// Four blocks at a time, where nearly all of them have nothing to stop at.
const far = 4 * lanes;
const Far = @Vector(far, u8);

pub fn find(haystack: []const u8, needle: []const u8) ?usize {
    return findPos(haystack, 0, needle);
}

/// The same answer as `std.mem.findPos(u8, …)`.
pub fn findPos(haystack: []const u8, from: usize, needle: []const u8) ?usize {
    if (needle.len == 0) return if (from <= haystack.len) from else null;
    if (needle.len > haystack.len or from > haystack.len - needle.len) return null;
    if (needle.len == 1) return std.mem.findScalarPos(u8, haystack, from, needle[0]);

    // Two bytes that match at the right distance are rare enough to compare the rest.
    const last = needle.len - 1;
    const starts = haystack.len - last;
    const one, const other = if (starts - from >= 8 * lanes) rarest(needle) else .{ 0, last };
    var i = from;
    while (i + far <= starts) {
        const ones: Far = haystack[i + one ..][0..far].*;
        const others: Far = haystack[i + other ..][0..far].*;
        if (@reduce(.Or, (ones == @as(Far, @splat(needle[one]))) & (others == @as(Far, @splat(needle[other]))))) {
            for (0..far / lanes) |_| {
                if (findIn(lanes, haystack, needle, i, one, other)) |at| return at;
                i += lanes;
            }
        } else i += far;
    }
    inline for (widths) |width| while (i + width <= starts) : (i += width) {
        if (findIn(width, haystack, needle, i, one, other)) |at| return at;
    };
    while (i < starts) : (i += 1) {
        if (haystack[i] == needle[0] and std.mem.eql(u8, haystack[i + 1 ..][0..last], needle[1..])) return i;
    }
    return null;
}

/// Where the needle begins in the block at `i`.
inline fn findIn(comptime width: usize, haystack: []const u8, needle: []const u8, i: usize, one: usize, other: usize) ?usize {
    const ones: @Vector(width, u8) = haystack[i + one ..][0..width].*;
    const others: @Vector(width, u8) = haystack[i + other ..][0..width].*;
    const is_one = ones == @as(@Vector(width, u8), @splat(needle[one]));
    const is_other = others == @as(@Vector(width, u8), @splat(needle[other]));
    var hits: @Int(.unsigned, width) = @bitCast(is_one & is_other);
    while (hits != 0) : (hits &= hits - 1) {
        const at = i + @ctz(hits);
        if (std.mem.eql(u8, haystack[at..][0..needle.len], needle)) return at;
    }
    return null;
}

/// The same answer as `std.ascii.findIgnoreCasePos`.
pub fn findIgnoreCasePos(haystack: []const u8, from: usize, needle: []const u8) ?usize {
    if (needle.len < 2) return std.ascii.findIgnoreCasePos(haystack, from, needle);
    if (needle.len > haystack.len or from > haystack.len - needle.len) return null;
    const last = needle.len - 1;
    const starts = haystack.len - last;
    // One bit makes a letter small; other bytes that it changes fail the full comparison.
    const small: Block = @splat(0x20);
    const one, const other = rarest(needle);
    const one_byte: Block = @splat(needle[one] | 0x20);
    const other_byte: Block = @splat(needle[other] | 0x20);
    var i = from;
    while (i + lanes <= starts) : (i += lanes) {
        while (i + far <= starts) : (i += far) {
            const ones: Far = haystack[i + one ..][0..far].*;
            const others: Far = haystack[i + other ..][0..far].*;
            const wide_small: Far = @splat(0x20);
            if (@reduce(.Or, (ones | wide_small == @as(Far, @splat(needle[one] | 0x20))) & (others | wide_small == @as(Far, @splat(needle[other] | 0x20))))) break;
        }
        if (i + lanes > starts) break;
        const ones: Block = haystack[i + one ..][0..lanes].*;
        const others: Block = haystack[i + other ..][0..lanes].*;
        var hits: Mask = @as(Mask, @bitCast(ones | small == one_byte)) & @as(Mask, @bitCast(others | small == other_byte));
        while (hits != 0) : (hits &= hits - 1) {
            const at = i + @ctz(hits);
            if (std.ascii.eqlIgnoreCase(haystack[at..][0..needle.len], needle)) return at;
        }
    }
    while (i < starts) : (i += 1) if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return i;
    return null;
}

/// The first `byte` from `from` on. Quicker than the standard library when it is near.
pub fn findByte(text: []const u8, from: usize, byte: u8) ?usize {
    return if (findByteNoting(text, from, byte, byte)) |found| found.at else null;
}

pub const Found = struct { at: usize, is_noted: bool };

/// The same, and whether `noted` stands before it.
pub fn findByteNoting(text: []const u8, from: usize, byte: u8, noted: u8) ?Found {
    var i = from;
    var seen = false;
    inline for (widths) |width| while (i + width <= text.len) : (i += width) {
        const Wide = @Vector(width, u8);
        const block: Wide = text[i..][0..width].*;
        const hits: @Int(.unsigned, width) = @bitCast(block == @as(Wide, @splat(byte)));
        const notes: @Int(.unsigned, width) = if (byte == noted) 0 else @bitCast(block == @as(Wide, @splat(noted)));
        if (hits != 0) return .{ .at = i + @ctz(hits), .is_noted = seen or notes & (hits ^ (hits - 1)) != 0 };
        seen = seen or notes != 0;
    };
    while (i < text.len) : (i += 1) {
        if (text[i] == byte) return .{ .at = i, .is_noted = seen };
        seen = seen or text[i] == noted;
    }
    return null;
}

/// How often a byte is met in HTML, roughly. `<script` is found by its `<` and `c`, not by `<` and `t`.
const commonness = table: {
    var rank: [256]u8 = @splat(20);
    for ('a'..'z' + 1) |c| rank[c] = 60;
    for ('A'..'Z' + 1) |c| rank[c] = 25;
    for ('0'..'9' + 1) |c| rank[c] = 50;
    for ("etaisnrolcd", 0..) |c, i| rank[c] = 100 - i;
    for ("jqxzkvyw") |c| rank[c] = 30;
    for (" \"=-/<>") |c| rank[c] = 80;
    for (0x80..0x100) |c| rank[c] = 40;
    break :table rank;
};

/// The places of the two rarest bytes of a needle, in order.
fn rarest(needle: []const u8) [2]usize {
    var one: usize = 0;
    var other: usize = 1;
    if (commonness[needle[1]] < commonness[needle[0]]) std.mem.swap(usize, &one, &other);
    for (needle[2..@min(needle.len, 12)], 2..) |c, i| {
        if (commonness[c] < commonness[needle[one]]) {
            other = one;
            one = i;
        } else if (commonness[c] < commonness[needle[other]]) other = i;
    }
    return .{ one, other };
}

/// What the parser and the decoder want to know about the whole of a page, from one run over it.
pub const Marks = struct {
    /// UTF-8 without an escape byte.
    is_plain_utf8: bool = false,
    has_nul: bool = true,
    has_returns: bool = true,
    /// `$R` may be the start of a call that React streams with a page.
    has_dollar_r: bool = true,
};

/// The other marks are only right for plain UTF-8. The standard library checks byte by byte from the
/// first letter outside ASCII to the end of the text.
pub fn marksOf(text: []const u8) Marks {
    var marks: Marks = .{ .has_nul = false, .has_returns = false, .has_dollar_r = false };
    var i: usize = 0;
    while (true) {
        while (i + lanes <= text.len) : (i += lanes) {
            const block: Block = text[i..][0..lanes].*;
            const outside: Mask = @bitCast(block >= @as(Block, @splat(0x80)));
            if (outside == 0 and !@reduce(.Or, isNotable(lanes, block))) {
                // The rest of most pages is like this too.
                while (i + lanes + far <= text.len) : (i += far) {
                    const blocks: Far = text[i + lanes ..][0..far].*;
                    if (@reduce(.Or, isNotable(far, blocks) | (blocks >= @as(Far, @splat(0x80))))) break;
                }
                continue;
            }
            if (@reduce(.Or, isNotable(lanes, block))) {
                if (@reduce(.Or, block == @as(Block, @splat(0x1b)))) return .{};
                marks.has_nul = marks.has_nul or @reduce(.Min, block) == 0;
                marks.has_returns = marks.has_returns or @reduce(.Or, block == @as(Block, @splat('\r')));
                if (!marks.has_dollar_r) {
                    var dollars: Mask = @bitCast(block == @as(Block, @splat('$')));
                    while (dollars != 0) : (dollars &= dollars - 1) {
                        const next = i + @ctz(dollars) + 1;
                        if (next < text.len and text[next] == 'R') marks.has_dollar_r = true;
                    }
                }
            }
            if (outside == 0) continue;
            i += @ctz(outside);
            break;
        } else while (i < text.len and text[i] < 0x80) : (i += 1) switch (text[i]) {
            0x1b => return .{},
            0 => marks.has_nul = true,
            '\r' => marks.has_returns = true,
            '$' => if (i + 1 < text.len and text[i + 1] == 'R') {
                marks.has_dollar_r = true;
            },
            else => {},
        };
        // A run of letters outside ASCII.
        while (i < text.len and text[i] >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{};
            if (i + len > text.len) return .{};
            if (len == 3) {
                const second = text[i + 1];
                const low: u8 = if (text[i] == 0xE0) 0xA0 else 0x80;
                const top: u8 = if (text[i] == 0xED) 0x9F else 0xBF;
                if (second < low or second > top or text[i + 2] & 0xC0 != 0x80) return .{};
            } else if (!std.unicode.utf8ValidateSlice(text[i..][0..len])) return .{};
            i += len;
        }
        if (i == text.len) {
            marks.is_plain_utf8 = true;
            return marks;
        }
    }
}

/// Bytes that `marksOf` looks at one by one. Nearly every block has a line end, so that one is none of them.
inline fn isNotable(comptime width: usize, block: @Vector(width, u8)) @Vector(width, bool) {
    const Wide = @Vector(width, u8);
    return (block == @as(Wide, @splat('$'))) | (block == @as(Wide, @splat(0))) | (block == @as(Wide, @splat('\r'))) | (block == @as(Wide, @splat(0x1b)));
}

pub const Weight = struct {
    /// Bytes that begin a letter or sign other than white space.
    letters: usize = 0,
    /// The same with ideographs and kana counting double. An ideographic space counts nothing.
    weight: usize = 0,
};

pub fn weight(text: []const u8) usize {
    return weigh(text).weight;
}

pub fn weigh(text: []const u8) Weight {
    return weighIn(text, 0, text.len);
}

/// The same for the part of a longer text. What comes behind it may be loaded, which saves a branch.
pub fn weighIn(whole: []const u8, start: usize, end: usize) Weight {
    const text = whole[start..end];
    var sums: Sums = .{};
    var i: usize = 0;
    inline for (widths) |width| while (i + width <= text.len) : (i += width) sums.add(width, text[i..][0..width].*);
    // The zeros behind the rest count nothing.
    if (i < text.len) sums.add(16, @as([16]u8, @bitCast(if (whole.len - (start + i) >= 16)
        names.keyIn(whole[start + i ..][0..16].*, text.len - i)
    else
        names.keyOf(text[i..]))));
    if (sums.has_kana) {
        var at: usize = 0;
        while (findPos(text, at, "\u{3000}")) |space| : (at = space + 3) sums.weight -= 2;
    }
    return .{ .letters = sums.letters, .weight = sums.weight };
}

const Sums = struct {
    letters: usize = 0,
    weight: usize = 0,
    has_kana: bool = false,

    inline fn add(self: *Sums, comptime width: usize, block: @Vector(width, u8)) void {
        const Wide = @Vector(width, u8);
        const one: Wide = @splat(1);
        const none: Wide = @splat(0);
        const signed: @Vector(width, i8) = @bitCast(block);
        var begins = @select(u8, signed > @as(@Vector(width, i8), @splat(0x20)), one, none);
        if (@reduce(.Or, block >= @as(Wide, @splat(0x80)))) {
            // The bytes that go on with a letter are below 0xC0.
            begins += @select(u8, block >= @as(Wide, @splat(0xC0)), one, none);
            self.weight += @reduce(.Add, @select(u8, block >= @as(Wide, @splat(0xE3)), one, none));
            self.has_kana = self.has_kana or @reduce(.Or, block == @as(Wide, @splat(0xE3)));
        }
        const count = @reduce(.Add, begins);
        self.letters += count;
        self.weight += count;
    }
};

test "the same answers as the standard library" {
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var text: [90]u8 = undefined;
    for (0..20_000) |_| {
        const hay = text[0..r.uintAtMost(usize, text.len)];
        for (hay) |*c| c.* = 'a' + r.uintLessThan(u8, 3);
        var needle_buffer: [6]u8 = undefined;
        const needle = needle_buffer[0..r.uintAtMost(usize, needle_buffer.len)];
        for (needle) |*c| c.* = 'a' + r.uintLessThan(u8, 3);
        const from = r.uintAtMost(usize, hay.len);
        try std.testing.expectEqual(std.mem.findPos(u8, hay, from, needle), findPos(hay, from, needle));
        for (hay) |*c| if (r.boolean()) {
            c.* ^= 0x20;
        };
        if (needle.len > 0) try std.testing.expectEqual(std.ascii.findIgnoreCasePos(hay, from, needle), findIgnoreCasePos(hay, from, needle));
    }
}

test "UTF-8 without an escape byte, as the standard library sees it" {
    var random: std.Random.DefaultPrng = .init(2);
    const r = random.random();
    const pieces = [_][]const u8{ "a", "plain words here ", "é", "日本", "😀", "\xE0\x80\x80", "\xED\xA0\x80", "\xF4\x90\x80\x80", "\x80", "\xE3\x81", "\xC0\x80", "\x1b", "\x00", "\r", "$", "R" };
    var buffer: [200]u8 = undefined;
    for (0..20_000) |_| {
        var text: std.ArrayList(u8) = .initBuffer(&buffer);
        for (0..r.uintAtMost(usize, 10)) |_| {
            const usual = r.uintLessThan(u8, 12) != 0;
            text.appendSliceAssumeCapacity(pieces[if (usual) r.uintLessThan(usize, 5) else r.uintLessThan(usize, pieces.len)]);
        }
        const marks = marksOf(text.items);
        try std.testing.expectEqual(std.unicode.utf8ValidateSlice(text.items) and std.mem.findScalar(u8, text.items, 0x1b) == null, marks.is_plain_utf8);
        if (!marks.is_plain_utf8) continue;
        try std.testing.expectEqual(std.mem.findScalar(u8, text.items, 0) != null, marks.has_nul);
        try std.testing.expectEqual(std.mem.findScalar(u8, text.items, '\r') != null, marks.has_returns);
        try std.testing.expectEqual(std.mem.find(u8, text.items, "$R") != null, marks.has_dollar_r);
    }
}

test "letters and their weight" {
    const text = "ab c\n日本 のé\u{3000}, and a longer tail 漢\u{3000}字";
    for (0..text.len + 1) |end| {
        var plain: usize = 0;
        var doubled: usize = 0;
        for (text[0..end], 0..) |c, i| {
            if (c <= 0x20 or c >= 0x80 and c < 0xC0) continue;
            plain += 1;
            doubled += if (c < 0xE3) 1 else if (std.mem.startsWith(u8, text[i..end], "\u{3000}")) 0 else 2;
        }
        try std.testing.expectEqual(Weight{ .letters = plain, .weight = doubled }, weigh(text[0..end]));
    }
}

test "the first byte, and what stands before it" {
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    var text: [70]u8 = undefined;
    for (0..20_000) |_| {
        const hay = text[0..r.uintAtMost(usize, text.len)];
        for (hay) |*c| c.* = if (r.uintLessThan(u8, 12) == 0) 'a' + r.uintLessThan(u8, 2) else 'x';
        const from = r.uintAtMost(usize, hay.len);
        const at = std.mem.findScalarPos(u8, hay, from, 'a');
        try std.testing.expectEqual(at, findByte(hay, from, 'a'));
        const found = findByteNoting(hay, from, 'a', 'b');
        try std.testing.expectEqual(at == null, found == null);
        if (at) |end| try std.testing.expectEqual(Found{ .at = end, .is_noted = std.mem.findScalar(u8, hay[from..end], 'b') != null }, found.?);
    }
}
