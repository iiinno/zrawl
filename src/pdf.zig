//! Turns a PDF into Markdown. Pure: bytes in, text out.
//!
//! A PDF whose text cannot be read in full is a typed failure, never an empty
//! or partial success: files that need a password, scans, fonts without a Unicode mapping
//! and pages with broken content each have their own error.
//!
//! The object, font and filter code under `pdf/` derives from zpdf (CC0-1.0).

const std = @import("std");
const decompress = @import("pdf/decompress.zig");
const documents = @import("pdf/document.zig");
const encodings = @import("pdf/encodings.zig");
const markdown = @import("pdf/markdown.zig");
const text = @import("pdf/text.zig");

const Allocator = std.mem.Allocator;

pub const ExtractOptions = struct {
    /// Size of the file.
    max_bytes: usize = 50 * 1024 * 1024,
    /// Everything the filters produce and the parser reads, for the whole document.
    max_decoded_bytes: usize = 256 * 1024 * 1024,
    /// Memory in use at any one time, without the file itself.
    max_memory_bytes: usize = 512 * 1024 * 1024,
};

pub const PdfError = error{
    OutOfMemory,
    /// One of `ExtractOptions` was exceeded.
    TooLarge,
    /// It does not open without a password, or uses an unknown kind of encryption.
    EncryptedPdf,
    /// There is no text: every page is a picture or blank.
    ImageOnlyPdf,
    /// The fonts do not say which characters most of the text stands for.
    UnsupportedEncoding,
    /// Not a PDF, or too damaged to read every page.
    InvalidPdf,
};

pub const PdfResult = struct {
    /// Not empty. U+FFFD stands for a character the file gives no meaning for.
    markdown: []u8,
    title: ?[]u8 = null,
    author: ?[]u8 = null,
    page_count: usize,
    /// Pages that are an image with next to no text, so their content is missing.
    image_only_pages: usize,

    pub fn deinit(self: *PdfResult, gpa: Allocator) void {
        gpa.free(self.markdown);
        if (self.title) |s| gpa.free(s);
        if (self.author) |s| gpa.free(s);
        self.* = undefined;
    }
};

/// Readers accept a header anywhere in this many leading bytes.
const header_window = 1024;
/// Above one unreadable character in this many, the text is not usable.
const min_unmapped_ratio = 5;

/// Servers send PDFs under any type, `text/plain` included, so the body decides
/// as well.
pub fn isPdf(content_type: ?[]const u8, body: []const u8) bool {
    if (content_type) |value| {
        const essence = std.mem.trim(u8, value[0 .. std.mem.indexOfScalar(u8, value, ';') orelse value.len], " \t");
        if (std.ascii.eqlIgnoreCase(essence, "application/pdf") or
            std.ascii.eqlIgnoreCase(essence, "application/x-pdf")) return true;
    }
    return headerOffset(body) != null;
}

/// Requires the version digit, so that prose about "%PDF-" does not match.
fn headerOffset(body: []const u8) ?usize {
    const window = body[0..@min(body.len, header_window + "%PDF-".len)];
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, window, from, "%PDF-")) |at| {
        from = at + "%PDF-".len;
        if (from < body.len and std.ascii.isDigit(body[from])) return at;
    }
    return null;
}

pub fn extract(gpa: Allocator, body: []const u8, opts: ExtractOptions) PdfError!PdfResult {
    if (body.len > opts.max_bytes) return error.TooLarge;
    const header = headerOffset(body) orelse return error.InvalidPdf;

    var limited: LimitedAllocator = .{ .child = gpa, .remaining = opts.max_memory_bytes };
    return extractLimited(gpa, limited.allocator(), body[header..], opts) catch |err| {
        return if (err == error.OutOfMemory and limited.exceeded) error.TooLarge else err;
    };
}

fn extractLimited(gpa: Allocator, limited: Allocator, body: []const u8, opts: ExtractOptions) PdfError!PdfResult {
    var arena = std.heap.ArenaAllocator.init(limited);
    defer arena.deinit();
    var budget: decompress.Budget = .{ .remaining = opts.max_decoded_bytes };
    var doc = try documents.Document.open(arena.allocator(), limited, &budget, body);
    const pages = try doc.pages();

    var extractor: text.Extractor = .{ .allocator = limited, .doc = &doc };
    defer extractor.deinit();
    for (pages) |page| try extractor.page(page);
    if (doc.incomplete()) return error.InvalidPdf;

    if (extractor.visible + extractor.unmapped == 0 or extractor.image_pages == pages.len) return error.ImageOnlyPdf;
    if (extractor.unmapped * min_unmapped_ratio > extractor.visible + extractor.unmapped) return error.UnsupportedEncoding;

    var result: PdfResult = .{
        .markdown = try markdown.render(gpa, extractor.text.items, extractor.lines.items, extractor.cells.items),
        .page_count = pages.len,
        .image_only_pages = extractor.image_pages,
    };
    errdefer result.deinit(gpa);
    if (try doc.getDict(doc.table.trailer, "Info")) |info| {
        result.title = try textString(gpa, try doc.get(info, "Title"));
        result.author = try textString(gpa, try doc.get(info, "Author"));
    }
    return result;
}

/// A PDF text string as UTF-8. Null when it is missing or blank.
fn textString(gpa: Allocator, object: @import("pdf/parser.zig").Object) error{OutOfMemory}!?[]u8 {
    const raw = switch (object) {
        .string, .hex_string => |s| s,
        else => return null,
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    if (std.mem.startsWith(u8, raw, "\xFE\xFF")) {
        var i: usize = 2;
        while (i + 1 < raw.len) : (i += 2) {
            const unit = std.mem.readInt(u16, raw[i..][0..2], .big);
            var c: u21 = unit;
            if (std.unicode.utf16IsHighSurrogate(unit) and i + 3 < raw.len) {
                const pair = [2]u16{ unit, std.mem.readInt(u16, raw[i + 2 ..][0..2], .big) };
                if (std.unicode.utf16DecodeSurrogatePair(&pair)) |decoded| {
                    c = decoded;
                    i += 2;
                } else |_| {}
            }
            try appendCodepoint(gpa, &out, c);
        }
    } else if (std.mem.startsWith(u8, raw, "\xEF\xBB\xBF") and std.unicode.utf8ValidateSlice(raw)) {
        try out.appendSlice(gpa, raw[3..]);
    } else for (raw) |byte| try appendCodepoint(gpa, &out, encodings.pdf_doc[byte]);

    const trimmed = std.mem.trim(u8, out.items, " \t\r\n\x00");
    return if (trimmed.len == 0) null else try gpa.dupe(u8, trimmed);
}

fn appendCodepoint(gpa: Allocator, out: *std.ArrayList(u8), c: u21) error{OutOfMemory}!void {
    var utf8: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(c, &utf8) catch
        std.unicode.utf8Encode(std.unicode.replacement_character, &utf8) catch unreachable;
    try out.appendSlice(gpa, utf8[0..len]);
}

/// Fails once more than `remaining` bytes are in use, so that a small file that
/// describes a huge structure cannot take the machine's memory.
const LimitedAllocator = struct {
    child: Allocator,
    remaining: usize,
    exceeded: bool = false,

    fn allocator(self: *LimitedAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn fits(self: *LimitedAllocator, old: usize, new: usize) bool {
        if (new <= old or new - old <= self.remaining) return true;
        self.exceeded = true;
        return false;
    }

    fn account(self: *LimitedAllocator, old: usize, new: usize) void {
        self.remaining = self.remaining + old - new;
    }

    fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ptr));
        if (!self.fits(0, len)) return null;
        const memory = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.account(0, len);
        return memory;
    }

    fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ptr));
        if (!self.fits(memory.len, new_len) or !self.child.rawResize(memory, alignment, new_len, ra)) return false;
        self.account(memory.len, new_len);
        return true;
    }

    fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ptr));
        if (!self.fits(memory.len, new_len)) return null;
        const moved = self.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        self.account(memory.len, new_len);
        return moved;
    }

    fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *LimitedAllocator = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ra);
        self.account(memory.len, 0);
    }
};

// Tests. Each one builds the PDF it needs.

const testing = std.testing;

test {
    _ = @import("pdf/cff.zig");
    _ = @import("pdf/crypt.zig");
    _ = @import("pdf/decompress.zig");
    _ = @import("pdf/font.zig");
    _ = @import("pdf/parser.zig");
    _ = @import("pdf/xref.zig");
}

/// Objects 1 and 2 are the catalog and the page tree; `objects` start at 3, and
/// the first of them is the only page.
fn buildPdf(objects: []const []const u8, trailer: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("%PDF-1.7\n");
    const fixed = [_][]const u8{ "<</Type/Catalog/Pages 2 0 R>>", "<</Type/Pages/Count 1/Kids[3 0 R]>>" };
    var offsets: [32]usize = undefined;
    const count = fixed.len + objects.len;
    for (offsets[0..count], 0..) |*offset, i| {
        offset.* = w.end;
        try w.print("{d} 0 obj\n{s}\nendobj\n", .{ i + 1, if (i < fixed.len) fixed[i] else objects[i - fixed.len] });
    }
    const start = w.end;
    try w.print("xref\n0 {d}\n0000000000 65535 f \n", .{count + 1});
    for (offsets[0..count]) |offset| try w.print("{d:0>10} 00000 n \n", .{offset});
    try w.print("trailer\n<</Size {d}/Root 1 0 R{s}>>\nstartxref\n{d}\n%%EOF\n", .{ count + 1, trailer, start });
    return out.toOwnedSlice();
}

fn stream(dict: []const u8, data: []const u8) ![]u8 {
    return std.fmt.allocPrint(testing.allocator, "<<{s}/Length {d}>>stream\n{s}\nendstream", .{ dict, data.len, data });
}

fn deflate(data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = try .initCapacity(testing.allocator, 1024);
    defer out.deinit();
    const window = try testing.allocator.alloc(u8, std.compress.flate.max_window_len);
    defer testing.allocator.free(window);
    var compress = try std.compress.flate.Compress.init(&out.writer, window, .zlib, .default);
    try compress.writer.writeAll(data);
    try compress.finish();
    return out.toOwnedSlice();
}

const helvetica = "<</Type/Font/Subtype/Type1/BaseFont/Helvetica/Encoding/WinAnsiEncoding>>";
const plain_page = "<</Type/Page/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>>>>>";

/// A page whose content is `content`, with Helvetica as F1.
fn contentPdf(content: []const u8, trailer: []const u8) ![]u8 {
    const body = try stream("", content);
    defer testing.allocator.free(body);
    return buildPdf(&.{ plain_page, body, helvetica }, trailer);
}

fn expectMarkdown(expected: []const u8, pdf: []const u8) !void {
    var result = try extract(testing.allocator, pdf, .{});
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings(expected, result.markdown);
    try testing.expectEqual(1, result.page_count);
}

fn expectFailure(expected: PdfError, pdf: []const u8, opts: ExtractOptions) !void {
    if (extract(testing.allocator, pdf, opts)) |success| {
        var result = success;
        defer result.deinit(testing.allocator);
        std.debug.print("unexpected text: {s}\n", .{result.markdown});
        return error.TestUnexpectedSuccess;
    } else |err| try testing.expectEqual(expected, err);
}

test "isPdf looks at the type and the first 1024 bytes" {
    try testing.expect(isPdf("application/pdf", ""));
    try testing.expect(isPdf("Application/PDF; qs=0.001", ""));
    try testing.expect(isPdf("application/pdf;charset=UTF-8", ""));
    try testing.expect(isPdf("text/plain", "%PDF-1.4\n"));
    try testing.expect(isPdf("application/octet-stream", "\r\n\x00%PDF-2.0\n"));
    const padding: [1025]u8 = @splat(' ');
    try testing.expect(isPdf(null, padding[1..] ++ "%PDF-1.4"));
    try testing.expect(!isPdf(null, padding ++ "%PDF-1.4"));
    try testing.expect(!isPdf("text/html", "<p>A PDF starts with %PDF- and a version.</p>"));
    try testing.expect(!isPdf(null, "%PDF-"));
    try testing.expect(!isPdf("application/json", "{}"));
}

test "minimal PDF: lines, words, paragraphs, a heading and a list" {
    const pdf = try contentPdf(
        \\BT /F1 24 Tf 72 700 Td (Title) Tj
        \\/F1 12 Tf 0 -40 Td (First) Tj 40 0 Td (line) Tj
        \\0 -14 Td [(sec) 20 (ond) -300 (line)] TJ
        \\0 -40 Td (\225 item) Tj 14 TL T* (next \(paren\)) Tj ET
    , "/Info<</Title(\xFE\xFF\x65\xE5\x67\x2C)/Author(J. Doe)>>");
    defer testing.allocator.free(pdf);
    try expectMarkdown("# Title\n\nFirst line\nsecond line\n\n- item\nnext (paren)\n", pdf);

    var result = try extract(testing.allocator, pdf, .{});
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("日本", result.title.?);
    try testing.expectEqualStrings("J. Doe", result.author.?);
}

test "words of a standard font without /Widths stay whole" {
    const pdf = try contentPdf("BT /F1 10 Tf 72 700 Td (W) Tj 9.44 0 Td (ill) Tj 9.44 0 Td (it) Tj ET", "");
    defer testing.allocator.free(pdf);
    try expectMarkdown("Will it\n", pdf);
}

test "columns are read one after the other" {
    const pdf = try contentPdf(
        \\BT /F1 10 Tf 50 700 Td (left one) Tj 0 -12 Td (left two) Tj ET
        \\BT /F1 10 Tf 300 700 Td (right one) Tj 0 -12 Td (right two) Tj ET
    , "");
    defer testing.allocator.free(pdf);
    try expectMarkdown("left one\nleft two\n\nright one\nright two\n", pdf);
}

test "Flate content, found also when the xref offsets are wrong" {
    const packed_content = try deflate("BT /F1 12 Tf 72 700 Td (compressed text) Tj ET");
    defer testing.allocator.free(packed_content);
    const body = try stream("/Filter/FlateDecode", packed_content);
    defer testing.allocator.free(body);
    const pdf = try buildPdf(&.{ plain_page, body, helvetica }, "");
    defer testing.allocator.free(pdf);
    try expectMarkdown("compressed text\n", pdf);

    const shifted = try std.mem.replaceOwned(u8, testing.allocator, pdf, "%PDF-1.7\n", "%PDF-1.7\n%some more bytes\n");
    defer testing.allocator.free(shifted);
    try expectMarkdown("compressed text\n", shifted);
}

test "objects inside an object stream behind an xref stream" {
    const catalog = "<</Type/Catalog/Pages 2 0 R>> ";
    const tree = "<</Type/Pages/Count 1/Kids[3 0 R]>> ";
    const index = std.fmt.comptimePrint("1 0 2 {d} 3 {d} ", .{ catalog.len, catalog.len + tree.len });
    const inner = index ++ catalog ++ tree ++ "<</Type/Page/Contents 5 0 R>>";
    const pdf = std.fmt.comptimePrint(
        "%PDF-1.5\n4 0 obj\n<</Type/ObjStm/N 3/First {d}/Length {d}>>stream\n{s}\nendstream\nendobj\n",
        .{ index.len, inner.len, inner },
    );
    const content = "5 0 obj\n<</Length 28>>stream\nBT 12 0 0 12 0 0 Tm(inner)' ET\nendstream\nendobj\n";
    // Rows of type, offset or stream, index.
    const table = std.fmt.comptimePrint(
        "00000000 02000400 02000401 02000402 01000900 01{x:0>4}00",
        .{pdf.len},
    );
    const whole = pdf ++ content ++ std.fmt.comptimePrint(
        "6 0 obj\n<</Type/XRef/Size 6/W[1 2 1]/Root 1 0 R/Filter/ASCIIHexDecode/Length {d}>>stream\n{s}\nendstream\nendobj\nstartxref\n{d}\n%%EOF",
        .{ table.len, table, pdf.len + content.len },
    );
    try expectMarkdown("inner\n", whole);
}

const cjk_font = "<</Type/Font/Subtype/Type0/BaseFont/X/Encoding/Identity-H/DescendantFonts[<</Subtype/CIDFontType2/DW 1000>>]";

test "CJK through ToUnicode; without it the text is refused, not guessed" {
    const body = try stream("", "BT /F1 12 Tf 72 700 Td <000100020003> Tj ET");
    defer testing.allocator.free(body);
    const cmap = try stream("", "1 begincodespacerange <0000><FFFF> endcodespacerange " ++
        "3 beginbfchar <0001><65E5> <0002><672C> <0003><8A9E> endbfchar");
    defer testing.allocator.free(cmap);

    const mapped = try buildPdf(&.{ plain_page, body, cjk_font ++ "/ToUnicode 6 0 R>>", cmap }, "");
    defer testing.allocator.free(mapped);
    try expectMarkdown("日本語\n", mapped);

    const unmapped = try buildPdf(&.{ plain_page, body, cjk_font ++ ">>" }, "");
    defer testing.allocator.free(unmapped);
    try expectFailure(error.UnsupportedEncoding, unmapped, .{});
}

test "encrypted PDFs are refused, also when only a scan finds the trailer" {
    const pdf = try contentPdf("BT /F1 12 Tf (x) Tj ET", "/Encrypt<</Filter/Standard/V 1>>");
    defer testing.allocator.free(pdf);
    try expectFailure(error.EncryptedPdf, pdf, .{});

    const broken = try std.mem.replaceOwned(u8, testing.allocator, pdf, "startxref", "startxxxx");
    defer testing.allocator.free(broken);
    try expectFailure(error.EncryptedPdf, broken, .{});
}

const crypt = @import("pdf/crypt.zig");

/// `contentPdf` with its content and title encrypted.
fn encryptedPdf(writer: *const crypt.TestWriter, method: []const u8, content: []const u8) ![]u8 {
    const gpa = testing.allocator;
    const sealed = try writer.encrypt(gpa, 4, content);
    defer gpa.free(sealed);
    // The length is an object of its own, as many writers do it.
    const body = try std.fmt.allocPrint(gpa, "<</Length 7 0 R>>stream\n{s}\nendstream", .{sealed});
    defer gpa.free(body);
    const length = try std.fmt.allocPrint(gpa, "{d}", .{sealed.len});
    defer gpa.free(length);
    const title = try writer.encrypt(gpa, 6, "Sealed title");
    defer gpa.free(title);
    const info = try std.fmt.allocPrint(gpa, "<</Title<{x}>>>", .{title});
    defer gpa.free(info);
    const p = writer.params;
    const encrypt = try std.fmt.allocPrint(
        gpa,
        "<</Filter/Standard/V {d}/R {d}/Length {d}/P {d}/O<{x}>/U<{x}>/OE<{x}>/UE<{x}>{s}>>",
        .{ p.version, p.revision, p.key_bits, p.permissions, p.owner, p.user, p.owner_key, p.user_key, method },
    );
    defer gpa.free(encrypt);
    const trailer = try std.fmt.allocPrint(gpa, "/Info 6 0 R/Encrypt 8 0 R/ID[<{x}><00>]", .{p.id});
    defer gpa.free(trailer);
    return buildPdf(&.{ plain_page, body, helvetica, info, length, encrypt }, trailer);
}

test "encrypted PDFs open when the user or the owner password is empty" {
    const crypt_filter = "/CF<</StdCF<</CFM/{s}>>>>/StmF/StdCF/StrF/StdCF";
    inline for (.{
        .{ 1, 2, .rc4, "" },
        .{ 2, 3, .rc4, "" },
        .{ 4, 4, .rc4, "V2" },
        .{ 4, 4, .aes_128, "AESV2" },
        .{ 5, 5, .aes_256, "AESV3" },
        .{ 5, 6, .aes_256, "AESV3" },
    }) |case| {
        const method = if (case[3].len == 0) "" else std.fmt.comptimePrint(crypt_filter, .{case[3]});
        for ([_]crypt.TestWriter.Password{ .empty, .empty_owner, .secret }) |password| {
            var writer: crypt.TestWriter = undefined;
            writer.init(case[0], case[1], case[2], password);
            // Every length modulo 16, so that any last byte turns up.
            for (0..16) |spaces| {
                const pad: [16]u8 = @splat(' ');
                const content = try std.mem.concat(testing.allocator, u8, &.{ "BT /F1 12 Tf (sealed text) Tj ET", pad[0..spaces] });
                defer testing.allocator.free(content);
                const pdf = try encryptedPdf(&writer, method, content);
                defer testing.allocator.free(pdf);
                const broken = try std.mem.replaceOwned(u8, testing.allocator, pdf, "startxref", "startxxxx");
                defer testing.allocator.free(broken);
                for ([_][]const u8{ pdf, broken }) |file| {
                    if (password == .secret) {
                        try expectFailure(error.EncryptedPdf, file, .{});
                        continue;
                    }
                    var result = try extract(testing.allocator, file, .{});
                    defer result.deinit(testing.allocator);
                    try testing.expectEqualStrings("sealed text\n", result.markdown);
                    try testing.expectEqualStrings("Sealed title", result.title.?);
                }
            }
        }
    }
}

test "tables: aligned left, right and centered, with a hole, between paragraphs" {
    const pdf = try contentPdf(
        \\BT /F1 10 Tf 72 700 Td (A paragraph that comes before the table and is long.) Tj ET
        \\BT /F1 10 Tf 72 680 Td (Name) Tj 100 0 Td (Price) Tj 100 0 Td (In stock) Tj ET
        \\BT /F1 10 Tf 72 666 Td (Bolt) Tj 105 0 Td (1.50) Tj 100 0 Td (yes) Tj ET
        \\BT /F1 10 Tf 72 652 Td (Washer|ring) Tj 205 0 Td (no) Tj ET
        \\BT /F1 10 Tf 72 638 Td (Nut) Tj 99.44 0 Td (12.50) Tj 100 0 Td (yes) Tj -5 -12 Td (since May) Tj ET
        \\BT /F1 10 Tf 72 624 Td (Metric) Tj ET
        \\BT /F1 10 Tf 72 610 Td (Screw) Tj 99.44 0 Td (10.00) Tj 100 0 Td (yes) Tj ET
        \\BT /F1 10 Tf 72 590 Td (A paragraph that comes after the table and is long.) Tj ET
    , "");
    defer testing.allocator.free(pdf);
    try expectMarkdown(
        \\A paragraph that comes before the table and is long.
        \\
        \\| Name | Price | In stock |
        \\|---|---|---|
        \\| Bolt | 1.50 | yes |
        \\| Washer\|ring | | no |
        \\| Nut | 12.50 | yes since May |
        \\| Metric | | |
        \\| Screw | 10.00 | yes |
        \\
        \\A paragraph that comes after the table and is long.
        \\
    , pdf);
}

test "tables: gaps made of spaces, and a rotated page" {
    const spaces = try contentPdf(
        \\BT /F1 10 Tf 0 1 -1 0 300 72 Tm (a1        b1        c1) Tj 0 -14 Td (a2        b2        c2) Tj ET
    , "");
    defer testing.allocator.free(spaces);
    try expectMarkdown("| a1 | b1 | c1 |\n|---|---|---|\n| a2 | b2 | c2 |\n", spaces);
}

test "what is not a table stays text" {
    inline for (.{
        // One row only.
        .{ "BT /F1 10 Tf 72 700 Td (a) Tj 90 0 Td (b) Tj 90 0 Td (c) Tj ET", "a b c\n" },
        // Two rows of two.
        .{ "BT /F1 10 Tf 72 700 Td (From) Tj 90 0 Td (Me) Tj -90 -12 Td (To) Tj 90 0 Td (You) Tj ET", "From Me\nTo You\n" },
        // Nothing lines up.
        .{ "BT /F1 10 Tf 72 700 Td (aa) Tj 90 0 Td (bb) Tj 90 0 Td (cc) Tj " ++
            "-172 -12 Td (aa) Tj 82 0 Td (bb) Tj 108 0 Td (cc) Tj ET", "aa bb cc\naa bb cc\n" },
        // A list.
        .{ "BT /F1 10 Tf 72 700 Td (1.) Tj 25 0 Td (one) Tj -25 -12 Td (2.) Tj 25 0 Td (two) Tj " ++
            "-25 -12 Td (3.) Tj 25 0 Td (three) Tj ET", "1. one\n2. two\n3. three\n" },
        // Prose in two columns, drawn line by line.
        .{ "BT /F1 10 Tf 72 700 Td (this is the text of a left column) Tj 220 0 Td (and this is one of a right column) Tj " ++
            "-220 -12 Td (which goes on for some more lines) Tj 220 0 Td (that has nothing to do with the left) Tj " ++
            "-220 -12 Td (until it comes to an end at last.) Tj 220 0 Td (but is just as long as that one is.) Tj ET", "this is the text of a left column and this is one of a right column\n" ++
            "which goes on for some more lines that has nothing to do with the left\n" ++
            "until it comes to an end at last. but is just as long as that one is.\n" },
    }) |case| {
        const pdf = try contentPdf(case[0], "");
        defer testing.allocator.free(pdf);
        try expectMarkdown(case[1], pdf);
    }
}

test "scans and blank pages are not a success" {
    const image = "<</Type/XObject/Subtype/Image/Width 1/Height 1/Length 1>>stream\nx\nendstream";
    const page = "<</Type/Page/Contents 4 0 R/Resources<</Font<</F1 5 0 R>>/XObject<</Im0 6 0 R>>>>>>";
    for ([_][]const u8{ "q /Im0 Do Q", "q 612 0 0 792 0 0 cm /Im0 Do Q BT /F1 8 Tf (p. 1) Tj ET", "" }) |content| {
        const body = try stream("", content);
        defer testing.allocator.free(body);
        const pdf = try buildPdf(&.{ page, body, helvetica, image }, "");
        defer testing.allocator.free(pdf);
        try expectFailure(error.ImageOnlyPdf, pdf, .{});
    }

    const body = try stream("", "q 50 0 0 50 0 0 cm /Im0 Do Q BT /F1 20 Tf (Logo and title) Tj ET");
    defer testing.allocator.free(body);
    const pdf = try buildPdf(&.{ page, body, helvetica, image }, "");
    defer testing.allocator.free(pdf);
    try expectMarkdown("Logo and title\n", pdf);
}

test "text in Form XObjects, nested and with their own fonts; recursion ends" {
    const body = try stream("", "q /Fm0 Do Q");
    defer testing.allocator.free(body);
    const outer = try stream("/Subtype/Form/Matrix[1 0 0 1 0 100]/Resources<</Font<</G 5 0 R>>/XObject<</Fm1 7 0 R/Fm0 6 0 R>>>>", "BT /G 12 Tf (in a form) Tj ET /Fm1 Do /Fm0 Do");
    defer testing.allocator.free(outer);
    const inner = try stream("/Subtype/Form", "BT /G 12 Tf 0 -14 Td (nested) Tj ET");
    defer testing.allocator.free(inner);
    const pdf = try buildPdf(&.{
        "<</Type/Page/Contents 4 0 R/Resources<</XObject<</Fm0 6 0 R>>>>>>", body, helvetica, outer, inner,
    }, "");
    defer testing.allocator.free(pdf);
    var result = try extract(testing.allocator, pdf, .{});
    defer result.deinit(testing.allocator);
    try testing.expect(std.mem.startsWith(u8, result.markdown, "in a form\nnested\n"));
    try testing.expectEqual(15, std.mem.count(u8, result.markdown, "nested"));
}

test "a page whose content cannot be decoded fails the document" {
    const body = try stream("/Filter/FlateDecode", "\x78\x9cnot deflate data");
    defer testing.allocator.free(body);
    const pdf = try buildPdf(&.{ plain_page, body, helvetica }, "");
    defer testing.allocator.free(pdf);
    try expectFailure(error.InvalidPdf, pdf, .{});
    try expectFailure(error.InvalidPdf, "<html>not found</html>", .{});
    try expectFailure(error.InvalidPdf, "%PDF-1.4\n", .{});
}

test "a file cut off at any byte gives all of its text or an error" {
    const pdf = "%PDF-1.4\n" ++
        "1 0 obj\n<</Type/Catalog/Pages 2 0 R>>\nendobj\n" ++
        "2 0 obj\n<</Type/Pages/Count 2/Kids[3 0 R 4 0 R]>>\nendobj\n" ++
        "3 0 obj\n<</Type/Page/Contents 5 0 R/Resources<</Font<</F1 7 0 R>>>>>>\nendobj\n" ++
        "4 0 obj\n<</Type/Page/Contents[6 0 R]/Resources<</Font<</F1 7 0 R>>>>>>\nendobj\n" ++
        "5 0 obj\n<</Length 39>>stream\nBT /F1 12 Tf 72 700 Td (page one) Tj ET\nendstream\nendobj\n" ++
        "6 0 obj\n<</Length 39>>stream\nBT /F1 12 Tf 72 700 Td (\\214 two on) Tj ET\nendstream\nendobj\n" ++
        "7 0 obj\n<</Type/Font/Subtype/Type1/BaseFont/X/Encoding<</Differences[140/a]>>>>\nendobj\n" ++
        "trailer\n<</Root 1 0 R>>\n%%EOF\n";
    const whole = "page one\n\na two on\n";
    for (0..pdf.len + 1) |len| {
        errdefer std.debug.print("cut at {d} of {d}\n", .{ len, pdf.len });
        var result = extract(testing.allocator, pdf[0..len], .{}) catch |err| {
            try testing.expect(len < pdf.len);
            try testing.expect(err == error.InvalidPdf or err == error.ImageOnlyPdf);
            continue;
        };
        defer result.deinit(testing.allocator);
        try testing.expectEqualStrings(whole, result.markdown);
    }

    // With its end in place, a reference to nothing is an empty page.
    const cut = pdf[0..std.mem.indexOf(u8, pdf, "6 0 obj").?];
    try expectFailure(error.InvalidPdf, cut, .{});
    const ended = try std.mem.concat(testing.allocator, u8, &.{ cut, "startxref\n0\n%%EOF\n" });
    defer testing.allocator.free(ended);
    var result = try extract(testing.allocator, ended, .{});
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("page one\n", result.markdown);
}

test "limits: file size, one bomb, many streams, memory" {
    const small = try contentPdf("BT /F1 12 Tf (x) Tj ET", "");
    defer testing.allocator.free(small);
    try expectFailure(error.TooLarge, small, .{ .max_bytes = small.len - 1 });
    try expectFailure(error.TooLarge, small, .{ .max_decoded_bytes = 10 });
    try expectFailure(error.TooLarge, small, .{ .max_memory_bytes = 1000 });

    // 17 MiB from about 17 KB: within the total, but no text compresses so well.
    const zeros = try testing.allocator.alloc(u8, 17 * 1024 * 1024);
    defer testing.allocator.free(zeros);
    @memset(zeros, ' ');
    const bomb = try deflate(zeros);
    defer testing.allocator.free(bomb);
    const body = try stream("/Filter/FlateDecode", bomb);
    defer testing.allocator.free(body);
    const pdf = try buildPdf(&.{ plain_page, body, helvetica }, "");
    defer testing.allocator.free(pdf);
    try expectFailure(error.TooLarge, pdf, .{});

    // A form that draws itself twice doubles at every level.
    const page_body = try stream("", "/Fm0 Do");
    defer testing.allocator.free(page_body);
    const form = try stream("/Subtype/Form/Resources<</XObject<</Fm0 6 0 R>>>>", "/Fm0 Do /Fm0 Do /Fm0 Do /Fm0 Do");
    defer testing.allocator.free(form);
    const forms = try buildPdf(&.{
        "<</Type/Page/Contents 4 0 R/Resources<</XObject<</Fm0 6 0 R>>>>>>", page_body, helvetica, form,
    }, "");
    defer testing.allocator.free(forms);
    try expectFailure(error.TooLarge, forms, .{ .max_decoded_bytes = 1024 * 1024 });
}

test "running out of memory anywhere leaks nothing" {
    const pdf = try contentPdf("BT /F1 12 Tf 72 700 Td (some text) Tj ET", "/Info<</Title(T)/Author(A)>>");
    defer testing.allocator.free(pdf);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator, body: []const u8) !void {
            var result = try extract(gpa, body, .{});
            result.deinit(gpa);
        }
    }.run, .{pdf});
}
