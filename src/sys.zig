//! OS ごとに違う呼び出しを、ここ 1 か所に閉じ込める。ソケット、時計、停止の合図を扱う。
//!
//! 返り値の決まりは BSD ソケットと同じで、負の数が失敗を表す。理由は `lastError` で読む。
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

pub const os = builtin.os.tag;
const is_windows = os == .windows;

pub const Socket = if (is_windows) usize else c.fd_t;
/// どの OS でも、開けなかったソケットを表す。`poll` に渡すと無視される。
pub const no_socket: Socket = if (is_windows) std.math.maxInt(usize) else -1;

pub const AF = c.AF;
pub const STREAM = c.SOCK.STREAM;
pub const sockaddr = c.sockaddr;
pub const socklen_t = c.socklen_t;

pub const POLL = if (is_windows) struct {
    pub const IN = 0x300;
    pub const OUT = 0x10;
    pub const ERR = 0x1;
    pub const HUP = 0x2;
} else struct {
    pub const IN = c.POLL.IN;
    pub const OUT = c.POLL.OUT;
    pub const ERR = c.POLL.ERR;
    pub const HUP = c.POLL.HUP;
};

pub const pollfd = if (is_windows) extern struct { fd: Socket, events: i16, revents: i16 } else c.pollfd;

pub const addrinfo = if (is_windows) extern struct {
    flags: c_int,
    family: c_int,
    socktype: c_int,
    protocol: c_int,
    addrlen: usize,
    canonname: ?[*:0]u8,
    addr: ?*sockaddr,
    next: ?*addrinfo,
} else c.addrinfo;

pub const Mode = enum { blocking, nonblocking };

/// 子プロセスに渡らず、切れた相手に書いても SIGPIPE を起こさないソケット。
pub fn openSocket(family: c_int, kind: c_int, protocol: c_int, mode: Mode) Socket {
    startWinsock();
    if (os == .linux) {
        const flags: c_int = c.SOCK.CLOEXEC | (if (mode == .nonblocking) @as(c_int, c.SOCK.NONBLOCK) else 0);
        return c.socket(@intCast(family), @intCast(kind | flags), @intCast(protocol));
    }
    return prepare(if (is_windows) win.socket(family, kind, protocol) else c.socket(@intCast(family), @intCast(kind), @intCast(protocol)), mode);
}

/// `ms` だけ接続を待つ。来なければ `no_socket` を返す。受信の時間切れが接続待ちにも効くのは Linux だけ。
pub fn acceptWithin(listener: Socket, ms: u31) Socket {
    var fds = [_]pollfd{.{ .fd = listener, .events = POLL.IN, .revents = 0 }};
    if (poll(&fds, ms) != 1) return no_socket;
    const s = accept(listener, .blocking);
    if (s != no_socket) setReceiveTimeout(s, ms);
    return s;
}

pub fn accept(listener: Socket, mode: Mode) Socket {
    if (os == .linux) return c.accept4(listener, null, null, c.SOCK.CLOEXEC | (if (mode == .nonblocking) @as(c_uint, c.SOCK.NONBLOCK) else 0));
    return prepare(if (is_windows) win.accept(listener, null, null) else c.accept(listener, null, null), mode);
}

/// Linux では作るときに指定できることを、後から設定する。
fn prepare(s: Socket, mode: Mode) Socket {
    if (s == no_socket) return s;
    if (is_windows) {
        _ = win.SetHandleInformation(@ptrFromInt(s), win.HANDLE_FLAG_INHERIT, 0);
        var on: c_ulong = @intFromBool(mode == .nonblocking);
        _ = win.ioctlsocket(s, win.FIONBIO, &on);
        return s;
    }
    const on: c_int = 1;
    _ = c.setsockopt(s, c.SOL.SOCKET, c.SO.NOSIGPIPE, &on, @sizeOf(c_int));
    _ = c.fcntl(s, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
    // 受け付けたソケットは、待ち受けの NONBLOCK を引き継ぐ。
    var flags: c.O = @bitCast(@as(u32, @intCast(@max(0, c.fcntl(s, c.F.GETFL, @as(c_int, 0))))));
    flags.NONBLOCK = mode == .nonblocking;
    _ = c.fcntl(s, c.F.SETFL, @as(c_int, @bitCast(flags)));
    return s;
}

pub fn close(s: Socket) void {
    _ = if (is_windows) win.closesocket(s) else c.close(s);
}

pub fn connect(s: Socket, address: *const sockaddr, len: socklen_t) c_int {
    return if (is_windows) win.connect(s, address, @intCast(len)) else c.connect(s, address, len);
}

pub fn bind(s: Socket, address: *const sockaddr, len: socklen_t) c_int {
    return if (is_windows) win.bind(s, address, @intCast(len)) else c.bind(s, address, len);
}

pub fn listen(s: Socket, backlog: u31) c_int {
    return if (is_windows) win.listen(s, backlog) else c.listen(s, backlog);
}

pub fn getsockname(s: Socket, address: *sockaddr, len: *socklen_t) c_int {
    return if (is_windows) win.getsockname(s, address, @ptrCast(len)) else c.getsockname(s, address, len);
}

pub fn recv(s: Socket, buf: []u8) isize {
    return if (is_windows) win.recv(s, buf.ptr, intLen(buf.len), 0) else c.recv(s, buf.ptr, buf.len, 0);
}

/// 読まずに残したまま、届いているバイトを写す。
pub fn peek(s: Socket, buf: []u8) isize {
    return if (is_windows) win.recv(s, buf.ptr, intLen(buf.len), 2) else c.recv(s, buf.ptr, buf.len, c.MSG.PEEK);
}

pub fn send(s: Socket, bytes: []const u8) isize {
    if (is_windows) return win.send(s, bytes.ptr, intLen(bytes.len), 0);
    // Linux のほかでは、`prepare` が SO_NOSIGPIPE を付けている。
    return c.send(s, bytes.ptr, bytes.len, if (os == .linux) c.MSG.NOSIGNAL else 0);
}

fn intLen(len: usize) c_int {
    return @intCast(@min(len, std.math.maxInt(c_int)));
}

/// 相手に、もう送らないことを伝える。
pub fn shutdownSend(s: Socket) void {
    _ = if (is_windows) win.shutdown(s, 1) else c.shutdown(s, c.SHUT.WR);
}

pub fn setOption(s: Socket, level: i32, name: u32, value: anytype) c_int {
    const bytes = std.mem.asBytes(&value);
    return if (is_windows) win.setsockopt(s, level, @intCast(name), bytes, bytes.len) else c.setsockopt(s, level, name, bytes, bytes.len);
}

/// 小さな塊をためずに送る。
pub fn setNoDelay(s: Socket) void {
    // TCP_NODELAY は、どの OS でも 1。
    _ = setOption(s, c.IPPROTO.TCP, 1, @as(c_int, 1));
}

pub fn setReceiveTimeout(s: Socket, ms: u31) void {
    if (is_windows) {
        _ = setOption(s, c.SOL.SOCKET, c.SO.RCVTIMEO, @as(u32, ms));
    } else {
        _ = setOption(s, c.SOL.SOCKET, c.SO.RCVTIMEO, c.timeval{ .sec = ms / 1000, .usec = @intCast(@as(u32, ms % 1000) * 1000) });
    }
}

/// 待たない `connect` が成功したか。
pub fn isConnected(s: Socket) bool {
    var failure: c_int = 0;
    if (is_windows) {
        var len: c_int = @sizeOf(c_int);
        return win.getsockopt(s, c.SOL.SOCKET, c.SO.ERROR, std.mem.asBytes(&failure), &len) == 0 and failure == 0;
    }
    var len: socklen_t = @sizeOf(c_int);
    return c.getsockopt(s, c.SOL.SOCKET, c.SO.ERROR, &failure, &len) == 0 and failure == 0;
}

pub const Failure = enum { would_block, interrupted, in_progress, address_in_use, other };

/// 直前に失敗した呼び出しの理由。
pub fn lastError() Failure {
    if (is_windows) return switch (win.WSAGetLastError()) {
        10035 => .would_block,
        10004 => .interrupted,
        10036, 10037 => .in_progress,
        // ほかの利用者が使っているポートは、アクセスの拒否として返る。
        10048, 10013 => .address_in_use,
        else => .other,
    };
    return switch (c.errno(-1)) {
        .AGAIN => .would_block,
        .INTR => .interrupted,
        .INPROGRESS => .in_progress,
        .ADDRINUSE => .address_in_use,
        else => .other,
    };
}

/// 失敗したのは、今は読み書きできないだけか。
pub fn wouldBlock() bool {
    return switch (lastError()) {
        .would_block, .interrupted => true,
        else => false,
    };
}

pub fn poll(fds: []pollfd, timeout_ms: c_int) c_int {
    if (!is_windows) return c.poll(fds.ptr, @intCast(fds.len), timeout_ms);
    // WSAPoll は、待つものがないソケットを渡すと断るか、すぐに戻る。
    var live: [16]pollfd = undefined;
    var from: [16]usize = undefined;
    var count: usize = 0;
    for (fds, 0..) |*p, i| {
        p.revents = 0;
        if (p.fd == no_socket) continue;
        live[count] = p.*;
        from[count] = i;
        count += 1;
    }
    const ready = win.WSAPoll(&live, @intCast(count), timeout_ms);
    for (live[0..count], from[0..count]) |p, i| fds[i].revents = p.revents;
    return ready;
}

/// 名前か数値のアドレスを引く。`numeric` なら、名前を調べに行かない。使い終えたら `freeAddresses` で返す。
pub fn lookup(host: [:0]const u8, port: ?[:0]const u8, numeric: bool) ?*addrinfo {
    startWinsock();
    var hints = std.mem.zeroes(addrinfo);
    if (is_windows) {
        hints.flags = (if (numeric) @as(c_int, 4) else 0) | (if (port != null) @as(c_int, 8) else 0);
    } else {
        hints.flags = .{ .NUMERICHOST = numeric, .NUMERICSERV = port != null };
    }
    hints.family = AF.UNSPEC;
    hints.socktype = STREAM;
    hints.protocol = c.IPPROTO.TCP;
    const port_ptr: ?[*:0]const u8 = if (port) |p| p.ptr else null;
    var list: ?*addrinfo = null;
    if (is_windows) return if (win.getaddrinfo(host.ptr, port_ptr, &hints, &list) == 0) list else null;
    return if (@backingInt(c.getaddrinfo(host.ptr, port_ptr, &hints, &list)) == 0) list else null;
}

pub fn freeAddresses(list: *addrinfo) void {
    if (is_windows) win.freeaddrinfo(list) else c.freeaddrinfo(list);
}

/// ほかのスレッドの `poll` を起こす合図。`raise` の後は、閉じるまで読める状態が続く。`close` で閉じる。
pub fn openSignal() Socket {
    if (os == .linux) return c.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
    // 自分自身につないだ UDP ソケット。ほかから届いたものは、OS が捨てる。
    const s = openSocket(AF.INET, c.SOCK.DGRAM, 0, .nonblocking);
    if (s == no_socket) return s;
    var address = loopback(0);
    var len: socklen_t = @sizeOf(sockaddr.in);
    if (bind(s, @ptrCast(&address), len) == 0 and getsockname(s, @ptrCast(&address), &len) == 0 and connect(s, @ptrCast(&address), len) == 0) return s;
    close(s);
    return no_socket;
}

pub fn raise(signal: Socket) void {
    const one: u64 = 1;
    if (os == .linux) {
        _ = c.write(signal, std.mem.asBytes(&one), 8);
    } else _ = send(signal, std.mem.asBytes(&one));
}

/// 127.0.0.1 の `port`。
pub fn loopback(port: u16) sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
}

pub const Listener = struct { socket: Socket, port: u16 };

/// 空いているポートで、127.0.0.1 だけを待ち受ける。
pub fn listenLoopback(backlog: u31, mode: Mode) error{ListenFailed}!Listener {
    const s = openSocket(AF.INET, STREAM, 0, mode);
    if (s == no_socket) return error.ListenFailed;
    errdefer close(s);
    var address = loopback(0);
    var len: socklen_t = @sizeOf(sockaddr.in);
    if (bind(s, @ptrCast(&address), len) != 0 or listen(s, backlog) != 0 or getsockname(s, @ptrCast(&address), &len) != 0) return error.ListenFailed;
    return .{ .socket = s, .port = std.mem.bigToNative(u16, address.port) };
}

/// 戻らない時計。
pub fn monotonicNs() i64 {
    if (!is_windows) return clock(.MONOTONIC);
    var frequency: i64 = 0;
    var count: i64 = 0;
    _ = win.QueryPerformanceFrequency(&frequency);
    _ = win.QueryPerformanceCounter(&count);
    return @intCast(@divTrunc(@as(i128, count) * std.time.ns_per_s, frequency));
}

pub fn monotonicMs() i64 {
    return @divTrunc(monotonicNs(), std.time.ns_per_ms);
}

/// 1970 年からの時刻。
pub fn unixNs() i64 {
    if (!is_windows) return clock(.REALTIME);
    var time: win.FILETIME = undefined;
    win.GetSystemTimePreciseAsFileTime(&time);
    // 1601 年からの 100 ナノ秒単位。
    const ticks = @as(i64, time.high) << 32 | time.low;
    return (ticks - 116_444_736_000_000_000) * 100;
}

fn clock(id: c.clockid_t) i64 {
    var ts: c.timespec = undefined;
    _ = c.clock_gettime(id, &ts);
    return @as(i64, ts.sec) * std.time.ns_per_s + @as(i64, ts.nsec);
}

pub fn sleepMs(ms: u31) void {
    if (is_windows) return win.Sleep(ms);
    const ts: c.timespec = .{ .sec = ms / 1000, .nsec = @as(i64, ms % 1000) * std.time.ns_per_ms };
    _ = c.nanosleep(&ts, null);
}

/// 本人だけが読めるディレクトリとファイル。Windows では、置き場所のフォルダの権限を引き継ぐ。
pub const private_dir: std.Io.File.Permissions = if (is_windows) .default_dir else .fromMode(0o700);
pub const private_file: std.Io.File.Permissions = if (is_windows) .default_file else .fromMode(0o600);

/// `main` の最初に呼ぶ。Windows の画面に、UTF-8 の文字を正しく出す。
pub fn useUtf8Console() void {
    if (is_windows) _ = win.SetConsoleOutputCP(65001);
}

/// ファイルの書く位置を末尾に移す。Windows だけが使う。
pub fn seekToEnd(file: *anyopaque) error{SeekFailed}!void {
    if (win.SetFilePointerEx(file, 0, null, 2) == 0) return error.SeekFailed;
}

/// 数えて管理されるので、何度呼んでもよい。
fn startWinsock() void {
    if (!is_windows) return;
    const state = struct {
        var started: std.atomic.Value(bool) = .init(false);
    };
    if (state.started.load(.acquire)) return;
    var data: [512]u8 align(8) = undefined;
    if (win.WSAStartup(0x0202, &data) == 0) state.started.store(true, .release);
}

/// std が持たない Windows の宣言。
const win = struct {
    const HANDLE_FLAG_INHERIT = 1;
    const FIONBIO: c_long = @bitCast(@as(u32, 0x8004667e));
    const FILETIME = extern struct { low: u32, high: u32 };

    extern "ws2_32" fn WSAStartup(version: u16, data: *align(8) [512]u8) callconv(.winapi) c_int;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
    extern "ws2_32" fn WSAPoll(fds: [*]pollfd, count: c_ulong, timeout: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn socket(family: c_int, kind: c_int, protocol: c_int) callconv(.winapi) Socket;
    extern "ws2_32" fn accept(s: Socket, address: ?*sockaddr, len: ?*c_int) callconv(.winapi) Socket;
    extern "ws2_32" fn closesocket(s: Socket) callconv(.winapi) c_int;
    extern "ws2_32" fn connect(s: Socket, address: *const sockaddr, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn bind(s: Socket, address: *const sockaddr, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn listen(s: Socket, backlog: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockname(s: Socket, address: *sockaddr, len: *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn recv(s: Socket, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn send(s: Socket, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn shutdown(s: Socket, how: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn ioctlsocket(s: Socket, command: c_long, value: *c_ulong) callconv(.winapi) c_int;
    extern "ws2_32" fn setsockopt(s: Socket, level: c_int, name: c_int, value: [*]const u8, len: c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getsockopt(s: Socket, level: c_int, name: c_int, value: [*]u8, len: *c_int) callconv(.winapi) c_int;
    extern "ws2_32" fn getaddrinfo(host: [*:0]const u8, port: ?[*:0]const u8, hints: *const addrinfo, list: *?*addrinfo) callconv(.winapi) c_int;
    extern "ws2_32" fn freeaddrinfo(list: *addrinfo) callconv(.winapi) void;
    extern "kernel32" fn SetHandleInformation(handle: *anyopaque, mask: u32, flags: u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetFilePointerEx(file: *anyopaque, distance: i64, position: ?*i64, from: u32) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceCounter(count: *i64) callconv(.winapi) c_int;
    extern "kernel32" fn QueryPerformanceFrequency(frequency: *i64) callconv(.winapi) c_int;
    extern "kernel32" fn GetSystemTimePreciseAsFileTime(time: *FILETIME) callconv(.winapi) void;
    extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
    extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) c_int;
};

/// libcurl-impersonate の macOS 版は `pipe2` を呼ぶが、macOS 15 までの libSystem にはない。同じ働きのものを渡す。
const mac = struct {
    fn pipe2(fds: *[2]c.fd_t, flags: c_int) callconv(.c) c_int {
        if (c.pipe(fds) != 0) return -1;
        const wanted: c.O = @bitCast(@as(u32, @bitCast(flags)));
        for (fds) |fd| {
            if (wanted.CLOEXEC) _ = c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));
            if (wanted.NONBLOCK) _ = c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(c.O{ .NONBLOCK = true })));
        }
        return 0;
    }
};

comptime {
    if (os == .macos) @export(&mac.pipe2, .{ .name = "pipe2", .visibility = .hidden });
}

const testing = std.testing;

test "合図は、上げるまで待たせ、上げた後は読めるままになる" {
    const signal = openSignal();
    try testing.expect(signal != no_socket);
    defer close(signal);
    var fds = [_]pollfd{ .{ .fd = no_socket, .events = 0, .revents = 0 }, .{ .fd = signal, .events = POLL.IN, .revents = 0 } };
    try testing.expectEqual(0, poll(&fds, 20));
    raise(signal);
    for (0..2) |_| {
        try testing.expectEqual(1, poll(&fds, 5_000));
        try testing.expect(fds[1].revents & POLL.IN != 0);
    }
}

test "待たないソケットは、読むものがなければすぐに戻る" {
    const listener = try listenLoopback(1, .nonblocking);
    defer close(listener.socket);
    try testing.expectEqual(no_socket, accept(listener.socket, .blocking));
    try testing.expect(wouldBlock());

    const client = openSocket(AF.INET, STREAM, 0, .blocking);
    defer close(client);
    const address = loopback(listener.port);
    try testing.expectEqual(0, connect(client, @ptrCast(&address), @sizeOf(sockaddr.in)));
    try testing.expect(isConnected(client));
    var fds = [_]pollfd{.{ .fd = listener.socket, .events = POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, poll(&fds, 5_000));
    const server = accept(listener.socket, .nonblocking);
    defer close(server);
    var buf: [8]u8 = undefined;
    try testing.expect(recv(server, &buf) < 0 and wouldBlock());
    try testing.expectEqual(2, send(client, "ok"));
    fds[0].fd = server;
    try testing.expectEqual(1, poll(&fds, 5_000));
    try testing.expectEqual(2, peek(server, &buf));
    try testing.expectEqual(2, recv(server, &buf));
    try testing.expectEqualStrings("ok", buf[0..2]);
}

test "時計は進み、今の時刻を指す" {
    const before = monotonicNs();
    sleepMs(5);
    try testing.expect(monotonicNs() - before >= 4 * std.time.ns_per_ms);
    const year = @divTrunc(unixNs(), 365 * std.time.ns_per_day) + 1970;
    try testing.expect(year >= 2026 and year < 2200);
}
