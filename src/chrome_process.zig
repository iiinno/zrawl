//! Chrome のプロセスの起動と後始末。OS ごとの違いを、ここに閉じ込める。
//!
//! どの OS でも、呼び出し側が強制終了されたら Chrome も消える。
//! - Linux は、子が「親が死んだら SIGKILL」を予約する。
//! - macOS にはその仕組みがないので、小さな見張りを 1 つ付ける。
//! - Windows は、Chrome を Job に入れる。Job は、持ち主が終わると中のプロセスごと消える。
const std = @import("std");
const sys = @import("sys.zig");

const c = std.c;
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ;
const is_windows = sys.os == .windows;

/// 動いている Chrome と、その子孫。
pub const Process = struct {
    child: std.process.Child,
    job: if (is_windows) ?*anyopaque else void = if (is_windows) null else {},

    /// `argv[0]` は Chrome の場所。`main` が先に `runExecTrampoline` を呼んでいること。
    pub fn spawn(arena: Allocator, io: Io, argv: []const []const u8, env: *const Environ.Map) !Process {
        const command = if (is_windows) argv else try std.mem.concat(arena, []const u8, &.{ &.{
            if (sys.os == .linux) "/proc/self/exe" else try std.process.executablePathAlloc(io, arena),
            trampoline_arg,
            try std.fmt.allocPrint(arena, "{d}", .{c.getpid()}),
        }, argv });
        var p: Process = .{
            .child = try std.process.spawn(io, .{
                .argv = command,
                .environ_map = env,
                .pgid = if (is_windows) null else 0,
                // Job に入れる前に子を作られると、その子が Job から漏れる。
                .start_suspended = is_windows,
                .create_no_window = is_windows,
                .stdin = .ignore,
                .stdout = .ignore,
                .stderr = .ignore,
            }),
        };
        if (is_windows) {
            p.job = win.jobFor(p.child.id.?);
            _ = win.ResumeThread(p.child.thread_handle);
        }
        return p;
    }

    /// 回収せずに終了だけを調べる。回収は `kill` が行う。
    pub fn hasExited(p: *const Process) bool {
        const id = p.child.id orelse return true;
        if (is_windows) return win.WaitForSingleObject(id, 0) == 0;
        // 先頭は、どの OS でも `si_signo`。終わっていなければ 0 のまま残る。
        var info: [256]u8 align(8) = @splat(0);
        const no_wait: c_int = if (sys.os == .linux) 0x01000000 else 0x20;
        const exited = 4;
        const no_hang = 1;
        return waitid(1, @intCast(id), &info, exited | no_hang | no_wait) != 0 or std.mem.readInt(c_int, info[0..@sizeOf(c_int)], .native) != 0;
    }

    /// `spawn` が `pgid = 0` で起動するので、Chrome と子孫は 1 つのプロセスグループにいる。
    /// crashpad だけは別のグループへ移るが、Chrome が消えると自分で終わる。
    pub fn kill(p: *Process, io: Io) void {
        if (is_windows) {
            if (p.job) |job| {
                _ = win.TerminateJobObject(job, 1);
                p.child.kill(io);
                _ = win.CloseHandle(job);
                p.job = null;
            } else p.child.kill(io);
            return;
        }
        if (p.child.id) |pid| std.posix.kill(-pid, .KILL) catch {};
        p.child.kill(io);
    }
};

extern "c" fn waitid(kind: c_int, id: c_uint, info: *anyopaque, options: c_int) c_int;

/// `argv[1]` に置く合言葉。
const trampoline_arg = "--chrome-exec";

/// `main` の最初に、受け取った引数をそのまま渡して呼ぶ。ふだんは何もせずに戻る。
///
/// `Process.spawn` は自分自身を `--chrome-exec <親の PID> <Chrome> <引数...>` で起動する。その子は
/// ここで、親と一緒に消える用意をしてから Chrome に置き換わる。親が SIGKILL で
/// 落ちて後始末ができなくても、Chrome は残らない。
pub fn runExecTrampoline(args: []const [:0]const u8) void {
    if (comptime is_windows) return;
    if (args.len < 2 or !std.mem.eql(u8, args[1], trampoline_arg)) return;
    if (args.len < 4) c._exit(127);
    const parent = std.fmt.parseInt(c.pid_t, args[2], 10) catch c._exit(127);
    if (sys.os == .linux) _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    _ = c.setpgid(0, 0);
    // 予約より先に親が死んでいたら、合図は二度と来ない。
    if (c.getppid() != parent) c._exit(126);
    if (comptime sys.os == .macos) watch(parent);
    // コアダンプを書き終えるまで、Chrome はレンダラーが落ちたことを知れない(数百 MiB で 10 秒以上)。
    // ページの中身も Cookie もディスクに残さない。
    _ = c.setrlimit(.CORE, &.{ .cur = 0, .max = 0 });

    const command = args[3..];
    var argv: [128:null]?[*:0]const u8 = @splat(null);
    if (command.len > argv.len) c._exit(127);
    for (command, argv[0..command.len]) |arg, *slot| slot.* = arg.ptr;
    _ = c.execve(command[0], &argv, @ptrCast(c.environ));
    c._exit(127);
}

/// 親と、これから Chrome に置き換わる自分を見張る子を作る。親が先に消えたら、プロセスグループごと消す。
fn watch(parent: c.pid_t) void {
    const self = c.getpid();
    if (c.fork() != 0) return;
    const queue = c.kqueue();
    if (queue < 0) c._exit(1);
    var changes: [2]c.Kevent = undefined;
    for (&changes, [_]c.pid_t{ parent, self }) |*change, pid| change.* = .{
        .ident = @intCast(pid),
        .filter = c.EVFILT.PROC,
        .flags = c.EV.ADD | c.EV.ONESHOT,
        .fflags = c.NOTE.EXIT,
        .data = 0,
        .udata = 0,
    };
    var event: [1]c.Kevent = undefined;
    // もういない相手を頼むと、エラーの印が付いた通知がすぐに来る。
    while (c.kevent(queue, &changes, changes.len, &event, event.len, null) < 1) {}
    if (event[0].ident == @as(usize, @intCast(parent))) _ = c.kill(0, .KILL);
    c._exit(0);
}

const win = struct {
    const kill_on_job_close = 0x2000;
    const extended_limit_information = 9;

    /// 用意できなければ null。そのときは、Chrome 本体だけを終わらせる。
    fn jobFor(process: *anyopaque) ?*anyopaque {
        const job = CreateJobObjectW(null, null) orelse return null;
        // JOBOBJECT_EXTENDED_LIMIT_INFORMATION(144 バイト)。使うのは、16 バイト目の LimitFlags だけ。
        var limits: [18]u64 = @splat(0);
        limits[2] = kill_on_job_close;
        if (SetInformationJobObject(job, extended_limit_information, &limits, @sizeOf(@TypeOf(limits))) != 0 and
            AssignProcessToJobObject(job, process) != 0) return job;
        _ = CloseHandle(job);
        return null;
    }

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn SetInformationJobObject(job: *anyopaque, class: c_int, info: *const anyopaque, len: u32) callconv(.winapi) c_int;
    extern "kernel32" fn AssignProcessToJobObject(job: *anyopaque, process: *anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn TerminateJobObject(job: *anyopaque, code: c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn WaitForSingleObject(handle: *anyopaque, ms: u32) callconv(.winapi) u32;
    extern "kernel32" fn ResumeThread(thread: *anyopaque) callconv(.winapi) u32;
    extern "kernel32" fn CloseHandle(handle: *anyopaque) callconv(.winapi) c_int;
};

const testing = std.testing;

/// `args` を付けて踏み台を実行し、終了コードを返す。
fn trampolineExit(args: []const [:0]const u8) !u8 {
    const pid = c.fork();
    if (pid == 0) {
        runExecTrampoline(args);
        c._exit(99);
    }
    var status: c_int = 0;
    try testing.expectEqual(pid, c.waitpid(pid, &status, 0));
    return @truncate(@as(c_uint, @bitCast(status)) >> 8);
}

test "踏み台は、親を確かめてから Chrome に置き換わる" {
    if (comptime is_windows) return error.SkipZigTest;
    var buf: [16]u8 = undefined;
    const self = try std.mem.printSentinel(&buf, "{d}", .{c.getpid()}, 0);
    try testing.expectEqual(@as(u8, 7), try trampolineExit(&.{ "x", trampoline_arg, self, "/bin/sh", "-c", "exit 7" }));
    try testing.expectEqual(@as(u8, 126), try trampolineExit(&.{ "x", trampoline_arg, "1", "/bin/sh", "-c", "exit 7" }));
    try testing.expectEqual(@as(u8, 127), try trampolineExit(&.{ "x", trampoline_arg, self, "/nonexistent/chrome" }));
    try testing.expectEqual(@as(u8, 127), try trampolineExit(&.{ "x", trampoline_arg }));
    // コアダンプは残さない。
    try testing.expectEqual(@as(u8, 7), try trampolineExit(&.{ "x", trampoline_arg, self, "/bin/sh", "-c", "[ $(ulimit -Hc) = 0 ] && exit 7" }));
    // ふつうの引数では何もしない。
    try testing.expectEqual(@as(u8, 99), try trampolineExit(&.{ "x", "auto", "https://a.example/" }));
}

/// プロセスの名前と状態。いなければ null。
fn processState(io: Io, pid: c.pid_t, buf: []u8) ?struct { name: []const u8, state: u8 } {
    var number: [32]u8 = undefined;
    const id = std.mem.print(&number, "{d}", .{pid}) catch return null;
    if (sys.os != .linux) {
        const found = std.process.run(testing.allocator, io, .{ .argv = &.{ "/bin/ps", "-o", "state=,ucomm=", "-p", id } }) catch return null;
        defer testing.allocator.free(found.stderr);
        defer testing.allocator.free(found.stdout);
        const line = std.mem.trim(u8, found.stdout, " \n");
        const state, const name = std.mem.cutScalar(u8, line, ' ') orelse return null;
        const text = std.mem.trim(u8, name, " ");
        @memcpy(buf[0..text.len], text);
        return .{ .name = buf[0..text.len], .state = state[0] };
    }
    var path: [32]u8 = undefined;
    const text = Io.Dir.cwd().readFile(io, std.mem.print(&path, "/proc/{s}/stat", .{id}) catch return null, buf) catch return null;
    const open = std.mem.findScalar(u8, text, '(') orelse return null;
    const close = std.mem.findScalarLast(u8, text, ')') orelse return null;
    return .{ .name = text[open + 1 .. close], .state = text[close + 2] };
}

test "親が SIGKILL されると、置き換わった後の Chrome も消える" {
    if (comptime is_windows) return error.SkipZigTest;
    const io = testing.io;
    var pipe: [2]c.fd_t = undefined;
    try testing.expect(c.pipe(&pipe) == 0);
    defer _ = c.close(pipe[0]);
    const parent = c.fork();
    if (parent == 0) {
        var buf: [16]u8 = undefined;
        const self = std.mem.printSentinel(&buf, "{d}", .{c.getpid()}, 0) catch c._exit(1);
        const chrome = c.fork();
        if (chrome == 0) runExecTrampoline(&.{ "x", trampoline_arg, self, "/bin/sleep", "30" });
        _ = c.write(pipe[1], std.mem.asBytes(&chrome), @sizeOf(c.pid_t));
        while (true) sys.sleepMs(30_000);
    }
    _ = c.close(pipe[1]);
    var chrome: c.pid_t = undefined;
    try testing.expect(c.read(pipe[0], std.mem.asBytes(&chrome), @sizeOf(c.pid_t)) == @sizeOf(c.pid_t));
    var buf: [512]u8 = undefined;
    for (0..200) |_| {
        if (processState(io, chrome, &buf)) |p| if (std.mem.eql(u8, p.name, "sleep")) break;
        sys.sleepMs(10);
    } else return error.NeverStarted;

    try std.posix.kill(parent, .KILL);
    _ = c.waitpid(parent, null, 0);
    for (0..200) |_| {
        const p = processState(io, chrome, &buf) orelse break;
        if (p.state == 'Z') break;
        sys.sleepMs(10);
    } else return error.StillRunning;
}

test "終わらせるときは、孫のプロセスまで消す" {
    if (comptime is_windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var p: Process = .{ .child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $! > pid; mv pid grandchild; wait" },
        .cwd = .{ .dir = tmp.dir },
        .pgid = 0,
    }) };
    var buf: [512]u8 = undefined;
    const grandchild = for (0..200) |_| {
        if (tmp.dir.readFile(io, "grandchild", &buf)) |text| break try std.fmt.parseInt(c.pid_t, std.mem.trim(u8, text, "\n"), 10) else |_| {}
        sys.sleepMs(10);
    } else return error.NeverStarted;
    try testing.expect(!p.hasExited());
    p.kill(io);
    try testing.expect(p.hasExited());
    for (0..200) |_| {
        const left = processState(io, grandchild, &buf) orelse break;
        if (left.state == 'Z') break;
        sys.sleepMs(10);
    } else return error.StillRunning;
}

test "Windows では、終わったことが分かり、子も Job ごと消える" {
    if (comptime !is_windows) return error.SkipZigTest;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const io = testing.io;
    var env = try testing.environ.createMap(scratch.allocator());
    var p: Process = try .spawn(scratch.allocator(), io, &.{ "C:\\Windows\\System32\\cmd.exe", "/c", "C:\\Windows\\System32\\ping.exe -n 60 127.0.0.1" }, &env);
    try testing.expect(p.job != null);
    try testing.expect(!p.hasExited());
    p.kill(io);
    try testing.expect(p.hasExited());
    var short: Process = try .spawn(scratch.allocator(), io, &.{ "C:\\Windows\\System32\\cmd.exe", "/c", "exit" }, &env);
    defer short.kill(io);
    for (0..500) |_| {
        if (short.hasExited()) return;
        sys.sleepMs(10);
    }
    return error.NeverExited;
}
