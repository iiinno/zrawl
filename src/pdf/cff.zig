//! Derived from zpdf (https://github.com/Lulzx/zpdf, commit 7ea3458), CC0-1.0.
//!
//! Reads what is needed to turn a glyph index or a built-in character code into
//! a glyph name. Glyph outlines are not read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const agl = @import("agl.zig");

pub const CffError = error{
    InvalidHeader,
    TruncatedData,
    InvalidIndex,
    UnsupportedFeature,
    TooManyOperands,
    InvalidOperand,
};

pub const CffParser = struct {
    data: []const u8,
    allocator: Allocator,

    // Indices
    name_index: Index = .empty,
    top_dict_index: Index = .empty,
    string_index: Index = .empty,
    global_subr_index: Index = .empty,

    // Top DICT data
    charstrings_offset: usize = 0,
    charset_offset: usize = 0,
    encoding_offset: usize = 0,
    /// CID-keyed: the charset holds CIDs, not string IDs, so glyphs have no names.
    cid_keyed: bool = false,

    // Parsed tables
    charsets: []u16 = &[_]u16{}, // Map GID -> SID/CID. 0 means .notdef
    charstrings_index: Index = .empty,

    // Standard strings (SIDs 0-390)
    const std_strings = @import("cff_std_strings.zig").std_strings;

    pub fn init(allocator: Allocator, data: []const u8) !CffParser {
        var parser = CffParser{
            .data = data,
            .allocator = allocator,
        };
        try parser.parse();
        return parser;
    }

    pub fn deinit(self: *CffParser) void {
        self.allocator.free(self.charsets);
    }

    fn parse(self: *CffParser) !void {
        var cursor = Cursor{ .data = self.data };

        // 1. Header
        // Card8 major, Card8 minor, Card8 hdrSize, OffSize offSize
        if (cursor.remaining() < 4) return CffError.TruncatedData;
        const major = cursor.readCard8();
        const minor = cursor.readCard8();
        _ = minor;
        const hdr_size = cursor.readCard8();
        const off_size = cursor.readCard8();
        _ = off_size;

        if (major != 1) return CffError.UnsupportedFeature; // Only CFF 1.0 supported

        // Move to end of header (hdr_size might be larger than 4)
        cursor.pos = hdr_size;

        // 2. Name INDEX
        self.name_index = try Index.parse(&cursor);

        // 3. Top DICT INDEX
        self.top_dict_index = try Index.parse(&cursor);

        // 4. String INDEX
        self.string_index = try Index.parse(&cursor);

        // 5. Global Subr INDEX
        self.global_subr_index = try Index.parse(&cursor);

        // 6. Parse Top DICT (we only support the first font in the Set)
        if (self.top_dict_index.count > 0) {
            const top_dict_data = self.top_dict_index.getData(self.data, 0);
            try self.parseTopDict(top_dict_data);
        }

        // 7. Parse Charstrings INDEX
        if (self.charstrings_offset > 0) {
            var cs_cursor = Cursor{ .data = self.data, .pos = self.charstrings_offset };
            self.charstrings_index = try Index.parse(&cs_cursor);
        }

        // 8. Parse Charset
        if (self.charstrings_index.count > 0) {
            try self.parseCharset();
        }
    }

    fn parseTopDict(self: *CffParser, data: []const u8) !void {
        var p = DictParser{ .data = data };
        while (try p.next()) |op| {
            switch (op.operator) {
                15 => self.charset_offset = try offsetOperand(op.operands),
                16 => self.encoding_offset = try offsetOperand(op.operands),
                17 => self.charstrings_offset = try offsetOperand(op.operands),
                0x0C1E => self.cid_keyed = true, // ROS
                // We ignore other operators for now
                else => {},
            }
        }
    }

    fn offsetOperand(operands: []const i32) CffError!usize {
        if (operands.len == 0) return CffError.InvalidOperand;
        return std.math.cast(usize, operands[0]) orelse CffError.InvalidOperand;
    }

    fn parseCharset(self: *CffParser) !void {
        // Pre-ISO standard CFF charsets
        if (self.charset_offset == 0) { // ISOAdobe: identity mapping GID -> SID for GIDs 0-228
            const n = @min(self.charstrings_index.count, 229);
            self.charsets = try self.allocator.alloc(u16, n);
            for (0..n) |i| self.charsets[i] = @intCast(i);
            return;
        } else if (self.charset_offset == 1) { // Expert
            return;
        } else if (self.charset_offset == 2) { // ExpertSubset
            return;
        }

        var cursor = Cursor{ .data = self.data, .pos = self.charset_offset };
        const format = cursor.readCard8();
        const num_glyphs = self.charstrings_index.count;

        self.charsets = try self.allocator.alloc(u16, num_glyphs);
        @memset(self.charsets, 0); // .notdef

        var gid: usize = 1;

        switch (format) {
            0 => { // Format 0
                while (gid < num_glyphs and cursor.remaining() >= 2) {
                    const sid = cursor.readCard16();
                    self.charsets[gid] = sid;
                    gid += 1;
                }
            },
            1 => { // Format 1
                while (gid < num_glyphs and cursor.remaining() >= 3) {
                    const first_sid = cursor.readCard16();
                    const n_left = cursor.readCard8();
                    for (0..@as(usize, n_left) + 1) |i| {
                        if (gid + i < num_glyphs) {
                            self.charsets[gid + i] = first_sid +% @as(u16, @truncate(i));
                        }
                    }
                    gid += @as(usize, n_left) + 1;
                }
            },
            2 => { // Format 2
                while (gid < num_glyphs and cursor.remaining() >= 4) {
                    const first_sid = cursor.readCard16();
                    const n_left = cursor.readCard16();
                    for (0..@as(usize, n_left) + 1) |i| {
                        if (gid + i < num_glyphs) {
                            self.charsets[gid + i] = first_sid +% @as(u16, @truncate(i));
                        }
                    }
                    gid += @as(usize, n_left) + 1;
                }
            },
            else => return CffError.UnsupportedFeature,
        }
    }

    pub fn getGlyphName(self: *const CffParser, gid: u16) ?[]const u8 {
        if (self.cid_keyed or gid >= self.charsets.len) return null;
        const sid = self.charsets[gid];
        return self.getString(sid);
    }

    /// Fills `names` with the glyph names of the font's own encoding. False when
    /// the font uses a predefined encoding.
    pub fn builtinEncoding(self: *const CffParser, names: *[256]?[]const u8) bool {
        if (self.encoding_offset <= 1) return false;
        var cursor = Cursor{ .data = self.data, .pos = self.encoding_offset };
        const format = cursor.readCard8() & 0x7f;
        const count = cursor.readCard8();
        var gid: u16 = 1;
        for (0..count) |_| {
            const code = cursor.readCard8();
            const extra: usize = if (format == 1) cursor.readCard8() else 0;
            for (code..@min(code + extra + 1, 256)) |c| {
                names[c] = self.getGlyphName(gid);
                gid +|= 1;
            }
        }
        return format <= 1;
    }

    pub fn getString(self: *const CffParser, sid: u16) ?[]const u8 {
        if (sid < std_strings.len) {
            return std_strings[sid];
        }
        const index = sid - std_strings.len;
        if (index < self.string_index.count) {
            return self.string_index.getData(self.data, index);
        }
        return null;
    }
};

const Cursor = struct {
    data: []const u8,
    pos: usize = 0,

    fn remaining(self: *Cursor) usize {
        if (self.pos >= self.data.len) return 0;
        return self.data.len - self.pos;
    }

    fn readCard8(self: *Cursor) u8 {
        if (self.pos >= self.data.len) return 0;
        const v = self.data[self.pos];
        self.pos += 1;
        return v;
    }

    fn readCard16(self: *Cursor) u16 {
        if (self.pos + 1 >= self.data.len) return 0;
        const v = std.mem.readInt(u16, self.data[self.pos..][0..2], .big);
        self.pos += 2;
        return v;
    }

    fn readOffSize(self: *Cursor, size: usize) usize {
        var v: usize = 0;
        var i: usize = 0;
        while (i < size) : (i += 1) {
            v = (v << 8) | self.readCard8();
        }
        return v;
    }
};

const Index = struct {
    count: usize,
    off_size: usize,
    offsets_offset: usize,
    data_offset: usize,

    const empty: Index = .{ .count = 0, .off_size = 0, .offsets_offset = 0, .data_offset = 0 };

    fn parse(cursor: *Cursor) !Index {
        if (cursor.remaining() < 2) return CffError.TruncatedData;
        const count: usize = cursor.readCard16();
        if (count == 0) return .empty;

        if (cursor.remaining() < 1) return CffError.TruncatedData;
        const off_size: usize = cursor.readCard8();
        if (off_size == 0 or off_size > 4) return CffError.InvalidIndex;

        const offsets_offset = cursor.pos;
        // Skip offsets array: (count + 1) * off_size
        const offsets_len = (count + 1) * off_size;
        if (cursor.remaining() < offsets_len) return CffError.TruncatedData;

        // Read last offset to skip data
        // We need to peek at the last offset to know data size
        var temp_cursor = Cursor{ .data = cursor.data, .pos = offsets_offset + (count * off_size) };
        const data_size = temp_cursor.readOffSize(off_size) -| 1; // Offsets are 1-based usually relative to data start

        cursor.pos += offsets_len;
        const data_offset = cursor.pos;

        // Skip data
        // Note: The offsets in the index are relative to the byte preceding the data array
        // (i.e., the first offset is always 1). So total data length is last_offset - 1.
        cursor.pos += data_size;

        return Index{
            .count = count,
            .off_size = off_size,
            .offsets_offset = offsets_offset,
            .data_offset = data_offset,
        };
    }

    fn getData(self: Index, full_data: []const u8, index: usize) []const u8 {
        if (index >= self.count) return &[_]u8{};

        // Read offset[index]
        var cursor = Cursor{ .data = full_data, .pos = self.offsets_offset + (index * self.off_size) };
        const start = cursor.readOffSize(self.off_size);
        const end = cursor.readOffSize(self.off_size);

        // Offsets are relative to byte preceding data array. So offset 1 means start of data.
        // real_start = data_offset + start - 1
        if (start == 0 or end == 0) return &[_]u8{};
        const real_start = self.data_offset + start - 1;
        const real_end = self.data_offset + end - 1;

        if (real_start >= full_data.len or real_end > full_data.len or real_start > real_end) {
            return &[_]u8{};
        }

        return full_data[real_start..real_end];
    }
};

const DictParser = struct {
    data: []const u8,
    pos: usize = 0,
    /// Operands of the operator last returned by `next`.
    operand_buf: [48]i32 = undefined,

    const Op = struct {
        operator: u16,
        operands: []const i32,
    };

    fn next(self: *DictParser) !?Op {
        if (self.pos >= self.data.len) return null;

        var op_count: usize = 0;

        while (self.pos < self.data.len) {
            const b0 = self.data[self.pos];
            if (b0 <= 21) {
                // Operator
                self.pos += 1;
                var op: u16 = b0;
                if (b0 == 12) {
                    if (self.pos >= self.data.len) return CffError.TruncatedData;
                    const b1 = self.data[self.pos];
                    self.pos += 1;
                    op = (@as(u16, 12) << 8) | b1;
                }
                return Op{ .operator = op, .operands = self.operand_buf[0..op_count] };
            } else {
                if (op_count >= self.operand_buf.len) return CffError.TooManyOperands;
                self.operand_buf[op_count] = try self.readNumber();
                op_count += 1;
            }
        }
        return null;
    }

    fn readNumber(self: *DictParser) !i32 {
        if (self.pos >= self.data.len) return 0;
        const b0 = self.data[self.pos];
        self.pos += 1;

        if (b0 == 28) { // shortint
            if (self.pos + 1 >= self.data.len) return CffError.TruncatedData;
            const b1 = self.data[self.pos];
            const b2 = self.data[self.pos + 1];
            self.pos += 2;
            return @as(i16, @bitCast(@as(u16, (@as(u16, b1) << 8) | b2)));
        } else if (b0 == 29) { // longint
            if (self.pos + 3 >= self.data.len) return CffError.TruncatedData;
            const v = std.mem.readInt(i32, self.data[self.pos..][0..4], .big);
            self.pos += 4;
            return v;
        } else if (b0 >= 32 and b0 <= 246) {
            return @as(i32, b0) - 139;
        } else if (b0 >= 247 and b0 <= 250) {
            if (self.pos >= self.data.len) return CffError.TruncatedData;
            const b1 = self.data[self.pos];
            self.pos += 1;
            return (@as(i32, b0) - 247) * 256 + @as(i32, b1) + 108;
        } else if (b0 >= 251 and b0 <= 254) {
            if (self.pos >= self.data.len) return CffError.TruncatedData;
            const b1 = self.data[self.pos];
            self.pos += 1;
            return -(@as(i32, b0) - 251) * 256 - @as(i32, b1) - 108;
        } else if (b0 == 30) {
            // Real number: packed nibbles -> ASCII -> float -> round to i32
            var buf: [32]u8 = undefined;
            var buf_len: usize = 0;
            outer: while (self.pos < self.data.len) {
                const b = self.data[self.pos];
                self.pos += 1;
                inline for (0..2) |half| {
                    const nibble: u8 = if (half == 0) (b >> 4) else (b & 0xF);
                    switch (nibble) {
                        0...9 => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = '0' + nibble;
                                buf_len += 1;
                            }
                        },
                        0xA => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = '.';
                                buf_len += 1;
                            }
                        },
                        0xB => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = 'E';
                                buf_len += 1;
                            }
                        },
                        0xC => {
                            if (buf_len + 2 <= buf.len) {
                                buf[buf_len] = 'E';
                                buf[buf_len + 1] = '-';
                                buf_len += 2;
                            }
                        },
                        0xE => {
                            if (buf_len < buf.len) {
                                buf[buf_len] = '-';
                                buf_len += 1;
                            }
                        },
                        0xF => break :outer,
                        else => {},
                    }
                }
            }
            const f = std.fmt.parseFloat(f64, buf[0..buf_len]) catch 0.0;
            if (std.math.isNan(f) or std.math.isInf(f)) return 0;
            return std.math.lossyCast(i32, @round(f));
        }
        return 0;
    }
};

// ============================================================================
// TESTS
// ============================================================================

test "DictParser decodes CFF real number nibbles" {
    // Encode 3.14: nibbles 3, A('.'), 1, 4, F(end)
    // Packed: (3,A)=0x3A, (1,4)=0x14, (F,0)=0xF0
    // b0 = 0x1E (30 decimal) signals real number
    var p = DictParser{ .data = &[_]u8{ 0x1E, 0x3A, 0x14, 0xF0 }, .pos = 0 };
    const n = try p.readNumber();
    try std.testing.expectEqual(@as(i32, 3), n); // round(3.14) = 3
}

test "DictParser decodes negative CFF real number" {
    // Encode -1.5: nibbles E('-'), 1, A('.'), 5, F(end)
    // Packed: (E,1)=0xE1, (A,5)=0xA5, (F,0)=0xF0
    var p = DictParser{ .data = &[_]u8{ 0x1E, 0xE1, 0xA5, 0xF0 }, .pos = 0 };
    const n = try p.readNumber();
    try std.testing.expectEqual(@as(i32, -2), n); // round(-1.5) = -2 (away from zero)
}

test "CFF ISOAdobe charset is identity mapping" {
    // Construct a minimal CffParser state that triggers the ISOAdobe path:
    // charset_offset == 0 with 10 charstrings.
    var parser = CffParser{
        .data = &[_]u8{},
        .allocator = std.testing.allocator,
        .charset_offset = 0,
        .charstrings_index = .{
            .count = 10,
            .off_size = 1,
            .offsets_offset = 0,
            .data_offset = 0,
        },
    };
    try parser.parseCharset();
    defer parser.deinit();

    try std.testing.expectEqual(@as(usize, 10), parser.charsets.len);
    // Identity mapping: charsets[gid] == gid for all populated GIDs
    for (0..10) |i| {
        try std.testing.expectEqual(@as(u16, @intCast(i)), parser.charsets[i]);
    }
    // GID 0 → SID 0 → ".notdef" via standard CFF string table
    try std.testing.expectEqualStrings(".notdef", parser.getGlyphName(0).?);
    // GID 1 → SID 1 → "space"
    try std.testing.expectEqualStrings("space", parser.getGlyphName(1).?);
}
