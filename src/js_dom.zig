//! Tier 1.5: runs a page's JavaScript inside the process, with QuickJS-NG on a lexbor DOM, and
//! returns the HTML after the scripts. There is no layout, no canvas and no real waiting: timers
//! fire at once on a virtual clock.
//!
//! The tree lives in lexbor. `Engine` gives JavaScript a few functions on it (`natives`), and
//! `prelude` builds the web API from those. The page can reach the network only through
//! `RunOptions.fetch_fn`, which must refuse internal addresses itself.
//!
//! When to believe the result: `JsResult.rendered`. Everything else, `JsError` included, is a
//! page for Chrome.

const std = @import("std");
const lexbor = @import("c_lexbor.zig");
const q = @import("c_qjs.zig");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;
const Node = lexbor.Node;

pub const SubResponse = struct {
    status: u16 = 200,
    body: []const u8,
    content_type: []const u8 = "",
    /// After redirects. Empty means the requested URL.
    url: []const u8 = "",
};

/// `gpa` is an arena that `run` frees, and everything in the answer must be allocated from it.
/// `url` is absolute and http or https. An error becomes a network error in JavaScript.
/// `error.Skipped` does too, but it means that the page can do without the answer: it uses up no
/// request and counts as skipped, not as failed.
pub const FetchCallback = *const fn (ctx: *anyopaque, gpa: Allocator, method: []const u8, url: []const u8, body: ?[]const u8) anyerror!SubResponse;

pub const RunOptions = struct {
    /// Null leaves the page without a network.
    fetch_fn: ?FetchCallback = null,
    fetch_ctx: *anyopaque = undefined,
    user_agent: [:0]const u8 = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36",
    /// Holds for the JavaScript heap, and separately for the nodes that scripts add.
    memory_limit: usize = 64 << 20,
    stack_limit: usize = 1 << 20,
    /// Real time in scripts. Time inside `fetch_fn` does not count.
    timeout_ms: u32 = 500,
    /// Scripts and data together.
    max_subrequests: u32 = 8,
    max_subresponse_bytes: usize = 4 << 20,
    max_virtual_ms: u32 = 60_000,
    /// `<script src>` on another origin is skipped unless this is set.
    cross_origin_scripts: bool = false,
};

pub const JsError = error{ OutOfMemory, Timeout, ParseFailed };

pub const JsResult = struct {
    /// The document after the scripts, as UTF-8.
    html: []u8,
    /// Text nodes that scripts put into the body, and the new elements around them. Blank text,
    /// scripts and styles do not count.
    nodes_added: usize,
    /// Bytes in those text nodes.
    text_added: usize,
    scripts: u32,
    /// Scripts and callbacks that threw, and promises that were rejected without a handler.
    exceptions: u32,
    /// Whether one of the exceptions may have cost the page its content. The others follow from
    /// what `fetch_fn` skipped, or from a request that the page itself aborted.
    has_fatal_exception: bool,
    subrequests: u32,
    /// Refused by `fetch_fn`, by a limit, or answered with an HTTP error. The rendered text may
    /// then be an error message, so check it before believing it.
    subrequests_failed: u32,
    /// Left out on purpose, by `cross_origin_scripts` or by `error.Skipped`.
    scripts_skipped: u32,
    virtual_ms: u32,
    /// Where a script sent the page. The HTML is what was there before leaving.
    navigation: ?[]u8,
    /// The first fatal exception, or else the first one.
    first_error: ?[]u8,
    /// What scripts wrote to `document.cookie`, as `Set-Cookie` values without control characters.
    /// Only the last write for each name, which may delete the cookie.
    cookies: [][]u8,

    pub fn rendered(self: JsResult) bool {
        return self.nodes_added > 0;
    }

    pub fn deinit(self: *JsResult, gpa: Allocator) void {
        gpa.free(self.html);
        if (self.navigation) |s| gpa.free(s);
        if (self.first_error) |s| gpa.free(s);
        for (self.cookies) |s| gpa.free(s);
        gpa.free(self.cookies);
        self.* = undefined;
    }
};

/// `html` must be UTF-8. Not safe on a thread with less than about 2 MiB of stack.
pub fn run(gpa: Allocator, html: []const u8, base_url: []const u8, opts: RunOptions) JsError!JsResult {
    const doc = try lexbor.Document.parse(html);
    defer doc.deinit();

    var engine: Engine = .{ .gpa = gpa, .arena = .init(gpa), .opts = &opts, .doc = doc.root() };
    defer engine.deinit();
    try engine.selectors.init();
    var node: ?*Node = engine.doc;
    while (node) |n| : (node = following(n, engine.doc)) n.user = @ptrFromInt(original_bit);

    try engine.start(base_url);
    try engine.loop();
    return engine.finish();
}

/// Bits of `Node.user`: the JavaScript object of the node, which is aligned, and one flag.
const original_bit: usize = 1;

const Throw = error{ Throw, OutOfMemory };

const Engine = struct {
    gpa: Allocator,
    /// Strings for the result and names of modules.
    arena: std.heap.ArenaAllocator,
    opts: *const RunOptions,
    doc: *Node,
    selectors: Selectors = .{},

    rt: *q.Runtime = undefined,
    ctx: ?*q.Context = null,
    node_class: q.ClassId = 0,
    protos: [proto_count]q.Value = @splat(q.Value.undefined),
    step: q.Value = q.Value.undefined,
    /// `resolveModule` of the prelude.
    resolve_module: q.Value = q.Value.undefined,
    /// Every URL that `loadModule` asked for. QuickJS keeps the modules that loaded, so a second
    /// request for one of these is for a module that failed.
    modules: std.StringHashMapUnmanaged(void) = .empty,
    /// Rejected promises that nothing has handled in this turn.
    rejections: std.ArrayList(Rejection) = .empty,
    /// One reference for every object in `Node.user`. Nodes live as long as the document.
    objects: std.ArrayList(q.Value) = .empty,

    deadline_ns: i64 = 0,
    virtual_ms: u32 = 0,
    dom_bytes: usize = 0,
    timed_out: bool = false,
    out_of_memory: bool = false,

    scripts: u32 = 0,
    exceptions: u32 = 0,
    subrequests: u32 = 0,
    subrequests_failed: u32 = 0,
    scripts_skipped: u32 = 0,
    navigation: ?[]const u8 = null,
    first_error: ?[]const u8 = null,
    first_fatal: ?[]const u8 = null,
    has_fatal: bool = false,
    /// Calls of a missing function, which are harmless if a script was skipped.
    missing_calls: u32 = 0,
    cookies: std.array_hash_map.String([]const u8) = .empty,

    const Rejection = struct { promise: q.Value, reason: q.Value };

    fn deinit(self: *Engine) void {
        if (self.ctx) |ctx| {
            for (self.rejections.items) |r| freeRejection(ctx, r);
            for (self.objects.items) |v| q.JS_FreeValue(ctx, v);
            for (self.protos) |v| q.JS_FreeValue(ctx, v);
            q.JS_FreeValue(ctx, self.step);
            q.JS_FreeValue(ctx, self.resolve_module);
            q.JS_FreeContext(ctx);
            q.JS_FreeRuntime(self.rt);
        }
        self.objects.deinit(self.gpa);
        self.rejections.deinit(self.gpa);
        self.selectors.deinit();
        self.arena.deinit();
    }

    fn start(self: *Engine, base_url: []const u8) JsError!void {
        const rt = q.JS_NewRuntime3(&.{ .realtime_clock = realtimeClock, .monotonic_clock = monotonicClock, .clock_opaque = self }) orelse
            return error.OutOfMemory;
        q.JS_SetMemoryLimit(rt, self.opts.memory_limit);
        q.JS_SetGCThreshold(rt, 8 << 20);
        q.JS_SetMaxStackSize(rt, self.opts.stack_limit);
        // Makes `Atomics.wait` throw instead of stopping the thread.
        q.JS_SetCanBlock(rt, false);
        q.JS_SetInterruptHandler(rt, interrupt, self);
        q.JS_SetHostPromiseRejectionTracker(rt, promiseRejected, self);
        q.JS_SetModuleLoaderFunc(rt, normalizeModule, loadModule, self);
        const ctx = q.JS_NewContext(rt) orelse {
            q.JS_FreeRuntime(rt);
            return error.OutOfMemory;
        };
        self.rt = rt;
        self.ctx = ctx;
        q.JS_SetContextOpaque(ctx, self);
        self.deadline_ns = sys.monotonicNs() + @as(i64, self.opts.timeout_ms) * std.time.ns_per_ms;

        _ = q.JS_NewClassID(rt, &self.node_class);
        if (q.JS_NewClass(rt, self.node_class, &.{ .class_name = "Node" }) != 0) return error.OutOfMemory;
        self.boot(ctx, base_url) catch {
            self.report(ctx);
            return self.failure() orelse error.OutOfMemory;
        };
    }

    fn boot(self: *Engine, ctx: *q.Context, base_url: []const u8) Throw!void {
        const api = try self.check(q.JS_NewObject(ctx));
        defer q.JS_FreeValue(ctx, api);
        inline for (natives) |native| {
            try setProperty(ctx, api, native.name, try self.check(q.newFunction(ctx, wrapNative(native), native.name, native.arity)));
        }
        try setProperty(ctx, api, "document", try self.wrap(self.doc));
        try setProperty(ctx, api, "url", try self.string(base_url));
        try setProperty(ctx, api, "userAgent", try self.string(self.opts.user_agent));
        try setProperty(ctx, api, "maxVirtualMs", .number(@floatFromInt(self.opts.max_virtual_ms)));
        try setProperty(ctx, api, "crossOriginScripts", .boolean(self.opts.cross_origin_scripts));

        const main = try self.check(q.JS_Eval(ctx, prelude, prelude.len, "prelude", q.eval_type_global));
        defer q.JS_FreeValue(ctx, main);
        const global = q.JS_GetGlobalObject(ctx);
        defer q.JS_FreeValue(ctx, global);
        const entry = try self.check(q.JS_Call(ctx, main, .undefined, 2, &.{ api, global }));
        defer q.JS_FreeValue(ctx, entry);
        self.step = try self.check(q.JS_GetPropertyUint32(ctx, entry, 0));
        self.resolve_module = try self.check(q.JS_GetPropertyUint32(ctx, entry, 1));
    }

    fn loop(self: *Engine) JsError!void {
        const ctx = self.ctx.?;
        while (true) {
            const more = q.JS_Call(ctx, self.step, .undefined, 0, null);
            defer q.JS_FreeValue(ctx, more);
            if (more.isException()) self.report(ctx);
            // Microtasks run between two turns, as in a browser.
            while (true) switch (q.runPendingJob(self.rt)) {
                .none => break,
                .done => if (self.expired()) break,
                .threw => |job_ctx| {
                    self.report(job_ctx);
                    if (self.failure() != null) break;
                },
            };
            self.reportRejections(ctx);
            if (self.expired()) return error.Timeout;
            if (self.failure()) |e| return e;
            if (!more.isException() and q.JS_ToBool(ctx, more) == 0) return;
        }
    }

    /// The error that no script may survive.
    fn failure(self: *const Engine) ?JsError {
        if (self.timed_out) return error.Timeout;
        if (self.out_of_memory) return error.OutOfMemory;
        return null;
    }

    fn finish(self: *Engine) JsError!JsResult {
        const added = countAdded(self.doc);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(self.gpa);
        try serialize(self.gpa, self.doc, false, &out);
        if (!std.unicode.utf8ValidateSlice(out.items)) {
            // A script can cut a surrogate pair in half.
            const fixed = try lexbor.decodeToUtf8(self.gpa, out.items, "text/html; charset=utf-8");
            out.deinit(self.gpa);
            out = .fromOwnedSlice(fixed);
        }
        const navigation = if (self.navigation) |s| try self.gpa.dupe(u8, s) else null;
        errdefer if (navigation) |s| self.gpa.free(s);
        const first_error = if (self.first_fatal orelse self.first_error) |s| try self.gpa.dupe(u8, s) else null;
        errdefer if (first_error) |s| self.gpa.free(s);
        var cookies: std.ArrayList([]u8) = try .initCapacity(self.gpa, self.cookies.count());
        errdefer {
            for (cookies.items) |s| self.gpa.free(s);
            cookies.deinit(self.gpa);
        }
        for (self.cookies.values()) |s| cookies.appendAssumeCapacity(try self.gpa.dupe(u8, s));
        const cookie_list = try cookies.toOwnedSlice(self.gpa);
        errdefer {
            for (cookie_list) |s| self.gpa.free(s);
            self.gpa.free(cookie_list);
        }
        return .{
            .html = try out.toOwnedSlice(self.gpa),
            .nodes_added = added.nodes,
            .text_added = added.text,
            .scripts = self.scripts,
            .exceptions = self.exceptions,
            .has_fatal_exception = self.has_fatal or (self.missing_calls > 0 and self.scripts_skipped == 0),
            .subrequests = self.subrequests,
            .subrequests_failed = self.subrequests_failed,
            .scripts_skipped = self.scripts_skipped,
            .virtual_ms = self.virtual_ms,
            .navigation = navigation,
            .first_error = first_error,
            .cookies = cookie_list,
        };
    }

    fn expired(self: *Engine) bool {
        if (!self.timed_out) self.timed_out = sys.monotonicNs() >= self.deadline_ns;
        return self.timed_out;
    }

    /// Takes the pending exception and remembers it.
    fn report(self: *Engine, ctx: *q.Context) void {
        const exception = q.JS_GetException(ctx);
        defer q.JS_FreeValue(ctx, exception);
        self.reportValue(ctx, exception, null);
    }

    /// `code` is the classic script that threw, if it was one.
    fn reportValue(self: *Engine, ctx: *q.Context, exception: q.Value, code: ?[]const u8) void {
        self.exceptions += 1;
        self.noteOutOfMemory(ctx, exception);
        const message = self.text(exception) catch {
            q.JS_FreeValue(ctx, q.JS_GetException(ctx));
            self.has_fatal = true;
            return;
        };
        defer message.free();
        const kept = message.slice()[0..@min(message.len, 200)];
        if (self.first_error == null) self.first_error = self.arena.allocator().dupe(u8, kept) catch null;
        if (self.isDeliberate(ctx, exception)) return;
        if (code) |source| if (onlyCallsMissing(source, message.slice())) {
            self.missing_calls += 1;
            return;
        };
        self.has_fatal = true;
        if (self.first_fatal == null) self.first_fatal = self.arena.allocator().dupe(u8, kept) catch null;
    }

    /// The error of a request that `fetch_fn` skipped or that the page aborted.
    fn isDeliberate(self: *Engine, ctx: *q.Context, exception: q.Value) bool {
        if (exception.isNullish()) return false;
        const skipped = q.JS_GetPropertyStr(ctx, exception, skipped_mark);
        defer q.JS_FreeValue(ctx, skipped);
        const name_property = q.JS_GetPropertyStr(ctx, exception, "name");
        defer q.JS_FreeValue(ctx, name_property);
        if (skipped.isException() or name_property.isException()) {
            q.JS_FreeValue(ctx, q.JS_GetException(ctx));
            return false;
        }
        if (q.JS_ToBool(ctx, skipped) == 1) return true;
        const name = self.text(name_property) catch {
            q.JS_FreeValue(ctx, q.JS_GetException(ctx));
            return false;
        };
        defer name.free();
        return std.mem.eql(u8, name.slice(), "AbortError");
    }

    /// Reports what a browser would call an `unhandledrejection`.
    fn reportRejections(self: *Engine, ctx: *q.Context) void {
        // Reading an error can run a getter, which may reject another promise.
        var pending = self.rejections;
        self.rejections = .empty;
        defer pending.deinit(self.gpa);
        for (pending.items) |r| {
            self.reportValue(ctx, r.reason, null);
            freeRejection(ctx, r);
        }
    }

    fn freeRejection(ctx: *q.Context, r: Rejection) void {
        q.JS_FreeValue(ctx, r.promise);
        q.JS_FreeValue(ctx, r.reason);
    }

    /// Out of memory is an ordinary exception for a page, which may catch it or lose it in a promise.
    /// The exception is null when there was no room for an error object.
    fn noteOutOfMemory(self: *Engine, ctx: *q.Context, exception: q.Value) void {
        if (exception.isNull()) self.out_of_memory = true;
        if (!q.JS_IsError(exception)) return;
        const property = q.JS_GetPropertyStr(ctx, exception, "message");
        defer q.JS_FreeValue(ctx, property);
        const message = self.text(property) catch return q.JS_FreeValue(ctx, q.JS_GetException(ctx));
        defer message.free();
        if (std.mem.eql(u8, message.slice(), "out of memory")) self.out_of_memory = true;
    }

    fn check(self: *Engine, v: q.Value) Throw!q.Value {
        _ = self;
        return if (v.isException()) error.Throw else v;
    }

    fn string(self: *Engine, s: []const u8) Throw!q.Value {
        return self.check(q.JS_NewStringLen(self.ctx.?, s.ptr, s.len));
    }

    /// Counts memory that lexbor takes for a script and that QuickJS does not see.
    fn charge(self: *Engine, bytes: usize) Throw!void {
        self.dom_bytes +|= bytes;
        if (self.dom_bytes > self.opts.memory_limit) return error.OutOfMemory;
    }

    /// The one object that stands for `node`.
    fn wrap(self: *Engine, node: ?*Node) Throw!q.Value {
        const n = node orelse return .null;
        const ctx = self.ctx.?;
        const bits = @intFromPtr(n.user);
        if (@as(?*anyopaque, @ptrFromInt(bits & ~original_bit))) |object| return q.JS_DupValue(ctx, .object(object));

        const proto = self.protos[@backingInt(Proto.of(n))];
        const v = try self.check(q.JS_NewObjectProtoClass(ctx, if (proto.isNullish()) .null else proto, self.node_class));
        errdefer q.JS_FreeValue(ctx, v);
        _ = q.JS_SetOpaque(v, n);
        try self.objects.append(self.gpa, v);
        n.user = @ptrFromInt(@intFromPtr(v.asObject().?) | (bits & original_bit));
        return q.JS_DupValue(ctx, v);
    }

    fn unwrap(self: *Engine, v: q.Value) Throw!*Node {
        return self.unwrapOptional(v) orelse {
            _ = q.JS_ThrowTypeError(self.ctx.?, "parameter is not of type 'Node'");
            return error.Throw;
        };
    }

    fn unwrapOptional(self: *Engine, v: q.Value) ?*Node {
        return @ptrCast(@alignCast(q.JS_GetOpaque(v, self.node_class) orelse return null));
    }

    fn text(self: *Engine, v: q.Value) Throw!Text {
        var len: usize = 0;
        const ptr = q.JS_ToCStringLen2(self.ctx.?, &len, v, false) orelse return error.Throw;
        return .{ .ctx = self.ctx.?, .ptr = ptr, .len = len };
    }

    /// The answer as UTF-8, in `arena`. Counts it.
    fn request(self: *Engine, arena: Allocator, method: []const u8, url: []const u8, body: ?[]const u8) error{ Failed, Skipped, OutOfMemory }!SubResponse {
        var got = self.ask(arena, method, url, body) catch |err| {
            switch (err) {
                error.Failed => self.subrequests_failed += 1,
                error.Skipped => self.scripts_skipped += 1,
            }
            return err;
        };
        if (got.status >= 400) self.subrequests_failed += 1;
        if (!std.unicode.utf8ValidateSlice(got.body)) {
            got.body = lexbor.decodeToUtf8(arena, got.body, got.content_type) catch return error.OutOfMemory;
        }
        got.body = std.mem.cutPrefix(u8, got.body, "\u{FEFF}") orelse got.body;
        return got;
    }

    fn ask(self: *Engine, arena: Allocator, method: []const u8, url: []const u8, body: ?[]const u8) error{ Failed, Skipped }!SubResponse {
        const fetch_fn = self.opts.fetch_fn orelse return error.Failed;
        if (!std.ascii.startsWithIgnoreCase(url, "http://") and !std.ascii.startsWithIgnoreCase(url, "https://")) return error.Failed;
        if (self.subrequests >= self.opts.max_subrequests) return error.Failed;
        const before = sys.monotonicNs();
        defer self.deadline_ns += sys.monotonicNs() - before;
        const got = fetch_fn(self.opts.fetch_ctx, arena, method, url, body) catch |err| {
            if (err == error.Skipped) return error.Skipped;
            self.subrequests += 1;
            return error.Failed;
        };
        self.subrequests += 1;
        return if (got.body.len > self.opts.max_subresponse_bytes) error.Failed else got;
    }

    /// Compiles a module and loads what it imports. The value is for `JS_EvalFunction`.
    fn compileModule(self: *Engine, code: [:0]const u8, name: [:0]const u8) Throw!q.Value {
        const ctx = self.ctx.?;
        self.scripts += 1;
        const compiled = try self.check(q.JS_Eval(ctx, code.ptr, code.len, name.ptr, q.eval_type_module | q.eval_flag_compile_only | q.eval_flag_backtrace_barrier));
        errdefer q.JS_FreeValue(ctx, compiled);
        const meta = try self.check(q.JS_GetImportMeta(ctx, compiled.asModule().?));
        defer q.JS_FreeValue(ctx, meta);
        try setProperty(ctx, meta, "url", try self.string(name));
        return compiled;
    }

    fn setItem(ctx: *q.Context, out: q.Value, index: usize, v: q.Value) Throw!void {
        if (q.JS_SetPropertyUint32(ctx, out, @intCast(index), v) < 0) return error.Throw;
    }

    fn setProperty(ctx: *q.Context, object: q.Value, name: [*:0]const u8, v: q.Value) Throw!void {
        if (q.JS_SetPropertyStr(ctx, object, name, v) < 0) return error.Throw;
    }
};

/// A property of the error for a request that was skipped. Named in the prelude too.
const skipped_mark = "zrawlSkipped";

/// Whether a script failed because a function of another script is missing, and does nothing but
/// call that function: `gtag('config', …)` without the library that was skipped. Such a script
/// draws nothing. Anything less clear is not one.
fn onlyCallsMissing(code: []const u8, message: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, message, "ReferenceError: ") orelse return false;
    const missing = std.mem.cutSuffix(u8, rest, " is not defined") orelse return false;
    // Classes are more likely to be a web API that this engine lacks.
    if (missing.len == 0 or std.ascii.isUpper(missing[0])) return false;
    for ([_][]const u8{ "document", "window", "location", "HTML", "`" }) |word| {
        if (std.mem.find(u8, code, word) != null) return false;
    }
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, code, at, '(')) |open| : (at = open + 1) {
        const before = std.mem.trimEnd(u8, code[0..open], " \t\r\n");
        var start = before.len;
        while (start > 0 and (std.ascii.isAlphanumeric(before[start - 1]) or std.mem.findScalar(u8, "_$.", before[start - 1]) != null)) start -= 1;
        const callee = before[start..];
        if (callee.len == 0) {
            if (before.len > 0 and (before[before.len - 1] == ')' or before[before.len - 1] == ']')) return false;
            continue;
        }
        const name = std.mem.sliceTo(callee, '.');
        for ([_][]const u8{ missing, "function", "Date" }) |allowed| {
            if (std.mem.eql(u8, name, allowed)) break;
        } else return false;
    }
    return true;
}

/// A borrowed JavaScript string as UTF-8.
const Text = struct {
    ctx: *q.Context,
    ptr: [*:0]const u8,
    len: usize,

    fn slice(self: Text) [:0]const u8 {
        return self.ptr[0..self.len :0];
    }

    fn free(self: Text) void {
        q.JS_FreeCString(self.ctx, self.ptr);
    }
};

/// The order of the array that the prelude passes to `protos`.
const Proto = enum(u8) {
    element,
    text,
    comment,
    fragment,
    other,

    fn of(node: *const Node) Proto {
        return switch (node.type) {
            .element => .element,
            .text, .cdata => .text,
            .comment => .comment,
            .document_fragment => .fragment,
            else => .other,
        };
    }
};
const proto_count = std.enums.values(Proto).len;

fn realtimeClock(ptr: ?*anyopaque) callconv(.c) i64 {
    const engine: *const Engine = @ptrCast(@alignCast(ptr.?));
    return sys.unixNs() + @as(i64, engine.virtual_ms) * std.time.ns_per_ms;
}

fn monotonicClock(ptr: ?*anyopaque) callconv(.c) i64 {
    const engine: *const Engine = @ptrCast(@alignCast(ptr.?));
    return sys.monotonicNs() + @as(i64, engine.virtual_ms) * std.time.ns_per_ms;
}

fn interrupt(_: *q.Context, ptr: ?*anyopaque) callconv(.c) c_int {
    const engine: *Engine = @ptrCast(@alignCast(ptr.?));
    return @intFromBool(engine.expired());
}

fn promiseRejected(ctx: *q.Context, promise: q.Value, reason: q.Value, is_handled: bool, ptr: ?*anyopaque) callconv(.c) void {
    const engine: *Engine = @ptrCast(@alignCast(ptr.?));
    if (is_handled) {
        var i = engine.rejections.items.len;
        while (i > 0) {
            i -= 1;
            if (engine.rejections.items[i].promise.asObject() != promise.asObject()) continue;
            return Engine.freeRejection(ctx, engine.rejections.orderedRemove(i));
        }
        return;
    }
    engine.noteOutOfMemory(ctx, reason);
    engine.rejections.ensureUnusedCapacity(engine.gpa, 1) catch {
        engine.out_of_memory = true;
        return;
    };
    engine.rejections.appendAssumeCapacity(.{ .promise = q.JS_DupValue(ctx, promise), .reason = q.JS_DupValue(ctx, reason) });
}

/// The absolute URL of a module, which is also its identity.
fn normalizeModule(ctx: *q.Context, base: [*:0]const u8, name: [*:0]const u8, ptr: ?*anyopaque) callconv(.c) ?[*:0]u8 {
    const engine: *Engine = @ptrCast(@alignCast(ptr.?));
    const from = engine.string(std.mem.span(base)) catch return null;
    defer q.JS_FreeValue(ctx, from);
    const specifier = engine.string(std.mem.span(name)) catch return null;
    defer q.JS_FreeValue(ctx, specifier);
    const url = engine.check(q.JS_Call(ctx, engine.resolve_module, .undefined, 2, &.{ from, specifier })) catch return null;
    defer q.JS_FreeValue(ctx, url);
    const text = engine.text(url) catch return null;
    defer text.free();
    return q.js_strndup(ctx, text.ptr, text.len);
}

/// Fetches and compiles a module that is not loaded yet, which loads its own imports the same way.
/// An import cycle ends in QuickJS, which registers a module before it looks at its imports, and
/// `max_subrequests` bounds the depth.
fn loadModule(ctx: *q.Context, name: [*:0]const u8, ptr: ?*anyopaque) callconv(.c) ?*q.ModuleDef {
    const engine: *Engine = @ptrCast(@alignCast(ptr.?));
    const compiled = fetchModule(engine, std.mem.span(name)) catch |err| {
        switch (err) {
            error.Throw => {},
            error.Failed => _ = q.JS_ThrowTypeError(ctx, "Failed to fetch dynamically imported module: %s", name),
            error.Skipped => {
                _ = q.JS_ThrowTypeError(ctx, "Failed to fetch dynamically imported module: %s", name);
                const exception = q.JS_GetException(ctx);
                Engine.setProperty(ctx, exception, skipped_mark, .boolean(true)) catch q.JS_FreeValue(ctx, q.JS_GetException(ctx));
                _ = q.JS_Throw(ctx, exception);
            },
            error.OutOfMemory => {
                engine.out_of_memory = true;
                _ = q.JS_ThrowOutOfMemory(ctx);
            },
        }
        return null;
    };
    // The context keeps the module.
    defer q.JS_FreeValue(ctx, compiled);
    return compiled.asModule();
}

fn fetchModule(engine: *Engine, url: [:0]const u8) (Throw || error{ Failed, Skipped })!q.Value {
    if (engine.expired()) return error.Failed;
    if (engine.modules.contains(url)) return error.Failed;
    const arena = engine.arena.allocator();
    try engine.modules.put(arena, try arena.dupe(u8, url), {});
    var scratch: std.heap.ArenaAllocator = .init(engine.gpa);
    defer scratch.deinit();
    const got = try engine.request(scratch.allocator(), "GET", url, null);
    if (got.status >= 400) return error.Failed;
    return engine.compileModule(try scratch.allocator().dupeSentinel(u8, got.body, 0), url);
}

// The functions that the prelude sees as `N`.

const Native = struct {
    name: [:0]const u8,
    arity: c_int,
    call: fn (*Engine, []const q.Value) Throw!q.Value,
};

const natives = [_]Native{
    .{ .name = "protos", .arity = 1, .call = setProtos },
    .{ .name = "type", .arity = 1, .call = nodeType },
    .{ .name = "name", .arity = 1, .call = nodeName },
    .{ .name = "ns", .arity = 1, .call = nodeNamespace },
    .{ .name = "link", .arity = 2, .call = nodeLink },
    .{ .name = "data", .arity = 1, .call = getData },
    .{ .name = "setData", .arity = 2, .call = setData },
    .{ .name = "textOf", .arity = 1, .call = textOf },
    .{ .name = "attr", .arity = 2, .call = getAttribute },
    .{ .name = "setAttr", .arity = 3, .call = setAttribute },
    .{ .name = "delAttr", .arity = 2, .call = removeAttribute },
    .{ .name = "attrs", .arity = 1, .call = listAttributes },
    .{ .name = "create", .arity = 2, .call = createElement },
    .{ .name = "text", .arity = 1, .call = createText },
    .{ .name = "comment", .arity = 1, .call = createComment },
    .{ .name = "fragment", .arity = 0, .call = createFragment },
    .{ .name = "content", .arity = 1, .call = templateContent },
    .{ .name = "insert", .arity = 3, .call = insertNode },
    .{ .name = "remove", .arity = 1, .call = removeNode },
    .{ .name = "clone", .arity = 2, .call = cloneNode },
    .{ .name = "contains", .arity = 2, .call = containsNode },
    .{ .name = "parse", .arity = 2, .call = parseFragment },
    .{ .name = "html", .arity = 2, .call = nodeHtml },
    .{ .name = "find", .arity = 3, .call = findNodes },
    .{ .name = "byId", .arity = 1, .call = findById },
    .{ .name = "eval", .arity = 2, .call = evalScript },
    .{ .name = "evalModule", .arity = 2, .call = evalModule },
    .{ .name = "importModule", .arity = 1, .call = importModule },
    .{ .name = "report", .arity = 1, .call = reportError },
    .{ .name = "fetch", .arity = 3, .call = fetchUrl },
    .{ .name = "cookie", .arity = 2, .call = writeCookie },
    .{ .name = "skipped", .arity = 0, .call = skipScript },
    .{ .name = "navigate", .arity = 1, .call = navigate },
    .{ .name = "clock", .arity = 1, .call = setClock },
};

fn wrapNative(comptime native: Native) q.Function {
    return struct {
        fn call(ctx: *q.Context, _: q.Value, _: c_int, argv: [*]const q.Value) callconv(.c) q.Value {
            const engine: *Engine = @ptrCast(@alignCast(q.JS_GetContextOpaque(ctx).?));
            // The interpreter looks at the clock rarely, and these calls can be slow.
            if (engine.expired()) return q.JS_ThrowInternalError(ctx, "interrupted");
            return native.call(engine, argv[0..native.arity]) catch |err| switch (err) {
                error.Throw => q.Value.exception,
                error.OutOfMemory => {
                    engine.out_of_memory = true;
                    return q.JS_ThrowOutOfMemory(ctx);
                },
            };
        }
    }.call;
}

fn setProtos(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const ctx = engine.ctx.?;
    for (&engine.protos, 0..) |*slot, i| slot.* = try engine.check(q.JS_GetPropertyUint32(ctx, args[0], @intCast(i)));
    return .undefined;
}

fn nodeType(engine: *Engine, args: []const q.Value) Throw!q.Value {
    return .number(@floatFromInt(@backingInt((try engine.unwrap(args[0])).type)));
}

/// Lower case for HTML elements.
fn nodeName(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const el = (try engine.unwrap(args[0])).element() orelse return engine.string("");
    var len: usize = 0;
    const name = lxb_dom_element_qualified_name(el, &len) orelse return engine.string("");
    return engine.string(name[0..len]);
}

/// `lxb_ns_id_enum_t`.
const ns_math = 0x03;
const ns_svg = 0x04;

fn nodeNamespace(engine: *Engine, args: []const q.Value) Throw!q.Value {
    return engine.string(switch ((try engine.unwrap(args[0])).ns) {
        ns_math => "http://www.w3.org/1998/Math/MathML",
        ns_svg => "http://www.w3.org/2000/svg",
        else => "http://www.w3.org/1999/xhtml",
    });
}

/// `UP`, `FIRST`, `LAST`, `NEXT` and `PREV` in the prelude.
fn nodeLink(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const node = try engine.unwrap(args[0]);
    var way: f64 = 0;
    if (q.JS_ToFloat64(engine.ctx.?, &way, args[1]) != 0) return error.Throw;
    return engine.wrap(switch (@as(u3, @intFromFloat(way))) {
        0 => node.parent,
        1 => node.first_child,
        2 => node.last_child,
        3 => node.next,
        else => node.prev,
    });
}

/// Null unless the node is text or a comment.
fn getData(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const node = try engine.unwrap(args[0]);
    return switch (node.type) {
        .text, .cdata, .comment => engine.string(node.data()),
        else => .null,
    };
}

fn setData(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const node = try engine.unwrap(args[0]);
    switch (node.type) {
        .text, .cdata, .comment => {},
        else => return .undefined,
    }
    const value = try engine.text(args[1]);
    defer value.free();
    try engine.charge(value.len);
    if (lxb_dom_node_text_content_set(node, value.ptr, value.len) != lexbor.status_ok) return error.OutOfMemory;
    node.user = @ptrFromInt(@intFromPtr(node.user) & ~original_bit);
    return .undefined;
}

fn textOf(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const root = try engine.unwrap(args[0]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(engine.gpa);
    var node = following(root, root);
    while (node) |n| : (node = following(n, root)) {
        if (n.type == .text or n.type == .cdata) try out.appendSlice(engine.gpa, n.data());
    }
    return engine.string(out.items);
}

fn unwrapElement(engine: *Engine, v: q.Value) Throw!*lexbor.Element {
    return (try engine.unwrap(v)).element() orelse {
        _ = q.JS_ThrowTypeError(engine.ctx.?, "parameter is not of type 'Element'");
        return error.Throw;
    };
}

fn getAttribute(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const el = try unwrapElement(engine, args[0]);
    const name = try engine.text(args[1]);
    defer name.free();
    return engine.string(el.anyAttr(name.slice()) orelse return .null);
}

fn setAttribute(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const el = try unwrapElement(engine, args[0]);
    const name = try engine.text(args[1]);
    defer name.free();
    if (name.len == 0 or std.mem.findAny(u8, name.slice(), " \t\r\n\x0c/>=\x00") != null) {
        _ = q.JS_ThrowDOMException(engine.ctx.?, "InvalidCharacterError", "invalid attribute name");
        return error.Throw;
    }
    const value = try engine.text(args[2]);
    defer value.free();
    try engine.charge(attribute_bytes + name.len + value.len);
    _ = lxb_dom_element_set_attribute(el, name.ptr, name.len, value.ptr, value.len) orelse return error.OutOfMemory;
    return .undefined;
}

fn removeAttribute(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const el = try unwrapElement(engine, args[0]);
    const name = try engine.text(args[1]);
    defer name.free();
    _ = lxb_dom_element_remove_attribute(el, name.ptr, name.len);
    return .undefined;
}

/// `[name, value, name, value, …]`
fn listAttributes(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const el = try unwrapElement(engine, args[0]);
    const ctx = engine.ctx.?;
    const out = try engine.check(q.JS_NewArray(ctx));
    errdefer q.JS_FreeValue(ctx, out);
    var index: usize = 0;
    var attr = el.first_attr;
    while (attr) |a| : (attr = a.next) {
        var len: usize = 0;
        const name = lxb_dom_attr_qualified_name(a, &len) orelse continue;
        try Engine.setItem(ctx, out, index, try engine.string(name[0..len]));
        try Engine.setItem(ctx, out, index + 1, try engine.string(a.value()));
        index += 2;
    }
    return out;
}

const node_bytes = 256;
const attribute_bytes = 160;

fn createElement(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const name = try engine.text(args[0]);
    defer name.free();
    const ns = try engine.text(args[1]);
    defer ns.free();
    if (name.len == 0 or !std.ascii.isAlphabetic(name.ptr[0]) or std.mem.findAny(u8, name.slice(), " \t\r\n\x0c/><\x00") != null) {
        _ = q.JS_ThrowDOMException(engine.ctx.?, "InvalidCharacterError", "invalid element name");
        return error.Throw;
    }
    try engine.charge(node_bytes + name.len);
    const doc = engine.doc.owner_document.?;
    const el = (if (ns.len == 0)
        lxb_dom_document_create_element(doc, name.ptr, name.len, null)
    else
        lxb_dom_element_create(doc, name.ptr, name.len, ns.ptr, ns.len, null, 0, null, 0, false)) orelse return error.OutOfMemory;
    return engine.wrap(&el.node);
}

fn createText(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const value = try engine.text(args[0]);
    defer value.free();
    try engine.charge(node_bytes + value.len);
    return engine.wrap(lxb_dom_document_create_text_node(engine.doc.owner_document.?, value.ptr, value.len) orelse return error.OutOfMemory);
}

fn createComment(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const value = try engine.text(args[0]);
    defer value.free();
    try engine.charge(node_bytes + value.len);
    return engine.wrap(lxb_dom_document_create_comment(engine.doc.owner_document.?, value.ptr, value.len) orelse return error.OutOfMemory);
}

fn newFragment(engine: *Engine) Throw!*Node {
    try engine.charge(node_bytes);
    return lxb_dom_document_create_document_fragment(engine.doc.owner_document.?) orelse error.OutOfMemory;
}

fn createFragment(engine: *Engine, _: []const q.Value) Throw!q.Value {
    return engine.wrap(try newFragment(engine));
}

/// `lxb_html_template_element`, whose children are in a fragment of their own.
const Template = extern struct {
    element: extern struct {
        base: lexbor.Element,
        attr_id: ?*lexbor.Attr,
        attr_class: ?*lexbor.Attr,
        style: ?*anyopaque,
        list: ?*anyopaque,
        condition: c_uint,
        custom_state: c_uint,
    },
    content: ?*Node,
};

/// Null unless the node is a `<template>`.
fn templateContent(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const node = try engine.unwrap(args[0]);
    if (node.type != .element or node.tag() != .template or node.ns == ns_svg) return .null;
    return engine.wrap(@as(*Template, @ptrCast(node)).content);
}

fn insertNode(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const parent = try engine.unwrap(args[0]);
    const node = try engine.unwrap(args[1]);
    var ref = if (args[2].isNullish()) null else try engine.unwrap(args[2]);
    const container = switch (parent.type) {
        .element, .document, .document_fragment => true,
        else => false,
    };
    if (!container or node.type == .document or isWithin(parent, node)) {
        _ = q.JS_ThrowDOMException(engine.ctx.?, "HierarchyRequestError", "the node cannot be inserted here");
        return error.Throw;
    }
    if (ref) |r| {
        if (r.parent != parent) {
            _ = q.JS_ThrowDOMException(engine.ctx.?, "NotFoundError", "the reference is not a child of this node");
            return error.Throw;
        }
        if (r == node) ref = r.next;
    }
    if (node.type == .document_fragment) {
        while (node.first_child) |child| place(parent, child, ref);
    } else place(parent, node, ref);
    return .undefined;
}

fn place(parent: *Node, node: *Node, ref: ?*Node) void {
    lexbor.detach(node);
    if (ref) |r| lexbor.insertBefore(r, node) else lxb_dom_node_insert_child_wo_events(parent, node);
}

fn removeNode(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const node = try engine.unwrap(args[0]);
    if (node.type != .document) lexbor.detach(node);
    return .undefined;
}

fn cloneNode(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const node = try engine.unwrap(args[0]);
    const deep = q.JS_ToBool(engine.ctx.?, args[1]) == 1;
    var bytes: usize = 0;
    var at: ?*Node = node;
    while (at) |n| : (at = if (deep) following(n, node) else null) {
        bytes += node_bytes + n.data().len;
        if (n.element()) |el| {
            var attr = el.first_attr;
            while (attr) |a| : (attr = a.next) bytes += attribute_bytes + a.value().len;
        }
    }
    try engine.charge(bytes);
    const copy = lxb_dom_node_clone(node, deep) orelse return error.OutOfMemory;
    // lexbor copies `user` too.
    at = copy;
    while (at) |n| : (at = following(n, copy)) n.user = null;
    return engine.wrap(copy);
}

fn containsNode(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const ancestor = try engine.unwrap(args[0]);
    return .boolean(isWithin(engine.unwrapOptional(args[1]) orelse return .boolean(false), ancestor));
}

/// Parses as the children of `args[0]` and returns them in a fragment.
fn parseFragment(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const context = engine.unwrapOptional(args[0]) orelse engine.doc;
    const html = try engine.text(args[1]);
    defer html.free();
    const fragment = try newFragment(engine);
    if (html.len > 0) {
        try engine.charge(parsedSize(html.slice()));
        var body: ?*lexbor.Element = null;
        const el = context.element() orelse blk: {
            body = lxb_dom_document_create_element(engine.doc.owner_document.?, "body", 4, null);
            break :blk body orelse return error.OutOfMemory;
        };
        const root = lxb_html_document_parse_fragment(engine.doc.owner_document.?, el, html.ptr, html.len) orelse return error.OutOfMemory;
        while (root.first_child) |child| place(fragment, child, null);
    }
    return engine.wrap(fragment);
}

/// Upper estimate of what lexbor allocates, known before parsing: three bytes can make a node.
fn parsedSize(html: []const u8) usize {
    var bytes = html.len * 2;
    var in_tag = false;
    for (html) |c| switch (c) {
        '<' => {
            in_tag = true;
            bytes += node_bytes;
        },
        '>' => in_tag = false,
        ' ', '\t', '\n', '/', '"', '\'' => bytes += if (in_tag) attribute_bytes / 2 else 0,
        else => {},
    };
    return bytes;
}

fn nodeHtml(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const node = try engine.unwrap(args[0]);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(engine.gpa);
    try serialize(engine.gpa, node, q.JS_ToBool(engine.ctx.?, args[1]) == 1, &out);
    return engine.string(out.items);
}

const Serializer = struct { gpa: Allocator, out: *std.ArrayList(u8) };

fn serialize(gpa: Allocator, node: *Node, with_self: bool, out: *std.ArrayList(u8)) Allocator.Error!void {
    var sink: Serializer = .{ .gpa = gpa, .out = out };
    const status = if (with_self) lxb_html_serialize_tree_cb(node, writeHtml, &sink) else lxb_html_serialize_deep_cb(node, writeHtml, &sink);
    if (status != lexbor.status_ok) return error.OutOfMemory;
}

fn writeHtml(data: [*]const u8, len: usize, ptr: ?*anyopaque) callconv(.c) lexbor.Status {
    const sink: *Serializer = @ptrCast(@alignCast(ptr.?));
    sink.out.appendSlice(sink.gpa, data[0..len]) catch return status_no_memory;
    return lexbor.status_ok;
}

/// Mode 0 returns every match below the node, 1 the first one, 2 whether the node itself matches.
fn findNodes(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const ctx = engine.ctx.?;
    const root = try engine.unwrap(args[0]);
    const selector = try engine.text(args[1]);
    defer selector.free();
    var mode: f64 = 0;
    if (q.JS_ToFloat64(ctx, &mode, args[2]) != 0) return error.Throw;

    var found: Found = .{ .gpa = engine.gpa, .only_first = mode != 0 };
    defer found.nodes.deinit(engine.gpa);
    engine.selectors.find(root, selector.slice(), mode == 2, &found) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidSelector => {
            _ = q.JS_ThrowDOMException(ctx, "SyntaxError", "'%s' is not a valid selector", selector.ptr);
            return error.Throw;
        },
    };
    if (mode == 2) return .boolean(found.nodes.items.len > 0);
    if (mode == 1) return engine.wrap(if (found.nodes.items.len > 0) found.nodes.items[0] else null);

    const out = try engine.check(q.JS_NewArray(ctx));
    errdefer q.JS_FreeValue(ctx, out);
    for (found.nodes.items, 0..) |node, i| try Engine.setItem(ctx, out, i, try engine.wrap(node));
    return out;
}

const Found = struct { gpa: Allocator, only_first: bool, nodes: std.ArrayList(*Node) = .empty };

fn collect(node: *Node, _: u32, ptr: ?*anyopaque) callconv(.c) lexbor.Status {
    const found: *Found = @ptrCast(@alignCast(ptr.?));
    found.nodes.append(found.gpa, node) catch return status_no_memory;
    return if (found.only_first) status_stop else lexbor.status_ok;
}

const Selectors = struct {
    css: ?*CssParser = null,
    memory: ?*CssMemory = null,
    matcher: ?*Matcher = null,

    fn init(self: *Selectors) Allocator.Error!void {
        errdefer self.deinit();
        self.css = lxb_css_parser_create() orelse return error.OutOfMemory;
        self.memory = lxb_css_memory_create() orelse return error.OutOfMemory;
        self.matcher = lxb_selectors_create() orelse return error.OutOfMemory;
        if (lxb_css_parser_init(self.css.?, null) != lexbor.status_ok or
            lxb_css_memory_init(self.memory.?, 128) != lexbor.status_ok or
            lxb_selectors_init(self.matcher.?) != lexbor.status_ok) return error.OutOfMemory;
        lxb_css_parser_memory_set_noi(self.css.?, self.memory.?);
        lxb_selectors_opt_set_noi(self.matcher.?, match_first);
    }

    fn deinit(self: *Selectors) void {
        if (self.matcher) |p| _ = lxb_selectors_destroy(p, true);
        if (self.memory) |p| _ = lxb_css_memory_destroy(p, true);
        if (self.css) |p| _ = lxb_css_parser_destroy(p, true);
        self.* = .{};
    }

    fn find(self: *Selectors, root: *Node, selector: []const u8, self_only: bool, found: *Found) error{ OutOfMemory, InvalidSelector }!void {
        defer lxb_css_memory_clean(self.memory.?);
        const list = lxb_css_selectors_parse(self.css.?, selector.ptr, selector.len) orelse return error.InvalidSelector;
        const status = if (self_only)
            lxb_selectors_match_node(self.matcher.?, root, list, collect, found)
        else
            lxb_selectors_find(self.matcher.?, root, list, collect, found);
        if (status != lexbor.status_ok and status != status_stop) return error.OutOfMemory;
    }
};

fn findById(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const id = try engine.text(args[0]);
    defer id.free();
    if (id.len == 0) return .null;
    var node: ?*Node = engine.doc;
    while (node) |n| : (node = following(n, engine.doc)) {
        const el = n.element() orelse continue;
        var attr = el.first_attr;
        while (attr) |a| : (attr = a.next) {
            if (a.node.local_name == lexbor.attr_id and std.mem.eql(u8, a.value(), id.slice())) return engine.wrap(n);
        }
    }
    return .null;
}

/// A classic script.
fn evalScript(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const ctx = engine.ctx.?;
    const code = try engine.text(args[0]);
    defer code.free();
    const name = try engine.text(args[1]);
    defer name.free();
    engine.scripts += 1;
    const v = q.JS_Eval(ctx, code.ptr, code.len, name.ptr, q.eval_type_global | q.eval_flag_backtrace_barrier);
    defer q.JS_FreeValue(ctx, v);
    if (v.isException()) {
        const exception = q.JS_GetException(ctx);
        defer q.JS_FreeValue(ctx, exception);
        engine.reportValue(ctx, exception, code.slice());
    }
    return .undefined;
}

/// An inline module. When it throws, its promise is rejected, and `reportRejections` sees that.
fn evalModule(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const ctx = engine.ctx.?;
    const code = try engine.text(args[0]);
    defer code.free();
    const name = try engine.text(args[1]);
    defer name.free();
    const compiled = engine.compileModule(code.slice(), name.slice()) catch |err| {
        if (err == error.Throw) engine.report(ctx);
        return if (err == error.Throw) .undefined else err;
    };
    const v = q.JS_EvalFunction(ctx, compiled);
    defer q.JS_FreeValue(ctx, v);
    if (v.isException()) engine.report(ctx);
    return .undefined;
}

/// The promise of a module that is a file.
fn importModule(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const url = try engine.text(args[0]);
    defer url.free();
    return engine.check(q.JS_LoadModule(engine.ctx.?, url.ptr, url.ptr, .undefined));
}

fn reportError(engine: *Engine, args: []const q.Value) Throw!q.Value {
    engine.reportValue(engine.ctx.?, args[0], null);
    return .undefined;
}

/// `[status, body, content type, final URL]`, or null when there is no answer, or false when the
/// page can do without it.
fn fetchUrl(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const method = try engine.text(args[0]);
    defer method.free();
    const url = try engine.text(args[1]);
    defer url.free();
    const body = if (args[2].isNullish()) null else try engine.text(args[2]);
    defer if (body) |b| b.free();

    var scratch: std.heap.ArenaAllocator = .init(engine.gpa);
    defer scratch.deinit();
    const got = engine.request(scratch.allocator(), method.slice(), url.slice(), if (body) |b| b.slice() else null) catch |err| switch (err) {
        error.Failed => return .null,
        error.Skipped => return .boolean(false),
        error.OutOfMemory => |e| return e,
    };
    const ctx = engine.ctx.?;
    const out = try engine.check(q.JS_NewArray(ctx));
    errdefer q.JS_FreeValue(ctx, out);
    try Engine.setItem(ctx, out, 0, .number(@floatFromInt(got.status)));
    for ([_][]const u8{ got.body, got.content_type, got.url }, 1..) |part, i| try Engine.setItem(ctx, out, i, try engine.string(part));
    return out;
}

const max_cookies = 64;
const max_cookie_bytes = 4096;

/// Remembers a write to `document.cookie`. The value may become a header, so it must be one line.
fn writeCookie(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const name = try engine.text(args[0]);
    defer name.free();
    const line = try engine.text(args[1]);
    defer line.free();
    if (line.len > max_cookie_bytes) return .undefined;
    for (line.slice()) |c| if (std.ascii.isControl(c)) return .undefined;
    if (engine.cookies.count() >= max_cookies and !engine.cookies.contains(name.slice())) return .undefined;
    const arena = engine.arena.allocator();
    try engine.cookies.put(arena, try arena.dupe(u8, name.slice()), try arena.dupe(u8, line.slice()));
    return .undefined;
}

fn skipScript(engine: *Engine, _: []const q.Value) Throw!q.Value {
    engine.scripts_skipped += 1;
    return .null;
}

fn navigate(engine: *Engine, args: []const q.Value) Throw!q.Value {
    const url = try engine.text(args[0]);
    defer url.free();
    if (engine.navigation == null) engine.navigation = try engine.arena.allocator().dupe(u8, url.slice());
    return .undefined;
}

fn setClock(engine: *Engine, args: []const q.Value) Throw!q.Value {
    var ms: f64 = 0;
    if (q.JS_ToFloat64(engine.ctx.?, &ms, args[0]) != 0) return error.Throw;
    engine.virtual_ms = @max(engine.virtual_ms, std.math.lossyCast(u32, ms));
    return .undefined;
}

// The tree.

/// The next node in document order below `root`.
fn following(node: *Node, root: *Node) ?*Node {
    if (node.first_child) |child| return child;
    var at = node;
    while (at != root) {
        if (at.next) |next| return next;
        at = at.parent orelse return null;
    }
    return null;
}

fn isWithin(node: *Node, ancestor: *Node) bool {
    var at: ?*Node = node;
    while (at) |n| : (at = n.parent) if (n == ancestor) return true;
    return false;
}

const Added = struct { nodes: usize = 0, text: usize = 0 };

/// Text without `original_bit` in the body, and the new elements around it.
fn countAdded(doc: *Node) Added {
    var added: Added = .{};
    const body = findBody(doc) orelse return added;
    var node: ?*Node = body;
    while (node) |n| : (node = following(n, body)) {
        if (n.type != .text or isOriginal(n)) continue;
        const parent = n.parent orelse continue;
        switch (parent.tag()) {
            .script, .style, .noscript, .template, .iframe, .title => continue,
            else => {},
        }
        const text = std.mem.trim(u8, n.data(), " \t\r\n\x0c");
        if (text.len == 0) continue;
        added.text += text.len;
        added.nodes += 1;
        var at: ?*Node = parent;
        while (at) |p| : (at = p.parent) {
            if (isOriginal(p)) break;
            added.nodes += 1;
            // Counted once.
            p.user = @ptrFromInt(@intFromPtr(p.user) | original_bit);
        }
    }
    return added;
}

fn isOriginal(node: *const Node) bool {
    return @intFromPtr(node.user) & original_bit != 0;
}

fn findBody(doc: *Node) ?*Node {
    var html = doc.first_child;
    while (html) |h| : (html = h.next) {
        if (h.type != .element) continue;
        var child = h.first_child;
        while (child) |c| : (child = c.next) if (c.type == .element and c.tag() == .body) return c;
    }
    return null;
}

const CssParser = opaque {};
const CssMemory = opaque {};
const CssList = opaque {};
const Matcher = opaque {};

const status_no_memory: lexbor.Status = 0x02;
const status_stop: lexbor.Status = 0x13;
/// `LXB_SELECTORS_OPT_MATCH_FIRST`: a node that matches two selectors of a list is found once.
const match_first: c_uint = 1 << 2;

const SerializeFn = fn (data: [*]const u8, len: usize, ctx: ?*anyopaque) callconv(.c) lexbor.Status;
const FoundFn = fn (node: *Node, specificity: u32, ctx: ?*anyopaque) callconv(.c) lexbor.Status;

extern "c" fn lxb_dom_document_create_element(doc: *anyopaque, name: [*]const u8, len: usize, reserved: ?*anyopaque) ?*lexbor.Element;
extern "c" fn lxb_dom_element_create(doc: *anyopaque, name: [*]const u8, len: usize, ns: ?[*]const u8, ns_len: usize, prefix: ?[*]const u8, prefix_len: usize, is: ?[*]const u8, is_len: usize, sync_custom: bool) ?*lexbor.Element;
extern "c" fn lxb_dom_document_create_text_node(doc: *anyopaque, data: [*]const u8, len: usize) ?*Node;
extern "c" fn lxb_dom_document_create_comment(doc: *anyopaque, data: [*]const u8, len: usize) ?*Node;
extern "c" fn lxb_dom_document_create_document_fragment(doc: *anyopaque) ?*Node;
extern "c" fn lxb_dom_node_insert_child_wo_events(parent: *Node, node: *Node) void;
extern "c" fn lxb_dom_node_clone(node: *Node, deep: bool) ?*Node;
extern "c" fn lxb_dom_node_text_content_set(node: *Node, content: [*]const u8, len: usize) lexbor.Status;
extern "c" fn lxb_dom_element_qualified_name(el: *const lexbor.Element, len: *usize) ?[*]const u8;
extern "c" fn lxb_dom_attr_qualified_name(attr: *const lexbor.Attr, len: *usize) ?[*]const u8;
extern "c" fn lxb_dom_element_set_attribute(el: *lexbor.Element, name: [*]const u8, name_len: usize, value: [*]const u8, value_len: usize) ?*lexbor.Attr;
extern "c" fn lxb_dom_element_remove_attribute(el: *lexbor.Element, name: [*]const u8, name_len: usize) lexbor.Status;
extern "c" fn lxb_html_document_parse_fragment(doc: *anyopaque, context: *lexbor.Element, html: [*]const u8, len: usize) ?*Node;
/// The node with its own tag.
extern "c" fn lxb_html_serialize_tree_cb(node: *Node, cb: *const SerializeFn, ctx: ?*anyopaque) lexbor.Status;
/// Only what is inside the node.
extern "c" fn lxb_html_serialize_deep_cb(node: *Node, cb: *const SerializeFn, ctx: ?*anyopaque) lexbor.Status;

extern "c" fn lxb_css_parser_create() ?*CssParser;
extern "c" fn lxb_css_parser_init(parser: *CssParser, tokenizer: ?*anyopaque) lexbor.Status;
extern "c" fn lxb_css_parser_destroy(parser: *CssParser, self_destroy: bool) ?*CssParser;
extern "c" fn lxb_css_parser_memory_set_noi(parser: *CssParser, memory: *CssMemory) void;
extern "c" fn lxb_css_memory_create() ?*CssMemory;
extern "c" fn lxb_css_memory_init(memory: *CssMemory, prepare_count: usize) lexbor.Status;
extern "c" fn lxb_css_memory_clean(memory: *CssMemory) void;
extern "c" fn lxb_css_memory_destroy(memory: *CssMemory, self_destroy: bool) ?*CssMemory;
extern "c" fn lxb_css_selectors_parse(parser: *CssParser, data: [*]const u8, len: usize) ?*CssList;
extern "c" fn lxb_selectors_create() ?*Matcher;
extern "c" fn lxb_selectors_init(matcher: *Matcher) lexbor.Status;
extern "c" fn lxb_selectors_destroy(matcher: *Matcher, self_destroy: bool) ?*Matcher;
extern "c" fn lxb_selectors_opt_set_noi(matcher: *Matcher, opt: c_uint) void;
extern "c" fn lxb_selectors_find(matcher: *Matcher, root: *Node, list: *const CssList, cb: *const FoundFn, ctx: ?*anyopaque) lexbor.Status;
extern "c" fn lxb_selectors_match_node(matcher: *Matcher, node: *Node, list: *const CssList, cb: *const FoundFn, ctx: ?*anyopaque) lexbor.Status;

/// Called once per page with `(N, window)`. Returns `Engine.step` and `Engine.resolve_module`.
/// Page scripts can replace anything on `window` but cannot reach `N`.
const prelude: [:0]const u8 =
    \\(function (N, window) {
    \\'use strict';
    \\const document = N.document;
    \\const UP = 0, FIRST = 1, LAST = 2, NEXT = 3, PREV = 4;
    \\const noop = () => {};
    \\const define = (obj, props) => {
    \\  for (const k in props) Object.defineProperty(obj, k, { value: props[k], writable: true, configurable: true });
    \\};
    \\const accessor = (obj, name, get, set) => Object.defineProperty(obj, name, { get, set, configurable: true, enumerable: true });
    \\const camel = s => s.replace(/-([a-z])/g, (_, c) => c.toUpperCase());
    \\const kebab = s => s.replace(/[A-Z]/g, c => '-' + c.toLowerCase());
    \\const guard = (fn, self, ...args) => { try { return fn.apply(self, args); } catch (e) { N.report(e); } };
    \\
    \\// Events
    \\
    \\const listeners = new WeakMap();
    \\class EventTarget {
    \\  addEventListener(type, fn, opt) {
    \\    const self = this ?? window;
    \\    if (!fn) return;
    \\    let map = listeners.get(self);
    \\    if (!map) listeners.set(self, map = Object.create(null));
    \\    const list = map[type] ||= [];
    \\    if (!list.some(l => l.fn === fn)) list.push({ fn, once: !!(opt && opt.once) });
    \\  }
    \\  removeEventListener(type, fn) {
    \\    const list = listeners.get(this ?? window)?.[type];
    \\    const i = list ? list.findIndex(l => l.fn === fn) : -1;
    \\    if (i >= 0) list.splice(i, 1);
    \\  }
    \\  dispatchEvent(event) {
    \\    const self = this ?? window;
    \\    event.target = event.srcElement = self;
    \\    for (let at = self; at; at = at === document ? window : at instanceof Node ? at.parentNode : null) {
    \\      event.currentTarget = at;
    \\      const own = at['on' + event.type];
    \\      if (typeof own === 'function') guard(own, at, event);
    \\      for (const l of [...(listeners.get(at)?.[event.type] ?? [])]) {
    \\        if (l.once) at.removeEventListener(event.type, l.fn);
    \\        if (typeof l.fn === 'function') guard(l.fn, at, event); else guard(l.fn.handleEvent, l.fn, event);
    \\        if (event.stopped === 2) return !event.defaultPrevented;
    \\      }
    \\      if (!event.bubbles || event.stopped) break;
    \\    }
    \\    return !event.defaultPrevented;
    \\  }
    \\}
    \\class Event {
    \\  constructor(type, init) {
    \\    this.type = String(type);
    \\    this.bubbles = this.cancelable = this.defaultPrevented = false;
    \\    this.detail = null;
    \\    Object.assign(this, init);
    \\    this.timeStamp = performance.now();
    \\    this.stopped = 0;
    \\  }
    \\  initEvent(type, bubbles, cancelable, detail) { Object.assign(this, { type, bubbles, cancelable, detail }); }
    \\  initCustomEvent(...args) { this.initEvent(...args); }
    \\  preventDefault() { if (this.cancelable) this.defaultPrevented = true; }
    \\  stopPropagation() { this.stopped ||= 1; }
    \\  stopImmediatePropagation() { this.stopped = 2; }
    \\  composedPath() { return this.target ? [this.target] : []; }
    \\}
    \\const eventClasses = {};
    \\for (const name of ['CustomEvent', 'UIEvent', 'MouseEvent', 'KeyboardEvent', 'PointerEvent', 'TouchEvent', 'FocusEvent',
    \\  'InputEvent', 'MessageEvent', 'ErrorEvent', 'ProgressEvent', 'PopStateEvent', 'HashChangeEvent', 'PromiseRejectionEvent'])
    \\  eventClasses[name] = { [name]: class extends Event {} }[name];
    \\const fire = (target, type, init) => target.dispatchEvent(new Event(type, init));
    \\
    \\// Nodes
    \\
    \\class NodeList extends Array { item(i) { return this[i] ?? null; } namedItem(id) { return this.find(e => e.id === id || e.getAttribute('name') === id) ?? null; } }
    \\const list = array => Object.setPrototypeOf(array, NodeList.prototype);
    \\const siblings = (node, elementsOnly) => {
    \\  const out = [];
    \\  for (let n = N.link(node, FIRST); n; n = N.link(n, NEXT)) if (!elementsOnly || N.type(n) === 1) out.push(n);
    \\  return out;
    \\};
    \\const element = (node, way) => {
    \\  do node = N.link(node, way); while (node && N.type(node) !== 1);
    \\  return node;
    \\};
    \\const toNode = n => n instanceof Node ? n : N.text(String(n));
    \\const clear = node => { for (let c; (c = N.link(node, FIRST));) N.remove(c); };
    \\const cssEscape = s => String(s).replace(/[^\w\-\u0080-\uffff]/g, '\\$&').replace(/^(-?)(\d)/, '$1\\3$2 ');
    \\
    \\function find(root, selector, mode) {
    \\  if (root === document) flushWrites();
    \\  selector = String(selector);
    \\  if (!selector.includes(':scope')) return N.find(root, selector, mode);
    \\  if (N.type(root) !== 1) return N.find(root, selector.replace(/:scope/g, 'html'), mode);
    \\  N.setAttr(root, 'zrawl-scope', '');
    \\  try { return N.find(root, selector.replace(/:scope/g, '[zrawl-scope]'), mode); } finally { N.delAttr(root, 'zrawl-scope'); }
    \\}
    \\
    \\// Scripts and links made by `createElement` load when they enter the document. Scripts from `innerHTML` never run.
    \\const fresh = new Set();
    \\function insert(parent, node, ref) {
    \\  N.insert(parent, node, ref ?? null);
    \\  for (const s of fresh) {
    \\    const link = N.name(s) === 'link', external = N.attr(s, link ? 'href' : 'src') !== null;
    \\    if (!N.contains(document, s) || !external && (link || !N.textOf(s))) continue;
    \\    fresh.delete(s);
    \\    // A bundler waits for the style sheets of a chunk. They are never fetched.
    \\    if (link) tasks.push(() => fire(s, 'load'));
    \\    // A module must not start inside another one: see `JS_EvalFunction`.
    \\    else if (external || scriptType(s) === 'module') tasks.push(() => runScript(s)); else runScript(s);
    \\  }
    \\  return node;
    \\}
    \\
    \\class Node extends EventTarget {
    \\  get nodeType() { return N.type(this); }
    \\  get nodeName() {
    \\    const type = N.type(this);
    \\    return type === 1 ? this.tagName : type === 3 ? '#text' : type === 8 ? '#comment' : type === 9 ? '#document' : type === 11 ? '#document-fragment' : 'html';
    \\  }
    \\  get parentNode() { return N.link(this, UP); }
    \\  get parentElement() { const p = N.link(this, UP); return p && N.type(p) === 1 ? p : null; }
    \\  get firstChild() { return N.link(this, FIRST); }
    \\  get lastChild() { return N.link(this, LAST); }
    \\  get nextSibling() { return N.link(this, NEXT); }
    \\  get previousSibling() { return N.link(this, PREV); }
    \\  get nextElementSibling() { return element(this, NEXT); }
    \\  get previousElementSibling() { return element(this, PREV); }
    \\  get firstElementChild() { return siblings(this, true)[0] ?? null; }
    \\  get lastElementChild() { return siblings(this, true).at(-1) ?? null; }
    \\  get childNodes() { return list(siblings(this, false)); }
    \\  get children() { return list(siblings(this, true)); }
    \\  get childElementCount() { return siblings(this, true).length; }
    \\  get ownerDocument() { return this === document ? null : document; }
    \\  get isConnected() { return N.contains(document, this); }
    \\  get baseURI() { return baseURL(); }
    \\  get nodeValue() { return N.data(this); }
    \\  set nodeValue(v) { if (N.data(this) !== null) N.setData(this, String(v ?? '')); }
    \\  get textContent() { return this === document ? null : N.data(this) ?? N.textOf(this); }
    \\  set textContent(v) {
    \\    if (N.data(this) !== null) return N.setData(this, String(v ?? ''));
    \\    clear(this);
    \\    if (v !== null && v !== '') N.insert(this, N.text(String(v)), null);
    \\  }
    \\  hasChildNodes() { return N.link(this, FIRST) !== null; }
    \\  contains(other) { return !!other && N.contains(this, other); }
    \\  getRootNode() { let n = this; for (let p; (p = N.link(n, UP));) n = p; return n; }
    \\  isSameNode(other) { return this === other; }
    \\  isEqualNode(other) { return !!other && N.html(this, true) === N.html(other, true); }
    \\  compareDocumentPosition(other) {
    \\    if (this === other) return 0;
    \\    if (N.contains(this, other)) return 20;
    \\    if (N.contains(other, this)) return 10;
    \\    const path = n => { const out = []; for (; n; n = N.link(n, UP)) out.unshift(n); return out; };
    \\    const a = path(this), b = path(other);
    \\    if (a[0] !== b[0]) return 35;
    \\    let i = 0;
    \\    while (a[i] === b[i]) i++;
    \\    for (let n = a[i]; n; n = N.link(n, NEXT)) if (n === b[i]) return 4;
    \\    return 2;
    \\  }
    \\  normalize() {}
    \\  cloneNode(deep) {
    \\    const copy = N.clone(this, !!deep);
    \\    if (fresh.has(this)) fresh.add(copy);
    \\    return copy;
    \\  }
    \\  appendChild(node) { return insert(this, node, null); }
    \\  insertBefore(node, ref) { return insert(this, node, ref); }
    \\  removeChild(node) {
    \\    if (N.link(node, UP) !== this) throw new DOMException('The node is not a child of this node', 'NotFoundError');
    \\    N.remove(node);
    \\    return node;
    \\  }
    \\  replaceChild(node, old) { insert(this, node, old); if (node !== old) N.remove(old); return old; }
    \\  remove() { N.remove(this); }
    \\  before(...nodes) { const p = N.link(this, UP); if (p) for (const n of nodes) insert(p, toNode(n), this); }
    \\  after(...nodes) { const p = N.link(this, UP), ref = N.link(this, NEXT); if (p) for (const n of nodes) insert(p, toNode(n), ref); }
    \\  replaceWith(...nodes) {
    \\    if (nodes.includes(this)) return;
    \\    this.before(...nodes);
    \\    N.remove(this);
    \\  }
    \\  append(...nodes) { for (const n of nodes) insert(this, toNode(n), null); }
    \\  prepend(...nodes) { const ref = N.link(this, FIRST); for (const n of nodes) insert(this, toNode(n), ref); }
    \\  replaceChildren(...nodes) { clear(this); this.append(...nodes); }
    \\  querySelector(s) { return find(this, s, 1); }
    \\  querySelectorAll(s) { return list(find(this, s, 0)); }
    \\  getElementsByTagName(name) { return list(find(this, name === '*' ? '*' : cssEscape(name), 0)); }
    \\  getElementsByTagNameNS(_, name) { return this.getElementsByTagName(name); }
    \\  getElementsByClassName(names) {
    \\    const s = String(names).trim();
    \\    return list(s ? find(this, s.split(/\s+/).map(c => '.' + cssEscape(c)).join(''), 0) : []);
    \\  }
    \\}
    \\['ELEMENT_NODE', 'ATTRIBUTE_NODE', 'TEXT_NODE', 'CDATA_SECTION_NODE', , , 'PROCESSING_INSTRUCTION_NODE', 'COMMENT_NODE', 'DOCUMENT_NODE',
    \\  'DOCUMENT_TYPE_NODE', 'DOCUMENT_FRAGMENT_NODE'].forEach((name, i) => { Node[name] = Node.prototype[name] = i + 1; });
    \\
    \\class CharacterData extends Node {
    \\  get data() { return N.data(this); }
    \\  set data(v) { N.setData(this, String(v ?? '')); }
    \\  get length() { return N.data(this).length; }
    \\  appendData(s) { this.data += s; }
    \\}
    \\class Text extends CharacterData { get wholeText() { return N.data(this); } }
    \\class Comment extends CharacterData {}
    \\class DocumentFragment extends Node { getElementById(id) { return find(this, '#' + cssEscape(id), 1); } }
    \\
    \\class DOMTokenList {
    \\  #el; #name;
    \\  constructor(el, name) { this.#el = el; this.#name = name; }
    \\  get value() { return N.attr(this.#el, this.#name) ?? ''; }
    \\  set value(v) { N.setAttr(this.#el, this.#name, String(v)); }
    \\  #tokens() { return new Set(this.value.split(/\s+/).filter(Boolean)); }
    \\  get length() { return this.#tokens().size; }
    \\  item(i) { return [...this.#tokens()][i] ?? null; }
    \\  contains(c) { return this.#tokens().has(String(c)); }
    \\  add(...names) { const t = this.#tokens(); for (const c of names) t.add(String(c)); this.value = [...t].join(' '); }
    \\  remove(...names) { const t = this.#tokens(); for (const c of names) t.delete(String(c)); if (N.attr(this.#el, this.#name) !== null) this.value = [...t].join(' '); }
    \\  toggle(c, force) { const on = force ?? !this.contains(c); if (on) this.add(c); else this.remove(c); return !!on; }
    \\  replace(a, b) { if (!this.contains(a)) return false; this.remove(a); this.add(b); return true; }
    \\  supports() { return true; }
    \\  forEach(fn, self) { [...this.#tokens()].forEach(fn, self); }
    \\  [Symbol.iterator]() { return this.#tokens().values(); }
    \\  toString() { return this.value; }
    \\}
    \\
    \\// Kept in the attribute, so that the returned HTML says what a script showed or hid.
    \\function styleOf(el) {
    \\  const read = () => new Map([...(N.attr(el, 'style') ?? '').matchAll(/([\w-]+)\s*:\s*((?:[^;(]|\([^)]*\))*)/g)].map(m => [m[1].toLowerCase(), m[2].trim()]));
    \\  const write = (name, value) => {
    \\    const map = read();
    \\    if (value === '' || value == null) { if (!map.delete(name)) return; } else map.set(name, String(value));
    \\    N.setAttr(el, 'style', [...map].map(([k, v]) => k + ': ' + v).join('; '));
    \\  };
    \\  const name = k => k === 'cssFloat' ? 'float' : k.startsWith('--') ? k : kebab(k);
    \\  const methods = {
    \\    getPropertyValue: k => read().get(name(k)) ?? '', getPropertyPriority: () => '',
    \\    setProperty: (k, v) => write(name(k), v),
    \\    removeProperty: k => { const old = read().get(name(k)) ?? ''; write(name(k), ''); return old; },
    \\    item: i => [...read().keys()][i] ?? '',
    \\  };
    \\  return new Proxy({}, {
    \\    get: (_, k) => typeof k === 'symbol' ? undefined : k === 'cssText' ? N.attr(el, 'style') ?? '' : k === 'length' ? read().size : methods[k] ?? read().get(name(k)) ?? '',
    \\    set: (_, k, v) => { if (k === 'cssText') N.setAttr(el, 'style', String(v)); else write(name(String(k)), v); return true; },
    \\    has: (_, k) => typeof k === 'string',
    \\  });
    \\}
    \\const datasetOf = el => new Proxy({}, {
    \\  get: (_, k) => typeof k === 'symbol' ? undefined : N.attr(el, 'data-' + kebab(k)) ?? undefined,
    \\  set: (_, k, v) => { N.setAttr(el, 'data-' + kebab(k), String(v)); return true; },
    \\  has: (_, k) => typeof k === 'string' && N.attr(el, 'data-' + kebab(k)) !== null,
    \\  deleteProperty: (_, k) => { N.delAttr(el, 'data-' + kebab(k)); return true; },
    \\  ownKeys: () => el.getAttributeNames().filter(n => n.startsWith('data-')).map(n => camel(n.slice(5))),
    \\  getOwnPropertyDescriptor: (_, k) => ({ value: N.attr(el, 'data-' + kebab(String(k))) ?? undefined, writable: true, enumerable: true, configurable: true }),
    \\});
    \\const cached = make => { const cache = new WeakMap(); return el => cache.get(el) ?? (cache.set(el, make(el)), cache.get(el)); };
    \\const styleFor = cached(styleOf), datasetFor = cached(datasetOf), classListFor = cached(el => new DOMTokenList(el, 'class')), relListFor = cached(el => new DOMTokenList(el, 'rel'));
    \\const parseInto = (context, html) => N.parse(context, String(html ?? ''));
    \\
    \\class Element extends Node {
    \\  get localName() { return N.name(this); }
    \\  get tagName() { return this.namespaceURI === XHTML ? N.name(this).toUpperCase() : N.name(this); }
    \\  get namespaceURI() { return N.ns(this); }
    \\  get prefix() { return null; }
    \\  get classList() { return classListFor(this); }
    \\  set classList(v) { N.setAttr(this, 'class', String(v)); }
    \\  get dataset() { return datasetFor(this); }
    \\  get style() { return styleFor(this); }
    \\  set style(v) { N.setAttr(this, 'style', String(v)); }
    \\  get attributes() {
    \\    const flat = N.attrs(this), out = [];
    \\    for (let i = 0; i < flat.length; i += 2) {
    \\      out.push({ name: flat[i], nodeName: flat[i], localName: flat[i], value: flat[i + 1], nodeValue: flat[i + 1], specified: true, ownerElement: this });
    \\      out[flat[i]] = out[i / 2];
    \\    }
    \\    return Object.assign(out, { item: i => out[i] ?? null, getNamedItem: n => out.find(a => a.name === n) ?? null });
    \\  }
    \\  getAttributeNames() { return N.attrs(this).filter((_, i) => i % 2 === 0); }
    \\  getAttribute(name) { return N.attr(this, String(name)); }
    \\  getAttributeNode(name) { return this.attributes.getNamedItem(String(name).toLowerCase()); }
    \\  getAttributeNS(_, name) { return N.attr(this, String(name)); }
    \\  setAttribute(name, value) { N.setAttr(this, String(name), String(value)); }
    \\  setAttributeNS(_, name, value) { N.setAttr(this, String(name), String(value)); }
    \\  removeAttribute(name) { N.delAttr(this, String(name)); }
    \\  removeAttributeNS(_, name) { N.delAttr(this, String(name)); }
    \\  hasAttribute(name) { return N.attr(this, String(name)) !== null; }
    \\  hasAttributes() { return N.attrs(this).length > 0; }
    \\  toggleAttribute(name, force) {
    \\    const on = force ?? !this.hasAttribute(name);
    \\    if (on) { if (!this.hasAttribute(name)) this.setAttribute(name, ''); } else this.removeAttribute(name);
    \\    return !!on;
    \\  }
    \\  get content() { return N.name(this) === 'template' ? N.content(this) : N.name(this) === 'meta' ? N.attr(this, 'content') ?? '' : undefined; }
    \\  set content(v) { N.setAttr(this, 'content', String(v)); }
    \\  get innerHTML() { return N.html(N.content(this) ?? this, false); }
    \\  set innerHTML(html) {
    \\    const target = N.content(this) ?? this, parsed = parseInto(this, html);
    \\    clear(target);
    \\    N.insert(target, parsed, null);
    \\  }
    \\  get outerHTML() { return N.html(this, true); }
    \\  set outerHTML(html) { this.replaceWith(parseInto(N.link(this, UP) ?? this, html)); }
    \\  get innerText() { return N.textOf(this); }
    \\  set innerText(v) { this.textContent = v; }
    \\  get outerText() { return N.textOf(this); }
    \\  insertAdjacentHTML(where, html) {
    \\    where = String(where).toLowerCase();
    \\    const outside = where === 'beforebegin' || where === 'afterend';
    \\    this.insertAdjacentElement(where, parseInto(outside ? N.link(this, UP) : this, html));
    \\  }
    \\  insertAdjacentElement(where, node) {
    \\    switch (String(where).toLowerCase()) {
    \\      case 'beforebegin': this.before(node); break;
    \\      case 'afterbegin': this.prepend(node); break;
    \\      case 'beforeend': this.append(node); break;
    \\      case 'afterend': this.after(node); break;
    \\      default: throw new DOMException('Unknown position', 'SyntaxError');
    \\    }
    \\    return node;
    \\  }
    \\  insertAdjacentText(where, s) { this.insertAdjacentElement(where, N.text(String(s))); }
    \\  matches(s) { return find(this, s, 2); }
    \\  webkitMatchesSelector(s) { return find(this, s, 2); }
    \\  closest(s) { for (let e = this; e; e = e.parentElement) if (find(e, s, 2)) return e; return null; }
    \\  getBoundingClientRect() { return { x: 0, y: 0, top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }; }
    \\  getClientRects() { return []; }
    \\  click() { fire(this, 'click', { bubbles: true, cancelable: true }); }
    \\  toString() { return N.name(this) === 'a' ? this.href : '[object HTMLElement]'; }
    \\}
    \\define(Element.prototype, { focus: noop, blur: noop, scrollIntoView: noop, scrollTo: noop, scrollBy: noop, animate: () => ({ finished: Promise.resolve(), cancel: noop, play: noop, pause: noop }) });
    \\class HTMLElement extends Element {}
    \\
    \\const XHTML = 'http://www.w3.org/1999/xhtml';
    \\const reflect = { id: 'id', className: 'class', htmlFor: 'for' };
    \\for (const k of ['name', 'type', 'title', 'alt', 'rel', 'target', 'placeholder', 'lang', 'dir', 'media', 'method', 'srcset', 'role', 'integrity', 'width', 'height', 'label', 'nonce', 'charset']) reflect[k] = k;
    \\for (const k in reflect) accessor(Element.prototype, k, function () { return N.attr(this, reflect[k]) ?? ''; }, function (v) { N.setAttr(this, reflect[k], String(v)); });
    \\for (const k of ['checked', 'disabled', 'selected', 'hidden', 'async', 'defer', 'multiple', 'readOnly', 'required', 'noModule', 'open'])
    \\  accessor(Element.prototype, k, function () { return N.attr(this, k) !== null; }, function (v) { this.toggleAttribute(k, !!v); });
    \\for (const k of ['href', 'src', 'action'])
    \\  accessor(Element.prototype, k, function () { const v = N.attr(this, k); return v === null ? '' : resolve(v) ?? v; }, function (v) { N.setAttr(this, k, String(v)); });
    \\for (const k of ['protocol', 'host', 'hostname', 'port', 'pathname', 'search', 'hash', 'origin'])
    \\  accessor(Element.prototype, k, function () { if (N.name(this) === 'a') return URL.canParse(this.href) ? new URL(this.href)[k] : ''; });
    \\for (const k of ['offsetWidth', 'offsetHeight', 'offsetTop', 'offsetLeft', 'clientWidth', 'clientHeight', 'clientTop', 'clientLeft', 'scrollWidth', 'scrollHeight'])
    \\  accessor(Element.prototype, k, () => 0);
    \\for (const k of ['scrollTop', 'scrollLeft']) accessor(Element.prototype, k, () => 0, noop);
    \\accessor(Element.prototype, 'offsetParent', function () { return this.parentElement; });
    \\accessor(Element.prototype, 'text', function () { return N.textOf(this); }, function (v) { this.textContent = v; });
    \\accessor(Element.prototype, 'options', function () { return N.name(this) === 'select' ? this.querySelectorAll('option') : undefined; });
    \\accessor(Element.prototype, 'tabIndex', () => -1, noop);
    \\// Without it, bundlers fetch every `<link rel=modulepreload>` themselves.
    \\accessor(Element.prototype, 'relList', function () { return ['link', 'a', 'area', 'form'].includes(N.name(this)) ? relListFor(this) : undefined; });
    \\// Says which GPU draws, as the browser tier does. It cannot draw, and there is no 2D context.
    \\const debugInfo = { UNMASKED_VENDOR_WEBGL: 0x9245, UNMASKED_RENDERER_WEBGL: 0x9246 };
    \\const glParameters = new Map([
    \\  [0x1F00, 'WebKit'],
    \\  [0x1F02, 'WebGL 1.0 (OpenGL ES 2.0 Chromium)'],
    \\  [0x8B8C, 'WebGL GLSL ES 1.0 (OpenGL ES GLSL ES 1.0 Chromium)'],
    \\  [0x9245, 'Google Inc. (AMD)'],
    \\  [0x9246, 'ANGLE (AMD, AMD Radeon 680M (radeonsi rembrandt ACO), OpenGL ES 3.2)'],
    \\]);
    \\function getContext(type) {
    \\  if (type !== 'webgl' && type !== 'webgl2') return null;
    \\  const gl = { canvas: this };
    \\  define(gl, {
    \\    VENDOR: 0x1F00, VERSION: 0x1F02, SHADING_LANGUAGE_VERSION: 0x8B8C,
    \\    getParameter: name => name === 0x1F02 && type === 'webgl2' ? 'WebGL 2.0 (OpenGL ES 3.0 Chromium)' : name === 0x8B8C && type === 'webgl2' ? 'WebGL GLSL ES 3.00 (OpenGL ES GLSL ES 3.0 Chromium)' : glParameters.get(name) ?? null,
    \\    getExtension: name => name === 'WEBGL_debug_renderer_info' ? debugInfo : null,
    \\    getSupportedExtensions: () => ['WEBGL_debug_renderer_info'],
    \\  });
    \\  return gl;
    \\}
    \\accessor(Element.prototype, 'getContext', function () { return N.name(this) === 'canvas' ? getContext : undefined; });
    \\function WebGLRenderingContext() {}
    \\function WebGL2RenderingContext() {}
    \\define(window, { WebGLRenderingContext, WebGL2RenderingContext });
    \\const values = new WeakMap(), valued = new Set(['input', 'textarea', 'select', 'option', 'button', 'li', 'param', 'progress']);
    \\accessor(Element.prototype, 'defaultValue', function () { return N.name(this) === 'textarea' ? N.textOf(this) : N.attr(this, 'value') ?? ''; });
    \\accessor(Element.prototype, 'value', function () {
    \\  const name = N.name(this);
    \\  if (!valued.has(name)) return undefined;
    \\  if (values.has(this)) return values.get(this);
    \\  if (name === 'select') return (this.querySelector('option[selected]') ?? this.querySelector('option'))?.value ?? '';
    \\  return N.attr(this, 'value') ?? (name === 'textarea' || name === 'option' ? N.textOf(this) : '');
    \\}, function (v) { values.set(this, String(v ?? '')); });
    \\
    \\// `instanceof` by tag name, since every HTML element shares one prototype.
    \\const tagClasses = {};
    \\for (const [name, tags] of Object.entries({ Anchor: 'a', Body: 'body', Button: 'button', Canvas: 'canvas', Div: 'div', Form: 'form', Head: 'head', Html: 'html', IFrame: 'iframe',
    \\  Image: 'img', Input: 'input', Link: 'link', Media: 'video audio', Meta: 'meta', Option: 'option', Script: 'script', Select: 'select', Span: 'span', Style: 'style', Template: 'template',
    \\  TextArea: 'textarea', Video: 'video' })) {
    \\  const names = tags.split(' '), id = 'HTML' + name + 'Element';
    \\  tagClasses[id] = { [id]: class extends HTMLElement { static [Symbol.hasInstance](o) { return o instanceof Element && names.includes(N.name(o)); } } }[id];
    \\}
    \\class SVGElement extends Element { static [Symbol.hasInstance](o) { return o instanceof Element && o.namespaceURI.endsWith('/svg'); } }
    \\
    \\let ready = 'loading', currentScript = null, writes = '', writeAfter = null;
    \\const cookies = new Map();
    \\const child = (root, name) => siblings(root, true).find(e => N.name(e) === name) ?? null;
    \\
    \\// `document.write` lands right after the running script, or at the end of the body.
    \\function flushWrites() {
    \\  if (!writes) return;
    \\  const html = writes;
    \\  writes = '';
    \\  const anchor = writeAfter ?? currentScript;
    \\  const connected = anchor && N.contains(document, anchor);
    \\  const parent = connected ? N.link(anchor, UP) : document.body ?? document.documentElement;
    \\  const parsed = parseInto(parent, html), last = N.link(parsed, LAST), scripts = N.find(parsed, 'script', 0);
    \\  N.insert(parent, parsed, connected ? N.link(anchor, NEXT) : null);
    \\  writeAfter = last ?? writeAfter;
    \\  boot.unshift(...scripts.map(s => () => runScript(s)));
    \\}
    \\
    \\class Document extends Node {
    \\  get documentElement() { return siblings(this, true)[0] ?? null; }
    \\  get head() { return child(this.documentElement, 'head'); }
    \\  get body() { return child(this.documentElement, 'body'); }
    \\  get title() { return this.querySelector('title')?.textContent.trim() ?? ''; }
    \\  set title(v) {
    \\    let t = this.querySelector('title');
    \\    if (!t) this.head?.appendChild(t = this.createElement('title'));
    \\    if (t) t.textContent = v;
    \\  }
    \\  createElement(name) {
    \\    const el = N.create(String(name), '');
    \\    if (N.name(el) === 'script' || N.name(el) === 'link') fresh.add(el);
    \\    return el;
    \\  }
    \\  createElementNS(ns, name) { return !ns || ns === XHTML ? this.createElement(name) : N.create(String(name), String(ns)); }
    \\  createTextNode(s) { return N.text(String(s)); }
    \\  createComment(s) { return N.comment(String(s)); }
    \\  createDocumentFragment() { return N.fragment(); }
    \\  createEvent() { return new Event(''); }
    \\  createRange() {
    \\    return { createContextualFragment: html => parseInto(document.body, html), setStart: noop, setEnd: noop, setStartBefore: noop, setEndAfter: noop, selectNode: noop,
    \\      selectNodeContents: noop, collapse: noop, getBoundingClientRect: Element.prototype.getBoundingClientRect, getClientRects: () => [], commonAncestorContainer: document };
    \\  }
    \\  createTreeWalker(root, show = 0xffffffff, filter = null) {
    \\    const accept = typeof filter === 'function' ? filter : filter?.acceptNode?.bind(filter);
    \\    return { root, currentNode: root, nextNode() {
    \\      for (let n = this.currentNode; ;) {
    \\        let next = N.link(n, FIRST);
    \\        while (!next) { if (n === root) return null; next = N.link(n, NEXT); if (!next) { n = N.link(n, UP); if (!n) return null; } }
    \\        n = next;
    \\        if (show >>> (N.type(n) - 1) & 1 && (!accept || accept(n) === 1)) return this.currentNode = n;
    \\      }
    \\    } };
    \\  }
    \\  importNode(node, deep) { return node.cloneNode(deep); }
    \\  adoptNode(node) { N.remove(node); return node; }
    \\  getElementById(id) { flushWrites(); return N.byId(String(id)); }
    \\  getElementsByName(name) { return this.querySelectorAll('[name=' + JSON.stringify(String(name)) + ']'); }
    \\  write(...parts) { writes += parts.join(''); if (!currentScript) flushWrites(); }
    \\  writeln(...parts) { this.write(...parts, '\n'); }
    \\  get cookie() { return [...cookies].map(([k, v]) => k + '=' + v).join('; '); }
    \\  set cookie(v) {
    \\    const [pair, ...rest] = String(v).split(';'), at = pair.indexOf('=');
    \\    const name = pair.slice(0, Math.max(at, 0)).trim();
    \\    const expires = rest.map(r => /^\s*expires\s*=(.*)/i.exec(r)?.[1]).find(Boolean);
    \\    if (rest.some(r => /^\s*max-age\s*=\s*(0|-)/i.test(r)) || Date.parse(expires) <= Date.now()) cookies.delete(name); else cookies.set(name, pair.slice(at + 1).trim());
    \\    N.cookie(name, String(v));
    \\  }
    \\  get readyState() { return ready; }
    \\  get currentScript() { return currentScript; }
    \\  get defaultView() { return window; }
    \\  get location() { return location; }
    \\  set location(v) { navigate(v); }
    \\  get URL() { return page.href; }
    \\  get documentURI() { return page.href; }
    \\  get domain() { return page.hostname; }
    \\  get activeElement() { return this.body; }
    \\  get scrollingElement() { return this.documentElement; }
    \\  get doctype() { return siblings(this, false).find(n => N.type(n) === 10) ?? null; }
    \\  get forms() { return this.querySelectorAll('form'); }
    \\  get images() { return this.querySelectorAll('img'); }
    \\  get links() { return this.querySelectorAll('a[href]'); }
    \\  get scripts() { return this.querySelectorAll('script'); }
    \\}
    \\define(Document.prototype, { open: noop, close: noop, hasFocus: () => true, execCommand: () => false, elementFromPoint: () => null, getSelection: () => null,
    \\  referrer: '', compatMode: 'CSS1Compat', characterSet: 'UTF-8', charset: 'UTF-8', contentType: 'text/html', hidden: false, visibilityState: 'visible', styleSheets: [],
    \\  fonts: { ready: Promise.resolve(), load: () => Promise.resolve([]), addEventListener: noop },
    \\  implementation: { hasFeature: () => true, createHTMLDocument: title => new DetachedDocument('<title>' + (title ?? '') + '</title>') } });
    \\class HTMLDocument extends Document {}
    \\class DetachedDocument {
    \\  constructor(html) {
    \\    this.documentElement = N.create('html', '');
    \\    N.insert(this.documentElement, parseInto(this.documentElement, html), null);
    \\  }
    \\  get head() { return child(this.documentElement, 'head'); }
    \\  get body() { return child(this.documentElement, 'body'); }
    \\  get title() { return this.querySelector('title')?.textContent ?? ''; }
    \\  querySelector(s) { return find(this.documentElement, s, 1); }
    \\  querySelectorAll(s) { return list(find(this.documentElement, s, 0)); }
    \\  getElementsByTagName(s) { return this.documentElement.getElementsByTagName(s); }
    \\  getElementById(id) { return this.querySelector('#' + cssEscape(id)); }
    \\}
    \\for (const k of ['createElement', 'createElementNS', 'createTextNode', 'createComment', 'createDocumentFragment'])
    \\  define(DetachedDocument.prototype, { [k]: (...args) => document[k](...args) });
    \\class DOMParser { parseFromString(html) { return new DetachedDocument(html); } }
    \\class XMLSerializer { serializeToString(node) { return N.html(node, true); } }
    \\
    \\N.protos([HTMLElement.prototype, Text.prototype, Comment.prototype, DocumentFragment.prototype, Node.prototype]);
    \\Object.setPrototypeOf(document, HTMLDocument.prototype);
    \\
    \\// URLs
    \\
    \\const ports = { 'http:': '80', 'https:': '443', 'ws:': '80', 'wss:': '443', 'ftp:': '21', 'file:': '' };
    \\const encode = s => s.replace(/[\s"<>`{}]|[^\x00-\x7f]+/g, c => encodeURIComponent(c));
    \\class URL {
    \\  #params = null;
    \\  constructor(input, base) {
    \\    let rest = String(input).trim();
    \\    const scheme = /^([a-zA-Z][\w+.\-]*):/.exec(rest);
    \\    let from = null;
    \\    if (scheme) {
    \\      this.protocol = scheme[0].toLowerCase();
    \\      rest = rest.slice(scheme[0].length);
    \\    } else {
    \\      if (base === undefined) throw new TypeError('Invalid URL');
    \\      from = base instanceof URL ? base : new URL(base);
    \\      this.protocol = from.protocol;
    \\    }
    \\    const cut = c => { const i = rest.indexOf(c), tail = i < 0 ? '' : rest.slice(i); if (i >= 0) rest = rest.slice(0, i); return tail.length > 1 ? encode(tail) : ''; };
    \\    const hasQuery = rest.split('#')[0].includes('?');
    \\    this.hash = cut('#');
    \\    this._search = cut('?');
    \\    this.username = this.password = this.hostname = this.port = '';
    \\    if (scheme && !(this.protocol in ports)) { this.opaque = true; this.pathname = rest; return; }
    \\    rest = rest.replace(/\\/g, '/');
    \\    if (scheme || rest.startsWith('//')) {
    \\      rest = rest.replace(/^\/*/, '');
    \\      const slash = rest.indexOf('/');
    \\      const m = /^(?:([^:@]*)(?::([^@]*))?@)?(\[[^\]]*\]|[^:\[\]\s]*)(?::(\d*))?$/.exec(slash < 0 ? rest : rest.slice(0, slash));
    \\      if (!m || !m[3] && this.protocol !== 'file:') throw new TypeError('Invalid URL');
    \\      this.username = m[1] ?? ''; this.password = m[2] ?? ''; this.hostname = m[3].toLowerCase();
    \\      this.port = m[4] && m[4] !== ports[this.protocol] ? m[4] : '';
    \\      rest = slash < 0 ? '/' : rest.slice(slash);
    \\    } else {
    \\      if (from.opaque) throw new TypeError('Invalid URL');
    \\      this.username = from.username; this.password = from.password; this.hostname = from.hostname; this.port = from.port;
    \\      if (!rest) { rest = from.pathname; if (!hasQuery) this._search = from.search; }
    \\      else if (rest[0] !== '/') rest = from.pathname.slice(0, from.pathname.lastIndexOf('/') + 1) + rest;
    \\    }
    \\    const out = [], parts = rest.split('/').slice(1);
    \\    parts.forEach((p, i) => {
    \\      const dots = p.replace(/%2e/gi, '.');
    \\      if (dots === '..') out.pop(); else if (dots !== '.') return void out.push(p);
    \\      if (i === parts.length - 1) out.push('');
    \\    });
    \\    this.pathname = encode('/' + out.join('/'));
    \\  }
    \\  get search() { return this._search; }
    \\  set search(v) { v = String(v).replace(/^\?/, ''); this._search = v && '?' + encode(v); this.#params = null; }
    \\  get searchParams() { return this.#params ??= new URLSearchParams(this._search, s => { this._search = s && '?' + s; }); }
    \\  get host() { return this.hostname + (this.port && ':' + this.port); }
    \\  set host(v) { [this.hostname, this.port = ''] = String(v).split(':'); }
    \\  get origin() { return this.opaque || this.protocol === 'file:' ? 'null' : this.protocol + '//' + this.host; }
    \\  get href() {
    \\    const user = this.username && this.username + (this.password && ':' + this.password) + '@';
    \\    return this.protocol + (this.opaque ? '' : '//' + user + this.host) + this.pathname + this.search + this.hash;
    \\  }
    \\  toString() { return this.href; }
    \\  toJSON() { return this.href; }
    \\  static canParse(u, base) { try { new URL(u, base); return true; } catch { return false; } }
    \\  static createObjectURL(blob) {
    \\    if (!(blob instanceof Blob)) throw new TypeError('parameter 1 is not of type \'Blob\'');
    \\    const url = 'blob:' + page.origin + '/' + ++lastObjectURL;
    \\    objectURLs.set(url, blob);
    \\    return url;
    \\  }
    \\  static revokeObjectURL(url) { objectURLs.delete(String(url)); }
    \\}
    \\const formEncode = s => encodeURIComponent(s).replace(/%20/g, '+').replace(/[!'()~]/g, c => '%' + c.charCodeAt(0).toString(16).toUpperCase());
    \\const formDecode = s => { s = s.replace(/\+/g, ' '); try { return decodeURIComponent(s); } catch { return s; } };
    \\class URLSearchParams {
    \\  #pairs = []; #changed;
    \\  constructor(init = '', changed = noop) {
    \\    this.#changed = changed;
    \\    if (typeof init === 'object' && init) for (const [k, v] of init[Symbol.iterator] ? init : Object.entries(init)) this.#pairs.push([String(k), String(v)]);
    \\    else for (const part of String(init).replace(/^\?/, '').split('&')) if (part) {
    \\      const at = part.indexOf('=');
    \\      this.#pairs.push(at < 0 ? [formDecode(part), ''] : [formDecode(part.slice(0, at)), formDecode(part.slice(at + 1))]);
    \\    }
    \\  }
    \\  get size() { return this.#pairs.length; }
    \\  append(k, v) { this.#pairs.push([String(k), String(v)]); this.#changed(this.toString()); }
    \\  delete(k) { this.#pairs = this.#pairs.filter(p => p[0] !== String(k)); this.#changed(this.toString()); }
    \\  get(k) { return this.#pairs.find(p => p[0] === String(k))?.[1] ?? null; }
    \\  getAll(k) { return this.#pairs.filter(p => p[0] === String(k)).map(p => p[1]); }
    \\  has(k) { return this.#pairs.some(p => p[0] === String(k)); }
    \\  set(k, v) {
    \\    const first = this.#pairs.find(p => p[0] === String(k));
    \\    if (!first) return this.append(k, v);
    \\    first[1] = String(v);
    \\    this.#pairs = this.#pairs.filter(p => p === first || p[0] !== first[0]);
    \\    this.#changed(this.toString());
    \\  }
    \\  sort() { this.#pairs.sort((a, b) => a[0] < b[0] ? -1 : a[0] > b[0] ? 1 : 0); this.#changed(this.toString()); }
    \\  forEach(fn, self) { for (const [k, v] of this.#pairs) fn.call(self, v, k, this); }
    \\  entries() { return this.#pairs.map(p => [...p]).values(); }
    \\  keys() { return this.#pairs.map(p => p[0]).values(); }
    \\  values() { return this.#pairs.map(p => p[1]).values(); }
    \\  [Symbol.iterator]() { return this.entries(); }
    \\  toString() { return this.#pairs.map(([k, v]) => formEncode(k) + '=' + formEncode(v)).join('&'); }
    \\}
    \\class FormData extends URLSearchParams { constructor() { super(); } }
    \\
    \\let page = new URL(N.url), left = false;
    \\function baseURL() {
    \\  const base = N.find(document, 'base[href]', 1);
    \\  return base && URL.canParse(N.attr(base, 'href'), page) ? new URL(N.attr(base, 'href'), page).href : page.href;
    \\}
    \\const resolve = u => { try { return new URL(u, baseURL()).href; } catch { return null; } };
    \\function navigate(to) {
    \\  const target = resolve(String(to));
    \\  if (!target || !/^https?:/.test(target)) return;
    \\  if (target.split('#')[0] === page.href.split('#')[0] && target.includes('#')) page = new URL(target);
    \\  else { left = true; N.navigate(target); }
    \\}
    \\// Pages that refresh themselves every minute must not count as left. One that has just written a cookie wants to be asked for again with it.
    \\function reload() { if (cookies.size && now < 5000) { left = true; N.navigate(page.href); } }
    \\const location = { assign: navigate, replace: navigate, reload, toString: () => page.href, ancestorOrigins: [] };
    \\for (const k of ['href', 'protocol', 'host', 'hostname', 'port', 'pathname', 'search', 'hash'])
    \\  accessor(location, k, () => page[k], v => { const u = new URL(page); if (k === 'href') return navigate(v); u[k] = k === 'hash' ? '#' + String(v).replace(/^#/, '') : v; navigate(u.href); });
    \\accessor(location, 'origin', () => page.origin);
    \\const history = { state: null, length: 1, scrollRestoration: 'auto', back: noop, forward: noop, go: noop,
    \\  pushState(state, _, u) { this.state = state; if (u != null) page = new URL(u, page); }, replaceState(state, _, u) { this.pushState(state, _, u); } };
    \\
    \\// Network
    \\
    \\class Headers {
    \\  #map = new Map();
    \\  constructor(init) { if (init) for (const [k, v] of init[Symbol.iterator] ? init : Object.entries(init)) this.append(k, v); }
    \\  append(k, v) { k = String(k).toLowerCase(); this.#map.set(k, this.#map.has(k) ? this.#map.get(k) + ', ' + v : String(v)); }
    \\  set(k, v) { this.#map.set(String(k).toLowerCase(), String(v)); }
    \\  get(k) { return this.#map.get(String(k).toLowerCase()) ?? null; }
    \\  has(k) { return this.#map.has(String(k).toLowerCase()); }
    \\  delete(k) { this.#map.delete(String(k).toLowerCase()); }
    \\  forEach(fn, self) { this.#map.forEach((v, k) => fn.call(self, v, k, this)); }
    \\  entries() { return this.#map.entries(); }
    \\  keys() { return this.#map.keys(); }
    \\  values() { return this.#map.values(); }
    \\  [Symbol.iterator]() { return this.#map.entries(); }
    \\}
    \\class Response {
    \\  #body; #stream = null;
    \\  constructor(body = null, init = {}) {
    \\    this.#body = isBinary(body) || body instanceof ReadableStream ? body : body == null ? null : String(body);
    \\    this.status = init.status ?? 200;
    \\    this.ok = this.status >= 200 && this.status < 300;
    \\    this.statusText = init.statusText ?? '';
    \\    this.headers = new Headers(init.headers);
    \\    this.url = init.url ?? '';
    \\    this.type = 'basic'; this.redirected = false; this.bodyUsed = false;
    \\  }
    \\  get body() { return this.#stream ??= this.#body instanceof ReadableStream ? this.#body : this.#body === null ? null : streamOf(this.#body); }
    \\  async #read() {
    \\    if (!this.#stream && !(this.#body instanceof ReadableStream)) return this.#body;
    \\    const parts = [];
    \\    for await (const part of this.body) parts.push(bytesOf(part));
    \\    return joinBytes(parts);
    \\  }
    \\  async text() { return textOf(await this.#read()); }
    \\  async json() { return JSON.parse(textOf(await this.#read())); }
    \\  async bytes() { return bytesOf(await this.#read()).slice(); }
    \\  async arrayBuffer() { return (await this.bytes()).buffer; }
    \\  async blob() { return new Blob([await this.bytes()], { type: this.headers.get('content-type') ?? '' }); }
    \\  clone() {
    \\    if (!this.#stream && !(this.#body instanceof ReadableStream)) return new Response(this.#body, this);
    \\    const [mine, other] = this.body.tee();
    \\    this.#stream = mine;
    \\    return new Response(other, this);
    \\  }
    \\  static json(data, init) { return new Response(JSON.stringify(data), { ...init, headers: { 'content-type': 'application/json' } }); }
    \\}
    \\class Request {
    \\  constructor(input, init = {}) {
    \\    const from = input instanceof Request ? input : { url: resolve(input) ?? String(input), method: 'GET', headers: undefined, body: undefined };
    \\    this.url = from.url;
    \\    this.method = String(init.method ?? from.method).toUpperCase();
    \\    this.headers = new Headers(init.headers ?? from.headers);
    \\    this.body = init.body ?? from.body;
    \\    this.signal = init.signal;
    \\  }
    \\}
    \\const failure = (message, skipped) => {
    \\  const e = new TypeError(message);
    \\  if (skipped) define(e, { zrawlSkipped: true });
    \\  return e;
    \\};
    \\const send = (method, url, body) => {
    \\  if (url.startsWith('blob:')) {
    \\    const blob = objectAt(url);
    \\    return blob ? { status: 200, body: blob, type: blob.type, url } : { error: failure('Failed to fetch') };
    \\  }
    \\  const got = N.fetch(method, url, body == null || method === 'GET' || method === 'HEAD' ? null : textOf(body));
    \\  return got ? { status: got[0], body: got[1], type: got[2], url: got[3] || url } : { error: failure('Failed to fetch', got === false) };
    \\};
    \\function fetch(input, init) {
    \\  return new Promise((done, fail) => {
    \\    const request = new Request(input, init);
    \\    if (request.signal?.aborted) return fail(request.signal.reason);
    \\    const got = send(request.method, request.url, request.body);
    \\    if (got.error) return fail(got.error);
    \\    done(new Response(got.body, { status: got.status, url: got.url, headers: got.type ? { 'content-type': got.type } : {} }));
    \\  });
    \\}
    \\class XMLHttpRequest extends EventTarget {
    \\  #request; #type = '';
    \\  readyState = 0; status = 0; statusText = ''; responseText = ''; responseType = ''; response = ''; responseURL = ''; responseXML = null; timeout = 0; withCredentials = false;
    \\  upload = new EventTarget();
    \\  open(method, url, async = true) { this.#request = { method: String(method).toUpperCase(), url: resolve(url) ?? String(url), async }; this.#state(1); }
    \\  setRequestHeader() {}
    \\  overrideMimeType() {}
    \\  getResponseHeader(name) { return String(name).toLowerCase() === 'content-type' && this.#type || null; }
    \\  getAllResponseHeaders() { return this.#type ? 'content-type: ' + this.#type + '\r\n' : ''; }
    \\  abort() { this.#request = null; }
    \\  #state(n) { this.readyState = n; fire(this, 'readystatechange'); }
    \\  send(body) {
    \\    const request = this.#request;
    \\    if (!request) throw new DOMException('open() was not called', 'InvalidStateError');
    \\    const run = () => {
    \\      if (this.#request !== request) return;
    \\      const got = send(request.method, request.url, body);
    \\      if (!got.error) {
    \\        this.status = got.status; this.responseText = this.response = textOf(got.body); this.responseURL = got.url; this.#type = got.type;
    \\        if (this.responseType === 'json') try { this.response = JSON.parse(this.responseText); } catch { this.response = null; }
    \\        if (this.responseType === 'arraybuffer') this.response = bytesOf(got.body).slice().buffer;
    \\        if (this.responseType === 'blob') this.response = new Blob([got.body], { type: got.type });
    \\        this.#state(2); this.#state(3);
    \\      }
    \\      this.#state(4);
    \\      fire(this, got.error ? 'error' : 'load');
    \\      fire(this, 'loadend');
    \\    };
    \\    if (request.async) tasks.push(run); else run();
    \\  }
    \\}
    \\define(XMLHttpRequest, { UNSENT: 0, OPENED: 1, HEADERS_RECEIVED: 2, LOADING: 3, DONE: 4 });
    \\define(XMLHttpRequest.prototype, { DONE: 4 });
    \\
    \\// Timers. The clock jumps to the next one instead of waiting.
    \\
    \\const MAX_FIRED = 500, MAX_REPEATS = 20, MAX_FRAMES = 100;
    \\const timers = new Map();
    \\let lastTimer = 0, fired = 0, frames = 0, now = 0;
    \\function timer(fn, delay, args, every) {
    \\  const id = ++lastTimer, ms = Math.max(Number(delay) || 0, every ? 4 : 0);
    \\  timers.set(id, { at: now + ms, fn, args, every: every ? ms : 0, left: MAX_REPEATS });
    \\  return id;
    \\}
    \\function runTimer() {
    \\  let id = 0, next = null;
    \\  for (const [k, t] of timers) if (!next || t.at < next.at) { id = k; next = t; }
    \\  if (!next || fired >= MAX_FIRED || next.at > N.maxVirtualMs) return false;
    \\  fired++;
    \\  N.clock(now = next.at);
    \\  if (next.every && --next.left > 0) next.at = now + next.every; else timers.delete(id);
    \\  if (typeof next.fn === 'function') guard(next.fn, window, ...next.args); else N.eval(String(next.fn), page.href);
    \\  return true;
    \\}
    \\const setTimeout = (fn, delay, ...args) => timer(fn, delay, args, false);
    \\const setInterval = (fn, delay, ...args) => timer(fn, delay, args, true);
    \\const clearTimeout = id => { timers.delete(Number(id)); };
    \\const requestAnimationFrame = fn => ++frames > MAX_FRAMES ? 0 : timer(() => fn(performance.now()), 16, [], false);
    \\class MessagePort extends EventTarget {
    \\  postMessage(data) { setTimeout(() => fire(this.other, 'message', { data }), 0); }
    \\  start() {}
    \\  close() {}
    \\}
    \\class MessageChannel { constructor() { this.port1 = new MessagePort(); this.port2 = new MessagePort(); this.port1.other = this.port2; this.port2.other = this.port1; } }
    \\
    \\// Window
    \\
    \\class Storage {
    \\  #map = new Map();
    \\  get length() { return this.#map.size; }
    \\  key(i) { return [...this.#map.keys()][i] ?? null; }
    \\  getItem(k) { return this.#map.get(String(k)) ?? null; }
    \\  setItem(k, v) { this.#map.set(String(k), String(v)); }
    \\  removeItem(k) { this.#map.delete(String(k)); }
    \\  clear() { this.#map.clear(); }
    \\}
    \\class SilentObserver { observe() {} unobserve() {} disconnect() {} takeRecords() { return []; } }
    \\class MutationObserver extends SilentObserver {}
    \\class ResizeObserver extends SilentObserver {}
    \\// Everything counts as visible once, which is what loads lazy content.
    \\class IntersectionObserver extends SilentObserver {
    \\  #fn;
    \\  constructor(fn) { super(); this.#fn = fn; }
    \\  observe(target) {
    \\    const rect = target.getBoundingClientRect();
    \\    setTimeout(() => this.#fn([{ target, isIntersecting: true, intersectionRatio: 1, boundingClientRect: rect, intersectionRect: rect, rootBounds: null, time: now }], this), 0);
    \\  }
    \\}
    \\const abort = (signal, reason = new DOMException('Aborted', 'AbortError')) => {
    \\  if (signal.aborted) return;
    \\  signal.aborted = true;
    \\  signal.reason = reason;
    \\  fire(signal, 'abort');
    \\};
    \\class AbortSignal extends EventTarget {
    \\  aborted = false; reason;
    \\  throwIfAborted() { if (this.aborted) throw this.reason; }
    \\  static abort(reason) { const signal = new AbortSignal(); abort(signal, reason); return signal; }
    \\  static timeout(ms) { const signal = new AbortSignal(); setTimeout(() => abort(signal, new DOMException('The operation timed out', 'TimeoutError')), ms); return signal; }
    \\  static any(signals) {
    \\    const any = new AbortSignal();
    \\    for (const s of signals) if (s.aborted) abort(any, s.reason); else s.addEventListener('abort', () => abort(any, s.reason));
    \\    return any;
    \\  }
    \\}
    \\class AbortController { signal = new AbortSignal(); abort(reason) { abort(this.signal, reason); } }
    \\class TextEncoder { encoding = 'utf-8'; encode(s = '') { return Uint8Array.from(unescape(encodeURIComponent(String(s).toWellFormed())), c => c.charCodeAt(0)); } }
    \\class TextDecoder {
    \\  encoding = 'utf-8'; #rest = new Uint8Array(0);
    \\  decode(data, options) {
    \\    let bytes = data ? bytesOf(data) : new Uint8Array(0), cut = 0;
    \\    if (this.#rest.length) bytes = joinBytes([this.#rest, bytes]);
    \\    // A character that the next chunk completes.
    \\    if (options?.stream) for (let i = 1; i <= 3 && i <= bytes.length; i++) {
    \\      const b = bytes[bytes.length - i];
    \\      if (b >= 0xc0 && (b >= 0xf0 ? 4 : b >= 0xe0 ? 3 : 2) > i) cut = i;
    \\      if (b >= 0xc0 || b < 0x80) break;
    \\    }
    \\    this.#rest = bytes.slice(bytes.length - cut);
    \\    bytes = bytes.subarray(0, bytes.length - cut);
    \\    let s = '';
    \\    for (let i = 0; i < bytes.length; i += 4096) s += String.fromCharCode(...bytes.subarray(i, i + 4096));
    \\    try { return decodeURIComponent(escape(s)); } catch { return s; }
    \\  }
    \\}
    \\// Bytes
    \\
    \\const blobBytes = new WeakMap(), objectURLs = new Map();
    \\let lastObjectURL = 0;
    \\const isBinary = d => d instanceof Blob || d instanceof ArrayBuffer || ArrayBuffer.isView(d);
    \\const bytesOf = d => d instanceof Blob ? blobBytes.get(d) : d instanceof ArrayBuffer ? new Uint8Array(d)
    \\  : ArrayBuffer.isView(d) ? new Uint8Array(d.buffer, d.byteOffset, d.byteLength) : new TextEncoder().encode(String(d ?? ''));
    \\const textOf = d => isBinary(d) ? new TextDecoder().decode(bytesOf(d)) : String(d ?? '');
    \\const objectAt = u => u ? objectURLs.get(u.split('#')[0]) : undefined;
    \\function joinBytes(parts) {
    \\  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
    \\  let at = 0;
    \\  for (const p of parts) { out.set(p, at); at += p.length; }
    \\  return out;
    \\}
    \\class Blob {
    \\  constructor(parts = [], options) {
    \\    blobBytes.set(this, joinBytes([...parts].map(bytesOf)));
    \\    this.type = String(options?.type ?? '').toLowerCase();
    \\  }
    \\  get size() { return bytesOf(this).length; }
    \\  slice(start = 0, end = this.size, type = '') { return new Blob([bytesOf(this).slice(start, end)], { type }); }
    \\  async text() { return textOf(this); }
    \\  async bytes() { return bytesOf(this).slice(); }
    \\  async arrayBuffer() { return bytesOf(this).slice().buffer; }
    \\  stream() { return streamOf(this); }
    \\}
    \\class File extends Blob {
    \\  constructor(parts, name, options) { super(parts, options); this.name = String(name); this.lastModified = options?.lastModified ?? Date.now(); }
    \\}
    \\class FileReader extends EventTarget {
    \\  readyState = 0; result = null; error = null;
    \\  #read(blob, convert) {
    \\    if (!(blob instanceof Blob)) throw new TypeError('parameter 1 is not of type \'Blob\'');
    \\    this.readyState = 1;
    \\    tasks.push(() => {
    \\      if (this.readyState !== 1) return;
    \\      this.result = convert(bytesOf(blob));
    \\      this.readyState = 2;
    \\      fire(this, 'load');
    \\      fire(this, 'loadend');
    \\    });
    \\  }
    \\  readAsText(blob) { this.#read(blob, textOf); }
    \\  readAsArrayBuffer(blob) { this.#read(blob, b => b.slice().buffer); }
    \\  readAsDataURL(blob) { this.#read(blob, b => 'data:' + (blob.type || 'application/octet-stream') + ';base64,' + b.toBase64()); }
    \\  abort() { this.readyState = 2; }
    \\}
    \\
    \\function structuredClone(value) {
    \\  const seen = new Map();
    \\  const copy = v => {
    \\    if (typeof v !== 'object' && typeof v !== 'function' && typeof v !== 'symbol' || v === null) return v;
    \\    if (seen.has(v)) return seen.get(v);
    \\    const keep = c => { seen.set(v, c); return c; };
    \\    if (v instanceof Blob) return v;
    \\    if (typeof v !== 'object' || v instanceof EventTarget || v instanceof Promise || v instanceof WeakMap || v instanceof WeakSet)
    \\      throw new DOMException('The object could not be cloned', 'DataCloneError');
    \\    if (v instanceof Date) return keep(new Date(v));
    \\    if (v instanceof RegExp) return keep(new RegExp(v.source, v.flags));
    \\    if (v instanceof ArrayBuffer) return keep(v.slice(0));
    \\    if (v instanceof DataView) return keep(new DataView(copy(v.buffer), v.byteOffset, v.byteLength));
    \\    if (ArrayBuffer.isView(v)) return keep(new v.constructor(copy(v.buffer), v.byteOffset, v.length));
    \\    if (v instanceof Boolean || v instanceof Number || v instanceof String) return keep(Object(v.valueOf()));
    \\    if (v instanceof Map) { const c = keep(new Map()); for (const [k, x] of v) c.set(copy(k), copy(x)); return c; }
    \\    if (v instanceof Set) { const c = keep(new Set()); for (const x of v) c.add(copy(x)); return c; }
    \\    if (v instanceof Error) {
    \\      const c = keep(new ({ EvalError, RangeError, ReferenceError, SyntaxError, TypeError, URIError }[v.name] ?? Error)(v.message));
    \\      if ('cause' in v) define(c, { cause: copy(v.cause) });
    \\      return c;
    \\    }
    \\    const c = keep(Array.isArray(v) ? new Array(v.length) : {});
    \\    for (const k of Object.keys(v)) c[k] = copy(v[k]);
    \\    return c;
    \\  };
    \\  return copy(value);
    \\}
    \\
    \\// Streams. A source is asked for more only while a reader waits.
    \\
    \\class ReadableStreamDefaultReader { constructor(stream) { return stream.getReader(); } }
    \\class ReadableStream {
    \\  #source; #queue = []; #waiting = []; #state = 'readable'; #error; #started; #pulling = false; #again = false; #ended = Promise.withResolvers();
    \\  locked = false;
    \\  #controller = {
    \\    desired: () => this.#state === 'readable' ? 1 - this.#queue.length : this.#state === 'closed' ? 0 : null,
    \\    get desiredSize() { return this.desired(); },
    \\    byobRequest: null,
    \\    enqueue: value => {
    \\      if (this.#state !== 'readable' || this.closing) throw new TypeError('The stream is closed');
    \\      const next = this.#waiting.shift();
    \\      if (next) next.resolve({ value, done: false }); else this.#queue.push(value);
    \\    },
    \\    close: () => {
    \\      if (this.#state !== 'readable' || this.closing) throw new TypeError('The stream is closed');
    \\      this.closing = true;
    \\      if (!this.#queue.length) this.#finish();
    \\    },
    \\    error: e => {
    \\      if (this.#state !== 'readable') return;
    \\      this.#state = 'errored';
    \\      this.#error = e;
    \\      this.#queue = [];
    \\      for (const w of this.#waiting.splice(0)) w.reject(e);
    \\      this.#ended.reject(e);
    \\    },
    \\  };
    \\  constructor(source) {
    \\    Object.defineProperty(this, 'closing', { value: false, writable: true });
    \\    this.#ended.promise.catch(noop);
    \\    this.#source = source ?? {};
    \\    const c = this.#controller;
    \\    this.#started = Promise.resolve(this.#source.start?.(c));
    \\    this.#started.catch(c.error);
    \\  }
    \\  #finish() {
    \\    this.#state = 'closed';
    \\    for (const w of this.#waiting.splice(0)) w.resolve({ value: undefined, done: true });
    \\    this.#ended.resolve();
    \\  }
    \\  #pull() {
    \\    if (this.#pulling) { this.#again = true; return; }
    \\    if (!this.#source.pull || this.#state !== 'readable' || this.closing) return;
    \\    this.#pulling = true;
    \\    this.#started.then(() => this.#source.pull(this.#controller)).then(() => {
    \\      this.#pulling = false;
    \\      if (this.#again && this.#waiting.length) { this.#again = false; this.#pull(); }
    \\    }).catch(this.#controller.error);
    \\  }
    \\  #read() {
    \\    if (this.#queue.length) {
    \\      const value = this.#queue.shift();
    \\      if (this.closing && !this.#queue.length) this.#finish();
    \\      return Promise.resolve({ value, done: false });
    \\    }
    \\    if (this.#state === 'closed') return Promise.resolve({ value: undefined, done: true });
    \\    if (this.#state === 'errored') return Promise.reject(this.#error);
    \\    const next = Promise.withResolvers();
    \\    this.#waiting.push(next);
    \\    this.#pull();
    \\    return next.promise;
    \\  }
    \\  async #cancel(reason) {
    \\    if (this.#state !== 'readable') return;
    \\    this.#queue = [];
    \\    this.#finish();
    \\    await this.#source.cancel?.(reason);
    \\  }
    \\  getReader() {
    \\    if (this.locked) throw new TypeError('The stream is locked');
    \\    this.locked = true;
    \\    let open = true;
    \\    const released = () => Promise.reject(new TypeError('The reader was released'));
    \\    return Object.assign(Object.create(ReadableStreamDefaultReader.prototype), {
    \\      closed: this.#ended.promise,
    \\      read: () => open ? this.#read() : released(),
    \\      cancel: reason => open ? this.#cancel(reason) : released(),
    \\      releaseLock: () => { if (open) open = this.locked = false; },
    \\    });
    \\  }
    \\  cancel(reason) { return this.locked ? Promise.reject(new TypeError('The stream is locked')) : this.#cancel(reason); }
    \\  tee() {
    \\    const reader = this.getReader(), out = [];
    \\    const pull = () => reader.read().then(({ value, done }) => { for (const c of out) if (done) c.close(); else c.enqueue(value); }, e => { for (const c of out) c.error(e); });
    \\    return [0, 1].map(() => new ReadableStream({ start(c) { out.push(c); }, pull }));
    \\  }
    \\  async pipeTo(dest) {
    \\    const reader = this.getReader(), writer = dest.getWriter();
    \\    try {
    \\      for (let step; !(step = await reader.read()).done;) await writer.write(step.value);
    \\      await writer.close();
    \\    } catch (e) {
    \\      writer.abort(e).catch(noop);
    \\      reader.cancel(e).catch(noop);
    \\      throw e;
    \\    } finally { reader.releaseLock(); writer.releaseLock(); }
    \\  }
    \\  pipeThrough({ writable, readable }) { this.pipeTo(writable).catch(noop); return readable; }
    \\  async *[Symbol.asyncIterator]() {
    \\    const reader = this.getReader();
    \\    try { for (let step; !(step = await reader.read()).done;) yield step.value; } finally { reader.releaseLock(); }
    \\  }
    \\  static from(items) {
    \\    const it = items[Symbol.asyncIterator]?.() ?? items[Symbol.iterator]();
    \\    return new ReadableStream({ async pull(c) { const { value, done } = await it.next(); if (done) c.close(); else c.enqueue(await value); } });
    \\  }
    \\}
    \\class WritableStream {
    \\  #sink; #last; #ended = Promise.withResolvers();
    \\  locked = false;
    \\  constructor(sink) {
    \\    this.#sink = sink ?? {};
    \\    this.#ended.promise.catch(noop);
    \\    this.#last = Promise.resolve(this.#sink.start?.({ error: e => { this.#last = Promise.reject(e); this.#last.catch(noop); } }));
    \\    this.#last.catch(noop);
    \\  }
    \\  #then(step) { const done = this.#last.then(step); this.#last = done; done.catch(this.#ended.reject); return done; }
    \\  getWriter() {
    \\    if (this.locked) throw new TypeError('The stream is locked');
    \\    this.locked = true;
    \\    return {
    \\      ready: Promise.resolve(), closed: this.#ended.promise, desiredSize: 1,
    \\      write: chunk => this.#then(() => this.#sink.write?.(chunk)),
    \\      close: () => this.#then(() => this.#sink.close?.()).then(this.#ended.resolve),
    \\      abort: async reason => { this.#ended.reject(reason); await this.#sink.abort?.(reason); },
    \\      releaseLock: () => { this.locked = false; },
    \\    };
    \\  }
    \\}
    \\class TransformStream {
    \\  constructor(transformer = {}) {
    \\    let out;
    \\    this.readable = new ReadableStream({ start(c) { out = c; } });
    \\    const c = { get desiredSize() { return out.desiredSize; }, enqueue: v => out.enqueue(v), error: e => out.error(e), terminate: () => out.close() };
    \\    this.writable = new WritableStream({
    \\      start: () => transformer.start?.(c),
    \\      write: chunk => transformer.transform ? transformer.transform(chunk, c) : c.enqueue(chunk),
    \\      close: async () => { await transformer.flush?.(c); out.close(); },
    \\      abort: e => out.error(e),
    \\    });
    \\  }
    \\}
    \\class TextDecoderStream extends TransformStream {
    \\  constructor(label) {
    \\    const decoder = new TextDecoder(label);
    \\    super({
    \\      transform(chunk, c) { const s = decoder.decode(chunk, { stream: true }); if (s) c.enqueue(s); },
    \\      flush(c) { const s = decoder.decode(); if (s) c.enqueue(s); },
    \\    });
    \\    this.encoding = decoder.encoding;
    \\  }
    \\}
    \\class TextEncoderStream extends TransformStream {
    \\  encoding = 'utf-8';
    \\  constructor() { super({ transform: (chunk, c) => c.enqueue(new TextEncoder().encode(chunk)) }); }
    \\}
    \\const streamOf = body => new ReadableStream({ start(c) { const b = bytesOf(body); if (b.length) c.enqueue(b.slice()); c.close(); } });
    \\
    \\// IndexedDB that keeps nothing. Every request succeeds, and every read finds an empty store, as on a first visit.
    \\
    \\class IDBRequest extends EventTarget { result; error = null; source = null; transaction = null; readyState = 'pending'; }
    \\class IDBOpenDBRequest extends IDBRequest {}
    \\class IDBVersionChangeEvent extends Event {}
    \\function answer(result, request = new IDBRequest()) {
    \\  tasks.push(() => { request.readyState = 'done'; request.result = result; fire(request, 'success'); });
    \\  return request;
    \\}
    \\class IDBIndex {
    \\  constructor(name, keyPath = null) { this.name = name; this.keyPath = keyPath; }
    \\}
    \\class IDBObjectStore extends IDBIndex {
    \\  indexNames = namesOf([]);
    \\  index(name) { return new IDBIndex(name); }
    \\  createIndex(name, keyPath) { return new IDBIndex(name, keyPath); }
    \\  deleteIndex() {}
    \\  add(_, key) { return answer(key); }
    \\  put(_, key) { return answer(key); }
    \\  delete() { return answer(); }
    \\  clear() { return answer(); }
    \\}
    \\for (const [names, result] of [[['get', 'getKey'], () => undefined], [['getAll', 'getAllKeys'], () => []], [['count'], () => 0], [['openCursor', 'openKeyCursor'], () => null]])
    \\  for (const name of names) define(IDBIndex.prototype, { [name]: () => answer(result()) });
    \\const namesOf = names => Object.assign([...names], { contains: name => names.includes(name), item: i => names[i] ?? null });
    \\class IDBTransaction extends EventTarget {
    \\  error = null;
    \\  constructor(db, mode = 'readonly') {
    \\    super();
    \\    this.db = db; this.mode = mode;
    \\    // Tasks run before timers, so this follows the answers.
    \\    setTimeout(() => fire(this, 'complete'), 0);
    \\  }
    \\  objectStore(name) { return new IDBObjectStore(name); }
    \\  commit() {}
    \\  abort() {}
    \\}
    \\class IDBDatabase extends EventTarget {
    \\  objectStoreNames = namesOf([]);
    \\  constructor(name, version) { super(); this.name = name; this.version = version; }
    \\  createObjectStore(name, options) { this.objectStoreNames = namesOf([...this.objectStoreNames, name]); return new IDBObjectStore(name, options?.keyPath); }
    \\  deleteObjectStore(name) { this.objectStoreNames = namesOf(this.objectStoreNames.filter(n => n !== name)); }
    \\  transaction(_, mode) { return new IDBTransaction(this, mode); }
    \\  close() {}
    \\}
    \\class IDBFactory {
    \\  open(name, version = 1) {
    \\    const request = new IDBOpenDBRequest(), db = new IDBDatabase(String(name), version);
    \\    tasks.push(() => {
    \\      request.result = db;
    \\      request.readyState = 'done';
    \\      request.transaction = new IDBTransaction(db, 'versionchange');
    \\      request.dispatchEvent(new IDBVersionChangeEvent('upgradeneeded', { oldVersion: 0, newVersion: version }));
    \\      request.transaction = null;
    \\      answer(db, request);
    \\    });
    \\    return request;
    \\  }
    \\  deleteDatabase() { return answer(undefined, new IDBOpenDBRequest()); }
    \\  async databases() { return []; }
    \\  cmp(a, b) { return a < b ? -1 : a > b ? 1 : 0; }
    \\}
    \\class IDBKeyRange {
    \\  constructor(lower, upper, lowerOpen = false, upperOpen = false) { Object.assign(this, { lower, upper, lowerOpen, upperOpen }); }
    \\  static only(v) { return new IDBKeyRange(v, v); }
    \\  static lowerBound(v, open) { return new IDBKeyRange(v, undefined, open, true); }
    \\  static upperBound(v, open) { return new IDBKeyRange(undefined, v, true, open); }
    \\  static bound(a, b, aOpen, bOpen) { return new IDBKeyRange(a, b, aOpen, bOpen); }
    \\}
    \\class IDBCursor { advance() {} continue() {} continuePrimaryKey() {} update() { return answer(); } delete() { return answer(); } }
    \\class IDBCursorWithValue extends IDBCursor {}
    \\
    \\class Window extends EventTarget {}
    \\Object.setPrototypeOf(window, Window.prototype);
    \\const pdf = 'Portable Document Format';
    \\const plugins = [
    \\  ['PDF Viewer', 'internal-pdf-viewer', pdf],
    \\  ['Chrome PDF Viewer', 'internal-pdf-viewer', pdf],
    \\  ['Chromium PDF Viewer', 'internal-pdf-viewer', pdf],
    \\  ['Microsoft Edge PDF Viewer', 'internal-pdf-viewer', pdf],
    \\  ['WebKit built-in PDF', 'internal-pdf-viewer', pdf],
    \\].map(([name, filename, description]) => ({ name, filename, description, length: 2 }));
    \\const mimeTypes = ['application/pdf', 'text/pdf'].map(type => ({ type, suffixes: 'pdf', description: pdf, enabledPlugin: plugins[0] }));
    \\define(window, {
    \\  window, self: window, top: window, parent: window, frames: window, frameElement: null, opener: null, closed: false, name: '', length: 0,
    \\  document, history, navigator: { userAgent: N.userAgent, appName: 'Netscape', appVersion: N.userAgent.replace(/^Mozilla\//, ''), product: 'Gecko', vendor: 'Google Inc.',
    \\    platform: 'Linux x86_64', language: 'en-US', languages: ['en-US', 'en', 'ja'], onLine: true, cookieEnabled: true, hardwareConcurrency: 16, deviceMemory: 8, maxTouchPoints: 0, plugins, mimeTypes,
    \\    sendBeacon: () => true, javaEnabled: () => false },
    \\  console: Object.fromEntries(['log', 'info', 'warn', 'error', 'debug', 'trace', 'dir', 'table', 'group', 'groupCollapsed', 'groupEnd', 'time', 'timeEnd', 'timeLog', 'assert', 'count', 'clear'].map(k => [k, noop])),
    \\  localStorage: new Storage(), sessionStorage: new Storage(),
    \\  innerWidth: 1920, innerHeight: 1080, outerWidth: 1920, outerHeight: 1080, devicePixelRatio: 1, scrollX: 0, scrollY: 0, pageXOffset: 0, pageYOffset: 0, screenX: 0, screenY: 0,
    \\  screen: { width: 2560, height: 1440, availWidth: 2560, availHeight: 1440, colorDepth: 24, pixelDepth: 24, orientation: { type: 'landscape-primary', angle: 0 } },
    \\  scroll: noop, scrollTo: noop, scrollBy: noop, alert: noop, confirm: () => false, prompt: () => null, open: () => null, close: noop, print: noop, stop: noop, focus: noop, blur: noop, getSelection: () => null,
    \\  postMessage: data => { setTimeout(() => fire(window, 'message', { data, origin: page.origin, source: window }), 0); },
    \\  matchMedia: media => ({ media, matches: false, addListener: noop, removeListener: noop, addEventListener: noop, removeEventListener: noop }),
    \\  getComputedStyle: el => new Proxy(el.style, { get: (style, k) => k === 'getPropertyValue' ? p => style.getPropertyValue(p) || (p === 'display' ? 'block' : '') : style[k] || (k === 'display' ? 'block' : '') }),
    \\  crypto: { getRandomValues: a => { for (let i = 0; i < a.length; i++) a[i] = Math.random() * 2 ** 32; return a; },
    \\    randomUUID: () => '10000000-1000-4000-8000-100000000000'.replace(/[018]/g, c => (+c ^ Math.random() * 16 >> +c / 4).toString(16)) },
    \\  CSS: { escape: cssEscape, supports: () => false },
    \\  customElements: { define: noop, get: noop, upgrade: noop, whenDefined: () => new Promise(noop) },
    \\  NodeFilter: { FILTER_ACCEPT: 1, FILTER_REJECT: 2, FILTER_SKIP: 3, SHOW_ALL: 0xffffffff, SHOW_ELEMENT: 1, SHOW_TEXT: 4, SHOW_COMMENT: 128 },
    \\  setTimeout, setInterval, clearTimeout, clearInterval: clearTimeout, requestAnimationFrame, cancelAnimationFrame: clearTimeout,
    \\  requestIdleCallback: fn => timer(fn, 1, [{ didTimeout: false, timeRemaining: () => 50 }], false), cancelIdleCallback: clearTimeout,
    \\  setImmediate: (fn, ...args) => timer(fn, 0, args, false), clearImmediate: clearTimeout,
    \\  fetch, XMLHttpRequest, Headers, Request, Response, FormData, URL, URLSearchParams, AbortController, AbortSignal, TextEncoder, TextDecoder, MessageChannel, MessagePort,
    \\  ReadableStream, ReadableStreamDefaultReader, WritableStream, TransformStream, TextDecoderStream, TextEncoderStream, Blob, File, FileReader, structuredClone,
    \\  indexedDB: new IDBFactory(), IDBFactory, IDBDatabase, IDBObjectStore, IDBIndex, IDBTransaction, IDBRequest, IDBOpenDBRequest, IDBKeyRange, IDBCursor, IDBCursorWithValue, IDBVersionChangeEvent,
    \\  EventTarget, Event, ...eventClasses, Node, NodeList, HTMLCollection: NodeList, CharacterData, Text, Comment, DocumentFragment, Element, HTMLElement, ...tagClasses, SVGElement, SVGAnimatedString: class SVGAnimatedString {}, Document, HTMLDocument,
    \\  DOMTokenList, DOMParser, XMLSerializer, Storage, Window, MutationObserver, ResizeObserver, IntersectionObserver,
    \\  Image: function Image(width, height) { const el = document.createElement('img'); if (width !== undefined) el.width = width; if (height !== undefined) el.height = height; return el; },
    \\});
    \\performance.timing ??= { navigationStart: performance.timeOrigin, domLoading: performance.timeOrigin, responseStart: performance.timeOrigin };
    \\for (const k of ['mark', 'measure', 'clearMarks', 'clearMeasures']) performance[k] ??= noop;
    \\for (const k of ['getEntries', 'getEntriesByType', 'getEntriesByName']) performance[k] ??= () => [];
    \\window.queueMicrotask ??= fn => { Promise.resolve().then(() => guard(fn, undefined)); };
    \\accessor(window, 'location', () => location, navigate);
    \\
    \\// The page
    \\
    \\const boot = [], tasks = [];
    \\let loaded = false;
    \\const javascript = /^(|module|(text|application)\/(x-)?(java|ecma)script)$/i;
    \\
    \\const scriptType = s => (N.attr(s, 'type') ?? '').split(';')[0].trim().toLowerCase();
    \\const allowed = url => N.crossOriginScripts || new URL(url).origin === page.origin;
    \\
    \\function runScript(s) {
    \\  const type = scriptType(s);
    \\  if (type === 'importmap') return guard(readImportMap, undefined, N.textOf(s));
    \\  if (!javascript.test(type) || N.attr(s, 'nomodule') !== null) return;
    \\  const src = N.attr(s, 'src'), module = type === 'module';
    \\  let code = '', name = module ? baseURL() : page.href;
    \\  if (src !== null) {
    \\    name = resolve(src);
    \\    const blob = objectAt(name);
    \\    if (blob) code = textOf(blob);
    \\    else if (module && name) return void N.importModule(name).then(() => fire(s, 'load'), e => { N.report(e); fire(s, 'error'); });
    \\    else {
    \\      const got = name && (allowed(name) ? N.fetch('GET', name, null) : N.skipped());
    \\      if (!got || got[0] >= 400) return void fire(s, 'error');
    \\      code = got[1];
    \\    }
    \\  } else code = N.textOf(s);
    \\  const outer = currentScript;
    \\  currentScript = module ? null : s;
    \\  writeAfter = null;
    \\  if (module) N.evalModule(code, name); else N.eval(code, name);
    \\  flushWrites();
    \\  currentScript = outer;
    \\  if (src !== null) fire(s, 'load');
    \\}
    \\
    \\const importMap = new Map();
    \\function readImportMap(json) {
    \\  for (const [k, v] of Object.entries(JSON.parse(json).imports ?? {})) if (!importMap.has(k)) importMap.set(k, resolve(v));
    \\}
    \\// The URL that an `import` in `base` means. It names the module, so it must not depend on who asks.
    \\function resolveModule(base, name) {
    \\  const relative = /^\.{0,2}\//.test(name), from = URL.canParse(base) ? base : baseURL();
    \\  const key = relative ? new URL(name, from).href : name;
    \\  const prefix = importMap.has(key) ? key : [...importMap.keys()].filter(k => k.endsWith('/') && key.startsWith(k)).sort((a, b) => b.length - a.length)[0];
    \\  const url = prefix ? new URL(key.slice(prefix.length), importMap.get(prefix)).href : key;
    \\  if (!URL.canParse(url)) throw new TypeError('Failed to resolve module specifier "' + name + '"');
    \\  if (!allowed(url)) { N.skipped(); throw failure('Failed to fetch dynamically imported module: ' + url, true); }
    \\  return new URL(url).href;
    \\}
    \\
    \\const scripts = N.find(document, 'script', 0);
    \\const deferred = s => N.attr(s, 'type')?.toLowerCase() === 'module' || N.attr(s, 'defer') !== null && N.attr(s, 'src') !== null;
    \\for (const s of [...scripts.filter(s => !deferred(s)), ...scripts.filter(deferred)]) boot.push(() => runScript(s));
    \\boot.push(() => {
    \\  ready = 'interactive';
    \\  fire(document, 'readystatechange');
    \\  fire(document, 'DOMContentLoaded', { bubbles: true });
    \\});
    \\function load() {
    \\  loaded = true;
    \\  ready = 'complete';
    \\  fire(document, 'readystatechange');
    \\  const body = document.body, inline = body && N.attr(body, 'onload');
    \\  fire(window, 'load');
    \\  if (inline) N.eval('(function (event) {' + inline + '\n}).call(document.body)', page.href);
    \\  else if (typeof body?.onload === 'function') guard(body.onload, window, new Event('load'));
    \\  fire(window, 'pageshow');
    \\}
    \\
    \\// One turn of the event loop. False when nothing is left to do.
    \\const turn = () => {
    \\  if (left) return false;
    \\  if (boot.length) boot.shift()();
    \\  else if (tasks.length) tasks.shift()();
    \\  else if (!loaded) load();
    \\  else return runTimer();
    \\  return true;
    \\};
    \\return [turn, resolveModule];
    \\})
;

const testing = std.testing;

const page_url = "https://site.test/dir/page?x=1";

/// A network of fixed answers. An unknown URL is a 404.
const FakeSite = struct {
    pages: []const [2][]const u8 = &.{},
    log: std.ArrayList(u8) = .empty,

    fn fetch(ctx: *anyopaque, gpa: Allocator, method: []const u8, url: []const u8, body: ?[]const u8) anyerror!SubResponse {
        const self: *FakeSite = @ptrCast(@alignCast(ctx));
        try self.log.print(testing.allocator, "{s} {s} {s}\n", .{ method, url, body orelse "-" });
        if (std.mem.endsWith(u8, url, "/refused")) return error.ForbiddenAddress;
        for (self.pages) |page| {
            if (std.mem.eql(u8, page[0], url)) return .{ .body = try gpa.dupe(u8, page[1]), .content_type = "application/json" };
        }
        return .{ .status = 404, .body = "not found" };
    }

    fn run(self: *FakeSite, html: []const u8) JsError!JsResult {
        return js_run(testing.allocator, html, page_url, .{ .fetch_fn = fetch, .fetch_ctx = self });
    }

    fn deinit(self: *FakeSite) void {
        self.log.deinit(testing.allocator);
    }
};
const js_run = run;

fn runHtml(html: []const u8) JsError!JsResult {
    return run(testing.allocator, html, page_url, .{});
}

/// Runs `script` in a page with `body`, and compares what it passes to `out(…)`, one per line.
fn expectOutput(body: []const u8, script: []const u8, expected: []const u8) !void {
    const html = try std.mem.concat(testing.allocator, u8, &.{
        "<!doctype html><html><head><title>T</title></head><body>",                                                                                                             body,
        "<pre id=out></pre><script>const lines=[];const out=(...a)=>{lines.push(a.map(String).join(' '))};try{",                                                                script,
        "}catch(e){out('threw',e)}\naddEventListener('load',()=>setTimeout(()=>{document.getElementById('out').textContent=lines.join('\\n')},50000));</script></body></html>",
    });
    defer testing.allocator.free(html);
    var result = try runHtml(html);
    defer result.deinit(testing.allocator);
    const start = (std.mem.find(u8, result.html, "<pre id=\"out\">") orelse return error.TestNoOutput) + "<pre id=\"out\">".len;
    const end = std.mem.findPos(u8, result.html, start, "</pre>").?;
    errdefer std.debug.print("first error: {?s}\n", .{result.first_error});
    try testing.expectEqualStrings(expected, result.html[start..end]);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) return;
    std.debug.print("missing: {s}\nin: {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

test "document.write of a script that a same-origin library supports" {
    var site: FakeSite = .{ .pages = &.{.{ "https://site.test/static/lib.js", "window.join = (xs) => xs.map(x => '<a class=tag>' + x + '</a>').join(' ');" }} };
    defer site.deinit();
    var result = try site.run(
        \\<!doctype html><body><h1>Quotes</h1><script src="/static/lib.js"></script><script>
        \\var data = [{text: "“One”", author: "A", tags: ["x", "y"]}, {text: "“Two”", author: "B", tags: []}];
        \\for (var i in data) {
        \\  var d = data[i];
        \\  document.write("<div class='quote'><span class='text'>" + d.text + "</span><span>by <small class='author'>" + d.author + "</small></span>" + join(d.tags) + "</div>");
        \\}
        \\</script><footer>end</footer></body>
    );
    defer result.deinit(testing.allocator);
    try testing.expect(result.rendered());
    try testing.expectEqual(2, std.mem.count(u8, result.html, "class=\"quote\""));
    try expectContains(result.html, "“Two”</span><span>by <small class=\"author\">B</small></span></div><footer>end</footer>");
    try testing.expectEqualStrings("GET https://site.test/static/lib.js -\n", site.log.items);
    try testing.expectEqual(0, result.exceptions);
}

test "a 10 second timer takes no real time" {
    const before = sys.monotonicNs();
    var result = try runHtml(
        \\<body><div id="placeholder">Loading</div><script>
        \\const t0 = Date.now(), p0 = performance.now();
        \\setTimeout(function () {
        \\  const el = document.getElementById("placeholder");
        \\  el.innerHTML = "";
        \\  for (let i = 0; i < 10; i++) el.innerHTML += "<div class=quote>Quote " + i + "</div>";
        \\  el.innerHTML += "<i>" + (Date.now() - t0 >= 10000 && performance.now() - p0 >= 10000) + "</i>";
        \\}, 10000);
        \\</script></body>
    );
    defer result.deinit(testing.allocator);
    const elapsed_ms = @divTrunc(sys.monotonicNs() - before, std.time.ns_per_ms);
    try testing.expectEqual(10, std.mem.count(u8, result.html, "class=\"quote\""));
    try expectContains(result.html, "<i>true</i>");
    try testing.expectEqual(10_000, result.virtual_ms);
    try testing.expect(elapsed_ms < 2_000);
}

test "fetch, promises and scripts that throw" {
    var site: FakeSite = .{ .pages = &.{.{ "https://site.test/ajax/products", "[{\"name\":\"Hoodie\",\"price\":\"$52\"},{\"name\":\"Bag\",\"price\":\"$34\"}]" }} };
    defer site.deinit();
    var result = try site.run(
        \\<body><div id="grid">Loading…</div>
        \\<script src="https://cdn.other.test/turnstile.js"></script>
        \\<script>gtag('config', 'x');</script>
        \\<script>document.createElement('canvas').getContext('2d').fillRect(0, 0, 1, 1);</script>
        \\<script>this is not JavaScript</script>
        \\<script>
        \\document.addEventListener('DOMContentLoaded', () => {
        \\  const load = () => fetch('/ajax/products').then(r => r.json()).then(data => {
        \\    const grid = document.getElementById('grid');
        \\    grid.innerHTML = '';
        \\    data.forEach(p => grid.insertAdjacentHTML('beforeend', `<div class="product-item"><b>${p.name}</b> ${p.price}</div>`));
        \\  }).catch(e => console.error(e));
        \\  load();
        \\});
        \\</script></body>
    );
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "<div id=\"grid\"><div class=\"product-item\"><b>Hoodie</b> $52</div><div class=\"product-item\"><b>Bag</b> $34</div></div>");
    try testing.expect(result.rendered());
    try testing.expectEqual(3, result.exceptions);
    try testing.expectEqual(1, result.scripts_skipped);
    try testing.expectEqual(1, result.subrequests);
    // The call of a library that was skipped comes first, but it is harmless.
    try testing.expectEqualStrings("TypeError: cannot read property 'fillRect' of null", result.first_error.?);
    try testing.expect(result.has_fatal_exception);
    // Two elements with text in each product, and the price beside the name.
    try testing.expectEqual(8, result.nodes_added);
}

test "400 paragraphs after arithmetic on a typed array" {
    // The arithmetic is slow in Debug, and this test is not about the time limit.
    var result = try run(testing.allocator,
        \\<body><main id="root"></main><script>
        \\const a = new Float64Array(200000);
        \\for (let i = 0; i < a.length; i++) a[i] = Math.sqrt(i) * 1.5;
        \\let sum = 0;
        \\for (const v of a) sum += v;
        \\const root = document.getElementById('root');
        \\for (let i = 0; i < 400; i++) { const p = document.createElement('p'); p.textContent = 'Paragraph ' + i + ' ' + (sum > 0); root.appendChild(p); }
        \\</script></body>
    , page_url, .{ .timeout_ms = 20_000 });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(800, result.nodes_added);
    try expectContains(result.html, "<p>Paragraph 399 true</p>");
}

test "an endless loop stops after the time limit, whatever it hides behind" {
    for ([_][]const u8{
        "for(;;){}",
        "for(;;){try{for(;;){}}catch(e){}finally{continue}}",
        "Promise.resolve().then(function f(){return Promise.resolve().then(f)})",
        "setTimeout(()=>{for(;;){}},9000)",
        "/(a+)+$/.test('a'.repeat(40)+'b')",
        "for(;;){document.body.innerHTML='<p>'.repeat(500);document.querySelectorAll('p p p')}",
    }) |script| {
        const html = try std.mem.concat(testing.allocator, u8, &.{ "<body><script>document.write('<p>early text</p>')</script><script>", script, "</script>" });
        defer testing.allocator.free(html);
        const before = sys.monotonicNs();
        const result = run(testing.allocator, html, page_url, .{});
        const elapsed_ms = @divTrunc(sys.monotonicNs() - before, std.time.ns_per_ms);
        errdefer std.debug.print("{s}: {d} ms\n", .{ script, elapsed_ms });
        // The last one may use up the memory for nodes first.
        if (result) |_| return error.TestExpectedError else |err| try testing.expect(err == error.Timeout or err == error.OutOfMemory);
        try testing.expect(elapsed_ms < 900);
    }
    try testing.expectError(error.Timeout, runHtml("<script>for(;;){}</script>"));
}

test "memory limits hold for JavaScript and for the tree" {
    for ([_][]const u8{
        "const a=[];for(let i=0;i<1e9;i++)a.push({i,s:'x'+i})",
        "let s='x';for(;;)s=(s+s).toUpperCase()",
        "new Uint8Array(1e9)[0]=1;new ArrayBuffer(1e9)",
        "for(;;)document.body.appendChild(document.createElement('p'))",
        "const h='<p>'.repeat(4e6);document.body.innerHTML=h",
        "const d=document.createElement('div');d.innerHTML='<p>x</p>'.repeat(999);for(;;)document.body.appendChild(d.cloneNode(true))",
    }) |script| {
        const html = try std.mem.concat(testing.allocator, u8, &.{ "<body><script>", script, "</script>" });
        defer testing.allocator.free(html);
        errdefer std.debug.print("{s}\n", .{script});
        try testing.expectError(error.OutOfMemory, run(testing.allocator, html, page_url, .{ .timeout_ms = 20_000 }));
    }
}

test "deep recursion and Atomics.wait throw and the page goes on" {
    try expectOutput("",
        \\try { (function f() { f(); })(); } catch (e) { out(e.name); }
        \\try { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0); } catch (e) { out(e.name); }
    , "RangeError\nTypeError");
}

test "nothing added means nothing rendered" {
    for ([_][]const u8{
        "<body><p>Static text</p></body>",
        "<body><p>Static</p><script>document.body.appendChild(document.createElement('script')).src='//x.test/a.js';document.body.append(document.createElement('div'),' ')</script></body>",
        "<body><p id=a>Static</p><script>document.body.insertBefore(document.getElementById('a'),null)</script></body>",
        "<body><div id=root></div><script>undefinedFunction()</script></body>",
        "<head><script>document.title='x'</script></head><body>Static</body>",
        "",
    }) |html| {
        var result = try runHtml(html);
        defer result.deinit(testing.allocator);
        errdefer std.debug.print("{s}\n", .{html});
        try testing.expectEqual(0, result.nodes_added);
        try testing.expectEqual(0, result.text_added);
        try testing.expect(!result.rendered());
    }
}

test "replaced text counts as added" {
    var result = try runHtml("<body><p id=a>Loading</p><script>document.getElementById('a').firstChild.data='Ready now'</script></body>");
    defer result.deinit(testing.allocator);
    try testing.expectEqual(1, result.nodes_added);
    try testing.expectEqual("Ready now".len, result.text_added);
}

test "network limits" {
    var site: FakeSite = .{ .pages = &.{.{ "https://site.test/dir/ok", "ok" }} };
    defer site.deinit();
    var result = try site.run(
        \\<body><script>
        \\(async () => {
        \\  const seen = [];
        \\  const get = u => fetch(u).then(r => r.status, e => e.name);
        \\  for (const u of ['ok', '/missing', '/refused', 'file:///etc/passwd', 'data:,x']) seen.push(await get(u));
        \\  for (let i = 0; i < 9; i++) seen.push(await get('ok'));
        \\  document.body.append(seen.join(' '));
        \\})();
        \\</script></body>
    );
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "200 404 TypeError TypeError TypeError 200 200 200 200 200 TypeError TypeError TypeError TypeError");
    try testing.expectEqual(8, result.subrequests);
    try testing.expectEqual(8, result.subrequests_failed);
}

test "a skipped answer uses up no request" {
    const Site = struct {
        fn answer(_: *anyopaque, _: Allocator, _: []const u8, url: []const u8, _: ?[]const u8) anyerror!SubResponse {
            if (std.mem.find(u8, url, "ads.test") != null) return error.Skipped;
            return .{ .status = 200, .body = "Real data", .content_type = "text/plain", .url = url };
        }
    };
    var result = try run(testing.allocator,
        \\<body><script>
        \\(async () => {
        \\  performance.mark('start');
        \\  for (let i = 0; i < 9; i++) await fetch('https://ads.test/' + i).catch(() => {});
        \\  document.body.append(await (await fetch('/data')).text(), performance.timing.navigationStart > 0);
        \\})();
        \\</script></body>
    , "https://site.test/", .{ .fetch_fn = Site.answer });
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "Real datatrue");
    try testing.expectEqual(1, result.subrequests);
    try testing.expectEqual(0, result.subrequests_failed);
    try testing.expectEqual(9, result.scripts_skipped);
}

test "scripts on another origin run only on request" {
    var site: FakeSite = .{ .pages = &.{ .{ "https://cdn.test/a.js", "window.n = (window.n || 0) + 1" }, .{ "https://site.test/b.js", "o.append('n=' + window.n)" } } };
    defer site.deinit();
    const html = "<body><script src=//cdn.test/a.js></script><p id=o></p><script>const o = document.getElementById('o'); for (const u of ['https://cdn.test/a.js', '/b.js']) { const s = document.createElement('script'); s.src = u; s.onload = () => o.append('[loaded]'); s.onerror = () => o.append('[error]'); document.body.appendChild(s); }</script></body>";
    var closed = try site.run(html);
    defer closed.deinit(testing.allocator);
    try expectContains(closed.html, "<p id=\"o\">[error]n=undefined[loaded]</p>");
    try testing.expectEqual(2, closed.scripts_skipped);
    var open = try run(testing.allocator, html, page_url, .{ .fetch_fn = FakeSite.fetch, .fetch_ctx = &site, .cross_origin_scripts = true });
    defer open.deinit(testing.allocator);
    try expectContains(open.html, "<p id=\"o\">[loaded]n=2[loaded]</p>");
    try testing.expectEqual(0, open.scripts_skipped);
}

test "XMLHttpRequest" {
    var site: FakeSite = .{ .pages = &.{.{ "https://site.test/api?q=1", "{\"a\":[1,2]}" }} };
    defer site.deinit();
    var result = try site.run(
        \\<body><script>
        \\const x = new XMLHttpRequest(), states = [];
        \\x.onreadystatechange = () => states.push(x.readyState);
        \\x.onload = function () { document.body.append(states.join() + ' ' + this.status + ' ' + this.response.a.length + ' ' + x.getResponseHeader('Content-Type')); };
        \\x.open('post', '/api?q=1'); x.responseType = 'json'; x.setRequestHeader('A', 'b'); x.send(new URLSearchParams({ k: 'v w' }));
        \\const y = new XMLHttpRequest(); y.open('GET', '/refused', false); y.onerror = () => document.body.append('failed ' + y.status + ';'); y.send();
        \\</script></body>
    );
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "failed 0;1,2,3,4 200 2 application/json");
    try testing.expectEqualStrings("GET https://site.test/refused -\nPOST https://site.test/api?q=1 k=v+w\n", site.log.items);
}

test "order of scripts, events, microtasks and timers" {
    try expectOutput("<script defer src=/x.js></script><script type=module>window.log('module')</script><script type='text/template'>nope(</script>",
        \\window.log = out;
        \\out(document.readyState, document.currentScript.tagName);
        \\setTimeout(() => out('timer 20'), 20); setTimeout(() => { out('timer 0'); Promise.resolve().then(() => out('microtask in timer')); }, 0); setTimeout(() => out('timer 0b'), 0);
        \\const i = setInterval(() => { out('interval'); if (++n === 2) clearInterval(i); }, 5); let n = 0;
        \\const cancelled = setTimeout(() => out('never'), 1); clearTimeout(cancelled);
        \\Promise.resolve().then(() => out('microtask'));
        \\document.addEventListener('DOMContentLoaded', e => out(e.type, document.readyState));
        \\window.addEventListener('DOMContentLoaded', () => out('bubbled'));
        \\window.onload = () => out('onload', document.readyState); addEventListener('load', { handleEvent: e => out('object', e.type) });
        \\requestAnimationFrame(t => out('frame', typeof t));
    ,
        \\loading SCRIPT
        \\microtask
        \\module
        \\DOMContentLoaded interactive
        \\bubbled
        \\onload complete
        \\object load
        \\timer 0
        \\microtask in timer
        \\timer 0b
        \\interval
        \\interval
        \\frame number
        \\timer 20
    );
}

test "endless timers do not hold back a later one" {
    try expectOutput("",
        \\(function frame() { requestAnimationFrame(frame); })();
        \\let ticks = 0; setInterval(() => ticks++, 10); setInterval(() => ticks++, 100);
        \\setTimeout(() => out('late', ticks), 10000);
        \\setTimeout(() => out('too late'), 61000);
    , "late 40");
}

test "tree operations" {
    try expectOutput("<ul id=l><li>1<li>2<li>3</ul>",
        \\const l = document.getElementById('l'), [a, b, c] = l.children;
        \\out(l.children.length, a === l.firstElementChild, b.previousSibling === a, c.nextSibling, b.parentNode === l, l.childNodes[1] === b);
        \\l.insertBefore(c, a); out(l.textContent); l.insertBefore(a, a); out(l.textContent);
        \\const f = document.createDocumentFragment(); f.append('x', document.createElement('li')); l.appendChild(f); out(l.innerHTML, f.childNodes.length);
        \\l.removeChild(b); out(b.parentNode, b.isConnected, l.contains(b), l.contains(a), l.contains(l));
        \\for (const f of [() => l.removeChild(b), () => a.appendChild(l), () => a.appendChild(a), () => l.insertBefore(b, document.body), () => l.appendChild(null)]) try { f(); out('no'); } catch (e) { out(e.name); }
        \\l.replaceChildren(a); a.before('<'); a.after('>', b); out(l.outerHTML); a.replaceWith('-', c); out(l.innerHTML);
        \\out(a.compareDocumentPosition(b) !== 0, c.compareDocumentPosition(b), b.compareDocumentPosition(c), l.compareDocumentPosition(b), b.compareDocumentPosition(l));
        \\const d = l.cloneNode(true); d.firstChild.data = 'changed'; out(d === l, l.firstChild.data, d.children.length, l.cloneNode().childNodes.length, d.parentNode);
        \\out(l.nodeName, l.localName, l.nodeType, document.nodeName, document.documentElement.tagName, document.body === document.querySelector('body'), l instanceof HTMLElement, l instanceof Node, l instanceof HTMLInputElement);
        \\const s = document.createElementNS('http://www.w3.org/2000/svg', 'svg'); out(s.tagName, s instanceof SVGElement, document.createComment('c').nodeType);
    ,
        \\3 true true null true true
        \\312
        \\312
        \\&lt;li&gt;3&lt;/li&gt;&lt;li&gt;1&lt;/li&gt;&lt;li&gt;2&lt;/li&gt;x&lt;li&gt;&lt;/li&gt; 0
        \\null false false true true
        \\NotFoundError
        \\HierarchyRequestError
        \\HierarchyRequestError
        \\NotFoundError
        \\TypeError
        \\&lt;ul id="l"&gt;&amp;lt;&lt;li&gt;1&lt;/li&gt;&amp;gt;&lt;li&gt;2&lt;/li&gt;&lt;/ul&gt;
        \\&amp;lt;-&lt;li&gt;3&lt;/li&gt;&amp;gt;&lt;li&gt;2&lt;/li&gt;
        \\true 4 2 20 10
        \\false &lt; 2 0 null
        \\UL ul 1 #document HTML true true true false
        \\svg true 8
    );
}

test "HTML in and out" {
    try expectOutput("<div id=d></div><table><tbody id=t></tbody></table><template id=m><p class=c>in</p></template>",
        \\const d = document.getElementById('d'), t = document.getElementById('t');
        \\d.innerHTML = '<p>a<p>b &amp; c'; out(d.innerHTML, d.firstChild.parentNode === d);
        \\const p = d.lastChild;
        \\p.insertAdjacentHTML('beforebegin', '<i>1</i><i>2</i>'); p.insertAdjacentHTML('afterbegin', '3'); p.insertAdjacentHTML('beforeend', '4'); p.insertAdjacentHTML('afterend', '5'); out(d.innerHTML);
        \\t.innerHTML = '<tr><td>x</td></tr>'; out(t.innerHTML);
        \\p.outerHTML = '<b>new</b>'; out(d.innerHTML, p.parentNode);
        \\d.textContent = '<raw>'; out(d.innerHTML, d.innerText); d.innerHTML = null; out(d.hasChildNodes());
        \\const m = document.getElementById('m'); out(m.childNodes.length, m.content.querySelector('.c').textContent, m.innerHTML);
        \\d.append(m.content.cloneNode(true)); out(d.innerHTML);
        \\d.innerHTML = '<img src=x onerror=boom()><script>out("never")<\/script>'; out(d.children.length);
        \\const s = document.createElement('script'); s.text = 'out("ran", document.currentScript.tagName)'; d.append(s); d.append(s); out('after');
    ,
        \\&lt;p&gt;a&lt;/p&gt;&lt;p&gt;b &amp;amp; c&lt;/p&gt; true
        \\&lt;p&gt;a&lt;/p&gt;&lt;i&gt;1&lt;/i&gt;&lt;i&gt;2&lt;/i&gt;&lt;p&gt;3b &amp;amp; c4&lt;/p&gt;5
        \\&lt;tr&gt;&lt;td&gt;x&lt;/td&gt;&lt;/tr&gt;
        \\&lt;p&gt;a&lt;/p&gt;&lt;i&gt;1&lt;/i&gt;&lt;i&gt;2&lt;/i&gt;&lt;b&gt;new&lt;/b&gt;5 null
        \\&amp;lt;raw&amp;gt; &lt;raw&gt;
        \\false
        \\0 in &lt;p class="c"&gt;in&lt;/p&gt;
        \\&lt;p class="c"&gt;in&lt;/p&gt;
        \\2
        \\ran SCRIPT
        \\after
    );
}

test "attributes, classes, dataset, style" {
    try expectOutput("<a id=a class='x y' data-user-id=7 href='../up?q#h' style='display: none; background: url(a;b)'>t</a><input id=i value=v checked><select id=s><option>1<option value=two selected>2</select>",
        \\const a = document.getElementById('a'), i = document.getElementById('i');
        \\a.setAttribute('TITLE', 'é'); out(a.getAttribute('title'), a.title, a.getAttribute('none'), a.hasAttribute('class'), a.getAttributeNames());
        \\a.removeAttribute('title'); a.removeAttribute('title'); out(a.title === '', a.attributes.length, a.attributes.id.value);
        \\a.classList.add('z', 'x'); a.classList.remove('y'); out(a.className, a.classList.toggle('w'), a.classList.toggle('w'), a.classList.contains('z'), [...a.classList]);
        \\out(a.dataset.userId, 'userId' in a.dataset, a.dataset.none, Object.keys(a.dataset)); a.dataset.fooBar = 1; delete a.dataset.userId; out(a.getAttribute('data-foo-bar'), a.hasAttribute('data-user-id'));
        \\out(a.style.display, a.style.background, a.style.color === ''); a.style.display = 'block'; a.style.fontSize = '2px'; a.style.background = ''; out(a.getAttribute('style'), a.style.cssText.length, getComputedStyle(a).display);
        \\out(a.href, a.pathname, a.hostname, a.getAttribute('href'));
        \\out(i.value, i.checked, i.disabled, i.getAttribute('checked') === ''); i.value = 'new'; i.checked = false; out(i.value, i.getAttribute('value'), i.checked);
        \\out(document.getElementById('s').value, document.getElementById('s').options.length, a.value);
        \\for (const f of [() => a.setAttribute('a b', 1), () => document.createElement('a b'), () => document.createElement('')]) try { f(); out('no'); } catch (e) { out(e.name); }
    ,
        \\é é null true id,class,data-user-id,href,style,title
        \\true 5 a
        \\x z true false true x,z
        \\7 true undefined userId
        \\1 false
        \\none url(a;b) true
        \\display: block; font-size: 2px 30 block
        \\https://site.test/up?q#h /up site.test ../up?q#h
        \\v true false true
        \\new v false
        \\two 2 undefined
        \\InvalidCharacterError
        \\InvalidCharacterError
        \\InvalidCharacterError
    );
}

test "selectors" {
    try expectOutput("<div id=d class=k><p class='a b'>1</p><p class=b>2<i>3</i></p></div><p>4</p>",
        \\const d = document.getElementById('d'), texts = l => l.map(e => e.textContent).join();
        \\out(texts(document.querySelectorAll('p')), texts(d.querySelectorAll('p')), texts(document.querySelectorAll('p, .b, p.a')));
        \\out(document.querySelector('.b:not(.a) > i').textContent, document.querySelector('video'), texts(document.querySelectorAll('p:has(i)')), texts(d.querySelectorAll('p:nth-child(1)')));
        \\out(texts(d.querySelectorAll('.k p')), texts(d.querySelectorAll(':scope > p')), d.querySelectorAll(':scope > i').length, d.hasAttribute('zrawl-scope'));
        \\out(d.matches('div.k'), d.matches('p, div'), d.matches('p'), d.firstChild.closest('.k') === d, d.closest('p'));
        \\out(texts(document.getElementsByTagName('P')), texts(document.getElementsByClassName('b a')), document.getElementsByTagName('*').length > 5, document.getElementById(''), document.getElementById('no'));
        \\for (const s of ['p:', '[', '', 'a[b!=c]', '!']) try { document.querySelector(s); out('no', s); } catch (e) { out(e.name); }
        \\out(texts(document.querySelectorAll('p')));
    ,
        \\1,23,4 1,23 1,23,4
        \\3 null 23 1
        \\1,23 1,23 0 false
        \\true true false true null
        \\1,23,4 1 true null null
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\SyntaxError
        \\1,23,4
    );
}

test "navigator languages match the Accept-Language header" {
    try expectOutput("", "out(navigator.language, JSON.stringify(navigator.languages));",
        \\en-US ["en-US","en","ja"]
    );
}

test "navigator reports the plugins and hardware of desktop Chrome" {
    try expectOutput("",
        \\out(navigator.plugins.length, navigator.mimeTypes.length, navigator.hardwareConcurrency, navigator.deviceMemory, navigator.maxTouchPoints);
        \\for (const p of navigator.plugins) out([p.name, p.filename, p.description, p.length].join('|'));
        \\for (const m of navigator.mimeTypes) out([m.type, m.suffixes, m.description, m.enabledPlugin === navigator.plugins[0]].join('|'));
    ,
        \\5 2 16 8 0
        \\PDF Viewer|internal-pdf-viewer|Portable Document Format|2
        \\Chrome PDF Viewer|internal-pdf-viewer|Portable Document Format|2
        \\Chromium PDF Viewer|internal-pdf-viewer|Portable Document Format|2
        \\Microsoft Edge PDF Viewer|internal-pdf-viewer|Portable Document Format|2
        \\WebKit built-in PDF|internal-pdf-viewer|Portable Document Format|2
        \\application/pdf|pdf|Portable Document Format|true
        \\text/pdf|pdf|Portable Document Format|true
    );
}

test "a canvas has WebGL that names the GPU, and no 2D context" {
    try expectOutput("",
        \\const canvas = () => document.createElement('canvas');
        \\for (const type of ['webgl', 'webgl2']) {
        \\  const gl = canvas().getContext(type), info = gl.getExtension('WEBGL_debug_renderer_info');
        \\  out(type, info.UNMASKED_VENDOR_WEBGL === 0x9245, info.UNMASKED_RENDERER_WEBGL === 0x9246, gl.getSupportedExtensions().join());
        \\  for (const name of [info.UNMASKED_VENDOR_WEBGL, info.UNMASKED_RENDERER_WEBGL, gl.VERSION, gl.SHADING_LANGUAGE_VERSION, gl.VENDOR, 1]) out(gl.getParameter(name));
        \\  out(gl.getExtension('none'));
        \\}
        \\const c = canvas();
        \\out(!!(c.getContext && c.getContext('2d')), typeof document.createElement('div').getContext);
        \\try { c.getContext('2d').fillRect(0, 0, 1, 1); } catch (e) { out(e.name); }
        \\out(WebGL2RenderingContext.name);
    ,
        \\webgl true true WEBGL_debug_renderer_info
        \\Google Inc. (AMD)
        \\ANGLE (AMD, AMD Radeon 680M (radeonsi rembrandt ACO), OpenGL ES 3.2)
        \\WebGL 1.0 (OpenGL ES 2.0 Chromium)
        \\WebGL GLSL ES 1.0 (OpenGL ES GLSL ES 1.0 Chromium)
        \\WebKit
        \\null
        \\null
        \\webgl2 true true WEBGL_debug_renderer_info
        \\Google Inc. (AMD)
        \\ANGLE (AMD, AMD Radeon 680M (radeonsi rembrandt ACO), OpenGL ES 3.2)
        \\WebGL 2.0 (OpenGL ES 3.0 Chromium)
        \\WebGL GLSL ES 3.00 (OpenGL ES GLSL ES 3.0 Chromium)
        \\WebKit
        \\null
        \\null
        \\false undefined
        \\TypeError
        \\WebGL2RenderingContext
    );
}

test "URL, URLSearchParams, location" {
    try expectOutput("",
        \\for (const [u, b] of [['HTTPS://User:pw@Example.COM:443/a/./b/../c?q=1 2#f'], ['../x', location], ['?y', location.href], ['#z', location.href], ['//h.test:8080', location.href], ['/日本 語?ん', location.href], ['', location.href], ['mailto:a@b'], ['http:\\\\h\\p'], ['a/b/../../..', 'http://h/1/2/3']]) out(new URL(u, b).href);
        \\out(URL.canParse('nope'), URL.canParse('http://'), new URL('http://h:80/').port === '', new URL('http://h/p').origin);
        \\const u = new URL('http://h/?a=1&b=2&a=3'); u.searchParams.append('c', 'é &'); u.searchParams.delete('b'); out(u.href, u.searchParams.getAll('a')); u.search = ''; out(u.href, u.searchParams.size);
        \\const p = new URLSearchParams('?x=a+b%20c&y'); out(p.get('x'), p.get('y') === '', p.get('z'), p.has('y'), [...p].length, new URLSearchParams({ a: 1, b: 'c d' }));
        \\out(location.href, location.pathname, location.search, location.origin, location.host, String(location), document.URL);
        \\history.pushState({}, '', '/new'); out(location.href); location.hash = 'frag'; out(location.href);
        \\out(atob('aGk='), btoa('hi'), navigator.userAgent.includes('Chrome'), window === self, window.document === document, typeof console.log);
        \\out(new TextDecoder().decode(new TextEncoder().encode('日本')), new TextEncoder().encode('é').length, encodeURIComponent('é'));
    ,
        \\https://User:pw@example.com/a/c?q=1%202#f
        \\https://site.test/x
        \\https://site.test/dir/page?y
        \\https://site.test/dir/page?x=1#z
        \\https://h.test:8080/
        \\https://site.test/%E6%97%A5%E6%9C%AC%20%E8%AA%9E?%E3%82%93
        \\https://site.test/dir/page?x=1
        \\mailto:a@b
        \\http://h/p
        \\http://h/1/
        \\false false true http://h
        \\http://h/?a=1&amp;a=3&amp;c=%C3%A9+%26 1,3
        \\http://h/ 0
        \\a b c true null true 2 a=1&amp;b=c+d
        \\https://site.test/dir/page?x=1 /dir/page ?x=1 https://site.test site.test https://site.test/dir/page?x=1 https://site.test/dir/page?x=1
        \\https://site.test/new
        \\https://site.test/new#frag
        \\hi aGk= true true true function
        \\日本 2 %C3%A9
    );
}

test "a script that leaves the page says where to" {
    var result = try runHtml("<head><base href='/base/'></head><body><script>location.href = 'next?a=1'; location = '/second'; setTimeout(() => document.body.append('gone'), 1)</script></body>");
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("https://site.test/base/next?a=1", result.navigation.?);
    try testing.expect(!result.rendered());
}

test "events bubble, stop and survive a listener that throws" {
    try expectOutput("<div id=d><b id=b>x</b></div>",
        \\const d = document.getElementById('d'), b = document.getElementById('b');
        \\d.addEventListener('click', e => out('div', e.target.id, e.currentTarget.id)); d.onclick = () => out('handler');
        \\b.addEventListener('click', () => { throw new Error('x'); }); const once = () => out('once'); b.addEventListener('click', once, { once: true }); b.addEventListener('click', once);
        \\b.click(); b.click();
        \\b.addEventListener('stop', e => { e.stopPropagation(); e.preventDefault(); }); d.addEventListener('stop', () => out('never'));
        \\out(b.dispatchEvent(new CustomEvent('stop', { bubbles: true, cancelable: true, detail: 5 })), new CustomEvent('x', { detail: 5 }).detail, new MouseEvent('x') instanceof Event);
    , "once\nhandler\ndiv b d\nhandler\ndiv b d\nfalse 5 true");
}

test "a cut surrogate pair does not break the output" {
    var result = try runHtml("<body><script>document.body.append('😀'.slice(0, 1) + 'ok')</script></body>");
    defer result.deinit(testing.allocator);
    try testing.expect(std.unicode.utf8ValidateSlice(result.html));
    try expectContains(result.html, "ok</body>");
}

test "a failed allocation is an error, not a leak" {
    const Case = struct {
        fn check(gpa: Allocator) !void {
            var result = try run(gpa, "<body><p id=a>x</p><script>document.getElementById('a').innerHTML='<b>y</b>';location='/z';boom()</script>", page_url, .{});
            defer result.deinit(gpa);
            // The engine turns a failure in a script into OutOfMemory only when it matters to the result.
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Case.check, .{});
}

test "modules import each other, once each" {
    var site: FakeSite = .{
        .pages = &.{
            .{ "https://site.test/app/main.js", "import { title } from './lib/title.js'; import * as b from '/b.js'; import './lib/title.js'; const m = document.getElementById('m'); m.innerHTML = `<h1>${title}</h1><p>${b.text()}</p><i>${import.meta.url}</i>`;" },
            .{ "https://site.test/app/lib/title.js", "import { text } from '../../b.js'; export const title = 'Title'; export const again = () => text();" },
            // A cycle: b needs title, which needs b.
            .{ "https://site.test/b.js", "import { title } from 'https://site.test/app/lib/title.js'; export function text() { return 'Text of ' + title; }" },
        },
    };
    defer site.deinit();
    var result = try site.run("<body><div id=m></div><script type=module src=/app/main.js></script><script type=module>import { title } from '../app/lib/title.js'; document.body.append(title + '!')</script><script type=module src=/app/main.js></script></body>");
    defer result.deinit(testing.allocator);
    errdefer std.debug.print("{?s}\n", .{result.first_error});
    try expectContains(result.html, "<div id=\"m\"><h1>Title</h1><p>Text of Title</p><i>https://site.test/app/main.js</i></div>");
    try expectContains(result.html, "Title!</body>");
    try testing.expectEqualStrings("GET https://site.test/app/main.js -\nGET https://site.test/app/lib/title.js -\nGET https://site.test/b.js -\n", site.log.items);
    try testing.expectEqual(3, result.subrequests);
    try testing.expectEqual(0, result.exceptions);
    try testing.expect(result.rendered() and !result.has_fatal_exception);
}

test "import() in scripts and modules, and import maps" {
    var site: FakeSite = .{ .pages = &.{
        .{ "https://site.test/dir/lib.js", "export const x = 'lib'; export default n => n * 2;" },
        .{ "https://site.test/v/vue.js", "export const v = 'vue'" },
        .{ "https://site.test/v/part/a.js", "export const a = 'part'" },
    } };
    defer site.deinit();
    var result = try site.run(
        \\<body><p id=o></p><script type=importmap>{"imports":{"vue":"/v/vue.js","part/":"/v/part/"}}</script>
        \\<script>const o = document.getElementById('o'); import('./lib.js').then(m => o.append(m.x, m.default(21)));</script>
        \\<script type=module>const { x } = await import('./lib.js'); const [{ v }, { a }] = await Promise.all([import('vue'), import('part/a.js')]); o.append(` ${x} ${v} ${a}`);
        \\for (const name of ['nowhere', './gone.js', './gone.js']) await import(name).catch(e => o.append(` ${e.name}`));</script></body>
    );
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "<p id=\"o\">lib42 lib vue part TypeError TypeError TypeError</p>");
    // The missing module is asked for once.
    try testing.expectEqual(4, result.subrequests);
    try testing.expectEqual(1, result.subrequests_failed);
    try testing.expectEqual(0, result.exceptions);
}

test "a chain of modules ends at the request limit" {
    const Site = struct {
        fn answer(ctx: *anyopaque, gpa: Allocator, _: []const u8, url: []const u8, _: ?[]const u8) anyerror!SubResponse {
            const asked: *u32 = @ptrCast(@alignCast(ctx));
            asked.* += 1;
            return .{ .body = try std.fmt.allocPrint(gpa, "import '{s}x';", .{url}) };
        }
    };
    var asked: u32 = 0;
    var result = try run(testing.allocator, "<body><script type=module>import '/m'; document.body.append('never')</script></body>", page_url, .{ .fetch_fn = Site.answer, .fetch_ctx = &asked });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(8, asked);
    try testing.expectEqual(8, result.subrequests);
    try testing.expectEqual(1, result.subrequests_failed);
    try testing.expect(!result.rendered() and result.has_fatal_exception);
}

test "a module that starts another one which imports the first" {
    // QuickJS-NG would abort the process if the second one started inside the first.
    var site: FakeSite = .{ .pages = &.{.{ "https://site.test/a.js", "export const a = 1; const s = document.createElement('script'); s.type = 'module'; s.textContent = \"import { a } from '/a.js'; document.body.append('inner ' + a)\"; document.body.append(s); document.body.append('outer ');" }} };
    defer site.deinit();
    var result = try site.run("<body><script type=module src=/a.js></script></body>");
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "outer inner 1</body>");
    try testing.expectEqual(1, result.subrequests);
}

test "modules that throw, hang or fill the memory" {
    var site: FakeSite = .{ .pages = &.{
        .{ "https://site.test/throws.js", "export const x = 1; throw new RangeError('broken')" },
        .{ "https://site.test/syntax.js", "export const = 1" },
        .{ "https://site.test/hangs.js", "for (;;) {}" },
        .{ "https://site.test/fills.js", "const a = []; for (;;) a.push(new Uint8Array(1e6))" },
        .{ "https://site.test/deep.js", "(function f() { f(); })()" },
    } };
    defer site.deinit();
    for ([_][2][]const u8{ .{ "throws", "RangeError: broken" }, .{ "syntax", "SyntaxError: " }, .{ "deep", "RangeError: Maximum call stack size exceeded" } }) |case| {
        const html = try std.fmt.allocPrint(testing.allocator, "<body><script type=module>import '/{s}.js'</script><script type=module>document.body.append('next')</script></body>", .{case[0]});
        defer testing.allocator.free(html);
        var result = try site.run(html);
        defer result.deinit(testing.allocator);
        errdefer std.debug.print("{s}: {?s}\n", .{ case[0], result.first_error });
        try testing.expect(std.mem.startsWith(u8, result.first_error.?, case[1]));
        try testing.expectEqual(1, result.exceptions);
        try testing.expect(result.has_fatal_exception);
        try expectContains(result.html, "next</body>");
    }
    try testing.expectError(error.Timeout, site.run("<script type=module>import '/hangs.js'</script>"));
    try testing.expectError(error.OutOfMemory, site.run("<script type=module>import('/fills.js').catch(() => {})</script>"));
}

test "the memory limit is 64 MiB unless set, and the stack limit holds" {
    const fits = "<body><script>const b = new Blob([new Uint8Array(20e6)]); document.body.append(b.size)</script>";
    var result = try runHtml(fits);
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "20000000");
    try testing.expectError(error.OutOfMemory, run(testing.allocator, fits, page_url, .{ .memory_limit = 16 << 20 }));
    for ([_][]const u8{
        "new Uint8Array(68e6)",
        "const urls = []; for (;;) urls.push(URL.createObjectURL(new Blob(['x'.repeat(1e6)])))",
        "new ReadableStream({ start(c) { for (;;) c.enqueue(new Uint8Array(1e6)) } })",
        "const o = {}; let at = o; for (let i = 0; i < 3e5; i++) at = at.next = { s: 'x' + i }; for (;;) (window.all ??= []).push(structuredClone(Array(1e5).fill(1)))",
    }) |script| {
        const html = try std.mem.concat(testing.allocator, u8, &.{ "<body><script>", script, "</script>" });
        defer testing.allocator.free(html);
        errdefer std.debug.print("{s}\n", .{script});
        try testing.expectError(error.OutOfMemory, run(testing.allocator, html, page_url, .{ .timeout_ms = 20_000 }));
    }
    var depths: [2]usize = undefined;
    for (&depths, [_]usize{ 128 << 10, 1 << 20 }) |*depth, stack_limit| {
        var deep = try run(testing.allocator, "<body><script>let n = 0; try { (function f() { n++; f(); })(); } catch (e) { document.body.innerHTML = '<p>' + n + '</p>' }</script>", page_url, .{ .stack_limit = stack_limit });
        defer deep.deinit(testing.allocator);
        const start = std.mem.find(u8, deep.html, "<p>").? + 3;
        depth.* = try std.fmt.parseInt(usize, deep.html[start..std.mem.findPos(u8, deep.html, start, "</p>").?], 10);
    }
    try testing.expect(depths[0] > 0 and depths[0] * 4 < depths[1]);
}

test "a bundler waits for its style sheets, which are not fetched" {
    var site: FakeSite = .{ .pages = &.{.{ "https://site.test/page.js", "export default () => document.body.append('Page')" }} };
    defer site.deinit();
    var result = try site.run(
        \\<head><link rel=modulepreload href=/a.js></head><body><script type=module>
        \\if (!document.createElement('link').relList.supports('modulepreload')) for (const l of document.querySelectorAll('link[rel=modulepreload]')) fetch(l.href);
        \\const load = (make, deps) => Promise.all(deps.map(href => { const l = document.createElement('link'); l.rel = 'stylesheet'; l.href = href; document.head.appendChild(l); return new Promise((done, fail) => { l.addEventListener('load', done); l.addEventListener('error', fail); }); })).then(make);
        \\(await load(() => import('/page.js'), ['/page.css'])).default();
        \\</script></body>
    );
    defer result.deinit(testing.allocator);
    try expectContains(result.html, "Page</body>");
    try testing.expectEqualStrings("GET https://site.test/page.js -\n", site.log.items);
}

test "streams" {
    try expectOutput("",
        \\const bytes = new TextEncoder().encode('日本語'), parts = [bytes.slice(0, 2), bytes.slice(2, 7), bytes.slice(7)];
        \\const feed = () => { let i = 0; return new ReadableStream({ pull(c) { if (i < 3) c.enqueue(parts[i++]); else c.close(); } }); };
        \\(async () => {
        \\  const r = new ReadableStream({ start(c) { c.enqueue('a'); c.enqueue('b'); c.close(); } }), reader = r.getReader();
        \\  out(r.locked, JSON.stringify([await reader.read(), await reader.read(), await reader.read()])); await reader.closed;
        \\  try { r.getReader(); } catch (e) { out(e.name); }
        \\  let text = ''; for await (const s of feed().pipeThrough(new TextDecoderStream())) text += s + '|'; out(text);
        \\  out(await new Response(feed()).text(), (await new Response('{"a":1}').json()).a, (await new Response(feed()).arrayBuffer()).byteLength, new Response().body);
        \\  const [a, b] = feed().tee(); out(await new Response(a).text(), await new Response(b).text());
        \\  const response = new Response(feed()), copy = response.clone(); out(await response.text(), await copy.text());
        \\  let late; const waiting = new ReadableStream({ start(c) { late = c; } }).getReader(), read = waiting.read(); out(late.desiredSize); late.enqueue(1); out((await read).value);
        \\  late.error(new RangeError('x')); await waiting.read().catch(e => out(e.name, late.desiredSize));
        \\  await new ReadableStream({ pull() { throw new SyntaxError('y'); } }).getReader().read().catch(e => out(e.name));
        \\  const seen = []; await ReadableStream.from([1, 2]).pipeThrough(new TransformStream({ transform(n, c) { c.enqueue(n * 2); }, flush(c) { c.enqueue('end'); } })).pipeTo(new WritableStream({ write(v) { seen.push(v); }, close() { seen.push('closed'); } })); out(seen);
        \\  const d = new TextDecoder(); out(d.decode(parts[0], { stream: true }) + d.decode(parts[1], { stream: true }) + d.decode(parts[2]));
        \\})().catch(e => out('threw', e, e.stack));
    ,
        \\true [{"value":"a","done":false},{"value":"b","done":false},{"done":true}]
        \\TypeError
        \\日本|語|
        \\日本語 1 9 null
        \\日本語 日本語
        \\日本語 日本語
        \\1
        \\1
        \\RangeError null
        \\SyntaxError
        \\2,4,end,closed
        \\日本語
    );
}

test "blobs, object URLs and structuredClone" {
    try expectOutput("",
        \\const b = new Blob(['é', new Uint8Array([33, 34]), new Blob(['z'])], { type: 'Text/Plain' }), url = URL.createObjectURL(b);
        \\const s = document.createElement('script'); s.src = URL.createObjectURL(new Blob(['out("script", document.currentScript.tagName)'])); document.body.append(s);
        \\(async () => {
        \\  out(b.size, b.type, await b.text(), await b.slice(2, 4).text(), (await b.arrayBuffer()).byteLength, url.startsWith('blob:https://site.test/'));
        \\  const r = await fetch(url); out(r.status, r.headers.get('content-type'), (await r.blob()).size); URL.revokeObjectURL(url); await fetch(url).catch(e => out(e.message));
        \\  for (const how of ['readAsText', 'readAsDataURL', 'readAsArrayBuffer']) await new Promise(done => { const f = new FileReader(); f.onload = e => { out(f.readyState, typeof f.result === 'string' ? f.result : f.result.byteLength, e.target === f); done(); }; f[how](b); });
        \\  const f = new File(['x'], 'n.txt'); out(f.name, f instanceof Blob, await new Response(f).text());
        \\})();
        \\const v = { d: new Date(5), m: new Map([[1, { a: [1, , 3] }]]), s: new Set(['x']), r: /a/gi, u: new Uint16Array([1, 2]), e: new RangeError('no'), n: null, x: undefined }; v.self = v;
        \\const c = structuredClone(v); out(c !== v, c.self === c, c.d.getTime(), c.m.get(1).a.length, c.m.get(1) !== v.m.get(1), c.s.has('x'), c.r, c.u, c.u.buffer !== v.u.buffer, c.e instanceof RangeError, c.e.message, c.n, 'x' in c);
        \\for (const bad of [() => 1, { f() {} }, document.body, Symbol()]) try { structuredClone(bad); out('no'); } catch (e) { out(e.name); }
    ,
        \\true true 5 3 true true /a/gi 1,2 true true no null true
        \\DataCloneError
        \\DataCloneError
        \\DataCloneError
        \\DataCloneError
        \\5 text/plain é!"z !" 5 true
        \\200 text/plain 5
        \\Failed to fetch
        \\script SCRIPT
        \\2 é!"z true
        \\2 data:text/plain;base64,w6khIno= true
        \\2 5 true
        \\n.txt true x
    );
}

test "IndexedDB is empty, and signals time out" {
    try expectOutput("",
        \\const wait = r => new Promise((done, fail) => { r.onsuccess = () => done(r.result); r.onerror = fail; });
        \\(async () => {
        \\  const open = indexedDB.open('k', 3); open.onupgradeneeded = e => { out(e.oldVersion, e.newVersion, open.transaction.mode); const s = open.result.createObjectStore('a', { keyPath: 'id' }); s.createIndex('i', 'id'); };
        \\  const db = await wait(open); out(db instanceof IDBDatabase, db.version, db.objectStoreNames.contains('a'), db.objectStoreNames.contains('b'));
        \\  const tx = db.transaction(['a'], 'readwrite'), store = tx.objectStore('a'), done = new Promise(r => { tx.oncomplete = r; });
        \\  out(await wait(store.put({ id: 1 }, 1)), await wait(store.get(1)), await wait(store.getAll()), await wait(store.count()), await wait(store.openCursor()), await wait(store.index('i').get(IDBKeyRange.only(1))), store.index('i') instanceof IDBIndex);
        \\  out((await done).type);
        \\  const signal = AbortSignal.timeout(5000), any = AbortSignal.any([signal]); out(signal.aborted); await new Promise(r => any.addEventListener('abort', r)); out(any.reason.name, performance.now() >= 5000);
        \\  await fetch('/x', { signal: AbortSignal.abort() }).catch(e => out(e.name));
        \\})().catch(e => out('threw', e));
        \\out(typeof crypto.subtle, typeof Worker, '' instanceof SVGAnimatedString);
    ,
        \\undefined undefined false
        \\0 3 versionchange
        \\true 3 true false
        \\1 undefined  0 null undefined true
        \\complete
        \\false
        \\TimeoutError true
        \\AbortError
    );
}

test "which exceptions are harmless" {
    const Site = struct {
        fn answer(_: *anyopaque, _: Allocator, _: []const u8, url: []const u8, _: ?[]const u8) anyerror!SubResponse {
            if (std.mem.find(u8, url, "ads.test") != null) return error.Skipped;
            return .{ .status = 404, .body = "" };
        }
    };
    const skipped = "<script src=https://ads.test/tag.js></script>";
    for ([_]struct { []const u8, u32, bool }{
        .{ skipped ++ "<script>gtag('js', new Date()); gtag('config', 'x')</script>", 1, false },
        .{ skipped ++ "<script>googletag.cmd.push(function() { googletag.display('a'); });</script>", 1, false },
        .{ "<script>fetch('https://ads.test/hit')</script>", 1, false },
        .{ "<script type=module>import 'https://ads.test/m.js'</script>", 1, false },
        .{ "<script type=module src=https://ads.test/m.js></script>", 1, false },
        .{ "<script>const c = new AbortController(); c.abort(); fetch('/x', { signal: c.signal })</script>", 1, false },
        .{ "<script>const p = Promise.reject(new Error('later')); p.catch(() => {})</script>", 0, false },
        // Nothing was skipped that could have defined it.
        .{ "<script>gtag('config', 'x')</script>", 1, true },
        // The rest of the script never ran.
        .{ skipped ++ "<script>gtag('config', 'x'); draw()</script>", 1, true },
        .{ skipped ++ "<script>gtag('config', 'x'); document.body.textContent = 'x'</script>", 1, true },
        // This may be a web API that is missing here.
        .{ skipped ++ "<script>new Intl.NumberFormat('ja')</script>", 1, true },
        .{ "<script>Promise.reject(new Error('lost'))</script>", 1, true },
        .{ "<script>(async () => { null.x })()</script>", 1, true },
        .{ "<script>setTimeout(() => { throw 1 }, 5)</script>", 1, true },
        .{ "<script>Promise.reject()</script>", 1, true },
    }) |case| {
        var result = try run(testing.allocator, case[0], page_url, .{ .fetch_fn = Site.answer, .cross_origin_scripts = true });
        defer result.deinit(testing.allocator);
        errdefer std.debug.print("{s}: {d} {?s}\n", .{ case[0], result.exceptions, result.first_error });
        try testing.expectEqual(case[1], result.exceptions);
        try testing.expectEqual(case[2], result.has_fatal_exception);
        try testing.expectEqual(case[1] == 0, result.first_error == null);
    }
}

test "a reload counts as leaving only right after a cookie was written" {
    for ([_]struct { []const u8, bool }{
        .{ "<script>document.cookie = 'pass=1'; location.reload()</script>", true },
        .{ "<script>location.reload()</script>", false },
        .{ "<script>document.cookie = 'pass=1'; setTimeout(() => location.reload(), 30000)</script>", false },
    }) |case| {
        var result = try runHtml(case[0]);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(case[1], result.navigation != null);
    }
}

test "cookies that scripts write" {
    var result = try runHtml(
        \\<body><script>
        \\document.cookie = 'a=1; path=/; Secure'; document.cookie = 'b=2'; document.cookie = 'a=3; Max-Age=60'; document.cookie = 'b=; expires=Thu, 01 Jan 1970 00:00:00 GMT';
        \\document.cookie = 'evil=1\r\nHost: other.test'; document.cookie = 'big=' + 'x'.repeat(5000);
        \\document.body.append(document.cookie.split('; ')[0]);
        \\</script></body>
    );
    defer result.deinit(testing.allocator);
    try testing.expectEqual(2, result.cookies.len);
    try testing.expectEqualStrings("a=3; Max-Age=60", result.cookies[0]);
    try testing.expectEqualStrings("b=; expires=Thu, 01 Jan 1970 00:00:00 GMT", result.cookies[1]);
    var many = try runHtml("<script>for (let i = 0; i < 999; i++) document.cookie = 'c' + i + '=1'</script>");
    defer many.deinit(testing.allocator);
    try testing.expectEqual(max_cookies, many.cookies.len);
}

test "a failed allocation in a module or a rejection is an error, not a leak" {
    const Case = struct {
        fn answer(_: *anyopaque, gpa: Allocator, _: []const u8, url: []const u8, _: ?[]const u8) anyerror!SubResponse {
            return .{ .body = try gpa.dupe(u8, if (std.mem.endsWith(u8, url, "a.js")) "import '/b.js'; export const a = 1" else "import '/a.js'") };
        }
        fn check(gpa: Allocator) !void {
            var result = try run(gpa, "<body><p id=a>x</p><script type=module>import { a } from '/a.js'; document.body.append(a); document.cookie = 'k=v'; Promise.reject(new Error('x')); await fetch('/c')</script>", page_url, .{ .fetch_fn = answer });
            defer result.deinit(gpa);
        }
    };
    // A failure inside `fetch_fn` is a network error, which a page survives.
    var i: usize = 0;
    while (true) : (i += 1) {
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = i });
        const outcome = Case.check(failing.allocator());
        try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
        if (!failing.has_induced_failure) break try outcome;
        outcome catch |err| try testing.expectEqual(error.OutOfMemory, err);
    }
}
