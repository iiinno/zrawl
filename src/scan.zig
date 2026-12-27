//! Substring search over whole pages. `std.mem.find` steps through the text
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
    const first_byte: Block = @splat(needle[0]);
    const last_byte: Block = @splat(needle[last]);
    var i = from;
    while (i + lanes <= starts) : (i += lanes) {
        const heads: Block = haystack[i..][0..lanes].*;
        const tails: Block = haystack[i + last ..][0..lanes].*;
        var hits: Mask = @as(Mask, @bitCast(heads == first_byte)) & @as(Mask, @bitCast(tails == last_byte));
        while (hits != 0) : (hits &= hits - 1) {
            const at = i + @ctz(hits);
            if (std.mem.eql(u8, haystack[at + 1 ..][0 .. last - 1], needle[1..last])) return at;
        }
    }
    while (i < starts) : (i += 1) {
        if (haystack[i] == needle[0] and std.mem.eql(u8, haystack[i + 1 ..][0..last], needle[1..])) return i;
    }
    return null;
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
    }
}
