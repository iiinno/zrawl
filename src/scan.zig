//! Searching and counting in whole pages. `std.mem.find` steps through the text
//! byte by byte; it took a third of the CPU time of a batch.

const std = @import("std");

const lanes = 16; // The portable build has SSE2 only.
const Block = @Vector(lanes, u8);
const Mask = @Int(.unsigned, lanes);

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
    const one_byte: Block = @splat(needle[one]);
    const other_byte: Block = @splat(needle[other]);
    var i = from;
    while (i + lanes <= starts) : (i += lanes) {
        const ones: Block = haystack[i + one ..][0..lanes].*;
        const others: Block = haystack[i + other ..][0..lanes].*;
        var hits: Mask = @as(Mask, @bitCast(ones == one_byte)) & @as(Mask, @bitCast(others == other_byte));
        while (hits != 0) : (hits &= hits - 1) {
            const at = i + @ctz(hits);
            if (std.mem.eql(u8, haystack[at..][0..needle.len], needle)) return at;
        }
    }
    while (i < starts) : (i += 1) {
        if (haystack[i] == needle[0] and std.mem.eql(u8, haystack[i + 1 ..][0..last], needle[1..])) return i;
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
    while (i + lanes <= text.len) : (i += lanes) {
        const block: Block = text[i..][0..lanes].*;
        const hits: Mask = @bitCast(block == @as(Block, @splat(byte)));
        const notes: Mask = if (byte == noted) 0 else @bitCast(block == @as(Block, @splat(noted)));
        if (hits != 0) return .{ .at = i + @ctz(hits), .is_noted = seen or notes & (hits ^ (hits - 1)) != 0 };
        seen = seen or notes != 0;
    }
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
    for (needle[2..], 2..) |c, i| {
        if (commonness[c] < commonness[needle[one]]) {
            other = one;
            one = i;
        } else if (commonness[c] < commonness[needle[other]]) other = i;
    }
    return .{ one, other };
}

/// Whether the text is UTF-8 and has no escape byte. The standard library checks
/// byte by byte from the first letter outside ASCII to the end of the text.
pub fn isPlainUtf8(text: []const u8) bool {
    const high: Block = @splat(0x80);
    const escape: Block = @splat(0x1b);
    var i: usize = 0;
    while (true) {
        while (i + lanes <= text.len) : (i += lanes) {
            const block: Block = text[i..][0..lanes].*;
            if (@reduce(.Or, block == escape)) return false;
            const outside: Mask = @bitCast(block >= high);
            if (outside == 0) continue;
            i += @ctz(outside);
            break;
        } else while (i < text.len and text[i] < 0x80) : (i += 1) if (text[i] == 0x1b) return false;
        // A run of letters outside ASCII.
        while (i < text.len and text[i] >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return false;
            if (i + len > text.len) return false;
            if (len == 3) {
                const second = text[i + 1];
                const low: u8 = if (text[i] == 0xE0) 0xA0 else 0x80;
                const top: u8 = if (text[i] == 0xED) 0x9F else 0xBF;
                if (second < low or second > top or text[i + 2] & 0xC0 != 0x80) return false;
            } else if (!std.unicode.utf8ValidateSlice(text[i..][0..len])) return false;
            i += len;
        }
        if (i == text.len) return true;
    }
}

/// Bytes that begin a letter or sign other than white space.
pub fn letters(text: []const u8) usize {
    return weigh(text, false);
}

/// The same with ideographs and kana counting double. An ideographic space counts nothing.
pub fn weight(text: []const u8) usize {
    return weigh(text, true);
}

fn weigh(text: []const u8, comptime doubled: bool) usize {
    var sum: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (i += lanes) {
        const left = text.len - i;
        var block: Block = undefined;
        if (left >= lanes) block = text[i..][0..lanes].* else {
            // White space counts nothing.
            var rest: [lanes]u8 = @splat(' ');
            for (text[i..], rest[0..left]) |c, *r| r.* = c;
            block = rest;
        }
        const signed: @Vector(lanes, i8) = @bitCast(block);
        const spaces: @Vector(lanes, i8) = @splat(0x20);
        const zero: @Vector(lanes, i8) = @splat(0);
        const leads: @Vector(lanes, i8) = @splat(@bitCast(@as(u8, 0xC0)));
        const ascii: Mask = @bitCast(signed > spaces);
        const high: Mask = @bitCast(signed < zero);
        sum += @popCount(ascii);
        if (high == 0) continue;
        sum += @popCount(high & @as(Mask, @bitCast(signed >= leads)));
        if (!doubled) continue;
        const wide: Block = @splat(0xE3);
        sum += @popCount(@as(Mask, @bitCast(block >= wide)));
        var kana: Mask = @bitCast(block == wide);
        while (kana != 0) : (kana &= kana - 1) {
            if (std.mem.startsWith(u8, text[i + @ctz(kana) ..], "\u{3000}")) sum -= 2;
        }
    }
    return sum;
}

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
    const pieces = [_][]const u8{ "a", "plain words here ", "é", "日本", "😀", "\xE0\x80\x80", "\xED\xA0\x80", "\xF4\x90\x80\x80", "\x80", "\xE3\x81", "\xC0\x80", "\x1b" };
    var buffer: [200]u8 = undefined;
    for (0..20_000) |_| {
        var text: std.ArrayList(u8) = .initBuffer(&buffer);
        for (0..r.uintAtMost(usize, 10)) |_| {
            const usual = r.uintLessThan(u8, 12) != 0;
            text.appendSliceAssumeCapacity(pieces[if (usual) r.uintLessThan(usize, 5) else r.uintLessThan(usize, pieces.len)]);
        }
        const plain = std.unicode.utf8ValidateSlice(text.items) and std.mem.findScalar(u8, text.items, 0x1b) == null;
        try std.testing.expectEqual(plain, isPlainUtf8(text.items));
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
        try std.testing.expectEqual(plain, letters(text[0..end]));
        try std.testing.expectEqual(doubled, weight(text[0..end]));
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
