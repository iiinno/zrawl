//! Data shared by every module. No I/O and no allocation: all slices
//! are borrowed, and the producer of a value documents who owns the bytes.

const std = @import("std");

/// Ways to fetch a page, ordered from cheapest to most expensive.
pub const Tier = enum {
    http,
    /// Tier 1.5: runs the scripts of the page that `http` got, without a browser (`js_dom.zig`).
    js,
    browser,
    headed,

    pub fn atLeast(self: Tier, other: Tier) bool {
        return @backingInt(self) >= @backingInt(other);
    }
};

pub const OutputFormat = enum {
    md,
    json,
    text,
    /// The page as it arrived. Never stored in the cache.
    html,
};

pub const CacheSource = enum {
    live,
    cached,
    stale_cache,
    /// The page did not come; this is a copy that a web archive kept.
    archive,
    /// The publisher did not hand out the paper; this is the full text from a place that anyone may read.
    open_copy,

    /// The text does not come from the requested address.
    pub fn isElsewhere(source: CacheSource) bool {
        return source == .archive or source == .open_copy;
    }
};

pub const WafVendor = enum {
    none,
    cloudflare,
    datadome,
    akamai,
    perimeterx,
    aws_waf,
    incapsula,
    vercel,
    anubis,
    google,
};

pub const FailKind = enum {
    none,
    blocked,
    /// The site sent the reader to its login form instead of the page.
    needs_login,
    thin,
    empty,
    timeout,
    /// No HTTP response arrived.
    network_error,
    /// The server answered with a status that says it has no page to give (404, 500).
    http_error,
    invalid_url,
    /// The body is not text (PDF, image, archive).
    unsupported_type,
};

pub const HttpResponse = struct {
    status: u16,
    final_url: []const u8,
    content_type: []const u8,
    /// Raw `Name: value` lines. May hold one block per redirect hop, each
    /// starting with an `HTTP/` status line; the last block is the final one.
    headers_raw: []const u8,
    body: []const u8,
    elapsed_ms: u64,
};

pub const ExtractResult = struct {
    title: []const u8,
    markdown: []const u8,
    text_len: usize,
    heading_count: usize,
    /// Words of the pictures left out because a link next to them says the same.
    repeated_words: usize = 0,
    used_rsc: bool,
    /// The JSON-LD of the page says that it is not free to read.
    paywalled: bool = false,
    /// `.none` when the content is usable.
    defect: FailKind,
};

/// The browser that the `http` tier passes itself off as: TLS, HTTP/2 and default headers. Sites judge
/// them differently, so one that refuses the first often answers the next. Tried in this order.
pub const Identity = enum { chrome, firefox, safari_ios };

pub const Attempt = struct {
    tier: Tier,
    /// Null for a tier that is a browser itself.
    identity: ?Identity = null,
    /// 0 when no response arrived.
    status: u16,
    elapsed_ms: u64,
    defect: FailKind,
    waf_vendor: WafVendor,
};

/// Meaning of `--max-age-hours`.
pub const MaxAgePolicy = union(enum) {
    /// Option omitted: use a cached copy of any age.
    any_age,
    /// Positive: use a cached copy up to this many hours old.
    max_hours: u32,
    /// 0: always fetch again.
    refetch,
    /// -1: never touch the network.
    cache_only,

    pub fn fromHours(hours: ?i64) error{InvalidMaxAge}!MaxAgePolicy {
        const h = hours orelse return .any_age;
        if (h == 0) return .refetch;
        if (h == -1) return .cache_only;
        const max = std.math.cast(u32, h) orelse return error.InvalidMaxAge;
        return .{ .max_hours = max };
    }

    /// Whether a cached copy of this age may be returned without fetching.
    pub fn accepts(self: MaxAgePolicy, age_seconds: u64) bool {
        return switch (self) {
            .any_age, .cache_only => true,
            .max_hours => |h| age_seconds <= @as(u64, h) * std.time.s_per_hour,
            .refetch => false,
        };
    }

    pub fn allowsNetwork(self: MaxAgePolicy) bool {
        return self != .cache_only;
    }
};

test "max-age-hours keeps its four meanings" {
    const t = std.testing;
    try t.expect((try MaxAgePolicy.fromHours(null)).accepts(std.math.maxInt(u64)));
    try t.expect(!(try MaxAgePolicy.fromHours(0)).accepts(0));
    const day = try MaxAgePolicy.fromHours(24);
    try t.expect(day.accepts(86_400));
    try t.expect(!day.accepts(86_401));
    const offline = try MaxAgePolicy.fromHours(-1);
    try t.expect(offline.accepts(std.math.maxInt(u64)));
    try t.expect(!offline.allowsNetwork());
    try t.expect(day.allowsNetwork());
}

test "max-age-hours rejects values without a meaning" {
    try std.testing.expectError(error.InvalidMaxAge, MaxAgePolicy.fromHours(-2));
    try std.testing.expectError(error.InvalidMaxAge, MaxAgePolicy.fromHours(std.math.maxInt(i64)));
}

test "tiers are ordered by cost" {
    try std.testing.expect(Tier.headed.atLeast(.browser));
    try std.testing.expect(!Tier.js.atLeast(.browser));
    try std.testing.expect(!Tier.http.atLeast(.js));
}
