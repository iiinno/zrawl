//! Writes extracted lines as Markdown. Headings are told by font size and
//! paragraphs by spacing; line breaks inside a paragraph are kept.
//!
//! Tables are told by the positions of their cells alone. Ruling lines are not
//! read. A run of lines that does not clearly line up stays as lines, which
//! loses nothing.

const std = @import("std");
const texts = @import("text.zig");

const Allocator = std.mem.Allocator;
const Cell = texts.Cell;
const Line = texts.Line;

const max_heading_bytes = 200;

const max_columns = 32;
/// Lines further apart than this many font sizes are not rows of one table.
const max_row_distance = 4;
/// A line closer than this to the one above may be the rest of a wrapped cell.
const max_wrap_distance = 1.6;
/// Edges this close, in font sizes, line up.
const alignment = 0.5;
/// Columns that are all wider than this, in font sizes, are columns of prose.
const prose_width = 14;

pub fn render(gpa: Allocator, text: []const u8, lines: []const Line, cells: []const Cell) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const body = try bodySize(gpa, lines);

    var previous: usize = 0;
    var i: usize = 0;
    var no_table_before: usize = 0;
    var after_table = false;
    while (i < lines.len) : (i += 1) {
        const line = lines[i];
        if (i >= no_table_before and line.cell_count > 1) {
            const table: Table = .find(text, lines[i..], cells);
            if (table.valid) {
                if (i > 0) try out.appendSlice(gpa, "\n\n");
                try table.write(gpa, &out, text, lines[i..], cells);
                i += table.rows - 1;
                after_table = true;
                continue;
            }
            no_table_before = i + table.rows;
        }
        const content = text[line.start..line.end];
        const level = headingLevel(content, line.size / body);
        if (i > 0) {
            const same_block = level == previous and !line.new_block and !after_table;
            // A heading is one line in Markdown, so its lines are joined.
            try out.appendSlice(gpa, if (!same_block) "\n\n" else if (level > 0) " " else "\n");
            if (!same_block or level == 0) try appendMarker(gpa, &out, level);
        } else try appendMarker(gpa, &out, level);
        previous = level;
        after_table = false;

        // Symbol fonts give their bullets no Unicode value, hence U+FFFD.
        const bullet: usize = for ([_][]const u8{ "•", "▪", "‣", "◦", "\u{FFFD} " }) |mark| {
            if (std.mem.startsWith(u8, content, mark)) break mark.len;
        } else 0;
        if (level == 0 and bullet > 0) try out.appendSlice(gpa, "- ");
        try out.appendSlice(gpa, std.mem.trimStart(u8, content[bullet..], " "));
    }
    if (out.items.len > 0) try out.append(gpa, '\n');
    return out.toOwnedSlice(gpa);
}

fn appendMarker(gpa: Allocator, out: *std.ArrayList(u8), level: usize) !void {
    if (level == 0) return;
    try out.appendNTimes(gpa, '#', level);
    try out.append(gpa, ' ');
}

/// The size most of the text is set in.
fn bodySize(gpa: Allocator, lines: []const Line) !f64 {
    var bytes_by_size: std.AutoHashMapUnmanaged(i32, usize) = .empty;
    defer bytes_by_size.deinit(gpa);
    var best: i32 = 0;
    var most: usize = 0;
    for (lines) |line| {
        const half_points = std.math.lossyCast(i32, @round(line.size * 2));
        const slot = try bytes_by_size.getOrPutValue(gpa, half_points, 0);
        slot.value_ptr.* += line.end - line.start;
        if (slot.value_ptr.* > most) {
            most = slot.value_ptr.*;
            best = half_points;
        }
    }
    return @as(f64, @floatFromInt(@max(best, 1))) / 2;
}

fn headingLevel(content: []const u8, ratio: f64) usize {
    if (content.len > max_heading_bytes) return 0;
    for (content) |c| {
        if (c >= 0x80 or std.ascii.isAlphabetic(c)) break;
    } else return 0;
    if (ratio >= 1.8) return 1;
    if (ratio >= 1.5) return 2;
    return if (ratio >= 1.25) 3 else 0;
}

const Table = struct {
    /// Lines it takes up, or that need not be tried again when it is not valid.
    rows: usize,
    valid: bool = false,
    columns: [max_columns]Column = undefined,
    column_count: usize = 0,

    /// From left to right; no two overlap.
    const Column = struct { left: f64, right: f64 };

    /// The table that starts at the first line, which has several cells.
    fn find(text: []const u8, lines: []const Line, cells: []const Cell) Table {
        var table: Table = .{ .rows = 1 };
        if (!table.add(rowOf(lines[0], cells), lines[0].size)) return table;
        // Includes lines that belong to the table only if a full row follows.
        var grown = table;
        var full_rows: usize = 1;
        for (lines[1..], 1..) |line, i| {
            const above = lines[i - 1];
            const down = above.y - line.y;
            if (line.page != above.page or !(down > 0) or down > max_row_distance * @max(line.size, above.size)) break;
            if (!grown.add(rowOf(line, cells), line.size)) break;
            if (line.cell_count > 1) {
                full_rows += 1;
            } else if (!grown.wraps(line, above, cells)) {
                // One label on its own, not a paragraph.
                if (i + 1 == lines.len or lines[i + 1].cell_count == 1) break;
                continue;
            }
            grown.rows = i + 1;
            table = grown;
        }
        table.valid = table.column_count >= 2 and
            full_rows >= @as(usize, if (table.column_count == 2) 3 else 2) and
            table.linesUp(lines[0..table.rows], cells) and
            !table.isProseOrList(text, lines[0..table.rows], cells);
        return table;
    }

    /// Fits a row in, widening columns. False when a cell spans two columns or
    /// two cells share one.
    fn add(self: *Table, row: []const Cell, size: f64) bool {
        if (row.len > max_columns) return false;
        var next: usize = 0;
        for (row) |cell| {
            // Also false for the NaN of a broken matrix.
            if (!(cell.right >= cell.left)) return false;
            while (next < self.column_count and self.columns[next].right <= cell.left) next += 1;
            if (next < self.column_count and self.columns[next].left < cell.right) {
                const column = &self.columns[next];
                if (next + 1 < self.column_count and self.columns[next + 1].left < cell.right) return false;
                column.left = @min(column.left, cell.left);
                column.right = @max(column.right, cell.right);
            } else {
                if (self.column_count == max_columns) return false;
                std.mem.copyBackwards(Column, self.columns[next + 1 .. self.column_count + 1], self.columns[next..self.column_count]);
                self.columns[next] = .{ .left = cell.left, .right = cell.right };
                self.column_count += 1;
            }
            next += 1;
        }
        // Words of justified text leave no straight gap of any width.
        for (self.columns[0..self.column_count -| 1], self.columns[1..][0..self.column_count -| 1]) |a, b|
            if (b.left - a.right < alignment * size) return false;
        return true;
    }

    /// Whether a line is the rest of a cell above it. The first column is not
    /// trusted, since text below the table starts there as well.
    fn wraps(self: *const Table, line: Line, above: Line, cells: []const Cell) bool {
        return line.cell_count == 1 and
            above.y - line.y <= max_wrap_distance * line.size and
            cellIn(self.columns[0], rowOf(line, cells)) == null;
    }

    /// Whether the cells of most columns share a left edge, a right edge or a
    /// center, and most places have a cell.
    fn linesUp(self: *const Table, lines: []const Line, cells: []const Cell) bool {
        var filled: usize = 0;
        var full_rows: usize = 0;
        for (lines) |line| if (line.cell_count > 1) {
            filled += line.cell_count;
            full_rows += 1;
        };
        if (filled * 10 < full_rows * self.column_count * 6) return false;

        var aligned: usize = 0;
        for (self.columns[0..self.column_count]) |column| {
            var count: usize = 0;
            var left: usize = 0;
            var right: usize = 0;
            var center: usize = 0;
            var first: ?Cell = null;
            for (lines) |line| {
                const cell = cellIn(column, rowOf(line, cells)) orelse continue;
                count += 1;
                const close = alignment * line.size;
                if (@abs(cell.left - column.left) <= close) left += 1;
                if (@abs(cell.right - column.right) <= close) right += 1;
                const other = first orelse cell;
                if (@abs(cell.left + cell.right - other.left - other.right) <= 2 * close) center += 1;
                first = other;
            }
            if (count >= 2 and @max(left, right, center) * 10 >= count * 7) aligned += 1;
        }
        return aligned >= 2 and aligned * 3 >= self.column_count * 2;
    }

    /// Text set in columns, or a list whose markers stand apart.
    fn isProseOrList(self: *const Table, text: []const u8, lines: []const Line, cells: []const Cell) bool {
        var narrow = false;
        for (self.columns[0..self.column_count]) |column| {
            var width: f64 = 0;
            var count: f64 = 0;
            for (lines) |line| {
                const cell = cellIn(column, rowOf(line, cells)) orelse continue;
                width += (cell.right - cell.left) / line.size;
                count += 1;
            }
            if (width < prose_width * count) narrow = true;
        }
        if (!narrow) return true;
        if (self.column_count > 2) return false;
        var markers: usize = 0;
        var full_rows: usize = 0;
        for (lines) |line| {
            if (line.cell_count == 1) continue;
            full_rows += 1;
            const cell = rowOf(line, cells)[0];
            if (isMarker(text[cell.start..cell.end])) markers += 1;
        }
        return markers * 2 >= full_rows;
    }

    fn write(self: *const Table, gpa: Allocator, out: *std.ArrayList(u8), text: []const u8, lines: []const Line, cells: []const Cell) error{OutOfMemory}!void {
        var start: usize = 0;
        while (start < self.rows) {
            var end = start + 1;
            while (end < self.rows and self.wraps(lines[end], lines[end - 1], cells)) end += 1;
            if (start > 0) try out.append(gpa, '\n');
            for (self.columns[0..self.column_count]) |column| {
                try out.appendSlice(gpa, "| ");
                for (lines[start..end]) |line| {
                    const cell = cellIn(column, rowOf(line, cells)) orelse continue;
                    try appendTableWords(gpa, out, text[cell.start..cell.end]);
                }
            }
            try out.append(gpa, '|');
            if (start == 0) try appendTableRule(gpa, out, self.column_count);
            start = end;
        }
    }
};

fn rowOf(line: Line, cells: []const Cell) []const Cell {
    return cells[line.first_cell..][0..line.cell_count];
}

/// `Table.add` made sure there is at most one.
fn cellIn(column: Table.Column, row: []const Cell) ?Cell {
    for (row) |cell| if (cell.left >= column.left and cell.right <= column.right) return cell;
    return null;
}

/// "•", "1.", "A.3", "(a)", "[12]" and the like.
fn isMarker(cell: []const u8) bool {
    const characters = std.unicode.utf8CountCodepoints(cell) catch return false;
    if (characters == 1) return true;
    if (characters > 6) return false;
    return switch (cell[cell.len - 1]) {
        '.', ')', ']', ':' => true,
        else => for (cell[if (std.ascii.isUpper(cell[0])) 1 else 0..]) |c| {
            if (!std.ascii.isDigit(c) and c != '.') break false;
        } else true,
    };
}

/// Text of one table cell, on one line, with a space after every word.
pub fn appendTableWords(gpa: Allocator, out: *std.ArrayList(u8), content: []const u8) error{OutOfMemory}!void {
    var words = std.mem.tokenizeAny(u8, content, " \t\r\n");
    while (words.next()) |word| {
        for (word) |c| {
            if (c == '|') try out.append(gpa, '\\');
            try out.append(gpa, c);
        }
        try out.append(gpa, ' ');
    }
}

/// The line below the first row.
pub fn appendTableRule(gpa: Allocator, out: *std.ArrayList(u8), columns: usize) error{OutOfMemory}!void {
    try out.append(gpa, '\n');
    for (0..columns) |_| try out.appendSlice(gpa, "|---");
    try out.append(gpa, '|');
}
