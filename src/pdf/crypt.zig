//! The Standard Security Handler (ISO 32000-1, 7.6 and ISO 32000-2, 7.6.4) for
//! files that open without asking for a password. Pure.
//!
//! Only the empty password is tried, as user and as owner. A file that needs a
//! real one stays `error.EncryptedPdf`.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Md5 = std.crypto.hash.Md5;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Sha384 = std.crypto.hash.sha2.Sha384;
const Sha512 = std.crypto.hash.sha2.Sha512;
const Aes128 = std.crypto.core.aes.Aes128;
const Aes256 = std.crypto.core.aes.Aes256;

pub const Method = enum { identity, rc4, aes_128, aes_256 };

/// The /Encrypt dictionary, with references resolved.
pub const Params = struct {
    /// /V and /R.
    version: i64,
    revision: i64,
    /// /Length, in bits.
    key_bits: i64 = 40,
    /// /O, /U, /OE and /UE.
    owner: []const u8,
    user: []const u8,
    owner_key: []const u8 = "",
    user_key: []const u8 = "",
    /// /P. Written as a signed or an unsigned number.
    permissions: i64,
    encrypt_metadata: bool = true,
    /// First half of the trailer's /ID.
    id: []const u8,
    stream: Method,
    string: Method,
};

/// What pads a short password to 32 bytes, so all of an empty one.
const padding = "\x28\xBF\x4E\x5E\x4E\x75\x8A\x41\x64\x00\x4E\x56\xFF\xFA\x01\x08" ++
    "\x2E\x2E\x00\xB6\xD0\x68\x3E\x80\x2F\x0C\xA9\xFE\x64\x53\x69\x7A";

pub const Security = struct {
    key: [32]u8 = undefined,
    key_len: usize,
    stream: Method,
    string: Method,

    pub fn init(params: Params) error{EncryptedPdf}!Security {
        switch (params.version) {
            1, 2, 4 => {
                if (params.revision < 2 or params.revision > 4) return error.EncryptedPdf;
                return initMd5(params);
            },
            5 => {
                if (params.revision < 5 or params.revision > 6) return error.EncryptedPdf;
                return initSha(params);
            },
            // 3 was never published.
            else => return error.EncryptedPdf,
        }
    }

    /// Revisions 2 to 4.
    fn initMd5(params: Params) error{EncryptedPdf}!Security {
        if (params.owner.len < 32 or params.user.len < 32) return error.EncryptedPdf;
        const declared: usize = if (params.version == 1) 5 else @intCast(std.math.clamp(@divTrunc(params.key_bits, 8), 5, 16));
        // Writers disagree on where the length goes. The check against /U tells which one is right.
        for ([_]usize{ declared, 16, 5 }) |len| {
            if (fileKey(params, padding, len)) |key| return .withKey(params, &key, len);
            const password = userPassword(params, len);
            if (fileKey(params, &password, len)) |key| return .withKey(params, &key, len);
        }
        return error.EncryptedPdf;
    }

    /// Revisions 5 and 6: algorithm 2.A.
    fn initSha(params: Params) error{EncryptedPdf}!Security {
        if (params.user.len < 48) return error.EncryptedPdf;
        const user = params.user[0..48];
        const six = params.revision == 6;
        if (params.user_key.len >= 32 and std.mem.eql(u8, &passwordHash(six, user[32..40], ""), user[0..32]))
            return .withKey(params, &unwrapKey(passwordHash(six, user[40..48], ""), params.user_key[0..32]), 32);

        if (params.owner.len < 48 or params.owner_key.len < 32) return error.EncryptedPdf;
        const owner = params.owner[0..48];
        if (!std.mem.eql(u8, &passwordHash(six, owner[32..40], user), owner[0..32])) return error.EncryptedPdf;
        return .withKey(params, &unwrapKey(passwordHash(six, owner[40..48], user), params.owner_key[0..32]), 32);
    }

    fn withKey(params: Params, key: []const u8, len: usize) Security {
        var self: Security = .{ .key_len = len, .stream = params.stream, .string = params.string };
        @memcpy(self.key[0..len], key[0..len]);
        return self;
    }

    /// Algorithm 1. `number` and `generation` are of the indirect object the
    /// data is in. The caller owns the result.
    pub fn decrypt(self: *const Security, gpa: Allocator, method: Method, number: u32, generation: u16, data: []const u8) error{OutOfMemory}![]u8 {
        switch (method) {
            .identity => return gpa.dupe(u8, data),
            .rc4 => {
                const out = try gpa.dupe(u8, data);
                const key, const len = self.objectKey(number, generation, "");
                rc4(key[0..len], out);
                return out;
            },
            .aes_128 => {
                const key, _ = self.objectKey(number, generation, "sAlT");
                return cbcDecrypt(Aes128, gpa, key, data);
            },
            .aes_256 => return cbcDecrypt(Aes256, gpa, self.key, data),
        }
    }

    fn objectKey(self: *const Security, number: u32, generation: u16, salt: []const u8) struct { [16]u8, usize } {
        var h: Md5 = .init(.{});
        h.update(self.key[0..self.key_len]);
        h.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, number))[0..3]);
        h.update(std.mem.asBytes(&std.mem.nativeToLittle(u16, generation)));
        h.update(salt);
        return .{ h.finalResult(), @min(self.key_len + 5, 16) };
    }
};

/// Algorithm 2, then 4 or 5: the key, if `password` (padded) opens the file.
fn fileKey(params: Params, password: *const [32]u8, len: usize) ?[16]u8 {
    var h: Md5 = .init(.{});
    h.update(password);
    h.update(params.owner[0..32]);
    const permissions: u32 = @truncate(@as(u64, @bitCast(params.permissions)));
    h.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, permissions)));
    h.update(params.id);
    if (params.revision >= 4 and !params.encrypt_metadata) h.update("\xFF\xFF\xFF\xFF");
    var key = h.finalResult();
    if (params.revision >= 3) for (0..50) |_| Md5.hash(key[0..len], &key, .{});

    const expected = userEntry(params.revision, params.id, key[0..len]);
    // From revision 3 on, the second half is arbitrary.
    const checked: usize = if (params.revision == 2) 32 else 16;
    return if (std.mem.eql(u8, expected[0..checked], params.user[0..checked])) key else null;
}

fn userEntry(revision: i64, id: []const u8, key: []const u8) [32]u8 {
    var out = padding.*;
    if (revision == 2) {
        rc4(key, &out);
        return out;
    }
    var h: Md5 = .init(.{});
    h.update(padding);
    h.update(id);
    h.final(out[0..16]);
    for (0..20) |i| rc4Xor(key, @intCast(i), out[0..16]);
    return out;
}

/// Algorithm 7: the padded user password, as the empty owner password gives it.
fn userPassword(params: Params, len: usize) [32]u8 {
    const key = ownerKey(params.revision, len);
    var out = params.owner[0..32].*;
    if (params.revision == 2) {
        rc4(key[0..len], &out);
    } else {
        var i: u8 = 20;
        while (i > 0) : (i -= 1) rc4Xor(key[0..len], i - 1, &out);
    }
    return out;
}

/// Algorithm 3, steps a to d, for the empty owner password.
fn ownerKey(revision: i64, len: usize) [16]u8 {
    var key: [16]u8 = undefined;
    Md5.hash(padding, &key, .{});
    if (revision >= 3) for (0..50) |_| Md5.hash(key[0..len], &key, .{});
    return key;
}

/// The hash of the empty password: algorithm 2.B, or plain SHA-256 in revision 5.
fn passwordHash(revision_6: bool, salt: *const [8]u8, user: []const u8) [32]u8 {
    var h: Sha256 = .init(.{});
    h.update(salt);
    h.update(user);
    var k: [64]u8 = undefined;
    h.final(k[0..32]);
    if (!revision_6) return k[0..32].*;

    var k_len: usize = 32;
    var buffer: [64 * (64 + 48)]u8 = undefined;
    var round: usize = 1;
    while (true) : (round += 1) {
        const unit = k_len + user.len;
        const data = buffer[0 .. 64 * unit];
        for (0..64) |i| {
            @memcpy(data[i * unit ..][0..k_len], k[0..k_len]);
            @memcpy(data[i * unit + k_len ..][0..user.len], user);
        }
        cbcEncrypt(Aes128, k[0..16].*, k[16..32].*, data);
        // 256 is 1 modulo 3, so the digits add up to the same remainder.
        var sum: usize = 0;
        for (data[0..16]) |byte| sum += byte;
        k_len = switch (sum % 3) {
            0 => hashInto(Sha256, data, &k),
            1 => hashInto(Sha384, data, &k),
            else => hashInto(Sha512, data, &k),
        };
        if (round >= 64 and data[data.len - 1] <= round - 32) return k[0..32].*;
    }
}

fn hashInto(comptime Hash: type, data: []const u8, out: *[64]u8) usize {
    Hash.hash(data, out[0..Hash.digest_length], .{});
    return Hash.digest_length;
}

/// The file key in /UE or /OE: AES-256 in CBC mode, a zero IV and no padding.
fn unwrapKey(key: [32]u8, wrapped: *const [32]u8) [32]u8 {
    const aes = Aes256.initDec(key);
    var out: [32]u8 = undefined;
    aes.decrypt(out[0..16], wrapped[0..16]);
    aes.decrypt(out[16..32], wrapped[16..32]);
    for (out[16..32], wrapped[0..16]) |*byte, previous| byte.* ^= previous;
    return out;
}

fn rc4(key: []const u8, data: []u8) void {
    var s: [256]u8 = undefined;
    for (&s, 0..) |*slot, i| slot.* = @intCast(i);
    var j: u8 = 0;
    for (0..256) |i| {
        j = j +% s[i] +% key[i % key.len];
        std.mem.swap(u8, &s[i], &s[j]);
    }
    var i: u8 = 0;
    j = 0;
    for (data) |*byte| {
        i +%= 1;
        j +%= s[i];
        std.mem.swap(u8, &s[i], &s[j]);
        byte.* ^= s[s[i] +% s[j]];
    }
}

fn rc4Xor(key: []const u8, mask: u8, data: []u8) void {
    var changed: [16]u8 = undefined;
    for (changed[0..key.len], key) |*out, byte| out.* = byte ^ mask;
    rc4(changed[0..key.len], data);
}

/// `data` is whole blocks, encrypted in place.
fn cbcEncrypt(comptime Aes: type, key: [Aes.key_bits / 8]u8, iv: [16]u8, data: []u8) void {
    const aes = Aes.initEnc(key);
    var previous = iv;
    var i: usize = 0;
    while (i < data.len) : (i += 16) {
        const block = data[i..][0..16];
        for (block, previous) |*byte, p| byte.* ^= p;
        aes.encrypt(block, block);
        previous = block.*;
    }
}

/// The first block of `data` is the IV. A cut-off last block is dropped, and
/// padding that is wrong is kept, since filters ignore what follows their data.
fn cbcDecrypt(comptime Aes: type, gpa: Allocator, key: [Aes.key_bits / 8]u8, data: []const u8) error{OutOfMemory}![]u8 {
    const blocks = data.len / 16;
    if (blocks < 2) return gpa.alloc(u8, 0);
    const aes = Aes.initDec(key);
    var out = try gpa.alloc(u8, (blocks - 1) * 16);
    errdefer gpa.free(out);
    var i: usize = 0;
    while (i < out.len) : (i += 16) {
        aes.decrypt(out[i..][0..16], data[i + 16 ..][0..16]);
        for (out[i..][0..16], data[i..][0..16]) |*byte, previous| byte.* ^= previous;
    }
    const pad = out[out.len - 1];
    if (pad < 1 or pad > 16 or !std.mem.allEqual(u8, out[out.len - pad ..], pad)) return out;
    return gpa.realloc(out, out.len - pad);
}

/// Writes encrypted files for tests.
pub const TestWriter = struct {
    params: Params,
    security: Security,
    entries: [4][48]u8,

    pub const Password = enum { empty, empty_owner, secret };

    /// `self` must stay in place: `params` points into it.
    pub fn init(self: *TestWriter, version: i64, revision: i64, method: Method, password: Password) void {
        const testing_id = "0123456789abcdef";
        self.entries = @splat(@splat('s'));
        const o, const u, const oe, const ue = .{ &self.entries[0], &self.entries[1], &self.entries[2], &self.entries[3] };
        const long = revision >= 5;
        self.params = .{
            .version = version,
            .revision = revision,
            .key_bits = if (long) 256 else if (version == 1) 40 else 128,
            .owner = if (long) o else o[0..32],
            .user = if (long) u else u[0..32],
            .owner_key = oe[0..32],
            .user_key = ue[0..32],
            .permissions = -44,
            .id = testing_id,
            .stream = method,
            .string = method,
        };
        var key: [32]u8 = @splat('k');
        if (long) {
            const six = revision == 6;
            if (password == .empty) {
                u[0..32].* = passwordHash(six, u[32..40], "");
                ue[0..32].* = key;
                cbcEncrypt(Aes256, passwordHash(six, u[40..48], ""), @splat(0), ue[0..32]);
            } else if (password == .empty_owner) {
                o[0..32].* = passwordHash(six, o[32..40], u);
                oe[0..32].* = key;
                cbcEncrypt(Aes256, passwordHash(six, o[40..48], u), @splat(0), oe[0..32]);
            }
            self.security = .withKey(self.params, &key, 32);
            return;
        }
        const len: usize = if (version == 1) 5 else 16;
        const secret = ("secret" ++ padding)[0..32];
        if (password == .empty_owner) {
            o[0..32].* = secret.*;
            const owner = ownerKey(revision, len);
            if (revision == 2) rc4(owner[0..len], o[0..32]) else for (0..20) |i| rc4Xor(owner[0..len], @intCast(i), o[0..32]);
        }
        // The key does not depend on /U, so any first /U will do to compute it.
        var h: Md5 = .init(.{});
        h.update(if (password == .empty) padding else secret);
        h.update(o[0..32]);
        h.update(&.{ 0xD4, 0xFF, 0xFF, 0xFF });
        h.update(testing_id);
        h.final(key[0..16]);
        if (revision >= 3) for (0..50) |_| Md5.hash(key[0..len], key[0..16], .{});
        u[0..32].* = userEntry(revision, testing_id, key[0..len]);
        self.security = .withKey(self.params, &key, len);
    }

    /// Caller owns the result.
    pub fn encrypt(self: *const TestWriter, gpa: Allocator, number: u32, data: []const u8) ![]u8 {
        const method = self.params.stream;
        if (method == .rc4) return self.security.decrypt(gpa, .rc4, number, 0, data);
        const pad = 16 - data.len % 16;
        const out = try gpa.alloc(u8, 16 + data.len + pad);
        const iv: [16]u8 = "an iv of 16 byte".*;
        @memcpy(out[0..16], &iv);
        @memcpy(out[16..][0..data.len], data);
        @memset(out[16 + data.len ..], @intCast(pad));
        if (method == .aes_128) {
            const key, _ = self.security.objectKey(number, 0, "sAlT");
            cbcEncrypt(Aes128, key, iv, out[16..]);
        } else cbcEncrypt(Aes256, self.security.key, iv, out[16..]);
        return out;
    }
};

const testing = std.testing;

test "RC4 vectors" {
    var data = "Plaintext".*;
    rc4("Key", &data);
    try testing.expectEqualSlices(u8, "\xBB\xF3\x16\xE8\xD9\x40\xAF\x0A\xD3", &data);
    var wiki = "pedia".*;
    rc4("Wiki", &wiki);
    try testing.expectEqualSlices(u8, "\x10\x21\xBF\x04\x20", &wiki);
}

test "AES-CBC: a NIST vector, padding and short input" {
    // SP 800-38A, F.2.1.
    var key: [16]u8 = undefined;
    var iv: [16]u8 = undefined;
    var block: [16]u8 = undefined;
    var expected: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&key, "2b7e151628aed2a6abf7158809cf4f3c");
    _ = try std.fmt.hexToBytes(&iv, "000102030405060708090a0b0c0d0e0f");
    _ = try std.fmt.hexToBytes(&block, "6bc1bee22e409f96e93d7e117393172a");
    _ = try std.fmt.hexToBytes(&expected, "7649abac8119b246cee98e9b12e9197d");
    cbcEncrypt(Aes128, key, iv, &block);
    try testing.expectEqualSlices(u8, &expected, &block);

    var writer: TestWriter = undefined;
    writer.init(5, 6, .aes_256, .empty);
    for ([_]usize{ 0, 1, 15, 16, 17 }) |len| {
        const plain = "seventeen letters"[0..len];
        const sealed = try writer.encrypt(testing.allocator, 1, plain);
        defer testing.allocator.free(sealed);
        const opened = try writer.security.decrypt(testing.allocator, .aes_256, 1, 0, sealed);
        defer testing.allocator.free(opened);
        try testing.expectEqualStrings(plain, opened);
        const cut = try writer.security.decrypt(testing.allocator, .aes_256, 1, 0, sealed[0..15]);
        defer testing.allocator.free(cut);
        try testing.expectEqual(0, cut.len);
    }
}

test "the key of every revision, with an empty user or owner password only" {
    for ([_]struct { i64, i64, Method }{
        .{ 1, 2, .rc4 },     .{ 2, 3, .rc4 },     .{ 4, 4, .rc4 },
        .{ 4, 4, .aes_128 }, .{ 5, 5, .aes_256 }, .{ 5, 6, .aes_256 },
    }) |case| {
        var writer: TestWriter = undefined;
        for ([_]TestWriter.Password{ .empty, .empty_owner }) |password| {
            writer.init(case[0], case[1], case[2], password);
            const found = try Security.init(writer.params);
            try testing.expectEqualSlices(u8, writer.security.key[0..writer.security.key_len], found.key[0..found.key_len]);
        }
        writer.init(case[0], case[1], case[2], .secret);
        try testing.expectError(error.EncryptedPdf, Security.init(writer.params));

        writer.init(case[0], case[1], case[2], .empty);
        writer.params.user = writer.params.user[0..31];
        try testing.expectError(error.EncryptedPdf, Security.init(writer.params));
    }
}
