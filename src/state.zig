//! `--state-file` の読み書き。Playwright の `storageState` と同じ JSON の `cookies` を扱う。
//! Cookie はログインそのものなので、値を誤りの報告やログに載せず、使ったメモリは消してから返す。

const std = @import("std");
const hostOf = @import("url.zig").hostOf;
const isWithin = @import("url.zig").isWithin;
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const max_bytes = 4 << 20;
/// 西暦 9999 年の終わり。これを越える期限は壊れた値とみなす。
const max_expires = 253_402_300_799;

pub const SameSite = enum { Strict, Lax, None };

pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    /// 先頭が `.` ならサブドメインにも送る。なければそのホストだけに送る。
    domain: []const u8,
    path: []const u8 = "/",
    /// Unix 時刻の秒。null はセッション Cookie。
    expires: ?i64 = null,
    http_only: bool = false,
    secure: bool = false,
    same_site: SameSite = .Lax,
    /// 分割 Cookie(CHIPS)が結び付くサイト。例: `https://example.com`
    partition_site: ?[]const u8 = null,
    cross_site_ancestor: bool = false,

    fn validate(cookie: Cookie) error{InvalidCookie}!void {
        if (cookie.name.len == 0 or std.mem.findScalar(u8, cookie.name, '=') != null) return error.InvalidCookie;
        // 制御文字と `;` は、ヘッダや隣の Cookie へのはみ出しになる。空白や引用符はブラウザも受け入れる。
        for ([_][]const u8{ cookie.name, cookie.value, cookie.domain, cookie.path, cookie.partition_site orelse "" }) |text| {
            for (text) |byte| if (std.ascii.isControl(byte) or byte == ';') return error.InvalidCookie;
        }
        if (std.mem.trimStart(u8, cookie.domain, ".").len == 0) return error.InvalidCookie;
        if (!std.mem.startsWith(u8, cookie.path, "/")) return error.InvalidCookie;
        if (cookie.expires) |at| if (at <= 0 or at > max_expires) return error.InvalidCookie;
    }

    fn expired(cookie: Cookie, now: i64) bool {
        return if (cookie.expires) |at| at < now else false;
    }

    /// ドメイン、パス、`secure`、分割先が合い、`target` を直接開くときに送られるか。
    fn sentTo(cookie: Cookie, target: Target) bool {
        if (cookie.secure and !target.https) return false;
        if (cookie.partition_site) |site| {
            const top = Target.parse(site) orelse return false;
            if (cookie.cross_site_ancestor or top.https != target.https or !isWithin(target.host, top.host)) return false;
        }
        if (std.mem.cutPrefix(u8, cookie.domain, ".")) |parent| {
            const same = std.ascii.eqlIgnoreCase(target.host, parent);
            // IP アドレスにサブドメインはない。
            if (!same and (target.is_ip or !isWithin(target.host, parent))) return false;
        } else if (!std.ascii.eqlIgnoreCase(target.host, std.mem.trim(u8, cookie.domain, "[]"))) return false;
        const rest = std.mem.cutPrefix(u8, target.path, cookie.path) orelse return false;
        return rest.len == 0 or rest[0] == '/' or std.mem.endsWith(u8, cookie.path, "/");
    }

    /// curl の中での同じ Cookie。curl は分割先を持たず、パスの終わりの `/` を落とす。
    fn sameJarSlot(a: Cookie, b: Cookie) bool {
        return std.mem.eql(u8, a.name, b.name) and std.ascii.eqlIgnoreCase(a.domain, b.domain) and
            std.mem.eql(u8, std.mem.trimEnd(u8, a.path, "/"), std.mem.trimEnd(u8, b.path, "/"));
    }

    fn sameSlot(a: Cookie, b: Cookie) bool {
        return std.mem.eql(u8, a.name, b.name) and std.ascii.eqlIgnoreCase(a.domain, b.domain) and
            std.mem.eql(u8, a.path, b.path) and std.mem.eql(u8, a.partition_site orelse "", b.partition_site orelse "");
    }
};

/// 1 回の HTTP 取得で curl に預ける Cookie と、その前後で curl が持っていた一覧。
/// curl は受け取れない Cookie を黙って捨てるので、預けた一覧ではなく `before` と比べる。
pub const Jar = struct {
    /// `State.jarCookies` で作る。
    sent: []const Cookie,
    before: State,
    after: State,

    pub fn init(gpa: Allocator, sent: []const Cookie) Allocator.Error!Jar {
        var before: State = try .init(gpa);
        errdefer before.deinit();
        return .{ .sent = sent, .before = before, .after = try .init(gpa) };
    }

    pub fn deinit(jar: *Jar) void {
        jar.before.deinit();
        jar.after.deinit();
    }
};

const Target = struct {
    https: bool,
    host: []const u8,
    path: []const u8,
    is_ip: bool,

    fn parse(url: []const u8) ?Target {
        const https = std.ascii.startsWithIgnoreCase(url, "https://");
        if (!https and !std.ascii.startsWithIgnoreCase(url, "http://")) return null;
        const host = hostOf(url) orelse return null;
        const rest = url[if (https) "https://".len else "http://".len..];
        const tail = rest[std.mem.findAny(u8, rest, "/?#") orelse rest.len ..];
        const path = tail[0 .. std.mem.findAny(u8, tail, "?#") orelse tail.len];
        const is_ip = if (Io.net.IpAddress.parse(host, 0)) |_| true else |_| false;
        return .{ .https = https, .host = host, .path = if (path.len == 0) "/" else path, .is_ip = is_ip };
    }
};

pub const LoadError = error{
    FileNotFound,
    AccessDenied,
    /// パスの末尾がシンボリックリンク。
    SymlinkRefused,
    NotRegularFile,
    TooLarge,
    ReadFailed,
    /// JSON でないか、`storageState` の形をしていない。
    InvalidState,
    InvalidCookie,
} || Allocator.Error;

pub const SaveError = error{ AccessDenied, TooLarge, WriteFailed } || Allocator.Error;

pub const State = struct {
    vault: *Vault,
    cookies: std.ArrayList(Cookie) = .empty,
    /// `origins` の JSON そのまま。localStorage は使わないが、保存で失わないように持ち回る。
    origins: []const u8 = "[]",

    pub fn init(gpa: Allocator) Allocator.Error!State {
        return .{ .vault = try .create(gpa) };
    }

    /// 読んだファイルと Cookie のメモリを消してから返す。
    pub fn deinit(state: *State) void {
        state.vault.destroy();
        state.* = undefined;
    }

    /// 同じ名前・ドメイン・パスの Cookie を置き換える。期限切れなら消すだけ。文字列は複製する。
    pub fn put(state: *State, cookie: Cookie, now: i64) (error{InvalidCookie} || Allocator.Error)!void {
        try cookie.validate();
        const arena = state.vault.arena.allocator();
        var copy = cookie;
        copy.name = try arena.dupe(u8, cookie.name);
        copy.value = try arena.dupe(u8, cookie.value);
        copy.domain = try arena.dupe(u8, cookie.domain);
        copy.path = try arena.dupe(u8, cookie.path);
        if (cookie.partition_site) |site| copy.partition_site = try arena.dupe(u8, site);
        try state.cookies.ensureUnusedCapacity(arena, 1);
        for (state.cookies.items, 0..) |old, i| if (old.sameSlot(cookie)) {
            _ = state.cookies.orderedRemove(i);
            break;
        };
        if (!cookie.expired(now)) state.cookies.appendAssumeCapacity(copy);
    }

    /// `url` に送る Cookie をすべて外す。取得後の一覧を `put` する前に呼ぶと、サイトが消した Cookie が残らない。
    pub fn dropFor(state: *State, url: []const u8) void {
        const target = Target.parse(url) orelse return;
        var kept: usize = 0;
        for (state.cookies.items) |cookie| if (!cookie.sentTo(target)) {
            state.cookies.items[kept] = cookie;
            kept += 1;
        };
        state.cookies.shrinkRetainingCapacity(kept);
    }

    /// `url` に送る `Cookie` ヘッダの値。送るものがなければ null。返り値は `freeSecret` で返す。
    /// `url` のホストは Punycode にしておくこと。リダイレクト先の分は、その URL で作り直す。
    pub fn cookieHeader(state: State, gpa: Allocator, url: []const u8, now: i64) Allocator.Error!?[]u8 {
        const matched = try state.matching(gpa, url, now);
        defer gpa.free(matched);
        if (matched.len == 0) return null;
        var len = 2 * (matched.len - 1);
        for (matched) |cookie| len += cookie.name.len + 1 + cookie.value.len;
        // 長さを先に決める。伸ばすと、消されない写しが残る。
        const header = try gpa.alloc(u8, len);
        var out: Io.Writer = .fixed(header);
        for (matched, 0..) |cookie, i| {
            out.print("{s}{s}={s}", .{ if (i == 0) "" else "; ", cookie.name, cookie.value }) catch unreachable;
        }
        return header;
    }

    /// `url` に送る Cookie を CDP の `Storage.setCookies` に渡す形にする。文字列は `state` と `url` を指す。
    pub fn cdpCookies(state: State, gpa: Allocator, url: []const u8, now: i64) Allocator.Error![]CdpCookie {
        const matched = try state.matching(gpa, url, now);
        defer gpa.free(matched);
        const out = try gpa.alloc(CdpCookie, matched.len);
        for (out, matched) |*param, cookie| param.* = .{ .cookie = cookie, .url = url };
        return out;
    }

    /// HTTP の取得で curl に預ける Cookie。リダイレクト先の分も選べるように、`url` に送らないものも含める。
    /// curl は分割先を覚えないので、分割 Cookie は `url` に送るものだけにする。文字列は `state` を指す。
    pub fn jarCookies(state: State, gpa: Allocator, url: []const u8, now: i64) Allocator.Error![]Cookie {
        const target = Target.parse(url);
        var out: std.ArrayList(Cookie) = .empty;
        errdefer out.deinit(gpa);
        for (state.cookies.items) |cookie| {
            if (cookie.expired(now)) continue;
            if (cookie.partition_site != null and (target == null or !cookie.sentTo(target.?))) continue;
            try out.append(gpa, cookie);
        }
        return out.toOwnedSlice(gpa);
    }

    /// `jar` の取得で変わった分だけを移す。並行するほかの取得が変えた Cookie には触れない。変えたら true。
    pub fn absorb(state: *State, jar: Jar, now: i64) Allocator.Error!bool {
        var changed = false;
        for (jar.before.cookies.items) |old| {
            if (jar.after.findInJar(old) != null) continue;
            state.removeFromJar(old);
            changed = true;
        }
        for (jar.after.cookies.items) |new| {
            if (jar.before.findInJar(new)) |old| {
                if (std.mem.eql(u8, old.value, new.value) and old.expires == new.expires and
                    old.secure == new.secure and old.http_only == new.http_only) continue;
            }
            var cookie = new;
            // curl が覚えない項目は、預けたときの値を引き継ぐ。
            for (jar.sent) |known| if (known.sameJarSlot(new)) {
                cookie.path = known.path;
                cookie.same_site = known.same_site;
                cookie.partition_site = known.partition_site;
                cookie.cross_site_ancestor = known.cross_site_ancestor;
                break;
            };
            state.put(cookie, now) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidCookie => unreachable, // `jar.after` に入れるときに確かめている。
            };
            changed = true;
        }
        return changed;
    }

    fn findInJar(state: State, wanted: Cookie) ?Cookie {
        for (state.cookies.items) |cookie| if (cookie.sameJarSlot(wanted)) return cookie;
        return null;
    }

    fn removeFromJar(state: *State, gone: Cookie) void {
        for (state.cookies.items, 0..) |cookie, i| if (cookie.sameJarSlot(gone)) {
            _ = state.cookies.orderedRemove(i);
            return;
        };
    }

    /// RFC 6265 の順、つまりパスの長いものから並べる。
    fn matching(state: State, gpa: Allocator, url: []const u8, now: i64) Allocator.Error![]Cookie {
        var out: std.ArrayList(Cookie) = .empty;
        errdefer out.deinit(gpa);
        if (Target.parse(url)) |target| for (state.cookies.items) |cookie| {
            if (!cookie.expired(now) and cookie.sentTo(target)) try out.append(gpa, cookie);
        };
        std.mem.sort(Cookie, out.items, {}, struct {
            fn longerPath(_: void, a: Cookie, b: Cookie) bool {
                return a.path.len > b.path.len;
            }
        }.longerPath);
        return out.toOwnedSlice(gpa);
    }
};

/// JSON にすると CDP の `Network.CookieParam` になる。
pub const CdpCookie = struct {
    cookie: Cookie,
    url: []const u8,

    pub fn jsonStringify(param: CdpCookie, js: anytype) !void {
        const cookie = param.cookie;
        try js.beginObject();
        inline for (.{ "name", "value", "path", "secure" }) |name| {
            try js.objectField(name);
            try js.write(@field(cookie, name));
        }
        try js.objectField("httpOnly");
        try js.write(cookie.http_only);
        // `domain` を渡すとサブドメインにも送られるので、ホスト限定の Cookie は URL で渡す。
        const to_subdomains = std.mem.startsWith(u8, cookie.domain, ".");
        try js.objectField(if (to_subdomains) "domain" else "url");
        try js.write(if (to_subdomains) cookie.domain else param.url);
        // Chrome は `secure` のない `SameSite=None` を拒む。
        if (cookie.secure or cookie.same_site != .None) {
            try js.objectField("sameSite");
            try js.write(cookie.same_site);
        }
        if (cookie.expires) |at| {
            try js.objectField("expires");
            try js.write(at);
        }
        if (cookie.partition_site) |site| {
            try js.objectField("partitionKey");
            try js.write(.{ .topLevelSite = site, .hasCrossSiteAncestor = cookie.cross_site_ancestor });
        }
        try js.endObject();
    }
};

pub fn freeSecret(gpa: Allocator, secret: []u8) void {
    std.crypto.secureZero(u8, secret);
    gpa.free(secret);
}

/// シンボリックリンクをたどらずに開く。
fn openPlain(io: Io, dir: Io.Dir, path: []const u8) !Io.File {
    if (comptime sys.os == .windows) return dir.openFile(io, path, .{ .follow_symlinks = false });
    // NONBLOCK がないと、相手のいない FIFO を開いたところで止まる。
    const fd = try std.posix.openat(dir.handle, path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true, .NOCTTY = true }, 0);
    return .{ .handle = fd, .flags = .{ .nonblocking = true } };
}

/// 期限切れの Cookie を除いて読む。1 つでも読めない Cookie があれば、全体を失敗にする。
pub fn loadCookies(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, now: i64) LoadError!State {
    const file = openPlain(io, dir, path) catch |err| return switch (err) {
        error.FileNotFound => error.FileNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.SymLinkLoop => error.SymlinkRefused,
        error.NoDevice, error.IsDir => error.NotRegularFile,
        else => error.ReadFailed,
    };
    defer file.close(io);
    const stat = file.stat(io) catch return error.ReadFailed;
    if (stat.kind != .file) return error.NotRegularFile;
    if (stat.size > max_bytes) return error.TooLarge;

    var state: State = try .init(gpa);
    errdefer state.deinit();
    const arena = state.vault.arena.allocator();
    const text = try arena.alloc(u8, @intCast(stat.size));
    const len = file.readPositionalAll(io, text, 0) catch return error.ReadFailed;

    const wire = std.json.parseFromSliceLeaky(WireState(f64), arena, text[0..len], .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidState,
    };
    state.origins = wire.origins.text;
    for (wire.cookies) |cookie| try state.put(.{
        .name = cookie.name,
        .value = cookie.value,
        .domain = cookie.domain,
        .path = cookie.path,
        .expires = if (cookie.expires == -1 or cookie.expires == 0)
            null
        else if (cookie.expires >= 1 and cookie.expires <= max_expires)
            @trunc(cookie.expires)
        else
            return error.InvalidCookie,
        .http_only = cookie.httpOnly,
        .secure = cookie.secure,
        .same_site = for (std.enums.values(SameSite)) |known| {
            if (std.ascii.eqlIgnoreCase(cookie.sameSite, @tagName(known))) break known;
        } else return error.InvalidCookie,
        .partition_site = cookie.partitionKey,
        .cross_site_ancestor = cookie._crHasCrossSiteAncestor orelse false,
    }, now);
    return state;
}

/// 期限切れの Cookie を除いて書く。途中で失敗しても、元のファイルはそのまま残る。
pub fn saveCookies(state: State, gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, now: i64) SaveError!void {
    const vault: *Vault = try .create(gpa);
    defer vault.destroy();
    const arena = vault.arena.allocator();

    var cookies: std.ArrayList(WireCookie(i64)) = .empty;
    for (state.cookies.items) |cookie| if (!cookie.expired(now)) try cookies.append(arena, .{
        .name = cookie.name,
        .value = cookie.value,
        .domain = cookie.domain,
        .path = cookie.path,
        .expires = cookie.expires orelse -1,
        .httpOnly = cookie.http_only,
        .secure = cookie.secure,
        .sameSite = @tagName(cookie.same_site),
        .partitionKey = cookie.partition_site,
        ._crHasCrossSiteAncestor = if (cookie.partition_site != null) cookie.cross_site_ancestor else null,
    });
    const wire: WireState(i64) = .{ .cookies = cookies.items, .origins = .{ .text = state.origins } };
    const text = try std.json.Stringify.valueAlloc(arena, wire, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
    if (text.len > max_bytes) return error.TooLarge;

    var suffix: [8]u8 = undefined;
    io.random(&suffix);
    const tmp_path = try std.fmt.allocPrint(arena, "{s}.{x}.tmp", .{ path, &suffix });
    const private = sys.private_file;
    // `exclusive` は O_EXCL なので、先に置かれたリンクやファイルには書かない。
    const file = dir.createFile(io, tmp_path, .{ .exclusive = true, .permissions = private }) catch |err| return saveError(err);
    errdefer dir.deleteFile(io, tmp_path) catch {};
    {
        defer file.close(io);
        // umask が厳しすぎると、次に自分で読めなくなる。
        file.setPermissions(io, private) catch |err| return saveError(err);
        file.writeStreamingAll(io, text) catch |err| return saveError(err);
        file.sync(io) catch |err| return saveError(err);
    }
    dir.rename(tmp_path, dir, path, io) catch |err| return saveError(err);
}

fn saveError(err: anyerror) SaveError {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        else => error.WriteFailed,
    };
}

/// ファイルの形。知らない項目は、黙って捨てずに失敗にする。Playwright は期限を小数で書く。
fn WireState(comptime Expires: type) type {
    return struct { cookies: []const WireCookie(Expires), origins: RawArray = .{ .text = "[]" } };
}

fn WireCookie(comptime Expires: type) type {
    return struct {
        name: []const u8,
        value: []const u8,
        domain: []const u8,
        path: []const u8,
        expires: Expires,
        httpOnly: bool,
        secure: bool,
        sameSite: []const u8,
        partitionKey: ?[]const u8 = null,
        _crHasCrossSiteAncestor: ?bool = null,
    };
}

/// 中身を読まずに持ち回る JSON の配列。
const RawArray = struct {
    text: []const u8,

    pub fn jsonParse(_: Allocator, source: *std.json.Scanner, _: std.json.ParseOptions) !RawArray {
        if (try source.peekNextTokenType() != .array_begin) return error.UnexpectedToken;
        const start = source.cursor;
        try source.skipValue();
        return .{ .text = source.input[start..source.cursor] };
    }

    pub fn jsonStringify(raw: RawArray, js: anytype) !void {
        try js.beginWriteRaw();
        try js.writer.writeAll(raw.text);
        js.endWriteRaw();
    }
};

/// 返すメモリを必ず消す arena。JSON の読み書きの途中でできた写しも残らない。
const Vault = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,

    fn create(gpa: Allocator) Allocator.Error!*Vault {
        const vault = try gpa.create(Vault);
        vault.* = .{ .gpa = gpa, .arena = .init(.{ .ptr = vault, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } }) };
        return vault;
    }

    fn destroy(vault: *Vault) void {
        vault.arena.deinit();
        vault.gpa.destroy(vault);
    }

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const vault: *Vault = @ptrCast(@alignCast(context));
        return vault.gpa.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const vault: *Vault = @ptrCast(@alignCast(context));
        // 縮めると、手放した後ろの部分を消せない。
        return new_len >= memory.len and vault.gpa.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const vault: *Vault = @ptrCast(@alignCast(context));
        std.crypto.secureZero(u8, memory);
        vault.gpa.rawFree(memory, alignment, ret_addr);
    }
};

const testing = std.testing;
const test_now = 1_800_000_000;

fn cookieJson(comptime fields: []const u8) []const u8 {
    return "{\"cookies\":[{\"name\":\"n\",\"value\":\"v\",\"domain\":\"a.test\",\"path\":\"/\",\"httpOnly\":false,\"secure\":false," ++ fields ++ "}]}";
}

fn loadText(dir: Io.Dir, text: []const u8) !State {
    try dir.writeFile(testing.io, .{ .sub_path = "in.json", .data = text });
    return loadCookies(testing.allocator, testing.io, dir, "in.json", test_now);
}

fn expectHeader(expected: ?[]const u8, state: State, url: []const u8) !void {
    const header = try state.cookieHeader(testing.allocator, url, test_now) orelse return testing.expect(expected == null);
    defer freeSecret(testing.allocator, header);
    try testing.expectEqualStrings(expected orelse return error.TestUnexpectedResult, header);
}

test "Playwright のファイルを読み、同じ内容を書き戻す" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const origins = "[{\"origin\":\"https://a.test\",\"localStorage\":[{\"name\":\"k\",\"value\":\"]\\\"\"}]}]";
    var first = try loadText(tmp.dir,
        \\{"cookies":[
        \\ {"name":"sid","value":"a b=\"c\",日本","domain":".a.test","path":"/","expires":1900000000.75,"httpOnly":true,"secure":true,"sameSite":"none"},
        \\ {"name":"part","value":"","domain":"a.test","path":"/x","expires":-1,"httpOnly":false,"secure":true,"sameSite":"Strict","partitionKey":"https://a.test","_crHasCrossSiteAncestor":false}
        \\],"origins":
    ++ origins ++ "}");
    defer first.deinit();
    try saveCookies(first, testing.allocator, testing.io, tmp.dir, "out.json", test_now);
    var second = try loadCookies(testing.allocator, testing.io, tmp.dir, "out.json", test_now);
    defer second.deinit();
    for ([_]State{ first, second }) |state| {
        try testing.expectEqualDeep(@as([]const Cookie, &.{
            .{ .name = "sid", .value = "a b=\"c\",日本", .domain = ".a.test", .expires = 1_900_000_000, .http_only = true, .secure = true, .same_site = .None },
            .{ .name = "part", .value = "", .domain = "a.test", .path = "/x", .secure = true, .same_site = .Strict, .partition_site = "https://a.test" },
        }), state.cookies.items);
        try testing.expectEqualStrings(origins, state.origins);
    }
}

test "0600 の新しいファイルに置き換え、一時ファイルを残さない" {
    if (comptime sys.os == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "s.json", .data = "old", .flags = .{ .permissions = .fromMode(0o644) } });
    const before = try tmp.dir.statFile(testing.io, "s.json", .{});
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    try saveCookies(state, testing.allocator, testing.io, tmp.dir, "s.json", test_now);
    const after = try tmp.dir.statFile(testing.io, "s.json", .{});
    try testing.expectEqual(0o600, after.permissions.toMode() & 0o777);
    try testing.expect(before.inode != after.inode);

    // 置き換えられない相手なら、失敗を返して元のまま残す。
    try tmp.dir.createDir(testing.io, "folder", .default_dir);
    try testing.expectError(error.WriteFailed, saveCookies(state, testing.allocator, testing.io, tmp.dir, "folder", test_now));
    try testing.expectError(error.WriteFailed, saveCookies(state, testing.allocator, testing.io, tmp.dir, "missing/s.json", test_now));
    var names = tmp.dir.iterate();
    var count: usize = 0;
    while (try names.next(testing.io)) |_| count += 1;
    try testing.expectEqual(2, count);
}

test "リンク、通常ファイルでないもの、大きすぎるファイルは読まない" {
    if (comptime sys.os != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = "real.json", .data = "{\"cookies\":[]}" });
    try tmp.dir.symLink(io, "real.json", "link.json", .{});
    try tmp.dir.createDir(io, "folder", .default_dir);
    try testing.expectEqual(0, std.os.linux.mknodat(tmp.dir.handle, "fifo", std.os.linux.S.IFIFO | 0o600, 0));
    {
        const big = try tmp.dir.createFile(io, "big.json", .{});
        defer big.close(io);
        try big.setLength(io, max_bytes + 1);
    }
    for ([_]struct { []const u8, LoadError }{
        .{ "link.json", error.SymlinkRefused },
        .{ "folder", error.NotRegularFile },
        .{ "fifo", error.NotRegularFile },
        .{ "big.json", error.TooLarge },
        .{ "none.json", error.FileNotFound },
    }) |case| try testing.expectError(case[1], loadCookies(testing.allocator, io, tmp.dir, case[0], test_now));

    // 保存先がリンクなら、指す先ではなくリンクを置き換える。
    var state = try loadCookies(testing.allocator, io, tmp.dir, "real.json", test_now);
    defer state.deinit();
    try state.put(.{ .name = "a", .value = "1", .domain = "a.test" }, test_now);
    try saveCookies(state, testing.allocator, io, tmp.dir, "link.json", test_now);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("{\"cookies\":[]}", try tmp.dir.readFile(io, "real.json", &buffer));
}

test "期限切れは除き、-1 と 0 はセッション Cookie として読む" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    inline for (.{ .{ "-1", 1, null }, .{ "0", 1, null }, .{ "1799999999", 0, null }, .{ "1800000001", 1, 1_800_000_001 } }) |case| {
        var state = try loadText(tmp.dir, cookieJson("\"sameSite\":\"Lax\",\"expires\":" ++ case[0]));
        defer state.deinit();
        try testing.expectEqual(case[1], state.cookies.items.len);
        if (case[1] == 1) try testing.expectEqual(@as(?i64, case[2]), state.cookies.items[0].expires);
    }
    // 読んだ後に切れた Cookie も、送らず、書かない。
    var state = try loadText(tmp.dir, cookieJson("\"sameSite\":\"Lax\",\"expires\":1800000001"));
    defer state.deinit();
    try testing.expectEqual(null, try state.cookieHeader(testing.allocator, "http://a.test/", test_now + 2));
    try saveCookies(state, testing.allocator, testing.io, tmp.dir, "out.json", test_now + 2);
    var saved = try loadCookies(testing.allocator, testing.io, tmp.dir, "out.json", 0);
    defer saved.deinit();
    try testing.expectEqual(0, saved.cookies.items.len);
}

test "壊れたファイルは一部だけ使わず、全体を失敗にする" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{
        "",                                                        "[]",                                  "{}",                                               "{\"cookies\":[]",
        "{\"cookies\":[],\"origins\":{}}",                         "{\"cookies\":[],\"credentials\":[]}", "{\"cookies\":[{\"name\":\"n\",\"value\":\"v\"}]}", cookieJson("\"expires\":-1"),
        cookieJson("\"expires\":-1,\"sameSite\":\"Lax\",\"x\":1"),
    }) |text| try testing.expectError(error.InvalidState, loadText(tmp.dir, text));
    for ([_][]const u8{
        cookieJson("\"expires\":-2,\"sameSite\":\"Lax\""),
        cookieJson("\"expires\":1e300,\"sameSite\":\"Lax\""),
        cookieJson("\"expires\":-1,\"sameSite\":\"Any\""),
    }) |text| try testing.expectError(error.InvalidCookie, loadText(tmp.dir, text));

    var state: State = try .init(testing.allocator);
    defer state.deinit();
    for ([_]Cookie{
        .{ .name = "", .value = "v", .domain = "a.test" },
        .{ .name = "a=b", .value = "v", .domain = "a.test" },
        .{ .name = "n", .value = "v\r\nX: y", .domain = "a.test" },
        .{ .name = "n", .value = "v; admin=1", .domain = "a.test" },
        .{ .name = "n", .value = "v", .domain = "." },
        .{ .name = "n", .value = "v", .domain = "a.test", .path = "x" },
    }) |cookie| try testing.expectError(error.InvalidCookie, state.put(cookie, test_now));
}

test "URL に合う Cookie だけを、secure は https だけに送る" {
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    for ([_]Cookie{
        .{ .name = "all", .value = "1", .domain = ".Example.com" },
        .{ .name = "host", .value = "2", .domain = "example.com" },
        .{ .name = "safe", .value = "3", .domain = ".example.com", .secure = true },
        .{ .name = "deep", .value = "4", .domain = "example.com", .path = "/docs" },
        .{ .name = "ip", .value = "5", .domain = ".0.0.1" },
        .{ .name = "v6", .value = "6", .domain = "[::1]" },
        .{ .name = "mine", .value = "7", .domain = ".part.test", .secure = true, .partition_site = "https://part.test" },
        .{ .name = "embedded", .value = "8", .domain = ".part.test", .secure = true, .partition_site = "https://example.com" },
        .{ .name = "framed", .value = "9", .domain = ".part.test", .secure = true, .partition_site = "https://part.test", .cross_site_ancestor = true },
    }) |cookie| try state.put(cookie, test_now);

    try expectHeader("all=1; host=2; safe=3", state, "https://example.com");
    try expectHeader("all=1; host=2", state, "http://example.com/?a=/docs");
    try expectHeader("all=1; safe=3", state, "https://www.EXAMPLE.com:8443/docs");
    try expectHeader("deep=4; all=1; host=2; safe=3", state, "HTTPS://example.com/docs/a#b");
    try expectHeader("all=1; host=2", state, "http://user@example.com/docsx");
    try expectHeader("v6=6", state, "http://[::1]:80/");
    try expectHeader("mine=7", state, "https://www.part.test/");
    for ([_][]const u8{ "https://badexample.com/", "https://com/", "http://127.0.0.1/", "ftp://example.com/", "" }) |url| {
        try expectHeader(null, state, url);
    }
}

test "同じ Cookie は置き換え、サイトが消した Cookie は残さない" {
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    try state.put(.{ .name = "a", .value = "old", .domain = "a.test" }, test_now);
    try state.put(.{ .name = "a", .value = "other", .domain = "b.test" }, test_now);
    try state.put(.{ .name = "a", .value = "new", .domain = "A.test" }, test_now);
    try expectHeader("a=new", state, "http://a.test/");
    try state.put(.{ .name = "a", .value = "", .domain = "a.test", .expires = 1 }, test_now);
    try expectHeader(null, state, "http://a.test/");
    state.dropFor("http://b.test/");
    try testing.expectEqual(0, state.cookies.items.len);
}

test "CDP には、ホスト限定の Cookie を domain なしで渡す" {
    var state: State = try .init(testing.allocator);
    defer state.deinit();
    const url = "https://a.test/x";
    try state.put(.{ .name = "h", .value = "1", .domain = "a.test", .same_site = .None }, test_now);
    try state.put(.{ .name = "d", .value = "2", .domain = ".a.test", .expires = 1_900_000_000, .http_only = true, .secure = true, .same_site = .None, .partition_site = "https://a.test" }, test_now);
    try state.put(.{ .name = "z", .value = "3", .domain = "z.test" }, test_now);
    const params = try state.cdpCookies(testing.allocator, url, test_now);
    defer testing.allocator.free(params);
    const text = try std.json.Stringify.valueAlloc(testing.allocator, params, .{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(
        \\[{"name":"h","value":"1","path":"/","secure":false,"httpOnly":false,"url":"https://a.test/x"},
    ++
        \\{"name":"d","value":"2","path":"/","secure":true,"httpOnly":true,"domain":".a.test","sameSite":"None","expires":1900000000,"partitionKey":{"topLevelSite":"https://a.test","hasCrossSiteAncestor":false}}]
    , text);
}

test "読み書きに使ったメモリに、Cookie の値を残さない" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const memory = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(memory);
    @memset(memory, 0);
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    const gpa = fixed.allocator();
    var state: State = try .init(gpa);
    // JSON で書き方が変わる文字を含め、読むときにも写しを作らせる。
    try state.put(.{ .name = "sid", .value = "SECRET\"SECRET", .domain = "a.test" }, test_now);
    try saveCookies(state, gpa, testing.io, tmp.dir, "s.json", test_now);
    var loaded = try loadCookies(gpa, testing.io, tmp.dir, "s.json", test_now);
    const header = (try loaded.cookieHeader(gpa, "http://a.test/", test_now)).?;
    try testing.expect(std.mem.find(u8, memory, "SECRET") != null);
    freeSecret(gpa, header);
    loaded.deinit();
    state.deinit();
    try testing.expectEqual(null, std.mem.find(u8, memory, "SECRET"));
}
