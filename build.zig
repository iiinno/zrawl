const std = @import("std");

const Deps = struct { curl: bool = false, lexbor: bool = false, sqlite: bool = false, quickjs: bool = false };

const TestStep = struct { name: []const u8, roots: []const []const u8, deps: Deps = .{} };

/// One step per area, so an unfinished module only breaks its own step.
const test_steps = [_]TestStep{
    .{ .name = "test-core", .roots = &.{ "src/types.zig", "src/url.zig", "src/scan.zig", "src/waf.zig", "src/judge.zig", "src/distill.zig", "src/paper.zig" } },
    .{ .name = "test-http", .roots = &.{"src/http.zig"}, .deps = .{ .curl = true } },
    .{ .name = "test-extract", .roots = &.{ "src/extract.zig", "src/metadata.zig", "src/rsc.zig", "src/vocabulary.zig", "src/names.zig" }, .deps = .{ .lexbor = true } },
    .{ .name = "test-chrome", .roots = &.{ "src/ws.zig", "src/chrome.zig", "src/daemon.zig" } },
    .{ .name = "test-cache", .roots = &.{"src/cache.zig"}, .deps = .{ .sqlite = true } },
    .{ .name = "test-cli", .roots = &.{ "src/cli.zig", "src/map.zig" } },
    .{ .name = "test-state", .roots = &.{ "src/headers.zig", "src/state.zig" } },
    .{ .name = "test-pdf", .roots = &.{ "src/pdf.zig", "src/office.zig" } },
    .{ .name = "test-js", .roots = &.{"src/js_dom.zig"}, .deps = .{ .lexbor = true, .quickjs = true } },
    .{ .name = "test-main", .roots = &.{"src/main.zig"}, .deps = all_deps },
};

const static_curl = "libcurl-impersonate/libcurl-impersonate.a";

const all_deps: Deps = .{ .curl = true, .lexbor = true, .sqlite = true, .quickjs = true };

/// The same glibc floor as the C libraries from scripts/fetch-zig-deps.sh.
const portable_target: std.Target.Query = .{
    .cpu_arch = .x86_64,
    .os_tag = .linux,
    .abi = .gnu,
    .glibc_version = .{ .major = 2, .minor = 17, .patch = 0 },
};

/// From https://sqlite.org/compile.html. `--stdin` workers share one connection, so it stays thread-safe.
const sqlite_flags = [_][]const u8{
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_OMIT_LOAD_EXTENSION",
    "-DSQLITE_OMIT_DEPRECATED",
    "-DSQLITE_DEFAULT_MEMSTATUS=0",
    "-DSQLITE_DQS=0",
};

const quickjs_sources = [_][]const u8{ "quickjs.c", "dtoa.c", "libregexp.c", "libunicode.c" };

/// `-Os` also in Debug: an unoptimized interpreter overruns the time limit of js_dom.zig.
/// `-funsigned-char` comes from the upstream CMakeLists.txt. No unwind-table flags: zig cc 0.17.1 crashes on them.
const quickjs_flags = [_][]const u8{ "-Os", "-D_GNU_SOURCE", "-funsigned-char" };

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const ctx: Context = .{
        .b = b,
        // Release binaries must run on other machines, so they do not follow the host's glibc or CPU.
        .target = b.standardTargetOptions(.{ .default_target = if (optimize == .debug) .{} else portable_target }),
        .optimize = optimize,
        // `nm` finds nothing in a stripped binary, so the licence check needs the symbols.
        .strip = b.option(bool, "strip", "Drop symbols (default: all but Debug)") orelse (optimize != .debug),
        .deps_dir = b.option([]const u8, "deps-dir", "Prebuilt C libraries (default: ~/.cache/zrawl-zig-deps)") orelse
            b.pathJoin(&.{ b.graph.environ_map.get("HOME") orelse ".", ".cache/zrawl-zig-deps" }),
    };

    // Zig's own linker, the default in Debug, crashes on the static library.
    const static = ctx.optimize != .debug;
    const exe = b.addExecutable(.{
        .name = "zrawl",
        .root_module = ctx.module("src/main.zig", all_deps),
        .use_llvm = if (static) true else null,
        .use_lld = if (static) true else null,
    });
    b.installArtifact(exe);

    const licenses = ctx.checkNoLgpl();
    b.step("check-no-lgpl", "Fail if the static libcurl-impersonate contains libidn2 or libunistring").dependOn(licenses);
    // Debug links the shared library and is never distributed.
    if (static) exe.step.dependOn(licenses);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run zrawl").dependOn(&run.step);

    const test_all = b.step("test", "Run every test step");
    for (test_steps) |spec| {
        const step = b.step(spec.name, b.fmt("Test {s}", .{spec.name["test-".len..]}));
        for (spec.roots) |root| {
            const tests = b.addTest(.{ .name = std.fs.path.stem(root), .root_module = ctx.module(root, spec.deps) });
            step.dependOn(&b.addRunArtifact(tests).step);
        }
        test_all.dependOn(step);
    }
}

/// The upstream archive contains both LGPL libraries. A failed `nm` or an unreadable archive must
/// not look like a clean one, so the script also requires a symbol that is always there.
const no_lgpl_script =
    \\symbols=$(nm "$1") || exit 1
    \\case "$symbols" in
    \\  *" T curl_easy_init"*) ;;
    \\  *) echo "check-no-lgpl: no curl symbols in $1" >&2; exit 1 ;;
    \\esac
    \\if printf '%s\n' "$symbols" | grep -E 'idn2_|uninorm_|libunistring| T u(8|16|32)_' >&2; then
    \\  echo "check-no-lgpl: LGPL code in $1; run scripts/fetch-zig-deps.sh --build-no-idn2" >&2
    \\  exit 1
    \\fi
;

const Context = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    strip: bool,
    deps_dir: []const u8,

    fn module(ctx: Context, root: []const u8, deps: Deps) *std.Build.Module {
        const m = ctx.b.createModule(.{
            .root_source_file = ctx.b.path(root),
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .strip = ctx.strip,
        });
        if (deps.curl) {
            // Debug links the shared library, which keeps rebuilds short.
            if (ctx.optimize == .debug) {
                const dir = ctx.dep("libcurl-impersonate");
                m.addLibraryPath(dir);
                m.addRPath(dir);
                m.linkSystemLibrary("curl-impersonate", .{ .use_pkg_config = .no });
            } else m.addObjectFile(ctx.dep(static_curl));
        }
        if (deps.lexbor) m.addObjectFile(ctx.dep("lexbor/build/liblexbor_static.a"));
        if (deps.sqlite) m.addCSourceFile(.{ .file = ctx.dep("sqlite3/sqlite3.c"), .flags = &sqlite_flags });
        if (deps.quickjs) m.addCSourceFiles(.{
            .root = ctx.dep("quickjs-ng"),
            .files = &quickjs_sources,
            .flags = &quickjs_flags,
        });
        return m;
    }

    fn checkNoLgpl(ctx: Context) *std.Build.Step {
        const run = ctx.b.addSystemCommand(&.{ "sh", "-c", no_lgpl_script, "sh" });
        run.setName("check-no-lgpl");
        run.addFileArg2(ctx.dep(static_curl), .{});
        run.expectExitCode(0);
        return &run.step;
    }

    fn dep(ctx: Context, sub_path: []const u8) std.Build.LazyPath {
        return .{ .cwd_relative = ctx.b.pathJoin(&.{ ctx.deps_dir, sub_path }) };
    }
};
