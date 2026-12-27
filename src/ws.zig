//! Chrome の DevTools と話すための RFC 6455 WebSocket クライアント。
//! 拡張(permessage-deflate)は交渉しない。相手は loopback の Chrome だけを想定し、TLS は持たない。
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const sys = @import("sys.zig");
const is_windows = sys.os == .windows;

/// 1 メッセージの上限。Chrome 側の上限(256 MiB)より小さくし、暴走したページで親が落ちないようにする。
pub const default_max_message = 64 * 1024 * 1024;

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,

    fn isControl(op: Opcode) bool {
        return @backingInt(op) & 0x8 != 0;
    }
};

pub const Header = struct {
    fin: bool,
    opcode: Opcode,
    mask: ?[4]u8,
    payload_len: u64,
    /// ヘッダ自体のバイト数。
    len: usize,
};

pub const ProtocolError = error{ InvalidFrame, MessageTooBig };

/// 先頭のフレームヘッダを読む。バイトが足りなければ null。
pub fn decodeHeader(bytes: []const u8) error{InvalidFrame}!?Header {
    if (bytes.len < 2) return null;
    if (bytes[0] & 0x70 != 0) return error.InvalidFrame;
    const opcode: Opcode = @fromBackingInt(@as(u4, @truncate(bytes[0])));
    switch (opcode) {
        .continuation, .text, .binary, .close, .ping, .pong => {},
        _ => return error.InvalidFrame,
    }
    const fin = bytes[0] & 0x80 != 0;
    const len7 = bytes[1] & 0x7F;
    if (opcode.isControl() and (!fin or len7 > 125)) return error.InvalidFrame;

    var at: usize = 2;
    const payload_len: u64 = switch (len7) {
        126 => blk: {
            if (bytes.len < 4) return null;
            at = 4;
            break :blk std.mem.readInt(u16, bytes[2..4], .big);
        },
        127 => blk: {
            if (bytes.len < 10) return null;
            at = 10;
            break :blk std.mem.readInt(u64, bytes[2..10], .big);
        },
        else => len7,
    };
    var mask: ?[4]u8 = null;
    if (bytes[1] & 0x80 != 0) {
        if (bytes.len < at + 4) return null;
        mask = bytes[at..][0..4].*;
        at += 4;
    }
    return .{ .fin = fin, .opcode = opcode, .mask = mask, .payload_len = payload_len, .len = at };
}

pub fn applyMask(payload: []u8, mask: [4]u8) void {
    for (payload, 0..) |*b, i| b.* ^= mask[i % 4];
}

/// クライアントのフレーム(必ずマスク付き、分割なし)を `out` の末尾に足す。
pub fn encodeFrame(gpa: Allocator, out: *std.ArrayList(u8), opcode: Opcode, payload: []const u8, mask: [4]u8) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, payload.len + 14);
    out.appendAssumeCapacity(0x80 | @as(u8, @backingInt(opcode)));
    if (payload.len < 126) {
        out.appendAssumeCapacity(0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= std.math.maxInt(u16)) {
        out.appendAssumeCapacity(0x80 | 126);
        std.mem.writeInt(u16, out.addManyAsArrayAssumeCapacity(2), @intCast(payload.len), .big);
    } else {
        out.appendAssumeCapacity(0x80 | 127);
        std.mem.writeInt(u64, out.addManyAsArrayAssumeCapacity(8), payload.len, .big);
    }
    out.appendSliceAssumeCapacity(&mask);
    const start = out.items.len;
    out.appendSliceAssumeCapacity(payload);
    applyMask(out.items[start..], mask);
}

/// サーバーから届いたバイト列をメッセージへ組み立てる。
/// `next` が返すスライスは、次に `next` か `writable` を呼ぶまで有効。
pub const Decoder = struct {
    gpa: Allocator,
    max_message: usize = default_max_message,
    buf: std.ArrayList(u8) = .empty,
    start: usize = 0,
    /// 先頭のフレームを読み切るのに要る全長。大きなフレームで確保を 1 回にする。
    frame_total: usize = 0,
    fragments: std.ArrayList(u8) = .empty,
    fragment_state: enum { none, open, delivered } = .none,

    pub const Event = union(enum) {
        message: []const u8,
        ping: []const u8,
        pong,
        close,
    };

    pub fn deinit(d: *Decoder) void {
        d.buf.deinit(d.gpa);
        d.fragments.deinit(d.gpa);
        d.* = undefined;
    }

    /// 受信用の空き領域。書いたバイト数を `commit` で伝える。
    pub fn writable(d: *Decoder) Allocator.Error![]u8 {
        if (d.start > 0) {
            const rest = d.buf.items.len - d.start;
            @memmove(d.buf.items[0..rest], d.buf.items[d.start..]);
            d.buf.items.len = rest;
            d.start = 0;
        }
        const missing = d.frame_total -| d.buf.items.len;
        try d.buf.ensureUnusedCapacity(d.gpa, @max(missing, 16 * 1024));
        return d.buf.unusedCapacitySlice();
    }

    pub fn commit(d: *Decoder, n: usize) void {
        d.buf.items.len += n;
    }

    pub fn next(d: *Decoder) (ProtocolError || Allocator.Error)!?Event {
        if (d.fragment_state == .delivered) {
            d.fragments.clearRetainingCapacity();
            d.fragment_state = .none;
        }
        while (true) {
            const pending = d.buf.items[d.start..];
            const header = try decodeHeader(pending) orelse return null;
            // サーバーはマスクしてはならない(RFC 6455 5.1)。
            if (header.mask != null) return error.InvalidFrame;
            if (header.payload_len > d.max_message -| d.fragments.items.len) return error.MessageTooBig;
            const total = header.len + @as(usize, @intCast(header.payload_len));
            if (pending.len < total) {
                d.frame_total = total;
                return null;
            }
            d.frame_total = 0;
            const payload = pending[header.len..total];
            d.start += total;
            switch (header.opcode) {
                .ping => return .{ .ping = payload },
                .pong => return .pong,
                .close => return .close,
                .text, .binary => {
                    if (d.fragment_state != .none) return error.InvalidFrame;
                    if (header.fin) return .{ .message = payload };
                    try d.fragments.appendSlice(d.gpa, payload);
                    d.fragment_state = .open;
                },
                .continuation => {
                    if (d.fragment_state != .open) return error.InvalidFrame;
                    try d.fragments.appendSlice(d.gpa, payload);
                    if (header.fin) {
                        d.fragment_state = .delivered;
                        return .{ .message = d.fragments.items };
                    }
                },
                _ => unreachable,
            }
        }
    }
};

const accept_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub fn acceptKey(key: []const u8) [28]u8 {
    var sha: std.crypto.hash.Sha1 = .init(.{});
    sha.update(key);
    sha.update(accept_guid);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// `head` は空行の手前までの応答ヘッダ。
fn checkHandshake(head: []const u8, key: []const u8) error{HandshakeRejected}!void {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    if (!std.mem.startsWith(u8, lines.first(), "HTTP/1.1 101")) return error.HandshakeRejected;
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(line[0..colon], "sec-websocket-accept")) continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[colon + 1 ..], " \t"), &acceptKey(key))) return;
        break;
    }
    return error.HandshakeRejected;
}

pub const Client = struct {
    gpa: Allocator,
    io: Io,
    /// Windows の `Io` は、時間を区切った受信をまだできない。そこでだけ、ソケットを直接使う。
    stream: if (is_windows) sys.Socket else Io.net.Stream,
    decoder: Decoder,
    out: std.ArrayList(u8) = .empty,

    pub const SendError = Allocator.Error || error{ConnectionClosed};
    pub const ReceiveError = SendError || ProtocolError || Io.Cancelable || error{Timeout};
    pub const ConnectError = ReceiveError || error{ HandshakeRejected, ConnectFailed };

    /// 127.0.0.1 の `port` へつなぐ。`path` は `/devtools/browser/<id>`。
    pub fn connect(gpa: Allocator, io: Io, port: u16, path: []const u8, timeout: Io.Timeout) ConnectError!Client {
        const deadline = timeout.toDeadline(io);
        const stream = if (is_windows) try connectSocket(port) else blk: {
            const address: Io.net.IpAddress = .{ .ip4 = .loopback(port) };
            break :blk address.connect(io, .{ .mode = .stream }) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => return error.ConnectFailed,
            };
        };
        var c: Client = .{ .gpa = gpa, .io = io, .stream = stream, .decoder = .{ .gpa = gpa } };
        errdefer c.deinit();

        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        var key: [24]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key, &nonce);
        try c.out.print(gpa, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nUpgrade: websocket\r\n" ++
            "Connection: Upgrade\r\nSec-WebSocket-Key: {s}\r\nSec-WebSocket-Version: 13\r\n\r\n", .{ path, port, &key });
        try c.flush();

        while (true) {
            const received = c.decoder.buf.items;
            if (std.mem.find(u8, received, "\r\n\r\n")) |end| {
                try checkHandshake(received[0..end], &key);
                c.decoder.start = end + 4;
                return c;
            }
            if (received.len > 16 * 1024) return error.HandshakeRejected;
            try c.fill(deadline);
        }
    }

    fn connectSocket(port: u16) error{ConnectFailed}!sys.Socket {
        const s = sys.openSocket(sys.AF.INET, sys.STREAM, 0, .blocking);
        const address = sys.loopback(port);
        if (s != sys.no_socket and sys.connect(s, @ptrCast(&address), @sizeOf(sys.sockaddr.in)) == 0) return s;
        sys.close(s);
        return error.ConnectFailed;
    }

    /// Windows は、読み残しのあるソケットを閉じると、送り終えた命令まで相手に捨てさせる。相手が閉じるまで読み捨てる。
    fn closeSocket(s: sys.Socket) void {
        defer sys.close(s);
        sys.shutdownSend(s);
        const until = sys.monotonicMs() + 200;
        var rest: [4096]u8 = undefined;
        var fds = [_]sys.pollfd{.{ .fd = s, .events = sys.POLL.IN, .revents = 0 }};
        while (sys.poll(&fds, @intCast(@max(until - sys.monotonicMs(), 0))) > 0) if (sys.recv(s, &rest) <= 0) return;
    }

    pub fn deinit(c: *Client) void {
        if (is_windows) closeSocket(c.stream) else c.stream.close(c.io);
        c.decoder.deinit();
        c.out.deinit(c.gpa);
        c.* = undefined;
    }

    /// close フレームを送る。応答は待たない。
    pub fn close(c: *Client) void {
        c.send(.close, &.{ 0x03, 0xE8 }) catch {};
    }

    pub fn sendText(c: *Client, payload: []const u8) SendError!void {
        return c.send(.text, payload);
    }

    /// 次のテキスト(またはバイナリ)メッセージ。ping には自動で応える。
    /// 返すスライスは次の `receive` まで有効。
    pub fn receive(c: *Client, timeout: Io.Timeout) ReceiveError![]const u8 {
        const deadline = timeout.toDeadline(c.io);
        while (true) {
            if (try c.decoder.next()) |event| switch (event) {
                .message => |m| return m,
                .ping => |p| try c.send(.pong, p),
                .pong => {},
                .close => return error.ConnectionClosed,
            } else try c.fill(deadline);
        }
    }

    fn send(c: *Client, opcode: Opcode, payload: []const u8) SendError!void {
        var mask: [4]u8 = undefined;
        c.io.random(&mask);
        c.out.clearRetainingCapacity();
        try encodeFrame(c.gpa, &c.out, opcode, payload, mask);
        try c.flush();
    }

    fn flush(c: *Client) error{ConnectionClosed}!void {
        if (is_windows) {
            var rest: []const u8 = c.out.items;
            while (rest.len > 0) {
                const n = sys.send(c.stream, rest);
                if (n <= 0) return error.ConnectionClosed;
                rest = rest[@intCast(n)..];
            }
            return;
        }
        var w = c.stream.writer(c.io, &.{});
        w.interface.writeAll(c.out.items) catch return error.ConnectionClosed;
    }

    fn fill(c: *Client, deadline: Io.Timeout) ReceiveError!void {
        if (is_windows) return c.fillSocket(deadline);
        var data: [1][]u8 = .{try c.decoder.writable()};
        const result = c.io.operateTimeout(.{ .net_read = .{
            .socket_handle = c.stream.socket.handle,
            .data = &data,
        } }, deadline) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.Canceled => return error.Canceled,
            error.ConcurrencyUnavailable => return error.ConnectionClosed,
        };
        const n = (result.net_read catch return error.ConnectionClosed).data_len;
        if (n == 0) return error.ConnectionClosed;
        c.decoder.commit(n);
    }

    fn fillSocket(c: *Client, deadline: Io.Timeout) ReceiveError!void {
        const space = try c.decoder.writable();
        var fds = [_]sys.pollfd{.{ .fd = c.stream, .events = sys.POLL.IN, .revents = 0 }};
        while (true) {
            try c.io.checkCancel();
            const left = if (deadline.toDurationFromNow(c.io)) |d| d.raw.toMilliseconds() else 100;
            const ready = sys.poll(&fds, @intCast(std.math.clamp(left, 0, 100)));
            if (ready < 0) return error.ConnectionClosed;
            if (ready > 0) break;
            if (left <= 0) return error.Timeout;
        }
        const n = sys.recv(c.stream, space);
        if (n <= 0) return error.ConnectionClosed;
        c.decoder.commit(@intCast(n));
    }
};

const testing = std.testing;

/// サーバー役のフレーム(マスクなし)を作る。
fn serverFrame(out: *std.ArrayList(u8), first: u8, payload: []const u8) !void {
    const gpa = testing.allocator;
    try out.append(gpa, first);
    if (payload.len < 126) {
        try out.append(gpa, @intCast(payload.len));
    } else if (payload.len <= 0xFFFF) {
        try out.append(gpa, 126);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(payload.len))));
    } else {
        try out.append(gpa, 127);
        try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u64, payload.len)));
    }
    try out.appendSlice(gpa, payload);
}

fn feed(d: *Decoder, bytes: []const u8) !void {
    const space = try d.writable();
    @memcpy(space[0..bytes.len], bytes);
    d.commit(bytes.len);
}

test "RFC 6455 5.7 のマスク付き Hello と一致する" {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try encodeFrame(testing.allocator, &out, .text, "Hello", .{ 0x37, 0xfa, 0x21, 0x3d });
    try testing.expectEqualSlices(u8, &.{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 }, out.items);
}

test "長さの 3 形式を境界値で往復できる" {
    const gpa = testing.allocator;
    for ([_]usize{ 0, 125, 126, 65535, 65536 }, [_]usize{ 6, 6, 8, 8, 14 }) |len, header_len| {
        const payload = try gpa.alloc(u8, len);
        defer gpa.free(payload);
        for (payload, 0..) |*b, i| b.* = @truncate(i);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try encodeFrame(gpa, &out, .text, payload, .{ 1, 2, 3, 4 });
        const h = (try decodeHeader(out.items)).?;
        try testing.expectEqual(header_len, h.len);
        try testing.expectEqual(@as(u64, len), h.payload_len);
        applyMask(out.items[h.len..], h.mask.?);
        try testing.expectEqualSlices(u8, payload, out.items[h.len..]);
    }
}

test "1 バイトずつ届いても、制御フレームが割り込んでも分割メッセージを結合する" {
    const gpa = testing.allocator;
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(gpa);
    try serverFrame(&wire, 0x01, "日");
    try serverFrame(&wire, 0x89, "hb");
    try serverFrame(&wire, 0x00, "本");
    try serverFrame(&wire, 0x80, "語");
    try serverFrame(&wire, 0x81, "second");
    try serverFrame(&wire, 0x88, "");

    var d: Decoder = .{ .gpa = gpa };
    defer d.deinit();
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(gpa);
    for (wire.items) |byte| {
        try feed(&d, &.{byte});
        while (try d.next()) |event| switch (event) {
            .message => |m| try log.print(gpa, "[{s}]", .{m}),
            .ping => |p| try log.print(gpa, "<{s}>", .{p}),
            .pong => {},
            .close => try log.appendSlice(gpa, "x"),
        };
    }
    try testing.expectEqualStrings("<hb>[日本語][second]x", log.items);
}

test "規約違反のフレームと大きすぎるメッセージを断る" {
    try testing.expectError(error.InvalidFrame, decodeHeader(&.{ 0xC1, 0x00 })); // RSV1
    try testing.expectError(error.InvalidFrame, decodeHeader(&.{ 0x83, 0x00 })); // 未定義 opcode
    try testing.expectError(error.InvalidFrame, decodeHeader(&.{ 0x09, 0x00 })); // 分割された ping
    try testing.expectError(error.InvalidFrame, decodeHeader(&.{ 0x89, 126 })); // 長い ping

    const cases = [_]struct { []const u8, ProtocolError }{
        .{ &.{ 0x81, 0x80, 1, 2, 3, 4 }, error.InvalidFrame }, // サーバーがマスク
        .{ &.{ 0x80, 0x01, 'x' }, error.InvalidFrame }, // 始まりのない continuation
        .{ &.{ 0x01, 0x01, 'x', 0x81, 0x01, 'y' }, error.InvalidFrame }, // 結合中の新メッセージ
        .{ &.{ 0x81, 0x05 }, error.MessageTooBig },
        .{ &.{ 0x01, 0x03, 'a', 'b', 'c', 0x80, 0x02 }, error.MessageTooBig }, // 合計で超える
    };
    for (cases) |case| {
        var d: Decoder = .{ .gpa = testing.allocator, .max_message = 4 };
        defer d.deinit();
        try feed(&d, case[0]);
        try testing.expectError(case[1], d.next());
    }
}

test "ハンドシェイクの検証" {
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acceptKey(key));
    try checkHandshake("HTTP/1.1 101 Switching Protocols\r\nsec-websocket-accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", key);
    try testing.expectError(error.HandshakeRejected, checkHandshake("HTTP/1.1 101 X\r\nSec-WebSocket-Accept: bad", key));
    try testing.expectError(error.HandshakeRejected, checkHandshake("HTTP/1.1 403 Forbidden", key));
}

fn echoServer(io: Io, server: *Io.net.Server) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var read_buf: [4096]u8 = undefined;
    var r = stream.reader(io, &read_buf);
    var w = stream.writer(io, &.{});
    var key: [24]u8 = undefined;
    while (true) {
        const line = std.mem.trim(u8, try r.interface.takeDelimiterInclusive('\n'), "\r\n");
        if (line.len == 0) break;
        const name = "Sec-WebSocket-Key: ";
        if (std.mem.startsWith(u8, line, name)) key = line[name.len..][0..24].*;
    }
    // 101 応答と最初の ping を同じ書き込みに載せ、余ったバイトを捨てないことも見る。
    var head: [256]u8 = undefined;
    try w.interface.writeAll(try std.fmt.bufPrint(&head, "HTTP/1.1 101 OK\r\nSec-WebSocket-Accept: {s}\r\n\r\n\x89\x01p", .{&acceptKey(&key)}));
    for ([_]Opcode{ .pong, .text }) |want| {
        const first = try r.interface.takeByte();
        try testing.expectEqual(0x80 | @as(u8, @backingInt(want)), first);
        const len = (try r.interface.takeByte()) & 0x7F;
        const mask = (try r.interface.takeArray(4)).*;
        const payload = try r.interface.take(len);
        applyMask(payload, mask);
        if (want == .text) {
            try w.interface.writeAll(&.{ 0x81, len });
            try w.interface.writeAll(payload);
        }
    }
}

test "loopback で接続・送受信・時間切れ・切断を通す" {
    const io = testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var task = try io.concurrent(echoServer, .{ io, &server });
    errdefer task.cancel(io) catch {};

    const soon: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };
    var c = try Client.connect(testing.allocator, io, server.socket.address.getPort(), "/devtools/browser/x", soon);
    defer c.deinit();
    // ping に pong を返したうえで、メッセージが来ないまま時間切れになる。
    const brief: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } };
    try testing.expectError(error.Timeout, c.receive(brief));
    try c.sendText("{\"id\":1}");
    try testing.expectEqualStrings("{\"id\":1}", try c.receive(soon));
    try task.await(io);
    try testing.expectError(error.ConnectionClosed, c.receive(soon));
}
