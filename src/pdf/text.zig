//! Runs page content and collects its text as lines, in the order the page
//! draws them. That order follows columns, which sorting by position would mix.
//! Text inside Form XObjects is part of the page.

const std = @import("std");
const documents = @import("document.zig");
const fonts = @import("font.zig");
const parser = @import("parser.zig");

const Allocator = std.mem.Allocator;
const Document = documents.Document;
const Object = parser.Object;
const Dict = Object.Dict;
const Font = fonts.Font;

/// Forms nested deeper than this only occur when a form draws itself.
const max_form_depth = 16;
/// Charged for each form drawn, so that empty ones are not free.
const form_cost = 256;
/// A page mostly covered by images with fewer characters than this is a scan
/// with a stamp or a page number.
const min_page_characters = 16;
/// A gap wider than this many font sizes may separate two cells of a table.
/// The ideographic space that Japanese text uses inside a cell is exactly 1.
const cell_gap = 1.1;

/// Text without a wide gap in it. Positions are along the writing direction.
pub const Cell = struct {
    start: usize,
    end: usize,
    left: f64,
    right: f64,
};

pub const Line = struct {
    start: usize,
    end: usize,
    /// Average font size of its characters, in page units.
    size: f64,
    /// Set apart from the line before it.
    new_block: bool,
    page: usize,
    /// Of its first character, across the writing direction. Falls from line to line.
    y: f64,
    /// Into `Extractor.cells`. At least one.
    first_cell: usize,
    cell_count: usize,
};

const Vector = struct {
    x: f64,
    y: f64,

    fn dot(a: Vector, b: Vector) f64 {
        return a.x * b.x + a.y * b.y;
    }
    fn cross(a: Vector, b: Vector) f64 {
        return a.x * b.y - a.y * b.x;
    }
};

const Matrix = struct {
    a: f64 = 1,
    b: f64 = 0,
    c: f64 = 0,
    d: f64 = 1,
    e: f64 = 0,
    f: f64 = 0,

    /// Applies `self` first, then `other`.
    fn then(self: Matrix, other: Matrix) Matrix {
        return .{
            .a = self.a * other.a + self.b * other.c,
            .b = self.a * other.b + self.b * other.d,
            .c = self.c * other.a + self.d * other.c,
            .d = self.c * other.b + self.d * other.d,
            .e = self.e * other.a + self.f * other.c + other.e,
            .f = self.e * other.b + self.f * other.d + other.f,
        };
    }

    fn from(operands: []const Object) ?Matrix {
        if (operands.len < 6) return null;
        const last = operands[operands.len - 6 ..];
        return .{
            .a = num(last[0]),
            .b = num(last[1]),
            .c = num(last[2]),
            .d = num(last[3]),
            .e = num(last[4]),
            .f = num(last[5]),
        };
    }
};

const State = struct {
    ctm: Matrix = .{},
    font: *const Font = &Font.fallback,
    size: f64 = 0,
    char_spacing: f64 = 0,
    word_spacing: f64 = 0,
    stretch: f64 = 1,
    leading: f64 = 0,
};

const Operator = enum { q, Q, cm, BT, Tc, Tw, Tz, TL, Tf, Td, TD, Tm, @"T*", Tj, TJ, @"'", @"\"", Do, BI };

pub const Extractor = struct {
    /// For text, lines and temporary data.
    allocator: Allocator,
    doc: *Document,
    text: std.ArrayList(u8) = .empty,
    lines: std.ArrayList(Line) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    pages: usize = 0,
    visible: usize = 0,
    /// Characters the file gives no meaning for. They appear as U+FFFD.
    unmapped: usize = 0,
    /// Pages that are an image with next to no text.
    image_pages: usize = 0,

    /// By the address of the dictionary, which the document keeps in place.
    loaded_fonts: std.AutoHashMapUnmanaged([*]const Dict.Entry, *const Font) = .empty,

    state: State = .{},
    tm: Matrix = .{},
    line_start: Matrix = .{},
    image_area: f64 = 0,

    // The line being built.
    start: usize = 0,
    first_cell: usize = 0,
    y: f64 = 0,
    size_sum: f64 = 0,
    characters: f64 = 0,
    new_block: bool = true,
    /// Where the last string ended on the page.
    pen: ?struct { at: Vector, direction: Vector, size: f64 } = null,
    /// Distance skipped before the next character, in font sizes.
    gap: f64 = 0,
    last: u21 = ' ',

    pub fn deinit(self: *Extractor) void {
        self.text.deinit(self.allocator);
        self.lines.deinit(self.allocator);
        self.cells.deinit(self.allocator);
        self.loaded_fonts.deinit(self.allocator);
    }

    pub fn page(self: *Extractor, source: documents.Page) documents.PageError!void {
        const before = self.visible + self.unmapped;
        self.state = .{};
        self.image_area = 0;
        self.pen = null;
        self.new_block = true;

        const content = try self.doc.contents(self.allocator, source);
        defer self.allocator.free(content);
        try self.run(content, source.resources, 0);
        try self.endLine();
        self.pages += 1;
        const characters = self.visible + self.unmapped - before;
        const covered = self.image_area > source.area / 2;
        if (self.image_area > 0 and (characters == 0 or covered and characters < min_page_characters)) self.image_pages += 1;
    }

    fn run(self: *Extractor, content: []const u8, resources: Dict, depth: usize) documents.PageError!void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var saved: std.ArrayList(State) = .empty;
        defer saved.deinit(self.allocator);

        var operands: std.ArrayList(Object) = .empty;
        var p = parser.Parser.init(arena, content);
        p.references = false;
        while (true) {
            p.skipWhitespaceAndComments();
            if (p.pos >= content.len) return;
            const start = p.pos;
            switch (content[start]) {
                'a'...'z', 'A'...'Z', '\'', '"' => {
                    while (p.pos < content.len and !parser.isWhitespace(content[p.pos]) and !parser.isDelimiter(content[p.pos])) p.pos += 1;
                    if (std.meta.stringToEnum(Operator, content[start..p.pos])) |operator| switch (operator) {
                        .q => try saved.append(self.allocator, self.state),
                        .Q => self.state = saved.pop() orelse self.state,
                        .Do => if (operands.items.len > 0 and operands.items[0] == .name)
                            try self.draw(operands.items[0].name, resources, depth),
                        .BI => {
                            self.addImage();
                            p.pos = inlineImageEnd(content, p.pos);
                        },
                        else => try self.apply(operator, operands.items, resources),
                    };
                    operands = .empty;
                    _ = arena_state.reset(.retain_capacity);
                },
                else => {
                    const object = p.parseObject() catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        p.pos = @max(p.pos, start + 1);
                        continue;
                    };
                    try operands.append(arena, object);
                },
            }
        }
    }

    fn apply(self: *Extractor, operator: Operator, operands: []const Object, resources: Dict) documents.PageError!void {
        const state = &self.state;
        const last: Object = if (operands.len > 0) operands[operands.len - 1] else .null;
        switch (operator) {
            .q, .Q, .Do, .BI => unreachable,
            .cm => if (Matrix.from(operands)) |m| {
                state.ctm = m.then(state.ctm);
            },
            .BT => self.moveTo(.{}),
            .Tc => state.char_spacing = num(last),
            .Tw => state.word_spacing = num(last),
            .Tz => state.stretch = num(last) / 100,
            .TL => state.leading = num(last),
            .Tf => if (operands.len >= 2 and operands[operands.len - 2] == .name) {
                state.size = num(last);
                state.font = try self.font(operands[operands.len - 2].name, resources);
            },
            .Td, .TD => if (operands.len >= 2) {
                const y = num(last);
                if (operator == .TD) state.leading = -y;
                self.nextLine(num(operands[operands.len - 2]), y);
            },
            .Tm => if (Matrix.from(operands)) |m| self.moveTo(m),
            .@"T*" => self.nextLine(0, -state.leading),
            .Tj => try self.show(last),
            .@"'" => {
                self.nextLine(0, -state.leading);
                try self.show(last);
            },
            .@"\"" => if (operands.len >= 3) {
                state.word_spacing = num(operands[operands.len - 3]);
                state.char_spacing = num(operands[operands.len - 2]);
                self.nextLine(0, -state.leading);
                try self.show(last);
            },
            .TJ => if (last == .array) for (last.array) |item| {
                if (documents.asNumber(item)) |shift| {
                    self.advance(-shift / 1000 * state.size);
                } else try self.show(item);
            },
        }
    }

    fn moveTo(self: *Extractor, matrix: Matrix) void {
        self.tm = matrix;
        self.line_start = matrix;
    }

    fn nextLine(self: *Extractor, x: f64, y: f64) void {
        self.moveTo((Matrix{ .e = x, .f = y }).then(self.line_start));
    }

    fn advance(self: *Extractor, distance: f64) void {
        const move: Matrix = if (self.state.font.vertical)
            .{ .f = distance }
        else
            .{ .e = distance * self.state.stretch };
        self.tm = move.then(self.tm);
    }

    fn draw(self: *Extractor, name: []const u8, resources: Dict, depth: usize) documents.PageError!void {
        const xobjects = try self.doc.getDict(resources, "XObject") orelse return;
        const object = try self.doc.get(xobjects, name);
        if (object != .stream) return;
        const dict = object.stream.dict;
        const subtype = dict.getName("Subtype") orelse return;
        if (std.mem.eql(u8, subtype, "Image")) self.addImage();
        if (!std.mem.eql(u8, subtype, "Form") or depth >= max_form_depth) return;

        try self.doc.budget.charge(form_cost);
        const content = self.doc.streamData(self.allocator, object.stream) catch |err| switch (err) {
            error.BadStream => return error.InvalidPdf,
            else => |e| return e,
        };
        defer self.allocator.free(content);

        const outer = .{ self.state, self.tm, self.line_start };
        defer self.state, self.tm, self.line_start = outer;
        if (try self.doc.getArray(dict, "Matrix")) |matrix| {
            if (Matrix.from(matrix)) |m| self.state.ctm = m.then(self.state.ctm);
        }
        try self.run(content, try self.doc.getDict(dict, "Resources") orelse resources, depth + 1);
    }

    /// An image fills the unit square of the current coordinates.
    fn addImage(self: *Extractor) void {
        const m = self.state.ctm;
        self.image_area += @abs(m.a * m.d - m.b * m.c);
    }

    fn font(self: *Extractor, name: []const u8, resources: Dict) documents.PageError!*const Font {
        const dicts = try self.doc.getDict(resources, "Font") orelse return &Font.fallback;
        const dict = try self.doc.getDict(dicts, name) orelse return &Font.fallback;
        if (self.loaded_fonts.get(dict.entries.ptr)) |known| return known;
        const loaded = try self.doc.arena.create(Font);
        loaded.* = try fonts.load(self.doc, dict);
        try self.loaded_fonts.put(self.allocator, dict.entries.ptr, loaded);
        return loaded;
    }

    fn show(self: *Extractor, operand: Object) error{OutOfMemory}!void {
        var rest = switch (operand) {
            .string, .hex_string => |s| s,
            else => return,
        };
        if (rest.len == 0) return;
        const state = &self.state;
        const to_page = self.tm.then(state.ctm);
        const along: Vector = if (state.font.vertical)
            .{ .x = -to_page.c * state.size, .y = -to_page.d * state.size }
        else
            .{ .x = to_page.a * state.size, .y = to_page.b * state.size };
        const length = std.math.hypot(along.x, along.y);
        const direction: Vector = if (length > 0) .{ .x = along.x / length, .y = along.y / length } else .{ .x = 1, .y = 0 };
        const size = std.math.hypot(to_page.c, to_page.d) * @abs(state.size) * state.font.em;

        const origin: Vector = .{ .x = to_page.e, .y = to_page.f };
        try self.place(origin, direction, size);
        if (self.characters == 0) self.y = direction.cross(origin);
        var left = direction.dot(origin);
        // From text space to the page, along the line.
        const scale = if (state.font.vertical) 0 else state.stretch * direction.dot(.{ .x = to_page.a, .y = to_page.b });
        while (rest.len > 0) {
            const glyph = state.font.next(&rest);
            if (glyph.prefix.len > 0) {
                var it = std.unicode.Utf8View.initUnchecked(glyph.prefix).iterator();
                while (it.nextCodepoint()) |c| try self.put(c, size, left, left);
            }
            const right = left + glyph.width * state.size * scale;
            try self.put(glyph.codepoint, size, left, right);
            const spacing = state.char_spacing + if (glyph.word_space) state.word_spacing else 0;
            self.advance(if (state.font.vertical) spacing - state.size else glyph.width * state.size + spacing);
            left = right + spacing * scale;
        }
        const end = self.tm.then(state.ctm);
        self.pen = .{ .at = .{ .x = end.e, .y = end.f }, .direction = direction, .size = size };
    }

    /// Decides whether a string starting here continues the line.
    fn place(self: *Extractor, at: Vector, direction: Vector, size: f64) error{OutOfMemory}!void {
        const pen = self.pen orelse return;
        const reference = @max(size, pen.size);
        const move: Vector = .{ .x = at.x - pen.at.x, .y = at.y - pen.at.y };
        const forward = pen.direction.dot(move);
        const down = -pen.direction.cross(move);
        const turned = pen.direction.dot(direction) < 0.9;
        if (turned or @abs(down) > 0.5 * reference) {
            try self.endLine();
            if (turned or down < 0 or down > 1.8 * reference) self.new_block = true;
        } else if (forward < -2 * reference) {
            try self.endLine();
        } else {
            self.gap = if (size > 0) forward / size else 0;
        }
    }

    fn put(self: *Extractor, codepoint: ?u21, size: f64, left: f64, right: f64) error{OutOfMemory}!void {
        const c = normalize(codepoint);
        if (c == ' ' or self.last != ' ' and self.gap > if (isCjk(c) and isCjk(self.last)) @as(f64, 0.6) else 0.17) {
            if (self.last != ' ') try self.text.append(self.allocator, ' ');
            self.last = ' ';
        }
        self.gap = 0;
        if (c == ' ') return;

        self.last = c;
        const cells = self.cells.items[self.first_cell..];
        if (cells.len == 0 or left - cells[cells.len - 1].right > cell_gap * size) {
            const start = self.text.items.len;
            try self.cells.append(self.allocator, .{ .start = start, .end = start, .left = left, .right = right });
        }
        const cell = &self.cells.items[self.cells.items.len - 1];
        cell.right = @max(cell.right, right);
        defer cell.end = self.text.items.len;
        self.characters += 1;
        self.size_sum += size;
        if (c == std.unicode.replacement_character) self.unmapped += 1 else self.visible += 1;
        if (ligature(c)) |letters| return self.text.appendSlice(self.allocator, letters);
        var utf8: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(c, &utf8) catch unreachable;
        try self.text.appendSlice(self.allocator, utf8[0..len]);
    }

    fn endLine(self: *Extractor) error{OutOfMemory}!void {
        const end = std.mem.trimEnd(u8, self.text.items, " ").len;
        if (end > self.start) {
            try self.lines.append(self.allocator, .{
                .start = self.start,
                .end = end,
                .size = self.size_sum / self.characters,
                .new_block = self.new_block,
                .page = self.pages,
                .y = self.y,
                .first_cell = self.first_cell,
                .cell_count = self.cells.items.len - self.first_cell,
            });
            self.new_block = false;
        }
        self.start = self.text.items.len;
        self.first_cell = self.cells.items.len;
        self.size_sum = 0;
        self.characters = 0;
        self.gap = 0;
        // Drops spaces at the start of the next line.
        self.last = ' ';
    }
};

fn num(object: Object) f64 {
    return documents.asNumber(object) orelse 0;
}

/// A space for blanks and controls, U+FFFD for what has no meaning outside the font.
fn normalize(codepoint: ?u21) u21 {
    const c = codepoint orelse return std.unicode.replacement_character;
    return switch (c) {
        0...0x20, 0x7F...0xA0, 0x2000...0x200B, 0x2028, 0x2029, 0x3000, 0xFEFF => ' ',
        0xAD => '-',
        // Where Word keeps the bullet of the Symbol font.
        0xF0B7 => 0x2022,
        0xD800...0xDFFF, 0xE000...0xF0B6, 0xF0B8...0xF8FF => std.unicode.replacement_character,
        else => if (c > 0x10FFFF) std.unicode.replacement_character else c,
    };
}

fn ligature(c: u21) ?[]const u8 {
    return switch (c) {
        0xFB00 => "ff",
        0xFB01 => "fi",
        0xFB02 => "fl",
        0xFB03 => "ffi",
        0xFB04 => "ffl",
        0xFB05, 0xFB06 => "st",
        else => null,
    };
}

/// Scripts written without spaces, where a gap is only justification.
fn isCjk(c: u21) bool {
    return switch (c) {
        0x2E80...0x9FFF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x3FFFF => true,
        else => false,
    };
}

/// Position after the "EI" that ends an inline image. Its data may contain the
/// same letters, so what follows must look like content again.
fn inlineImageEnd(content: []const u8, from: usize) usize {
    var pos = from;
    while (std.mem.indexOfPos(u8, content, pos, "EI")) |at| {
        pos = at + 2;
        if (!parser.isWhitespace(content[at - 1])) continue;
        const after = content[pos..@min(pos + 12, content.len)];
        if (after.len > 0 and !parser.isWhitespace(after[0])) continue;
        for (after) |c| {
            if (c >= 0x7F or c < ' ' and !parser.isWhitespace(c)) break;
        } else return pos;
    }
    return content.len;
}
