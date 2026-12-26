//! 国際化ドメイン名を、DNS に渡せる ASCII(`xn--`)へ直す。libidn2(LGPL)を使わないための自前実装。
//!
//! 変換は RFC 3492 の Punycode。その前にかける UTS #46 の正規化は、次に限る。
//! 大文字(ラテン・ギリシャ・キリル・アルメニア)、全角英数、半角カナ、分かれた濁点と半濁点、全角の句点、見えない文字。
//! ほかの互換文字(`ŉ` や `ϐ` など)はそのまま符号化する。IDNA が登録を認めない名前になり、名前解決で失敗する。

const std = @import("std");

pub const Error = error{InvalidHost};

const max_label_len = 63;
/// 末尾の `.` を含めたホスト名の最大長。
pub const max_host_len = 254;

/// URL のホストだけを ASCII に直した複製を返す。ユーザー情報・ポート・パスは元のまま残る。
/// ホストが ASCII なら、URL は 1 バイトも変わらない。戻り値は呼び出し側が解放する。
pub fn toAsciiUrl(gpa: std.mem.Allocator, url: []const u8) (Error || std.mem.Allocator.Error)![:0]u8 {
    const host = hostSlice(url);
    var buffer: [max_host_len]u8 = undefined;
    const ascii = try toAsciiHost(host, &buffer);
    const start = host.ptr - url.ptr;
    return std.mem.concatWithSentinel(gpa, u8, &.{ url[0..start], ascii, url[start + host.len ..] }, 0);
}

/// ASCII のホスト(IPv6 の `[...]` と既存の `xn--` を含む)は、大文字も含めてそのまま返す。
/// それ以外は小文字にそろえて `buffer` に書き、その範囲を返す。`%E4%BE%8B` の形も解いてから変換する。
pub fn toAsciiHost(host: []const u8, buffer: *[max_host_len]u8) Error![]const u8 {
    if (std.mem.startsWith(u8, host, "[") or (isAscii(u8, host) and std.mem.findScalar(u8, host, '%') == null)) return host;

    var out: std.ArrayList(u8) = .initBuffer(buffer);
    var label_buffer: [max_host_len]u21 = undefined;
    var label: std.ArrayList(u21) = .initBuffer(&label_buffer);
    var reader: Reader = .{ .rest = host };
    while (try reader.next()) |raw| {
        const cp = try normalize(raw) orelse continue;
        if (cp == '.') {
            try appendLabel(&out, label.items);
            out.appendBounded('.') catch return error.InvalidHost;
            label.clearRetainingCapacity();
        } else if (composeVoiced(label.getLastOrNull(), cp)) |composed| {
            label.items[label.items.len - 1] = composed;
        } else {
            label.appendBounded(cp) catch return error.InvalidHost;
        }
    }
    // `例え.jp.` のような末尾の `.` は正しい。
    if (label.items.len > 0 or out.items.len == 0) try appendLabel(&out, label.items);
    return out.items;
}

fn hostSlice(url: []const u8) []const u8 {
    const authority_start = if (std.mem.find(u8, url, "://")) |i|
        if (std.mem.findAny(u8, url[0..i], "/?#") == null) i + 3 else 0
    else
        0;
    const rest = url[authority_start..];
    const authority = rest[0 .. std.mem.findAny(u8, rest, "/?#") orelse rest.len];
    const host = authority[if (std.mem.findScalarLast(u8, authority, '@')) |i| i + 1 else 0..];
    if (std.mem.startsWith(u8, host, "[")) return host;
    return host[0 .. std.mem.findScalar(u8, host, ':') orelse host.len];
}

/// `%XX` と UTF-8 を解きながら、コードポイントを 1 つずつ読む。
const Reader = struct {
    rest: []const u8,

    fn next(self: *Reader) Error!?u21 {
        if (self.rest.len == 0) return null;
        var bytes: [4]u8 = undefined;
        bytes[0] = try self.byte();
        const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return error.InvalidHost;
        for (bytes[1..len]) |*b| b.* = try self.byte();
        return std.unicode.utf8Decode(bytes[0..len]) catch return error.InvalidHost;
    }

    fn byte(self: *Reader) Error!u8 {
        if (self.rest.len == 0) return error.InvalidHost;
        if (self.rest[0] != '%') {
            defer self.rest = self.rest[1..];
            return self.rest[0];
        }
        if (self.rest.len < 3) return error.InvalidHost;
        defer self.rest = self.rest[3..];
        const high = std.fmt.charToDigit(self.rest[1], 16) catch return error.InvalidHost;
        const low = std.fmt.charToDigit(self.rest[2], 16) catch return error.InvalidHost;
        return high << 4 | low;
    }
};

/// `step` が 2 の範囲は、大文字と小文字が交互に並ぶ。
const CaseRange = struct { first: u21, last: u21, step: u2 = 1, delta: u21 };

const case_ranges = [_]CaseRange{
    .{ .first = 'A', .last = 'Z', .delta = 32 },
    .{ .first = 0x00C0, .last = 0x00D6, .delta = 32 },
    .{ .first = 0x00D8, .last = 0x00DE, .delta = 32 },
    .{ .first = 0x0100, .last = 0x012E, .step = 2, .delta = 1 },
    .{ .first = 0x0134, .last = 0x0136, .step = 2, .delta = 1 },
    .{ .first = 0x0139, .last = 0x013D, .step = 2, .delta = 1 },
    .{ .first = 0x0141, .last = 0x0147, .step = 2, .delta = 1 },
    .{ .first = 0x014A, .last = 0x0176, .step = 2, .delta = 1 },
    .{ .first = 0x0179, .last = 0x017D, .step = 2, .delta = 1 },
    .{ .first = 0x0388, .last = 0x038A, .delta = 37 },
    .{ .first = 0x038E, .last = 0x038F, .delta = 63 },
    .{ .first = 0x0391, .last = 0x03A1, .delta = 32 },
    .{ .first = 0x03A3, .last = 0x03AB, .delta = 32 },
    .{ .first = 0x03D8, .last = 0x03EE, .step = 2, .delta = 1 },
    .{ .first = 0x0400, .last = 0x040F, .delta = 80 },
    .{ .first = 0x0410, .last = 0x042F, .delta = 32 },
    .{ .first = 0x0460, .last = 0x0480, .step = 2, .delta = 1 },
    .{ .first = 0x048A, .last = 0x04BE, .step = 2, .delta = 1 },
    .{ .first = 0x04C1, .last = 0x04CD, .step = 2, .delta = 1 },
    .{ .first = 0x04D0, .last = 0x052E, .step = 2, .delta = 1 },
    .{ .first = 0x0531, .last = 0x0556, .delta = 48 },
    .{ .first = 0x1E00, .last = 0x1E94, .step = 2, .delta = 1 },
    .{ .first = 0x1EA0, .last = 0x1EFE, .step = 2, .delta = 1 },
};

/// U+FF65 から U+FF9F までの半角カナに対応する文字。最後の 2 つは、前の文字に付く濁点と半濁点。
/// どれも UTF-8 で 3 バイト。
const halfwidth_kana =
    "・ヲァィゥェォャュョッーアイウエオカキクケコサシスセソタチツテトナニヌネノハヒフヘホマミムメモヤユヨラリルレロワン\u{3099}\u{309A}";

/// 無視してよい文字なら null を返す。
fn normalize(raw: u21) Error!?u21 {
    const cp: u21 = switch (raw) {
        0x3002, 0xFF61 => '.',
        0xFF01...0xFF5E => raw - 0xFF01 + '!',
        0xFF65...0xFF9F => std.unicode.utf8Decode3(halfwidth_kana[3 * (raw - 0xFF65) ..][0..3].*) catch unreachable,
        0x00AD, 0x200B, 0x2060, 0xFE00...0xFE0F, 0xFEFF => return null,
        0x0178 => 0x00FF,
        0x0386 => 0x03AC,
        0x038C => 0x03CC,
        0x04C0 => 0x04CF,
        0x1E9E => 0x00DF,
        // 合成が要る結合文字とハングル字母。合成せずに符号化すると、別の名前になる。
        0x0300...0x036F, 0x1100...0x11FF => return error.InvalidHost,
        else => raw,
    };
    switch (cp) {
        0...' ', '"', '#', '%', '/', ':', '<', '>', '?', '@', '[', '\\', ']', '^', '`', '{', '|', '}', 0x7F...0x9F => return error.InvalidHost,
        else => {},
    }
    for (case_ranges) |range| {
        if (cp >= range.first and cp <= range.last and (cp - range.first) % range.step == 0) return cp + range.delta;
    }
    return cp;
}

/// macOS のファイル名などでは、「が」が「か」と濁点に分かれている。
fn composeVoiced(previous: ?u21, mark: u21) ?u21 {
    const base = previous orelse return null;
    // カタカナは、ひらがなの 0x60 後ろに同じ順で並ぶ。
    const offset: u21 = if (base >= 0x30A1) 0x60 else 0;
    const kana = base - @min(base, offset);
    const is_h_row = kana >= 0x306F and kana <= 0x307B and (kana - 0x306F) % 3 == 0;
    return switch (mark) {
        0x3099 => switch (kana) {
            0x304B...0x3062 => if (kana % 2 == 1) base + 1 else null,
            0x3064, 0x3066, 0x3068, 0x309D => base + 1,
            0x3046 => base + 0x4E,
            0x308F...0x3092 => if (offset > 0) base + 8 else null,
            else => if (is_h_row) base + 1 else null,
        },
        0x309A => if (is_h_row) base + 2 else null,
        else => null,
    };
}

fn appendLabel(out: *std.ArrayList(u8), label: []const u21) Error!void {
    if (label.len == 0) return error.InvalidHost;
    const start = out.items.len;
    if (isAscii(u21, label)) {
        for (label) |cp| out.appendBounded(@intCast(cp)) catch return error.InvalidHost;
    } else {
        // `xn--` で始まるのに ASCII でないラベルは、二重に符号化されてしまう。
        if (std.mem.startsWith(u21, label, &.{ 'x', 'n', '-', '-' })) return error.InvalidHost;
        out.appendSliceBounded("xn--") catch return error.InvalidHost;
        encodePunycode(out, label) catch return error.InvalidHost;
    }
    if (out.items.len - start > max_label_len) return error.InvalidHost;
}

/// RFC 3492 の 6.3 節。ラベルは `max_host_len` 文字までなので、`delta` は u32 に収まる。
fn encodePunycode(out: *std.ArrayList(u8), label: []const u21) error{OutOfMemory}!void {
    var basic: u32 = 0;
    for (label) |cp| if (cp < 0x80) {
        try out.appendBounded(@intCast(cp));
        basic += 1;
    };
    if (basic > 0) try out.appendBounded('-');

    var n: u32 = 0x80;
    var delta: u32 = 0;
    var bias: u32 = 72;
    var handled = basic;
    while (handled < label.len) {
        var next: u32 = std.math.maxInt(u32);
        for (label) |cp| if (cp >= n) {
            next = @min(next, cp);
        };
        delta += (next - n) * (handled + 1);
        n = next;
        for (label) |cp| {
            if (cp < n) delta += 1;
            if (cp != n) continue;
            var q = delta;
            var k: u32 = 36;
            while (true) : (k += 36) {
                const t = std.math.clamp(k -| bias, 1, 26);
                if (q < t) break;
                try out.appendBounded(digit(t + (q - t) % (36 - t)));
                q = (q - t) / (36 - t);
            }
            try out.appendBounded(digit(q));
            bias = adapt(delta, handled + 1, handled == basic);
            delta = 0;
            handled += 1;
        }
        delta += 1;
        n += 1;
    }
}

fn adapt(first_delta: u32, count: u32, first: bool) u32 {
    var delta = first_delta / @as(u32, if (first) 700 else 2);
    delta += delta / count;
    var k: u32 = 0;
    while (delta > 35 * 26 / 2) : (k += 36) delta /= 35;
    return k + 36 * delta / (delta + 38);
}

fn digit(value: u32) u8 {
    return "abcdefghijklmnopqrstuvwxyz0123456789"[value];
}

fn isAscii(comptime T: type, text: []const T) bool {
    for (text) |unit| if (unit >= 0x80) return false;
    return true;
}

const testing = std.testing;

fn expectHost(expected: []const u8, host: []const u8) !void {
    var buffer: [max_host_len]u8 = undefined;
    try testing.expectEqualStrings(expected, try toAsciiHost(host, &buffer));
}

test "日本語などのホストを Punycode にする" {
    for ([_][2][]const u8{
        .{ "例え.jp", "xn--r8jz45g.jp" },
        .{ "日本語.jp", "xn--wgv71a119e.jp" },
        .{ "www.総務省.jp", "www.xn--lhr645fjve.jp" },
        .{ "山﨑.jp", "xn--rht4187a.jp" },
        .{ "日本語.jp.", "xn--wgv71a119e.jp." },
        .{ "%E6%97%A5%E6%9C%AC%E8%AA%9E.jp", "xn--wgv71a119e.jp" },
        .{ "한국.kr", "xn--3e0b707e.kr" },
        .{ "straße.de", "xn--strae-oqa.de" },
        .{ "💩.la", "xn--ls8h.la" },
        // RFC 3492 の 7.1 節 (L)
        .{ "3年b組金八先生", "xn--3b-ww4c5e180e575a65lsy2b" },
    }) |case| try expectHost(case[1], case[0]);
}

test "変換の前に、大文字・全角・半角カナ・濁点・見えない文字をそろえる" {
    for ([_][2][]const u8{
        .{ "MiXeD-例え.JP", "xn--mixed--u53ep00u.jp" },
        .{ "BÜCHER.example", "xn--bcher-kva.example" },
        .{ "ΑΘΉΝΑ.gr", "xn--jxafb0a0a.gr" },
        .{ "ПРИМЕР.ИСПЫТАНИЕ", "xn--e1afmkfd.xn--80akhbyknj4f" },
        .{ "ｅｘａｍｐｌｅ。ＪＰ", "example.jp" },
        .{ "日本語｡jp", "xn--wgv71a119e.jp" },
        .{ "ﾄﾞﾒｲﾝ.jp", "xn--eckwd4c7c.jp" },
        .{ "ハ\u{309A}ン.jp", "xn--odk8c.jp" },
        .{ "か\u{3099}き.jp", "xn--v8jc.jp" },
        .{ "\u{FEFF}日本\u{200B}語.jp", "xn--wgv71a119e.jp" },
    }) |case| try expectHost(case[1], case[0]);
}

test "ASCII のホストは複製もせずに返す" {
    for ([_][]const u8{ "Example.COM", "xn--wgv71a119e.jp", "XN--WGV71A119E.jp", "127.0.0.1", "[::1]", "[fe80::1%25eth0]", "a_b.example", "" }) |host| {
        var buffer: [max_host_len]u8 = undefined;
        const ascii = try toAsciiHost(host, &buffer);
        try testing.expectEqual(host.ptr, ascii.ptr);
        try testing.expectEqual(host.len, ascii.len);
    }
    try expectHost("xn--wgv71a119e.xn--p8j9a0d9c9a", "日本語.xn--p8j9a0d9c9a");
}

test "壊れたホストを拒否する" {
    var buffer: [max_host_len]u8 = undefined;
    for ([_][]const u8{
        "\xff\xfe.jp", // UTF-8 ではない
        "日本\xe8\xaa", // 途中で切れている
        "\xc0\xaf.jp", // 冗長な符号化
        "\xed\xa0\x80.jp", // サロゲート
        "%E6%97.jp",
        "日本語%.jp",
        "日本語%zz.jp",
        "日本語%2Fevil.jp",
        "日本語%00.jp",
        "日本語／evil.jp",
        "日本語＠evil.jp",
        "日本語 .jp",
        "日本語..jp",
        "。jp",
        "\u{200B}",
        "xn--日本語.jp",
        "e\u{301}.example",
    }) |host| try testing.expectError(error.InvalidHost, toAsciiHost(host, &buffer));
}

test "DNS の長さの上限を守る" {
    var buffer: [max_host_len]u8 = undefined;
    var label: std.ArrayList(u8) = .empty;
    defer label.deinit(testing.allocator);
    // `あ` を並べたラベルは、57 文字で上限の 63 バイトになる。
    for (0..57) |_| try label.appendSlice(testing.allocator, "あ");
    try testing.expectEqual(max_label_len, (try toAsciiHost(label.items, &buffer)).len);
    for (0..400) |_| {
        try label.appendSlice(testing.allocator, "あ");
        try testing.expectError(error.InvalidHost, toAsciiHost(label.items, &buffer));
    }

    // 変換後は 1 段が 15 バイトで、16 段と `jp` で 242 バイトになる。
    label.clearRetainingCapacity();
    for (0..16) |_| try label.appendSlice(testing.allocator, "日本語.");
    try label.appendSlice(testing.allocator, "jp");
    try testing.expectEqual(242, (try toAsciiHost(label.items, &buffer)).len);
    try label.appendSlice(testing.allocator, ".日本語");
    try testing.expectError(error.InvalidHost, toAsciiHost(label.items, &buffer));
}

test "URL はホストだけを書き換える" {
    const gpa = testing.allocator;
    for ([_][2][]const u8{
        .{ "https://日本語.jp", "https://xn--wgv71a119e.jp" },
        .{ "https://日本語.jp:8443/パス?q=値#節", "https://xn--wgv71a119e.jp:8443/パス?q=値#節" },
        .{ "https://user:p@日本語.jp/@x", "https://user:p@xn--wgv71a119e.jp/@x" },
        .{ "http://例え.jp?u=http://日本語.jp/", "http://xn--r8jz45g.jp?u=http://日本語.jp/" },
        .{ "日本語.jp/a?u=http://b/", "xn--wgv71a119e.jp/a?u=http://b/" },
        .{ "https://Example.com:443/日本語", "https://Example.com:443/日本語" },
        .{ "http://[::1]:9/", "http://[::1]:9/" },
        .{ "", "" },
    }) |case| {
        const ascii = try toAsciiUrl(gpa, case[0]);
        defer gpa.free(ascii);
        try testing.expectEqualStrings(case[1], ascii);
    }
    try testing.expectError(error.InvalidHost, toAsciiUrl(gpa, "http://\xff.jp/"));
    try testing.expectError(error.InvalidHost, toAsciiUrl(gpa, "http://user@日本語..jp/"));
}
