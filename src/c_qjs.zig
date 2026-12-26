//! Hand-written declarations for the part of QuickJS-NG 0.19.0 that `js_dom.zig` uses
//! (`@cImport` no longer exists in Zig 0.17). They follow `quickjs.h` for 64-bit targets,
//! where a value is a payload and a tag.
//!
//! Ownership, as in `quickjs.h`: a returned `Value` belongs to the caller, who frees it with
//! `JS_FreeValue`. Arguments are borrowed unless the declaration says otherwise.

const std = @import("std");

comptime {
    if (@sizeOf(usize) != 8) @compileError("32-bit builds of QuickJS-NG use another JSValue layout");
}

pub const Runtime = opaque {};
pub const Context = opaque {};
pub const ModuleDef = opaque {};
pub const ClassId = u32;

pub const Value = extern struct {
    u: extern union { bits: u64, float64: f64, ptr: ?*anyopaque },
    tag: i64,

    const tag_module = -3;
    const tag_object = -1;
    const tag_bool = 1;
    const tag_null = 2;
    const tag_undefined = 3;
    const tag_exception = 6;
    const tag_float64 = 8;

    pub const @"null": Value = .{ .u = .{ .bits = 0 }, .tag = tag_null };
    pub const @"undefined": Value = .{ .u = .{ .bits = 0 }, .tag = tag_undefined };
    pub const exception: Value = .{ .u = .{ .bits = 0 }, .tag = tag_exception };

    pub fn boolean(b: bool) Value {
        return .{ .u = .{ .bits = @intFromBool(b) }, .tag = tag_bool };
    }

    pub fn number(n: f64) Value {
        return .{ .u = .{ .float64 = n }, .tag = tag_float64 };
    }

    /// `ptr` must come from `asObject`. Takes no reference.
    pub fn object(ptr: *anyopaque) Value {
        return .{ .u = .{ .ptr = ptr }, .tag = tag_object };
    }

    pub fn asObject(v: Value) ?*anyopaque {
        return if (v.kind() == tag_object) v.u.ptr else null;
    }

    /// Valid as long as the context, unless resolving the module fails.
    pub fn asModule(v: Value) ?*ModuleDef {
        return if (v.kind() == tag_module) @ptrCast(v.u.ptr.?) else null;
    }

    pub fn isException(v: Value) bool {
        return v.kind() == tag_exception;
    }

    pub fn isNull(v: Value) bool {
        return v.kind() == tag_null;
    }

    pub fn isNullish(v: Value) bool {
        return v.kind() == tag_null or v.kind() == tag_undefined;
    }

    /// `JS_VALUE_GET_TAG` also reads only the lower half.
    fn kind(v: Value) i32 {
        return @truncate(v.tag);
    }
};

pub const Function = fn (ctx: *Context, this: Value, argc: c_int, argv: [*]const Value) callconv(.c) Value;
pub const ClockFn = fn (@"opaque": ?*anyopaque) callconv(.c) i64;
pub const InterruptHandler = fn (ctx: *Context, @"opaque": ?*anyopaque) callconv(.c) c_int;

pub const RejectionTracker = fn (ctx: *Context, promise: Value, reason: Value, is_handled: bool, @"opaque": ?*anyopaque) callconv(.c) void;

/// Returns the name of the module from `js_strndup`, or null with a pending exception.
pub const ModuleNormalizeFn = fn (ctx: *Context, base: [*:0]const u8, name: [*:0]const u8, @"opaque": ?*anyopaque) callconv(.c) ?[*:0]u8;
/// Called once for a name that is not loaded. Returns null with a pending exception.
pub const ModuleLoaderFn = fn (ctx: *Context, name: [*:0]const u8, @"opaque": ?*anyopaque) callconv(.c) ?*ModuleDef;

pub const runtime_options_version = 1;

pub const RuntimeOptions = extern struct {
    version: c_int = runtime_options_version,
    malloc_functions: ?*const anyopaque = null,
    malloc_opaque: ?*anyopaque = null,
    random_bytes: ?*const anyopaque = null,
    random_opaque: ?*anyopaque = null,
    /// Nanoseconds since the Unix epoch.
    realtime_clock: ?*const ClockFn = null,
    /// Nanoseconds from any origin.
    monotonic_clock: ?*const ClockFn = null,
    timezone_offset: ?*const anyopaque = null,
    clock_opaque: ?*anyopaque = null,
};

pub const ClassDef = extern struct {
    class_name: [*:0]const u8,
    finalizer: ?*const anyopaque = null,
    gc_mark: ?*const anyopaque = null,
    call: ?*const anyopaque = null,
    exotic: ?*const anyopaque = null,
};

pub const eval_type_global: c_int = 0;
pub const eval_type_module: c_int = 1;
/// The value is the compiled script or module, for `JS_EvalFunction`.
pub const eval_flag_compile_only: c_int = 1 << 5;
pub const eval_flag_backtrace_barrier: c_int = 1 << 6;

const cfunc_generic: c_int = 0;

pub extern "c" fn JS_NewRuntime() ?*Runtime;
pub extern "c" fn JS_NewRuntime3(options: *const RuntimeOptions) ?*Runtime;
pub extern "c" fn JS_FreeRuntime(rt: *Runtime) void;
pub extern "c" fn JS_SetMemoryLimit(rt: *Runtime, limit: usize) void;
pub extern "c" fn JS_SetGCThreshold(rt: *Runtime, threshold: usize) void;
pub extern "c" fn JS_SetMaxStackSize(rt: *Runtime, size: usize) void;
pub extern "c" fn JS_SetInterruptHandler(rt: *Runtime, handler: ?*const InterruptHandler, @"opaque": ?*anyopaque) void;
pub extern "c" fn JS_SetHostPromiseRejectionTracker(rt: *Runtime, tracker: ?*const RejectionTracker, @"opaque": ?*anyopaque) void;
pub extern "c" fn JS_SetModuleLoaderFunc(rt: *Runtime, normalize: ?*const ModuleNormalizeFn, loader: ?*const ModuleLoaderFn, @"opaque": ?*anyopaque) void;
pub extern "c" fn JS_SetCanBlock(rt: *Runtime, can_block: bool) void;

pub extern "c" fn JS_NewContext(rt: *Runtime) ?*Context;
pub extern "c" fn JS_FreeContext(ctx: *Context) void;
pub extern "c" fn JS_GetContextOpaque(ctx: *Context) ?*anyopaque;
pub extern "c" fn JS_SetContextOpaque(ctx: *Context, @"opaque": ?*anyopaque) void;

/// `input[len]` must be 0.
pub extern "c" fn JS_Eval(ctx: *Context, input: [*:0]const u8, len: usize, filename: [*:0]const u8, flags: c_int) Value;
/// Takes ownership of `compiled`. A module gives a promise. Never call this for a module while
/// another module is being evaluated: QuickJS-NG aborts the process when the two import each other.
pub extern "c" fn JS_EvalFunction(ctx: *Context, compiled: Value) Value;
/// A promise of the namespace. The same rule as for `JS_EvalFunction`.
pub extern "c" fn JS_LoadModule(ctx: *Context, base: [*:0]const u8, name: [*:0]const u8, attributes: Value) Value;
/// Takes ownership of `v`.
pub extern "c" fn JS_Throw(ctx: *Context, v: Value) Value;
pub extern "c" fn JS_GetImportMeta(ctx: *Context, module: *ModuleDef) Value;
pub extern "c" fn js_strndup(ctx: *Context, s: [*]const u8, len: usize) ?[*:0]u8;
pub extern "c" fn JS_Call(ctx: *Context, func: Value, this: Value, argc: c_int, argv: ?[*]const Value) Value;
pub extern "c" fn JS_GetGlobalObject(ctx: *Context) Value;

pub extern "c" fn JS_FreeValue(ctx: *Context, v: Value) void;
pub extern "c" fn JS_DupValue(ctx: *Context, v: Value) Value;
pub extern "c" fn JS_ToBool(ctx: *Context, v: Value) c_int;
pub extern "c" fn JS_ToFloat64(ctx: *Context, out: *f64, v: Value) c_int;
pub extern "c" fn JS_NewStringLen(ctx: *Context, str: [*]const u8, len: usize) Value;
pub extern "c" fn JS_ToCStringLen2(ctx: *Context, len: *usize, v: Value, cesu8: bool) ?[*:0]const u8;
pub extern "c" fn JS_FreeCString(ctx: *Context, str: [*:0]const u8) void;

pub extern "c" fn JS_NewObject(ctx: *Context) Value;
pub extern "c" fn JS_NewArray(ctx: *Context) Value;
pub extern "c" fn JS_GetPropertyUint32(ctx: *Context, obj: Value, index: u32) Value;
/// Takes ownership of `v`. Returns -1 with a pending exception.
pub extern "c" fn JS_SetPropertyUint32(ctx: *Context, obj: Value, index: u32, v: Value) c_int;
/// Takes ownership of `v`. Returns -1 with a pending exception.
pub extern "c" fn JS_SetPropertyStr(ctx: *Context, obj: Value, name: [*:0]const u8, v: Value) c_int;

pub extern "c" fn JS_NewClassID(rt: *Runtime, id: *ClassId) ClassId;
pub extern "c" fn JS_NewClass(rt: *Runtime, id: ClassId, def: *const ClassDef) c_int;
pub extern "c" fn JS_NewObjectProtoClass(ctx: *Context, proto: Value, id: ClassId) Value;
pub extern "c" fn JS_SetOpaque(obj: Value, @"opaque": ?*anyopaque) c_int;
pub extern "c" fn JS_GetOpaque(obj: Value, id: ClassId) ?*anyopaque;

pub extern "c" fn JS_GetPropertyStr(ctx: *Context, obj: Value, name: [*:0]const u8) Value;
pub extern "c" fn JS_IsError(v: Value) bool;
pub extern "c" fn JS_GetException(ctx: *Context) Value;
pub extern "c" fn JS_ThrowOutOfMemory(ctx: *Context) Value;
pub extern "c" fn JS_ThrowTypeError(ctx: *Context, fmt: [*:0]const u8, ...) Value;
pub extern "c" fn JS_ThrowInternalError(ctx: *Context, fmt: [*:0]const u8, ...) Value;
pub extern "c" fn JS_ThrowDOMException(ctx: *Context, name: [*:0]const u8, fmt: [*:0]const u8, ...) Value;

extern "c" fn JS_NewCFunction2(ctx: *Context, func: *const Function, name: [*:0]const u8, length: c_int, cproto: c_int, magic: c_int) Value;
extern "c" fn JS_ExecutePendingJob(rt: *Runtime, ctx: *?*Context) c_int;

/// QuickJS-NG fills `argv` with undefined up to `length`.
pub fn newFunction(ctx: *Context, func: *const Function, name: [*:0]const u8, length: c_int) Value {
    return JS_NewCFunction2(ctx, func, name, length, cfunc_generic, 0);
}

pub const Job = union(enum) {
    /// The queue is empty.
    none,
    done,
    /// The job threw; the exception is pending in this context.
    threw: *Context,
};

/// `JS_ExecutePendingJob` writes null through its context argument when the queue is empty, so a
/// caller that passes its own context variable crashes on the next use. This wrapper is the only way in.
pub fn runPendingJob(rt: *Runtime) Job {
    var job_ctx: ?*Context = null;
    const status = JS_ExecutePendingJob(rt, &job_ctx);
    if (status == 0) return .none;
    if (status > 0) return .done;
    return .{ .threw = job_ctx orelse return .none };
}
