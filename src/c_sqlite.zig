//! 実行ファイルに静的に組み込む SQLite 3.55.0 のうち、cache.zig が使う関数だけの宣言。

pub const Db = opaque {};
pub const Stmt = opaque {};
pub const Mutex = opaque {};

pub const OK: c_int = 0;
pub const BUSY: c_int = 5;
pub const LOCKED: c_int = 6;
pub const CORRUPT: c_int = 11;
pub const NOTADB: c_int = 26;
pub const ROW: c_int = 100;
pub const DONE: c_int = 101;

pub const OPEN_READWRITE: c_int = 0x00000002;
pub const OPEN_CREATE: c_int = 0x00000004;
pub const OPEN_FULLMUTEX: c_int = 0x00010000;

pub const NULL: c_int = 5;

/// null は SQLITE_STATIC。渡した領域は step が終わるまで生かしておくこと。
pub const Destructor = ?*const fn (?*anyopaque) callconv(.c) void;
pub const ExecCallback = ?*const fn (?*anyopaque, c_int, ?[*]?[*:0]u8, ?[*]?[*:0]u8) callconv(.c) c_int;

pub extern "c" fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*Db, flags: c_int, vfs: ?[*:0]const u8) c_int;
pub extern "c" fn sqlite3_close_v2(db: ?*Db) c_int;
pub extern "c" fn sqlite3_sleep(ms: c_int) c_int;
pub extern "c" fn sqlite3_exec(db: *Db, sql: [*:0]const u8, callback: ExecCallback, arg: ?*anyopaque, errmsg: ?*?[*:0]u8) c_int;
pub extern "c" fn sqlite3_prepare_v2(db: *Db, sql: [*]const u8, len: c_int, stmt: *?*Stmt, tail: ?*?[*]const u8) c_int;
pub extern "c" fn sqlite3_finalize(stmt: ?*Stmt) c_int;
pub extern "c" fn sqlite3_reset(stmt: *Stmt) c_int;
pub extern "c" fn sqlite3_db_mutex(db: *Db) ?*Mutex;
pub extern "c" fn sqlite3_mutex_enter(mutex: ?*Mutex) void;
pub extern "c" fn sqlite3_mutex_leave(mutex: ?*Mutex) void;
pub extern "c" fn sqlite3_step(stmt: *Stmt) c_int;
pub extern "c" fn sqlite3_bind_int64(stmt: *Stmt, index: c_int, value: i64) c_int;
pub extern "c" fn sqlite3_bind_null(stmt: *Stmt, index: c_int) c_int;
pub extern "c" fn sqlite3_bind_text64(stmt: *Stmt, index: c_int, text: [*]const u8, len: u64, destructor: Destructor, encoding: u8) c_int;
pub extern "c" fn sqlite3_column_type(stmt: *Stmt, column: c_int) c_int;
pub extern "c" fn sqlite3_column_int64(stmt: *Stmt, column: c_int) i64;
pub extern "c" fn sqlite3_column_text(stmt: *Stmt, column: c_int) ?[*]const u8;
pub extern "c" fn sqlite3_column_bytes(stmt: *Stmt, column: c_int) c_int;

pub const UTF8: u8 = 1;
