//! Tables from short names to values. `std.StaticStringMap` compares a name with every key of its
//! length; the parser asks for two or three names per tag.

const std = @import("std");

/// The bytes of a name as one number. With its length it tells names of up to 16 bytes apart.
fn keyOf(name: []const u8) u128 {
    const half = std.mem.bytesToValue;
    if (name.len >= 8) {
        const low: u128 = half(u64, name[0..8]);
        return low | @as(u128, half(u64, name[name.len - 8 ..][0..8])) << 64;
    }
    if (name.len >= 4) {
        const low: u128 = half(u32, name[0..4]);
        return low | @as(u128, half(u32, name[name.len - 4 ..][0..4])) << 32;
    }
    var key: u128 = 0;
    for (name) |c| key = key << 8 | c;
    return key;
}

/// `entries` are pairs of a name of up to 16 bytes and a `Value`.
pub fn Table(comptime Value: type, comptime entries: anytype) type {
    const bits = std.math.log2_int_ceil(usize, entries.len) + 2;
    return struct {
        const Entry = struct { key: u128, len: u8, value: Value };
        const list: [entries.len]Entry = build: {
            @setEvalBranchQuota(1_000_000);
            var out: [entries.len]Entry = undefined;
            for (&out, entries) |*to, entry| {
                std.debug.assert(entry[0].len <= 16);
                to.* = .{ .key = keyOf(entry[0]), .len = entry[0].len, .value = entry[1] };
            }
            break :build out;
        };
        /// Places in `list` from 1 on, apart from it so that the few names of most tags stay close together.
        const places: [1 << bits]u8 = build: {
            @setEvalBranchQuota(1_000_000);
            var table: [1 << bits]u8 = @splat(0);
            for (list, 1..) |entry, place| {
                var at = slotOf(entry.key, entry.len);
                while (table[at] != 0) at = (at + 1) % table.len;
                table[at] = place;
            }
            break :build table;
        };

        fn slotOf(key: u128, len: usize) usize {
            const folded: u64 = @as(u64, @truncate(key)) ^ std.math.rotl(u64, @as(u64, @truncate(key >> 64)), 23) ^ len;
            return @intCast(folded *% 0x9E37_79B9_7F4A_7C15 >> (64 - bits));
        }

        pub fn get(name: []const u8) ?Value {
            if (name.len == 0 or name.len > 16) return null;
            const key = keyOf(name);
            var at = slotOf(key, name.len);
            while (places[at] != 0) : (at = (at + 1) % places.len) {
                const entry = &list[places[at] - 1];
                if (entry.key == key and entry.len == name.len) return entry.value;
            }
            return null;
        }
    };
}

test "a name is found, one that only looks like it is not" {
    const table = Table(u8, .{ .{ "a", 1 }, .{ "div", 2 }, .{ "span", 3 }, .{ "blockquote", 4 }, .{ "selectedcontent", 5 }, .{ "aaaaaaaaa", 6 } });
    const expect = std.testing.expectEqual;
    for ([_][]const u8{ "a", "div", "span", "blockquote", "selectedcontent", "aaaaaaaaa" }, 1..) |name, value| try expect(value, table.get(name).?);
    for ([_][]const u8{ "", "b", "aa", "dix", "spam", "blockquotes", "aaaaaaaa", "aaaaaaaaaa", "a-name-that-is-longer" }) |name| try expect(null, table.get(name));
}
