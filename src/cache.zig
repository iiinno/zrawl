//! ページ本文のキャッシュ、ホストごとに成功した取得段の学習、WAF を通過した Cookie、本文を返す公開 API。すべて 1 つの SQLite ファイルに置く。
//! Cookie が平文で入るので、ファイルは所有者だけが読み書きできる。
//! 時刻はすべて呼び出し側が渡す。単位は UNIX 秒で、名前が `_ms` で終わるものだけがミリ秒。

const std = @import("std");
const c = @import("c_sqlite.zig");
const types = @import("types.zig");
const sys = @import("sys.zig");
const Allocator = std.mem.Allocator;

/// 表の形を変えるときは名前の番号を上げる。古いファイルは読まない。
pub const db_file_name = "pages-v3.sqlite3";

/// 続けてこの回数失敗した取得段は、学習しなかったものとして扱う。
pub const max_consecutive_failures = 3;

/// 学習した取得段の有効期間。過ぎると軽い段から試し直すので、対策を緩めたサイトは速い段に戻れる。
pub const host_tier_ttl_secs: i64 = 7 * 24 * 3600;

/// WAF を通過した Cookie を再利用する期間の上限。期限のないセッション Cookie にもこの値を渡す。
pub const max_clearance_ttl_secs: i64 = 30 * 60;

/// 続けてこの回数拒否されたホストは、`clearance_rest_secs` の間 Cookie を再利用しない。
pub const max_consecutive_refusals = 3;
pub const clearance_rest_secs: i64 = 3600;

/// 429 を受けたホストに Cookie を再送しない時間。
pub const clearance_rate_limit_secs: i64 = 60;

/// ブラウザ段が認めた短い本文を、HTTP の本文と比べるのに使う期間。
pub const short_text_ttl_secs: i64 = 24 * 3600;

/// 覚えた API の有効期間。
pub const distilled_api_ttl_secs: i64 = 7 * 24 * 3600;

/// 同じホストへ続けて要求を出すときの間隔。
pub const host_interval_ms: u32 = 1_000;

/// 429 を受けたホストを休ませる時間の上限。
pub const max_host_cooldown_ms: u32 = 10 * 60 * 1_000;

const busy_timeout_ms = 5000;

pub const Error = error{ SqliteBusy, SqliteCorrupt, SqliteFailed, InsecurePermissions };

/// 値は秘密情報。ログや出力に出さないこと。
pub const ClearanceEntry = struct {
    cookie_header: []const u8,
    /// Cookie はこの UA に紐づく。再送するときは必ず一緒に送る。
    user_agent: []const u8,
    saved_at: i64,
    expires_at: i64,
    /// 上の文字列はすべてこの領域を指す。
    buffer: []u8,

    pub fn deinit(entry: *ClearanceEntry, gpa: Allocator) void {
        std.crypto.secureZero(u8, entry.buffer);
        gpa.free(entry.buffer);
        entry.* = undefined;
    }
};

/// どんな条件で取ったページか。`lookup` と `getStale` には、返してよい範囲として渡す。
pub const Reach = enum {
    /// 内部のアドレスから来たかもしれない。
    any,
    /// 接続先がすべて公開アドレスだと、接続のたびに確かめた。
    public_only,
};

pub const PageData = struct {
    title: []const u8,
    markdown: []const u8,
    final_url: []const u8,
    status: u16,
    tier: types.Tier,
    fetched_at: i64,
    reach: Reach = .any,
    /// 呼び出し側が決めた形の JSON。なければ空。
    metadata: []const u8 = "",
    etag: ?[]const u8 = null,
};

pub const Page = struct {
    data: PageData,
    /// `data` の文字列はすべてこの領域を指す。
    buffer: []u8,

    pub fn deinit(page: *Page, gpa: Allocator) void {
        gpa.free(page.buffer);
        page.* = undefined;
    }
};

/// ブラウザ段のページと同じ本文を返す公開 API。`distill.zig` が選ぶ。
pub const DistilledApi = struct {
    api_url: []u8,
    /// 覚えたときの本文の文字数。`distill.Rule.min_chars` に渡す。
    min_chars: usize,

    pub fn deinit(api: *DistilledApi, gpa: Allocator) void {
        gpa.free(api.api_url);
        api.* = undefined;
    }
};

pub const Lookup = union(enum) {
    cached: Page,
    /// 取得しに行く。失敗したら `getStale` で退避できる。
    miss,
    /// キャッシュ限定なのに無かった。ネットワークに出ずに失敗を返す。
    cache_only_miss,
};

pub const CacheStore = struct {
    db: *c.Db,
    /// `reserveHost` の文。どの取得も使うので、毎回は組み立てない。スレッドが分け合うので、`db` のミューテックスを取って使う。
    reserve: Query,
    /// 順番を取らずに、休みが残っているかだけを読む文。
    rest: Query,

    /// `dir` を必要なら作り、その中の `db_file_name` を開く。
    pub fn openDir(gpa: Allocator, io: std.Io, dir: []const u8) !CacheStore {
        _ = try std.Io.Dir.cwd().createDirPathStatus(io, dir, sys.private_dir);
        const path = try std.fs.path.joinZ(gpa, &.{ dir, db_file_name });
        defer gpa.free(path);
        return open(path);
    }

    pub fn open(path: [:0]const u8) Error!CacheStore {
        const on_disk = path.len != 0 and !std.mem.eql(u8, path, ":memory:");
        if (on_disk) createPrivate(path);
        var maybe_db: ?*c.Db = null;
        const rc = c.sqlite3_open_v2(path.ptr, &maybe_db, c.OPEN_READWRITE | c.OPEN_CREATE | c.OPEN_FULLMUTEX, null);
        errdefer _ = c.sqlite3_close_v2(maybe_db);
        try check(rc);
        if (on_disk) try restrictToOwner(path);
        var store: CacheStore = .{ .db = maybe_db orelse return error.SqliteFailed, .reserve = undefined, .rest = undefined };
        try store.exec(std.fmt.comptimePrint("PRAGMA busy_timeout={d};", .{busy_timeout_ms}));
        try store.enableWal();
        try store.exec("PRAGMA synchronous=NORMAL;");
        try store.exec(
            \\CREATE TABLE IF NOT EXISTS pages (
            \\  url TEXT NOT NULL,
            \\  format TEXT NOT NULL,
            \\  title TEXT NOT NULL,
            \\  markdown TEXT NOT NULL,
            \\  final_url TEXT NOT NULL,
            \\  status INTEGER NOT NULL,
            \\  tier TEXT NOT NULL,
            \\  fetched_at INTEGER NOT NULL,
            \\  metadata TEXT NOT NULL,
            \\  etag TEXT,
            \\  public_only INTEGER NOT NULL,
            \\  PRIMARY KEY (url, format)
            \\);
            \\CREATE TABLE IF NOT EXISTS hosts (
            \\  host TEXT PRIMARY KEY COLLATE NOCASE,
            \\  preferred_tier TEXT NOT NULL,
            \\  updated_at INTEGER NOT NULL,
            \\  consecutive_failures INTEGER NOT NULL DEFAULT 0
            \\) WITHOUT ROWID;
            \\CREATE TABLE IF NOT EXISTS host_identities (
            \\  host TEXT PRIMARY KEY COLLATE NOCASE,
            \\  identity TEXT NOT NULL,
            \\  updated_at INTEGER NOT NULL
            \\) WITHOUT ROWID;
            \\CREATE TABLE IF NOT EXISTS host_clearance (
            \\  host TEXT PRIMARY KEY COLLATE NOCASE,
            \\  cookie_header TEXT NOT NULL,
            \\  user_agent TEXT NOT NULL,
            \\  saved_at INTEGER NOT NULL,
            \\  expires_at INTEGER NOT NULL,
            \\  consecutive_refusals INTEGER NOT NULL DEFAULT 0,
            \\  rest_until INTEGER NOT NULL DEFAULT 0
            \\) WITHOUT ROWID;
            \\CREATE TABLE IF NOT EXISTS short_texts (
            \\  page_key TEXT PRIMARY KEY,
            \\  digest TEXT NOT NULL,
            \\  updated_at INTEGER NOT NULL
            \\) WITHOUT ROWID;
            \\CREATE TABLE IF NOT EXISTS distilled_apis (
            \\  page_key TEXT PRIMARY KEY,
            \\  api_url TEXT NOT NULL,
            \\  min_chars INTEGER NOT NULL,
            \\  updated_at INTEGER NOT NULL
            \\) WITHOUT ROWID;
            \\CREATE TABLE IF NOT EXISTS host_pace (
            \\  host TEXT PRIMARY KEY COLLATE NOCASE,
            \\  next_ms INTEGER NOT NULL
            \\) WITHOUT ROWID;
        );
        store.reserve = try .init(store.db, reserve_sql);
        errdefer store.reserve.deinit();
        store.rest = try .init(store.db, "SELECT next_ms FROM host_pace WHERE host = ?1");
        return store;
    }

    pub fn close(store: *CacheStore) void {
        store.reserve.deinit();
        store.rest.deinit();
        _ = c.sqlite3_close_v2(store.db);
        store.* = undefined;
    }

    pub fn lookup(
        store: CacheStore,
        gpa: Allocator,
        url: []const u8,
        format: types.OutputFormat,
        max_age: types.MaxAgePolicy,
        reach: Reach,
        now: i64,
    ) (Error || Allocator.Error)!Lookup {
        const oldest: i64 = switch (max_age) {
            .refetch => return .miss,
            .any_age, .cache_only => std.math.minInt(i64),
            .max_hours => |h| now -| @as(i64, h) * std.time.s_per_hour,
        };
        if (try store.select(gpa, url, format, reach, oldest)) |page| return .{ .cached = page };
        return if (max_age == .cache_only) .cache_only_miss else .miss;
    }

    /// ライブ取得に失敗したときの退避先。古さは問わない。
    pub fn getStale(store: CacheStore, gpa: Allocator, url: []const u8, format: types.OutputFormat, reach: Reach) (Error || Allocator.Error)!?Page {
        return store.select(gpa, url, format, reach, std.math.minInt(i64));
    }

    pub fn put(store: CacheStore, url: []const u8, format: types.OutputFormat, page: PageData) Error!void {
        const q = try Query.init(store.db,
            \\INSERT OR REPLACE INTO pages
            \\  (url, format, title, markdown, final_url, status, tier, fetched_at, etag, metadata, public_only)
            \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
        );
        defer q.deinit();
        try q.bindText(1, url);
        try q.bindText(2, @tagName(format));
        try q.bindText(3, page.title);
        try q.bindText(4, page.markdown);
        try q.bindText(5, page.final_url);
        try q.bindInt(6, page.status);
        try q.bindText(7, @tagName(page.tier));
        try q.bindInt(8, page.fetched_at);
        if (page.etag) |etag| try q.bindText(9, etag) else try check(c.sqlite3_bind_null(q.stmt, 9));
        try q.bindText(10, page.metadata);
        try q.bindInt(11, @intFromBool(page.reach == .public_only));
        try q.run();
    }

    /// 最初に試すべき取得段。学習が無い、古い、失敗続きのどれかなら null。
    pub fn preferredTier(store: CacheStore, host: []const u8, now: i64) Error!?types.Tier {
        const q = try Query.init(store.db,
            \\SELECT preferred_tier FROM hosts
            \\WHERE host = ?1 AND updated_at > ?2 AND consecutive_failures < ?3
        );
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindInt(2, now -| host_tier_ttl_secs);
        try q.bindInt(3, max_consecutive_failures);
        if (!try q.next()) return null;
        return try q.tier(0);
    }

    /// 自動選択で成功した段を覚える。同じ段の成功が続いても有効期間は延びない。
    pub fn recordSuccess(store: CacheStore, host: []const u8, tier: types.Tier, now: i64) Error!void {
        const q = try Query.init(store.db,
            \\INSERT INTO hosts (host, preferred_tier, updated_at) VALUES (?1, ?2, ?3)
            \\ON CONFLICT (host) DO UPDATE SET
            \\  updated_at = CASE
            \\    WHEN preferred_tier = excluded.preferred_tier AND updated_at > ?4 THEN updated_at
            \\    ELSE excluded.updated_at END,
            \\  preferred_tier = excluded.preferred_tier,
            \\  consecutive_failures = 0
        );
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindText(2, @tagName(tier));
        try q.bindInt(3, now);
        try q.bindInt(4, now -| host_tier_ttl_secs);
        try q.run();
    }

    /// このホストが HTTP で答えた名乗り。覚えがなければ null。
    pub fn preferredIdentity(store: CacheStore, host: []const u8, now: i64) Error!?types.Identity {
        const q = try Query.init(store.db, "SELECT identity FROM host_identities WHERE host = ?1 AND updated_at > ?2");
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindInt(2, now -| host_tier_ttl_secs);
        if (!try q.next()) return null;
        return std.meta.stringToEnum(types.Identity, q.text(0));
    }

    pub fn recordIdentity(store: CacheStore, host: []const u8, identity: types.Identity, now: i64) Error!void {
        const q = try Query.init(store.db, "INSERT OR REPLACE INTO host_identities (host, identity, updated_at) VALUES (?1, ?2, ?3)");
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindText(2, @tagName(identity));
        try q.bindInt(3, now);
        try q.run();
    }

    /// 学習済みの段と同じ段が失敗したときだけ数える。ほかの段の失敗は学習に影響しない。
    pub fn recordFailure(store: CacheStore, host: []const u8, tier: types.Tier) Error!void {
        const q = try Query.init(store.db,
            \\UPDATE hosts SET consecutive_failures = consecutive_failures + 1
            \\WHERE host = ?1 AND preferred_tier = ?2
        );
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindText(2, @tagName(tier));
        try q.run();
    }

    /// 再送してよい Cookie。期限切れ、休止中、拒否されて消した後なら null。
    pub fn getClearance(store: CacheStore, gpa: Allocator, host: []const u8, now_sec: i64) (Error || Allocator.Error)!?ClearanceEntry {
        // 時計が戻ったときに上限より長く使わないよう、残り時間の上限もここで確かめる。
        const q = try Query.init(store.db,
            \\SELECT cookie_header, user_agent, saved_at, expires_at FROM host_clearance
            \\WHERE host = ?1 AND cookie_header <> ''
            \\  AND expires_at > ?2 AND expires_at <= ?3 AND rest_until <= ?2
        );
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindInt(2, now_sec);
        try q.bindInt(3, now_sec +| max_clearance_ttl_secs);
        if (!try q.next()) return null;

        const cookie_header = q.text(0);
        const user_agent = q.text(1);
        const buffer = try std.mem.concat(gpa, u8, &.{ cookie_header, user_agent });
        return .{
            .buffer = buffer,
            .cookie_header = buffer[0..cookie_header.len],
            .user_agent = buffer[cookie_header.len..],
            .saved_at = q.int(2),
            .expires_at = q.int(3),
        };
    }

    /// `ttl_sec` は `max_clearance_ttl_secs` で切り詰める。休止中のホストに保存しても休止は解けない。
    /// 拒否の回数もそのまま残る。拒否のたびに取り直した Cookie がまた拒否されるホストを、休止に入れるため。
    pub fn putClearance(
        store: CacheStore,
        host: []const u8,
        cookie_header: []const u8,
        user_agent: []const u8,
        now_sec: i64,
        ttl_sec: i64,
    ) Error!void {
        try store.dropExpiredClearances(now_sec);
        const q = try Query.init(store.db,
            \\INSERT INTO host_clearance (host, cookie_header, user_agent, saved_at, expires_at)
            \\VALUES (?1, ?2, ?3, ?4, ?5)
            \\ON CONFLICT (host) DO UPDATE SET
            \\  cookie_header = excluded.cookie_header,
            \\  user_agent = excluded.user_agent,
            \\  saved_at = excluded.saved_at,
            \\  expires_at = excluded.expires_at
        );
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindText(2, cookie_header);
        try q.bindText(3, user_agent);
        try q.bindInt(4, now_sec);
        try q.bindInt(5, now_sec +| std.math.clamp(ttl_sec, 0, max_clearance_ttl_secs));
        try q.run();
    }

    /// 再送した Cookie が WAF に拒否された(403 や 503 の確認画面)。Cookie を消して 1 回と数える。拒否による休止が
    /// 明けた後は 1 から数え直す。429 は Cookie の無効を意味しないので、`recordClearanceRateLimit` を使う。
    pub fn recordClearanceRefusal(store: CacheStore, host: []const u8, now_sec: i64) Error!void {
        const q = try Query.init(store.db,
            \\UPDATE host_clearance SET
            \\  cookie_header = '', user_agent = '', expires_at = 0,
            \\  consecutive_refusals = CASE
            \\    WHEN rest_until BETWEEN 1 AND ?2 AND consecutive_refusals >= ?3 THEN 1
            \\    ELSE consecutive_refusals + 1 END,
            \\  rest_until = CASE
            \\    WHEN rest_until BETWEEN 1 AND ?2 AND consecutive_refusals >= ?3 THEN 0
            \\    WHEN consecutive_refusals + 1 >= ?3 THEN ?4
            \\    ELSE rest_until END
            \\WHERE host = ?1
        );
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindInt(2, now_sec);
        try q.bindInt(3, max_consecutive_refusals);
        try q.bindInt(4, now_sec +| clearance_rest_secs);
        try q.run();
    }

    /// 再送が 429 を受けた。Cookie も拒否の回数も残し、短い間だけ再送を止める。拒否による長い休止は縮めない。
    pub fn recordClearanceRateLimit(store: CacheStore, host: []const u8, now_sec: i64) Error!void {
        const q = try Query.init(store.db, "UPDATE host_clearance SET rest_until = max(rest_until, ?2) WHERE host = ?1");
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindInt(2, now_sec +| clearance_rate_limit_secs);
        try q.run();
    }

    pub fn recordClearanceSuccess(store: CacheStore, host: []const u8) Error!void {
        const q = try Query.init(store.db, "UPDATE host_clearance SET consecutive_refusals = 0 WHERE host = ?1");
        defer q.deinit();
        try q.bindText(1, host);
        try q.run();
    }

    // 時計が戻ると `next_ms` がずっと先に見える。ありえないほど先なら、空いているものとして扱う。
    const reserve_sql =
        \\INSERT INTO host_pace (host, next_ms) VALUES (?1, ?2 + ?3)
        \\ON CONFLICT (host) DO UPDATE SET
        \\  next_ms = ?3 + CASE WHEN next_ms BETWEEN ?2 AND ?5 THEN next_ms ELSE ?2 END
        \\  WHERE next_ms NOT BETWEEN ?2 AND ?5 OR next_ms - ?2 <= ?4
        \\RETURNING next_ms - ?3 - ?2
    ;

    /// `host` へ次の要求を出す順番を取り、それまで待つミリ秒を返す。同じファイルを開いたほかのスレッドや
    /// プロセスとも順番が重ならない。`max_wait_ms` までに番が来なければ、順番を取らずに null を返す。
    /// `interval_ms` は、この要求から次の要求までに空ける時間。0 なら 429 の後の休みだけを守る。
    pub fn reserveHost(store: CacheStore, host: []const u8, now_ms: i64, interval_ms: u32, max_wait_ms: u64) Error!?u64 {
        const mutex = c.sqlite3_db_mutex(store.db);
        c.sqlite3_mutex_enter(mutex);
        defer c.sqlite3_mutex_leave(mutex);
        const latest_ms = now_ms +| 2 * @as(i64, max_host_cooldown_ms);
        if (interval_ms == 0) {
            // 順番を取らないので、書くものはない。
            const rest = store.rest;
            defer _ = c.sqlite3_reset(rest.stmt);
            try rest.bindText(1, host);
            if (!try rest.next()) return 0;
            const next_ms = rest.int(0);
            if (next_ms < now_ms or next_ms > latest_ms) return 0;
            const wait_ms: u64 = @intCast(next_ms - now_ms);
            return if (wait_ms > max_wait_ms) null else wait_ms;
        }
        const q = store.reserve;
        // 前の実行の失敗は、そのときに返している。
        defer _ = c.sqlite3_reset(q.stmt);
        try q.bindText(1, host);
        try q.bindInt(2, now_ms);
        try q.bindInt(3, interval_ms);
        try q.bindInt(4, std.math.lossyCast(i64, max_wait_ms));
        try q.bindInt(5, latest_ms);
        if (!try q.next()) return null;
        const wait_ms = q.int(0);
        // 書き込みは、文を最後まで進めて初めて確定する。
        try q.run();
        return @intCast(wait_ms);
    }

    /// 429 を受けた。`cooldown_ms` の間、どの取得もこのホストへ要求を出さない。決まっている休みは縮めない。
    pub fn restHost(store: CacheStore, host: []const u8, now_ms: i64, cooldown_ms: u64) Error!void {
        const q = try Query.init(store.db,
            \\INSERT INTO host_pace (host, next_ms) VALUES (?1, ?2)
            \\ON CONFLICT (host) DO UPDATE SET next_ms = max(next_ms, excluded.next_ms)
        );
        defer q.deinit();
        try q.bindText(1, host);
        try q.bindInt(2, now_ms +| @as(i64, @intCast(@min(cooldown_ms, max_host_cooldown_ms))));
        try q.run();
    }

    /// ブラウザ段が認めた短い本文を覚える。本文そのものは返さないので、要約値だけを残す。
    pub fn saveShortText(store: CacheStore, page_key: []const u8, text: []const u8, now_sec: i64) Error!void {
        const expired = try Query.init(store.db, "DELETE FROM short_texts WHERE updated_at <= ?1");
        defer expired.deinit();
        try expired.bindInt(1, now_sec -| short_text_ttl_secs);
        try expired.run();

        const q = try Query.init(store.db, "INSERT OR REPLACE INTO short_texts (page_key, digest, updated_at) VALUES (?1, ?2, ?3)");
        defer q.deinit();
        const digest = digestOf(text);
        try q.bindText(1, page_key);
        try q.bindText(2, &digest);
        try q.bindInt(3, now_sec);
        try q.run();
    }

    /// `text` が、ブラウザ段が認めた本文と同じか。
    pub fn isShortText(store: CacheStore, page_key: []const u8, text: []const u8, now_sec: i64) Error!bool {
        const q = try Query.init(store.db, "SELECT 1 FROM short_texts WHERE page_key = ?1 AND digest = ?2 AND updated_at > ?3");
        defer q.deinit();
        const digest = digestOf(text);
        try q.bindText(1, page_key);
        try q.bindText(2, &digest);
        try q.bindInt(3, now_sec -| short_text_ttl_secs);
        return q.next();
    }

    fn digestOf(text: []const u8) [64]u8 {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// `page_key` は `put` に渡すのと同じ URL。同じホストでも、ページが違えば本文を返す API は違う。
    /// 期限の切れた行はここで消す。
    pub fn saveDistilledApi(store: CacheStore, page_key: []const u8, api_url: []const u8, min_chars: usize, now_sec: i64) Error!void {
        const expired = try Query.init(store.db, "DELETE FROM distilled_apis WHERE updated_at <= ?1");
        defer expired.deinit();
        try expired.bindInt(1, now_sec -| distilled_api_ttl_secs);
        try expired.run();

        const q = try Query.init(store.db, "INSERT OR REPLACE INTO distilled_apis (page_key, api_url, min_chars, updated_at) VALUES (?1, ?2, ?3, ?4)");
        defer q.deinit();
        try q.bindText(1, page_key);
        try q.bindText(2, api_url);
        try q.bindInt(3, std.math.lossyCast(i64, min_chars));
        try q.bindInt(4, now_sec);
        try q.run();
    }

    /// 覚えていないか、期限が切れていれば null。
    pub fn loadDistilledApi(store: CacheStore, gpa: Allocator, page_key: []const u8, now_sec: i64) (Error || Allocator.Error)!?DistilledApi {
        const q = try Query.init(store.db, "SELECT api_url, min_chars FROM distilled_apis WHERE page_key = ?1 AND updated_at > ?2");
        defer q.deinit();
        try q.bindText(1, page_key);
        try q.bindInt(2, now_sec -| distilled_api_ttl_secs);
        if (!try q.next()) return null;
        const min_chars = std.math.cast(usize, q.int(1)) orelse return error.SqliteCorrupt;
        return .{ .api_url = try gpa.dupe(u8, q.text(0)), .min_chars = min_chars };
    }

    /// API が前と違うものを返すようになった。次はブラウザ段から覚え直す。
    pub fn deleteDistilledApi(store: CacheStore, page_key: []const u8) Error!void {
        const q = try Query.init(store.db, "DELETE FROM distilled_apis WHERE page_key = ?1");
        defer q.deinit();
        try q.bindText(1, page_key);
        try q.run();
    }

    /// 使えなくなった Cookie をファイルに残さない。拒否の回数や休止が残っている行は消さない。
    fn dropExpiredClearances(store: CacheStore, now_sec: i64) Error!void {
        const q = try Query.init(store.db,
            \\DELETE FROM host_clearance
            \\WHERE expires_at <= ?1 AND rest_until <= ?1 AND consecutive_refusals = 0
        );
        defer q.deinit();
        try q.bindInt(1, now_sec);
        try q.run();
    }

    fn select(store: CacheStore, gpa: Allocator, url: []const u8, format: types.OutputFormat, reach: Reach, oldest: i64) (Error || Allocator.Error)!?Page {
        const q = try Query.init(store.db,
            \\SELECT title, markdown, final_url, etag, status, tier, fetched_at, metadata, public_only FROM pages
            \\WHERE url = ?1 AND format = ?2 AND fetched_at >= ?3 AND public_only >= ?4
        );
        defer q.deinit();
        try q.bindText(1, url);
        try q.bindText(2, @tagName(format));
        try q.bindInt(3, oldest);
        try q.bindInt(4, @intFromBool(reach == .public_only));
        if (!try q.next()) return null;

        const status = std.math.cast(u16, q.int(4)) orelse return error.SqliteCorrupt;
        const tier = try q.tier(5);
        const title = q.text(0);
        const markdown = q.text(1);
        const final_url = q.text(2);
        const metadata = q.text(7);
        const etag = q.text(3);
        const buffer = try std.mem.concat(gpa, u8, &.{ title, markdown, final_url, metadata, etag });
        var rest: []const u8 = buffer;
        return .{ .buffer = buffer, .data = .{
            .title = take(&rest, title.len),
            .markdown = take(&rest, markdown.len),
            .final_url = take(&rest, final_url.len),
            .metadata = take(&rest, metadata.len),
            .etag = if (c.sqlite3_column_type(q.stmt, 3) == c.NULL) null else rest,
            .status = status,
            .tier = tier,
            .fetched_at = q.int(6),
            .reach = if (q.int(8) == 0) .any else .public_only,
        } };
    }

    /// 新しいファイルを複数のプロセスが同時に開くと、WAL への切り替えは読み取りロックの昇格で衝突する。
    /// SQLite はこのとき busy_timeout を待たずに BUSY を返すので、ここで待ち直す。
    fn enableWal(store: CacheStore) Error!void {
        const wait_ms = 10;
        for (0..busy_timeout_ms / wait_ms) |_| {
            return store.exec("PRAGMA journal_mode=WAL;") catch |err| switch (err) {
                error.SqliteBusy => {
                    _ = c.sqlite3_sleep(wait_ms);
                    continue;
                },
                else => err,
            };
        }
        return error.SqliteBusy;
    }

    fn exec(store: CacheStore, sql: [*:0]const u8) Error!void {
        try check(c.sqlite3_exec(store.db, sql, null, null, null));
    }
};

/// SQLite が 0644 で作る前に、空のファイルを 0600 で作っておく。既にあれば何もしない。
/// 自分で open して close すると、同じプロセスの別の接続が持つ POSIX ロックが外れるので、fd を開かない mknod を使う。
fn createPrivate(path: [:0]const u8) void {
    switch (sys.os) {
        .linux => _ = std.os.linux.mknod(path.ptr, std.os.linux.S.IFREG | 0o600, 0),
        // 利用者のフォルダの権限を引き継ぐ。
        .windows => {},
        // 一般の利用者は mknod を使えない。新しく作れたときだけ閉じるので、ほかの接続のロックは外れない。
        else => {
            const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(c_uint, 0o600));
            if (fd >= 0) _ = std.c.close(fd);
        },
    }
}

/// 以前の版が広い権限で作ったファイルを直す。以後に作られる -wal と -shm は本体の権限を引き継ぐ。
fn restrictToOwner(path: [:0]const u8) Error!void {
    if (comptime sys.os == .windows) return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
        const file = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ path, suffix }, 0) catch return error.InsecurePermissions;
        switch (std.c.errno(std.c.chmod(file.ptr, 0o600))) {
            .SUCCESS => {},
            .NOENT => if (suffix.len == 0) return error.InsecurePermissions,
            else => return error.InsecurePermissions,
        }
    }
}

fn take(rest: *[]const u8, len: usize) []const u8 {
    defer rest.* = rest.*[len..];
    return rest.*[0..len];
}

fn check(rc: c_int) Error!void {
    // 上位ビットは拡張コードなので、基本コードだけで分ける。
    return switch (rc & 0xff) {
        c.OK, c.ROW, c.DONE => {},
        c.BUSY, c.LOCKED => error.SqliteBusy,
        c.CORRUPT, c.NOTADB => error.SqliteCorrupt,
        else => error.SqliteFailed,
    };
}

const Query = struct {
    stmt: *c.Stmt,

    fn init(db: *c.Db, sql: []const u8) Error!Query {
        var stmt: ?*c.Stmt = null;
        try check(c.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &stmt, null));
        return .{ .stmt = stmt orelse return error.SqliteFailed };
    }

    fn deinit(q: Query) void {
        _ = c.sqlite3_finalize(q.stmt);
    }

    fn bindText(q: Query, index: c_int, value: []const u8) Error!void {
        try check(c.sqlite3_bind_text64(q.stmt, index, value.ptr, value.len, null, c.UTF8));
    }

    fn bindInt(q: Query, index: c_int, value: i64) Error!void {
        try check(c.sqlite3_bind_int64(q.stmt, index, value));
    }

    fn next(q: Query) Error!bool {
        const rc = c.sqlite3_step(q.stmt);
        try check(rc);
        return rc == c.ROW;
    }

    fn run(q: Query) Error!void {
        _ = try q.next();
    }

    fn int(q: Query, column: c_int) i64 {
        return c.sqlite3_column_int64(q.stmt, column);
    }

    fn text(q: Query, column: c_int) []const u8 {
        const ptr = c.sqlite3_column_text(q.stmt, column) orelse return "";
        return ptr[0..@intCast(c.sqlite3_column_bytes(q.stmt, column))];
    }

    fn tier(q: Query, column: c_int) Error!types.Tier {
        return std.meta.stringToEnum(types.Tier, q.text(column)) orelse error.SqliteCorrupt;
    }
};

const testing = std.testing;
const test_url = "https://example.com/a";
const test_page: PageData = .{
    .title = "題名",
    .markdown = "# 本文\n\x00末尾",
    .final_url = "https://example.com/b",
    .status = 200,
    .tier = .browser,
    .fetched_at = 1_000_000,
    .metadata = "{\"author\":\"著者\"}",
    .etag = "\"v1\"",
};

fn expectCached(store: CacheStore, max_age: types.MaxAgePolicy, now: i64) !void {
    var found = try store.lookup(testing.allocator, test_url, .md, max_age, .any, now);
    switch (found) {
        .cached => |*page| {
            defer page.deinit(testing.allocator);
            try testing.expectEqualDeep(test_page, page.data);
        },
        else => return error.TestExpectedCached,
    }
}

fn expectLookup(store: CacheStore, expected: std.meta.Tag(Lookup), max_age: types.MaxAgePolicy, now: i64) !void {
    var found = try store.lookup(testing.allocator, test_url, .md, max_age, .any, now);
    defer if (found == .cached) found.cached.deinit(testing.allocator);
    try testing.expectEqual(expected, std.meta.activeTag(found));
}

test "キャッシュが無いときの 4 通り" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try expectLookup(store, .miss, .any_age, 0);
    try expectLookup(store, .miss, .{ .max_hours = 1 }, 0);
    try expectLookup(store, .miss, .refetch, 0);
    try expectLookup(store, .cache_only_miss, .cache_only, 0);
}

test "キャッシュがあるときの 4 通りと期限の境目" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.put(test_url, .md, test_page);
    const at = test_page.fetched_at;
    const years_later = at + 10 * 365 * 24 * 3600;

    try expectCached(store, .any_age, years_later);
    try expectCached(store, .cache_only, years_later);
    try expectCached(store, .{ .max_hours = 2 }, at + 2 * 3600);
    try expectCached(store, .{ .max_hours = std.math.maxInt(u32) }, years_later);
    try expectLookup(store, .miss, .{ .max_hours = 2 }, at + 2 * 3600 + 1);
    try expectLookup(store, .miss, .refetch, at);
}

test "期限切れのページを getStale で取り出せる" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try testing.expectEqual(null, try store.getStale(testing.allocator, test_url, .md, .any));
    try store.put(test_url, .md, test_page);
    try expectLookup(store, .miss, .{ .max_hours = 1 }, test_page.fetched_at + 7200);
    var stale = (try store.getStale(testing.allocator, test_url, .md, .any)).?;
    defer stale.deinit(testing.allocator);
    try testing.expectEqualDeep(test_page, stale.data);
}

test "形式ごとに分けて保存し、同じキーは上書きする" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.put(test_url, .md, test_page);
    try testing.expectEqual(null, try store.getStale(testing.allocator, test_url, .json, .any));

    var newer = test_page;
    newer.markdown = "";
    newer.etag = null;
    newer.fetched_at += 60;
    try store.put(test_url, .md, newer);
    var found = (try store.getStale(testing.allocator, test_url, .md, .any)).?;
    defer found.deinit(testing.allocator);
    try testing.expectEqualDeep(newer, found.data);
}

test "public_only では、公開アドレスだと確かめて取ったページだけを返す" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    var page = test_page;
    for ([_]Reach{ .any, .public_only, .any }) |reach| {
        page.reach = reach;
        try store.put(test_url, .md, page);
        // 指定のない取得は、どちらのページも使える。
        var open = (try store.getStale(testing.allocator, test_url, .md, .any)).?;
        defer open.deinit(testing.allocator);
        try testing.expectEqualDeep(page, open.data);

        var stale = try store.getStale(testing.allocator, test_url, .md, .public_only);
        defer if (stale) |*found| found.deinit(testing.allocator);
        try testing.expectEqual(reach == .public_only, stale != null);
        for ([_]types.MaxAgePolicy{ .any_age, .cache_only, .{ .max_hours = 1 } }) |max_age| {
            var found = try store.lookup(testing.allocator, test_url, .md, max_age, .public_only, page.fetched_at);
            defer if (found == .cached) found.cached.deinit(testing.allocator);
            try testing.expectEqual(reach == .public_only, found == .cached);
        }
    }
}

test "成功した段を次回の最初の段として返す" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try testing.expectEqual(null, try store.preferredTier("www.nytimes.com", 0));
    try store.recordSuccess("www.nytimes.com", .headed, 0);
    try testing.expectEqual(.headed, try store.preferredTier("WWW.NYTimes.com", 1));
    try testing.expectEqual(null, try store.preferredTier("example.com", 1));
    try store.recordSuccess("www.nytimes.com", .browser, 2);
    try testing.expectEqual(.browser, try store.preferredTier("www.nytimes.com", 3));
}

test "学習した段が続けて失敗すると忘れ、成功すると数え直す" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.recordSuccess("a.test", .browser, 0);
    for (0..max_consecutive_failures) |_| try store.recordFailure("a.test", .http);
    for (1..max_consecutive_failures) |_| try store.recordFailure("a.test", .browser);
    try testing.expectEqual(.browser, try store.preferredTier("a.test", 1));
    try store.recordFailure("a.test", .browser);
    try testing.expectEqual(null, try store.preferredTier("a.test", 1));
    try store.recordSuccess("a.test", .browser, 2);
    try testing.expectEqual(.browser, try store.preferredTier("a.test", 3));
}

test "成功が続いても期間が過ぎれば軽い段から試し直す" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.recordSuccess("a.test", .browser, 0);
    try store.recordSuccess("a.test", .browser, host_tier_ttl_secs - 1);
    try testing.expectEqual(.browser, try store.preferredTier("a.test", host_tier_ttl_secs - 1));
    try testing.expectEqual(null, try store.preferredTier("a.test", host_tier_ttl_secs));
    try store.recordSuccess("a.test", .browser, host_tier_ttl_secs);
    try testing.expectEqual(.browser, try store.preferredTier("a.test", host_tier_ttl_secs + 1));
}

fn pragma(store: CacheStore, sql: []const u8, buf: []u8) ![]const u8 {
    const q = try Query.init(store.db, sql);
    defer q.deinit();
    try testing.expect(try q.next());
    return std.fmt.bufPrint(buf, "{s}", .{q.text(0)});
}

fn testDirPath(tmp: *const testing.TmpDir, buf: []u8) ![]const u8 {
    return buf[0..try tmp.dir.realPath(testing.io, buf)];
}

test "接続の設定が効いている" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    var nested_buf: [4096]u8 = undefined;
    const dir = try std.fmt.bufPrint(&nested_buf, "{s}/新規/cache", .{try testDirPath(&tmp, &path_buf)});
    var store = try CacheStore.openDir(testing.allocator, testing.io, dir);
    defer store.close();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("wal", try pragma(store, "PRAGMA journal_mode", &buf));
    try testing.expectEqualStrings("1", try pragma(store, "PRAGMA synchronous", &buf));
    try testing.expectEqualStrings("5000", try pragma(store, "PRAGMA busy_timeout", &buf));
}

test "閉じて開き直しても内容が残る" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const dir = try testDirPath(&tmp, &path_buf);
    {
        var store = try CacheStore.openDir(testing.allocator, testing.io, dir);
        defer store.close();
        try store.put(test_url, .md, test_page);
    }
    var store = try CacheStore.openDir(testing.allocator, testing.io, dir);
    defer store.close();
    try expectCached(store, .any_age, 0);
}

test "SQLite でないファイルは壊れていると返す" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = db_file_name, .data = &@as([2048]u8, @splat('x')) });
    var path_buf: [4096]u8 = undefined;
    const dir = try testDirPath(&tmp, &path_buf);
    try testing.expectError(error.SqliteCorrupt, CacheStore.openDir(testing.allocator, testing.io, dir));
}

const test_cookie = "cf_clearance=dummy-value";
const test_ua = "Mozilla/5.0 Chrome/158.0.0.0";

fn expectClearance(store: CacheStore, host: []const u8, now: i64, expires_at: ?i64) !void {
    var entry = (try store.getClearance(testing.allocator, host, now)) orelse
        return testing.expectEqual(expires_at, null);
    defer entry.deinit(testing.allocator);
    try testing.expectEqualStrings(test_cookie, entry.cookie_header);
    try testing.expectEqualStrings(test_ua, entry.user_agent);
    try testing.expectEqual(expires_at, entry.expires_at);
}

test "通過した Cookie は 30 分を上限に期限まで返す" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try expectClearance(store, "a.test", 1000, null);

    try store.putClearance("a.test", test_cookie, test_ua, 1000, 86_400);
    try expectClearance(store, "A.Test", 1000, 2800);
    try expectClearance(store, "a.test", 2799, 2800);
    try expectClearance(store, "a.test", 2800, null);
    try expectClearance(store, "sub.a.test", 1000, null);
    // 時計が戻っても、上限より長くは使わない。
    try expectClearance(store, "a.test", 999, null);

    try store.putClearance("a.test", test_cookie, test_ua, 1000, 60);
    try expectClearance(store, "a.test", 1059, 1060);
    try expectClearance(store, "a.test", 1060, null);
    try store.putClearance("a.test", test_cookie, test_ua, 1000, -5);
    try expectClearance(store, "a.test", 1000, null);
}

test "429 では Cookie を残し、60 秒だけ再送を止める" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.recordClearanceRateLimit("a.test", 0);
    try store.putClearance("a.test", test_cookie, test_ua, 0, 1800);
    // 何度受けても拒否には数えない。
    for (0..max_consecutive_refusals + 1) |_| try store.recordClearanceRateLimit("a.test", 100);
    try expectClearance(store, "a.test", 159, null);
    try expectClearance(store, "a.test", 160, 1800);
}

test "429 は拒否の回数も拒否による休止も変えない" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.putClearance("a.test", test_cookie, test_ua, 0, 1800);
    // 拒否の間に 429 の休止が挟まって明けても、3 回目の拒否で長い休止に入る。
    var now: i64 = 0;
    for (0..max_consecutive_refusals) |_| {
        try store.recordClearanceRateLimit("a.test", now);
        now += clearance_rate_limit_secs;
        try store.recordClearanceRefusal("a.test", now);
    }
    try store.recordClearanceRateLimit("a.test", now + 1);
    try store.putClearance("a.test", test_cookie, test_ua, now + 3000, 1800);
    try expectClearance(store, "a.test", now + clearance_rest_secs - 1, null);
    try expectClearance(store, "a.test", now + clearance_rest_secs, now + 4800);
}

test "拒否された Cookie はすぐ消え、3 回続くと 1 時間休む" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.putClearance("a.test", test_cookie, test_ua, 0, 1800);
    try store.recordClearanceRefusal("a.test", 10);
    try expectClearance(store, "a.test", 10, null);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("0", try pragma(store, "SELECT count(*) FROM host_clearance WHERE cookie_header || user_agent <> ''", &buf));

    // 拒否のたびに新しい Cookie を取り直しても、回数は続きから数える。
    for (1..max_consecutive_refusals) |_| {
        try store.putClearance("a.test", test_cookie, test_ua, 10, 1800);
        try expectClearance(store, "a.test", 10, 1810);
        try store.recordClearanceRefusal("a.test", 10);
    }
    // 休止中に新しい Cookie を保存しても、休止が明けるまで返さない。
    try store.putClearance("a.test", test_cookie, test_ua, 3000, 1800);
    try expectClearance(store, "a.test", 3609, null);
    try expectClearance(store, "a.test", 3610, 4800);

    // 休止が明けた後の 1 回の拒否では、次の休止に入らない。
    try store.recordClearanceRefusal("a.test", 3610);
    try store.putClearance("a.test", test_cookie, test_ua, 3611, 1800);
    try expectClearance(store, "a.test", 3611, 5411);
}

test "成功すると拒否の回数を数え直す" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.putClearance("a.test", test_cookie, test_ua, 0, 1800);
    for (1..max_consecutive_refusals) |_| try store.recordClearanceRefusal("a.test", 1);
    try store.recordClearanceSuccess("a.test");
    for (1..max_consecutive_refusals) |_| try store.recordClearanceRefusal("a.test", 2);
    try store.putClearance("a.test", test_cookie, test_ua, 3, 1800);
    try expectClearance(store, "a.test", 3, 1803);
}

test "期限の切れた Cookie は、次に保存するときにファイルから消える" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.putClearance("a.test", test_cookie, test_ua, 0, 1800);
    try store.putClearance("b.test", test_cookie, test_ua, 1800, 1800);
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("b.test", try pragma(store, "SELECT group_concat(host) FROM host_clearance", &buf));
}

test "ブラウザ段が認めた短い本文は、同じページの同じ文字だけを 1 日だけ認める" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try testing.expect(!try store.isShortText(test_url, "short", 0));
    try store.saveShortText(test_url, "short", 0);
    try testing.expect(try store.isShortText(test_url, "short", short_text_ttl_secs - 1));
    try testing.expect(!try store.isShortText(test_url, "short", short_text_ttl_secs));
    try testing.expect(!try store.isShortText(test_url, "shorter", 1));
    try testing.expect(!try store.isShortText("https://example.com/other", "short", 1));
    try store.saveShortText(test_url, "new", 1);
    try testing.expect(!try store.isShortText(test_url, "short", 2));
}

fn expectDistilled(store: CacheStore, page_key: []const u8, now: i64, expected: ?DistilledApi) !void {
    var found = try store.loadDistilledApi(testing.allocator, page_key, now) orelse return testing.expectEqual(null, expected);
    defer found.deinit(testing.allocator);
    try testing.expectEqualDeep(expected, found);
}

test "本文を返す API をページごとに 7 日だけ覚え、無効にできる" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    var first = "https://api.example.com/items?page=1".*;
    var second = "https://api.example.com/v2/items".*;
    try expectDistilled(store, test_url, 0, null);

    try store.saveDistilledApi(test_url, &first, 1200, 100);
    try expectDistilled(store, test_url, 100 + distilled_api_ttl_secs - 1, .{ .api_url = &first, .min_chars = 1200 });
    try expectDistilled(store, test_url, 100 + distilled_api_ttl_secs, null);
    try expectDistilled(store, "https://example.com/other", 100, null);

    // 覚え直すと、内容も期限も新しくなる。
    try store.saveDistilledApi(test_url, &second, 800, 200);
    try expectDistilled(store, test_url, 100 + distilled_api_ttl_secs, .{ .api_url = &second, .min_chars = 800 });

    try store.deleteDistilledApi(test_url);
    try store.deleteDistilledApi(test_url);
    try expectDistilled(store, test_url, 200, null);
}

test "期限の切れた API は、次に覚えるときにファイルから消える" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    try store.saveDistilledApi("https://a.test/", "https://a.test/api", 500, 0);
    try store.saveDistilledApi("https://b.test/", "https://b.test/api", 500, distilled_api_ttl_secs);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("https://b.test/", try pragma(store, "SELECT group_concat(page_key) FROM distilled_apis", &buf));
}

test "API の表がない以前のファイルを開くと、ページを残したまま表を足す" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const dir = try testDirPath(&tmp, &path_buf);
    {
        var store = try CacheStore.openDir(testing.allocator, testing.io, dir);
        defer store.close();
        try store.put(test_url, .md, test_page);
        try store.exec("DROP TABLE distilled_apis;");
    }
    var store = try CacheStore.openDir(testing.allocator, testing.io, dir);
    defer store.close();
    try expectCached(store, .any_age, 0);
    var api_url = "https://example.com/api".*;
    try store.saveDistilledApi(test_url, &api_url, 500, 0);
    try expectDistilled(store, test_url, 1, .{ .api_url = &api_url, .min_chars = 500 });
}

test "DB と WAL のファイルは所有者だけが読める" {
    if (comptime sys.os == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const dir = try testDirPath(&tmp, &path_buf);
    const files = [_][]const u8{ db_file_name, db_file_name ++ "-wal", db_file_name ++ "-shm" };
    // 1 回目は新しく作り、2 回目は以前の版が 0644 で作ったファイルを開く。
    for (0..2) |_| {
        var store = try CacheStore.openDir(testing.allocator, testing.io, dir);
        defer store.close();
        try store.putClearance("a.test", test_cookie, test_ua, 0, 1800);
        for (files) |name| {
            const stat = try tmp.dir.statFile(testing.io, name, .{});
            try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
        }
        try tmp.dir.setFilePermissions(testing.io, db_file_name, .fromMode(0o644), .{});
    }
}

fn writeFromNewConnection(dir: []const u8, id: usize, failed: *std.atomic.Value(bool)) void {
    writeRows(dir, id) catch failed.store(true, .release);
}

fn writeRows(dir: []const u8, id: usize) !void {
    var store = try CacheStore.openDir(std.heap.page_allocator, testing.io, dir);
    defer store.close();
    for (0..20) |i| {
        var buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&buf, "https://example.com/{d}/{d}", .{ id, i });
        try store.put(url, .md, test_page);
        try store.recordSuccess("example.com", .http, 0);
        try store.saveDistilledApi(url, "https://example.com/api", 500, 0);
    }
}

test "別々の接続が新しいファイルへ同時に書いても失わない" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const dir = try testDirPath(&tmp, &path_buf);
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, id| t.* = try std.Thread.spawn(.{}, writeFromNewConnection, .{ dir, id, &failed });
    for (threads) |t| t.join();
    try testing.expect(!failed.load(.acquire));

    var store = try CacheStore.openDir(testing.allocator, testing.io, dir);
    defer store.close();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("160", try pragma(store, "SELECT count(*) FROM pages", &buf));
    try testing.expectEqualStrings("160", try pragma(store, "SELECT count(*) FROM distilled_apis", &buf));
}

test "同じホストへの要求は順に間隔を空け、ほかのホストは待たせない" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    const t: i64 = 1_800_000_000_000;
    // 4 並列が同時に来ても、1 件ずつずれる。
    for (0..4) |i| try testing.expectEqual(i * 1_000, try store.reserveHost("a.test", t, host_interval_ms, 30_000));
    try testing.expectEqual(0, try store.reserveHost("b.test", t, host_interval_ms, 0));
    try testing.expectEqual(3_500, try store.reserveHost("A.Test", t + 500, host_interval_ms, 30_000));
    // 空いてから来れば待たない。
    try testing.expectEqual(0, try store.reserveHost("a.test", t + 60_000, host_interval_ms, 0));
    // 間に合わないなら順番を取らず、後の要求を遅らせない。
    for (0..3) |_| try testing.expectEqual(null, try store.reserveHost("a.test", t + 60_000, host_interval_ms, 999));
    try testing.expectEqual(1_000, try store.reserveHost("a.test", t + 60_000, host_interval_ms, 1_000));
    // 間隔が 0 なら、後の要求を待たせない。
    for (0..2) |_| try testing.expectEqual(0, try store.reserveHost("c.test", t, 0, 0));
}

test "429 の後は決めた時間だけホストを休ませ、短い休みで上書きしない" {
    var store = try CacheStore.open(":memory:");
    defer store.close();
    const t: i64 = 1_800_000_000_000;
    try store.restHost("a.test", t, 8_000);
    try store.restHost("a.test", t, 2_000);
    try testing.expectEqual(null, try store.reserveHost("a.test", t, 0, 7_999));
    try testing.expectEqual(8_000, try store.reserveHost("a.test", t, host_interval_ms, 8_000));
    try testing.expectEqual(9_000, try store.reserveHost("a.test", t, host_interval_ms, 30_000));
    try testing.expectEqual(0, try store.reserveHost("a.test", t + 10_000, host_interval_ms, 0));

    // 長すぎる `Retry-After` は切り詰める。
    try store.restHost("b.test", t, std.math.maxInt(u64));
    try testing.expectEqual(max_host_cooldown_ms, try store.reserveHost("b.test", t, 0, std.math.maxInt(u64)));
    // 時計が 1 日戻っても、1 日待たせない。
    try testing.expectEqual(0, try store.reserveHost("b.test", t - 24 * 3600 * 1_000, 0, 0));
}

fn reserveFromNewConnection(dir: []const u8, waits: []u64, failed: *std.atomic.Value(bool)) void {
    reserveAll(dir, waits) catch failed.store(true, .release);
}

fn reserveAll(dir: []const u8, waits: []u64) !void {
    var store = try CacheStore.openDir(std.heap.page_allocator, testing.io, dir);
    defer store.close();
    for (waits) |*wait| wait.* = (try store.reserveHost("a.test", 0, host_interval_ms, std.math.maxInt(u64))).?;
}

test "別々の接続が同時に順番を取っても重ならない" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [4096]u8 = undefined;
    const dir = try testDirPath(&tmp, &path_buf);
    var failed: std.atomic.Value(bool) = .init(false);
    var waits: [4][10]u64 = undefined;
    var threads: [4]std.Thread = undefined;
    for (&threads, &waits) |*t, *mine| t.* = try std.Thread.spawn(.{}, reserveFromNewConnection, .{ dir, mine, &failed });
    for (threads) |t| t.join();
    try testing.expect(!failed.load(.acquire));

    const all: *[40]u64 = @ptrCast(&waits);
    std.mem.sort(u64, all, {}, std.sort.asc(u64));
    for (all, 0..) |wait, i| try testing.expectEqual(i * 1_000, wait);
}
