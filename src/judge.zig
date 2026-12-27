//! Chooses what to do after one fetch attempt. Pure (sans-IO): the caller runs
//! the returned action, appends `Decision.attempt` to its list and asks again.
//! Every tier runs once, and up to `max_rate_limit_retries` times more after a 429, so the loop ends.

const std = @import("std");
const scan = @import("scan.zig");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;
const waf = @import("waf.zig");

const Tier = types.Tier;
const FailKind = types.FailKind;
const WafVendor = types.WafVendor;
const Attempt = types.Attempt;

pub const Outcome = union(enum) {
    page: struct {
        response: types.HttpResponse,
        extract: types.ExtractResult,
        /// The browser holds a cookie that is issued for passing a check.
        cleared: bool = false,
        /// The `js` tier drew most of the text, and nothing went wrong. What the page says about
        /// disabled scripts is then out of date.
        scripts_drew: bool = false,
        /// The `js` tier ran every script to the end: no exception that could have cost text
        /// (`JsResult.has_fatal_exception`), no failed or skipped request, no WAF check and no
        /// navigation. A short text is then all the page has. Must stay false when the caller set
        /// `defect` itself, as for a page that lost content.
        js_clean_idle: bool = false,
        /// A browser drew exactly this short text not long ago, so its scripts add nothing. Same
        /// condition as for `js_clean_idle`.
        drawn_before: bool = false,
    },
    /// No usable response arrived. `kind` must not be `.none`, except in the `js` tier, where it
    /// means that the scripts changed nothing about the page that `http` got.
    failed: struct { kind: FailKind, elapsed_ms: u64 },
};

pub const Input = struct {
    /// Tier that produced `outcome`.
    tier: Tier,
    /// The page the caller asked for. Empty when unknown; a login form is then not told from a page.
    requested_url: []const u8 = "",
    outcome: Outcome,
    /// Attempts before this one.
    attempts: []const Attempt = &.{},
    /// Lowest tier known to work for this host, from earlier runs.
    learned: ?Tier = null,
    remaining_ms: u64,
    /// The page came over HTTP with scripts that the `js` tier may run.
    scripts_runnable: bool = false,
    /// The `http` tier can ask again as another browser.
    identity_left: bool = false,
    /// False when no display can be used.
    headed_available: bool = true,
};

pub const Failure = struct { kind: FailKind, vendor: WafVendor = .none };

pub const Action = union(enum) {
    accept,
    /// Ask over HTTP again as another browser. It costs a round trip, a real browser costs seconds.
    change_identity,
    escalate_js,
    escalate_browser,
    escalate_headed,
    fail: Failure,
};

/// The site asked for fewer requests. No stronger tier helps against that.
pub const RateLimit = struct {
    /// How long the host wants to be left alone.
    wait_ms: u64,
    /// The same tier may run again after `withJitter(wait_ms, …)`: tries and time are left.
    retry: bool,
};

pub const Decision = struct {
    action: Action,
    attempt: Attempt,
    /// Set for a 429 that is not a check. `action` is then `.fail`, which is right for a caller that
    /// does not wait.
    rate_limit: ?RateLimit = null,
    /// Whether the page may be stored for later runs. False unless `action` is
    /// `.accept`, and also for a page accepted only because of what happened
    /// earlier in this run: a stored copy would hide that nobody checked it.
    cacheable: bool,
};

/// Time a tier needs to have a chance; with less left, starting it is a waste.
pub const min_js_ms = 1_000;
pub const min_browser_ms = 1_500;
pub const min_headed_ms = 3_000;
const min_http_ms = 1_000;

pub const max_rate_limit_retries = 2;

/// Tier to begin with for a host.
pub fn startTier(learned: ?Tier, headed_available: bool) Tier {
    return switch (learned orelse .http) {
        // The scripts come with the page that `http` gets.
        .http, .js => .http,
        .browser => .browser,
        .headed => if (headed_available) .headed else .browser,
    };
}

pub fn decide(in: Input) Decision {
    const found = assess(in);
    const attempt: Attempt = .{
        .tier = in.tier,
        .status = switch (in.outcome) {
            .page => |p| p.response.status,
            .failed => 0,
        },
        .elapsed_ms = switch (in.outcome) {
            .page => |p| p.response.elapsed_ms,
            .failed => |f| f.elapsed_ms,
        },
        .defect = found.kind,
        .waf_vendor = found.vendor,
    };
    const action: Action = if (found.kind == .none)
        .accept
    else if (found.rate_limited)
        .{ .fail = .{ .kind = found.kind, .vendor = found.vendor } }
    else switch (nextTier(in, found) orelse .http) {
        .http => if (mayChangeIdentity(in, found)) .change_identity else .{ .fail = .{ .kind = found.kind, .vendor = found.vendor } },
        .js => .escalate_js,
        .browser, .headed => |tier| if (mayChangeIdentity(in, found)) .change_identity else if (tier == .browser) .escalate_browser else .escalate_headed,
    };
    return .{
        .action = action,
        .attempt = attempt,
        .rate_limit = if (found.rate_limited) rateLimit(in, attempt) else null,
        .cacheable = found.kind == .none and found.cacheable,
    };
}

fn rateLimit(in: Input, attempt: Attempt) RateLimit {
    var before: u6 = 0;
    for (in.attempts) |a| if (a.tier == in.tier and a.status == 429) {
        before = @min(before + 1, max_rate_limit_retries);
    };
    const own_backoff = @as(u64, 1_000) << 2 * before;
    const wait_ms = @max(retryAfterMs(in.outcome.page.response.headers_raw) orelse own_backoff, 1_000);
    const tier_needs: u64 = if (attempt.tier.atLeast(.browser)) min_browser_ms else min_http_ms;
    return .{
        .wait_ms = wait_ms,
        .retry = before < max_rate_limit_retries and in.remaining_ms >= wait_ms +| wait_ms / 4 +| tier_needs,
    };
}

/// `wait_ms` and up to a quarter more, so that requests refused together do not come back together.
pub fn withJitter(wait_ms: u64, random: u64) u64 {
    return wait_ms +| random % (wait_ms / 4 + 1);
}

/// The `Retry-After` of the final response. A date is compared with the server's own `Date`, so a
/// local clock that is wrong does no harm. Null when absent or unreadable.
pub fn retryAfterMs(headers_raw: []const u8) ?u64 {
    const headers: waf.Headers = .last(headers_raw);
    const value = headers.get("retry-after") orelse return null;
    if (std.fmt.parseInt(u32, value, 10)) |seconds| return @as(u64, seconds) * 1_000 else |_| {}
    const until = httpDateSeconds(value) orelse return null;
    const now = httpDateSeconds(headers.get("date") orelse return null) orelse return null;
    return (until -| now) * 1_000;
}

/// Seconds since 1970 of `Sun, 06 Nov 1994 08:49:37 GMT`, the only form that servers may send.
fn httpDateSeconds(text: []const u8) ?u64 {
    if (text.len != 29 or !std.mem.eql(u8, text[25..], " GMT")) return null;
    const number = struct {
        fn at(bytes: []const u8) ?u64 {
            return std.fmt.parseInt(u16, bytes, 10) catch null;
        }
    }.at;
    const day = number(text[5..7]) orelse return null;
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const month_at = scan.find(months, text[8..11]) orelse return null;
    if (month_at % 3 != 0) return null;
    const year = number(text[12..16]) orelse return null;
    const hour = number(text[17..19]) orelse return null;
    const minute = number(text[20..22]) orelse return null;
    const second = number(text[23..25]) orelse return null;
    if (year < 1970 or day == 0 or day > 31 or hour > 23 or minute > 59 or second > 60) return null;
    // Counting years from March puts the leap day last.
    const month = month_at / 3 + 1;
    const y = if (month <= 2) year - 1 else year;
    const day_of_year = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    const days = 365 * y + y / 4 - y / 100 + y / 400 + day_of_year - 719_468;
    return ((days * 24 + hour) * 60 + minute) * 60 + second;
}

const Finding = struct {
    kind: FailKind,
    vendor: WafVendor = .none,
    /// Whether a stronger tier could give a different result.
    retry: bool = true,
    cacheable: bool = true,
    /// A check that the page's own scripts might pass.
    automatic_check: bool = false,
    rate_limited: bool = false,
};

fn assess(in: Input) Finding {
    const page = switch (in.outcome) {
        .failed => |f| {
            // Scripts that draw nothing do not lift a refusal, so what `http` found still stands.
            if (in.tier == .js and in.attempts.len > 0) {
                const shell = in.attempts[in.attempts.len - 1];
                const drew_nothing = switch (f.kind) {
                    .none, .thin, .empty, .timeout => true,
                    else => false,
                };
                if (f.kind == .none or (drew_nothing and shell.defect == .blocked))
                    return .{ .kind = shell.defect, .vendor = shell.waf_vendor };
            }
            std.debug.assert(f.kind != .none);
            // A browser cannot read a PDF at all. That says less than the refusal which led to the browser.
            if (f.kind == .unsupported_type) for (in.attempts) |a| if (a.tier == .http and a.defect == .blocked)
                return .{ .kind = .blocked, .vendor = a.waf_vendor, .retry = false };
            return .{
                .kind = f.kind,
                .retry = switch (f.kind) {
                    // The answer is final; only the site can change it.
                    .invalid_url, .http_error, .unsupported_type => false,
                    else => true,
                },
            };
        },
        .page => |p| p,
    };

    const verdict = waf.detect(page.response);
    if (page.response.status == 429 and (verdict.vendor_only or !verdict.blocked()))
        return .{ .kind = .blocked, .vendor = verdict.vendor, .rate_limited = true };
    if (verdict.blocked()) return .{
        .kind = .blocked,
        .vendor = verdict.vendor,
        .retry = switch (verdict.challenge) {
            .automatic => true,
            // A real browser is often not asked at all, one with a window less often still. Once
            // that was asked too, nobody is there to answer.
            .interactive => in.tier != .headed,
            .unsolvable => false,
        },
        .automatic_check = verdict.challenge == .automatic and !verdict.vendor_only and switch (verdict.vendor) {
            // These study the browser itself. The `js` tier never passed one of 110 sites on 2026-12-27, and
            // Akamai then also refused the identities that it had answered before.
            .cloudflare, .datadome, .akamai, .aws_waf, .perimeterx, .google => false,
            .none, .incapsula, .vercel, .anubis => true,
        },
    };
    switch (page.response.status) {
        401 => return .{ .kind = .needs_login, .retry = false },
        407, 451 => return .{ .kind = .blocked, .retry = false },
        // Some sites refuse robots with a 503 that names no vendor.
        503 => return .{ .kind = .http_error },
        // Cloudflare uses it for a server that is down, and says so. Another shield sends nothing but the script
        // that sets its cookie.
        521 => return if (page.extract.text_len == 0) .{ .kind = .blocked, .automatic_check = true } else .{ .kind = .http_error, .retry = false },
        404, 410, 500...502, 504...520, 522...599 => return .{ .kind = .http_error, .retry = false },
        400, 402, 403, 405, 406, 408, 409, 411...428, 430...450, 452...499, 999 => return .{ .kind = .blocked },
        else => {},
    }
    // No stronger tier has an account, or may agree in the reader's place.
    if (gateOf(in.requested_url, page.response)) |gate| return .{
        .kind = switch (gate) {
            .login => .needs_login,
            .consent => .blocked,
        },
        .retry = false,
    };

    // Decided by a browser in an earlier run. The status and the vendor checks above still count.
    if (page.drawn_before and page.response.status == 200 and page.extract.defect == .thin)
        return .{ .kind = .none, .cacheable = false };

    if (page.extract.defect == .none or page.extract.defect == .thin) {
        if (isCode(page.extract.markdown, page.response)) return .{ .kind = .thin };
        // The text is in the page already, so without scripts a browser would find no more.
        if (lostMost(page.extract, page.response))
            return .{ .kind = .thin, .retry = std.ascii.findIgnoreCase(page.response.body, "<script") != null };
    }

    // Over HTTP a short text may be a shell whose scripts have not run. A browser
    // has run them, so what it shows is all there is. It must still look like a
    // page, or have been refused before and let through now: the cookie alone
    // proves little, as some sites give it to everyone.
    if (in.tier.atLeast(.browser) and page.response.status == 200 and page.extract.defect == .thin and
        !isNotice(page.extract, false) and (looksWritten(page.extract) or (page.cleared and wasBlocked(in.attempts))))
        return .{ .kind = .none, .cacheable = false };

    // The scripts ran to the end without a browser and had nothing to add. A text above the limit
    // is not short, so the caller called it thin for another reason.
    if (in.tier == .js and page.js_clean_idle and page.response.status == 200 and page.extract.defect == .thin and
        page.extract.text_len < max_notice_chars and !isNotice(page.extract, false) and looksWritten(page.extract))
        return .{ .kind = .none, .cacheable = false };

    // Without a browser, an app that misses an API draws its error or consent screen.
    if (in.tier == .js and page.extract.defect == .none and page.extract.text_len < max_notice_chars and isNotice(page.extract, page.scripts_drew))
        return .{ .kind = .thin };

    return .{
        .kind = page.extract.defect,
        .retry = switch (page.extract.defect) {
            // The site itself said that the page does not exist.
            .unsupported_type, .invalid_url => false,
            else => true,
        },
    };
}

pub const Gate = enum { login, consent };

/// Whether the site answered with a page that stands in front of the requested one. A reader who asks for
/// the login page itself gets it: only an address that the site moved to counts.
pub fn gateOf(requested_url: []const u8, response: types.HttpResponse) ?Gate {
    const from = Place.of(requested_url) orelse return null;
    const to = Place.of(response.final_url) orelse return null;
    if (from.isLogin() or (std.ascii.eqlIgnoreCase(from.host, to.host) and std.mem.eql(u8, from.path, to.path))) return null;
    if (to.isLogin() and (to.leadsBack() or hasPasswordField(response.body))) return .login;
    // An article may have the word in its own address, so the way back must be there as well.
    const names_consent = for ([_][]const u8{ "consent", "zustimmung", "cookiewall", "cookie-wall", "privacy-gate", "privacywall" }) |word| {
        if (std.ascii.findIgnoreCase(to.path, word) != null or std.ascii.findIgnoreCase(to.host, word) != null) break true;
    } else false;
    return if (names_consent and to.leadsBack()) .consent else null;
}

const Place = struct {
    host: []const u8,
    path: []const u8,
    query: []const u8,

    fn of(url: []const u8) ?Place {
        const host = hostOf(url) orelse return null;
        const rest = std.mem.sliceTo(url[@intFromPtr(host.ptr) - @intFromPtr(url.ptr) + host.len ..], '#');
        const path_start = std.mem.findAny(u8, rest, "/?") orelse rest.len;
        const path, const query = std.mem.cutScalar(u8, rest[path_start..], '?') orelse .{ rest[path_start..], "" };
        return .{ .host = host, .path = path, .query = query };
    }

    fn isLogin(place: Place) bool {
        const label = std.mem.sliceTo(place.host, '.');
        for ([_][]const u8{ "login", "signin", "sso", "auth", "accounts", "idp" }) |name| if (std.ascii.eqlIgnoreCase(label, name)) return true;
        var segments = std.mem.tokenizeAny(u8, place.path, "/");
        while (segments.next()) |segment| {
            const word = std.mem.sliceTo(segment, '.');
            for ([_][]const u8{ "login", "log-in", "log_in", "signin", "sign-in", "sign_in", "logon", "servicelogin", "authwall", "wp-login" }) |name| {
                if (std.ascii.eqlIgnoreCase(word, name)) return true;
            }
        }
        return false;
    }

    /// The query remembers the page to return to.
    fn leadsBack(place: Place) bool {
        var params = std.mem.tokenizeScalar(u8, place.query, '&');
        while (params.next()) |param| {
            const name, const value = std.mem.cutScalar(u8, param, '=') orelse continue;
            if (value.len == 0) continue;
            for ([_][]const u8{ "next", "return", "return_to", "returnto", "returnurl", "return_url", "redirect", "redirect_to", "redirect_uri", "redirecturl", "redirect_url", "continue", "from", "dest", "destination", "goto", "service", "url", "back", "came_from" }) |known| {
                if (std.ascii.eqlIgnoreCase(name, known)) return true;
            }
        }
        return false;
    }
};

fn hasPasswordField(html: []const u8) bool {
    for ([_][]const u8{ "type=\"password\"", "type='password'", "type=password" }) |mark| if (std.ascii.findIgnoreCase(html, mark) != null) return true;
    return false;
}

/// Fewer words than this cannot be what a page of `min_page_words` is about. Only one of 2,164 WCXB and
/// AEB pages was below both limits, and its text was wrong. A share of the page's words would not do: it
/// also catches short articles among long menus.
const min_extracted_words = 40;
const min_page_words = 300;

/// Whether the extractor kept next to nothing of a page that shows a lot of text.
fn lostMost(page: types.ExtractResult, response: types.HttpResponse) bool {
    if (response.body.len == 0 or !waf.mayBeHtml(response.content_type)) return false;
    var kept: WordCount = .{ .halves = 2 * page.repeated_words };
    var rest = page.markdown;
    while (rest.len > 0 and kept.words() < min_extracted_words) {
        const link = scan.find(rest, "](") orelse rest.len;
        kept.add(rest[0..link]);
        rest = rest[link..];
        if (rest.len > 0) rest = rest[std.mem.findScalar(u8, rest, ')') orelse rest.len - 1 ..][1..];
    }
    // In another encoding the words of the page cannot be counted.
    return kept.words() < min_extracted_words and std.unicode.utf8ValidateSlice(response.body) and pageWords(response.body) >= min_page_words;
}

/// Words that a reader sees in `html`, counted up to `min_page_words`.
fn pageWords(html: []const u8) usize {
    var count: WordCount = .{};
    var hidden: ?[]const u8 = null;
    var segments: waf.Segments = .{ .html = html };
    while (segments.next()) |segment| switch (segment) {
        .text => |text| if (hidden == null) {
            count.add(text);
            count.in_word = false;
            if (count.words() >= min_page_words) break;
        },
        .tag => |tag| if (hidden) |name| {
            if (std.mem.startsWith(u8, tag, "</") and std.ascii.startsWithIgnoreCase(tag[2..], name)) hidden = null;
        } else for ([_][]const u8{ "noscript", "template", "svg", "select" }) |name| {
            if (std.ascii.eqlIgnoreCase(waf.tagName(tag), name)) hidden = name;
        },
        .raw => {},
    };
    return count.words();
}

/// Counts words the same way in Markdown and in HTML text. Scripts written without spaces, such as
/// Japanese, count one word for two characters.
const WordCount = struct {
    halves: usize = 0,
    in_word: bool = false,

    fn words(self: WordCount) usize {
        return self.halves / 2;
    }

    fn add(self: *WordCount, text: []const u8) void {
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c < 0x80) {
                // `&nbsp;` and the like are no words.
                if (c == '&') if (std.mem.findScalar(u8, text[i..@min(i + 10, text.len)], ';')) |end| {
                    i += end + 1;
                    continue;
                };
                i += 1;
                if (std.ascii.isAlphanumeric(c)) self.letter() else if (std.ascii.isWhitespace(c)) self.in_word = false;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const char = std.unicode.utf8Decode(text[i..@min(i + len, text.len)]) catch 0;
            i += len;
            switch (char) {
                0xC0...0x0DFF, 0x1E00...0x1FFF => self.letter(),
                0x0E00...0x1DFF, 0x3040...0xD7FF, 0xF900...0xFAFF, 0xFF66...0xFF9F, 0x20000...0x3FFFF => {
                    self.halves += 1;
                    self.in_word = false;
                },
                else => self.in_word = false,
            }
        }
    }

    fn letter(self: *WordCount) void {
        if (!self.in_word) self.halves += 2;
        self.in_word = true;
    }
};

/// Written in the scripts that sites put into their pages, not in prose about them.
const script_marks = [_][]const u8{
    "function(w,d,s,l",         "gtm.start",               "googletagmanager.com/", "window.dataLayer", "dataLayer.push(",
    "gtag('",                   "gtag(\"",                 "fbq('",                 "window.__",        "self.__next_f",
    "webpackChunk",             "document.createElement(", "document.write(",       "!function(",       "(function(",
    "document.getElementById(",
};

/// Whether two or three bytes that some mark of a script or `{{` has are in the text. One run over the
/// text for all of them; false only where none is.
fn mayHoldScript(text: []const u8) bool {
    const lanes = scan.lanes;
    const Block = @Vector(lanes, u8);
    const Mask = @Int(.unsigned, lanes);
    const eq = struct {
        inline fn eq(block: Block, byte: u8) Mask {
            return @bitCast(block == @as(Block, @splat(byte)));
        }
    }.eq;
    var i: usize = 0;
    while (i + lanes + 2 <= text.len) : (i += lanes) {
        const one: Block = text[i..][0..lanes].*;
        const two: Block = text[i + 1 ..][0..lanes].*;
        const three: Block = text[i + 2 ..][0..lanes].*;
        // A parenthesis in Markdown stands mostly after `]` or a space.
        const found = (eq(two, '(') & ~(eq(one, ']') | eq(one, ' '))) | (eq(one, '_') & eq(two, '_')) | (eq(one, '{') & eq(two, '{')) |
            (eq(one, 'a') & eq(two, 'L')) | (eq(one, 'k') & eq(two, 'C')) | (eq(one, 'g') & eq(two, 'm')) |
            (eq(one, 't') & eq(two, 'm') & eq(three, '.'));
        if (found != 0) return true;
    }
    for (i..text.len -| 1) |at| {
        const one = text[at];
        const two = text[at + 1];
        if (two == '(' and one != ']' and one != ' ') return true;
        for ([_]*const [2]u8{ "__", "{{", "aL", "kC", "gm", "tm" }) |pair| if (one == pair[0] and two == pair[1]) return true;
    }
    return false;
}

test "no mark of a script is missed" {
    for (script_marks ++ .{"{{"}) |mark| for (0..40) |before| {
        var buffer: [120]u8 = @splat('x');
        @memcpy(buffer[before..][0..mark.len], mark);
        try testing.expect(mayHoldScript(buffer[0 .. before + mark.len]));
        try testing.expect(mayHoldScript(&buffer));
    };
    try testing.expect(!mayHoldScript("[A treatment](/of/atm) (that) is [plain](/x) text about a length of 12 metres"));
}

/// How much of a long text is searched for code.
const code_scan_bytes = 16 * 1024;

/// Whether the text is the page's own script or an unfilled template instead of its content. Code
/// that the page shows as code does not count.
fn isCode(markdown: []const u8, response: types.HttpResponse) bool {
    if (response.body.len == 0 or !waf.mayBeHtml(response.content_type)) return false;
    const start = markdown[0..@min(markdown.len, code_scan_bytes)];
    // Nearly every page is done here.
    if (!mayHoldScript(start)) return false;
    for (script_marks ++ .{"{{"}) |mark| {
        if (scan.find(start, mark) != null) break;
    } else return false;
    var marked = false;
    var code: usize = 0;
    var total: usize = 0;
    var lines: ProseLines = .of(start);
    while (lines.next()) |line| {
        total += line.len;
        if (hasScriptMark(line)) {
            marked = true;
            code += line.len;
        } else if (isStatement(line)) {
            code += line.len;
        } else {
            const slots = slotBytes(line);
            if (slots > 0) marked = true;
            code += slots;
        }
    }
    return marked and code * 3 >= total;
}

/// The lines of a Markdown text outside of its code blocks.
const ProseLines = struct {
    lines: std.mem.TokenIterator(u8, .any),
    fenced: bool = false,

    fn of(markdown: []const u8) ProseLines {
        return .{ .lines = std.mem.tokenizeAny(u8, markdown, "\r\n") };
    }

    fn next(self: *ProseLines) ?[]const u8 {
        while (self.lines.next()) |line| {
            const text = std.mem.trim(u8, line, " \t>");
            if (std.mem.startsWith(u8, text, "```") or std.mem.startsWith(u8, text, "~~~")) {
                self.fenced = !self.fenced;
            } else if (!self.fenced and text.len > 0) return text;
        }
        return null;
    }
};

fn hasScriptMark(line: []const u8) bool {
    for (script_marks) |mark| if (findOutsideCode(line, 0, mark) != null) return true;
    return false;
}

fn isStatement(line: []const u8) bool {
    return switch (line[line.len - 1]) {
        ';', '{', '}' => std.mem.findAny(u8, line, "(=:") != null or line.len <= 3,
        else => false,
    };
}

/// Bytes of the `{{…}}` slots that a template engine should have filled.
fn slotBytes(line: []const u8) usize {
    var bytes: usize = 0;
    var pos: usize = 0;
    while (findOutsideCode(line, pos, "{{")) |start| {
        const end = scan.findPos(line, start + 2, "}}") orelse break;
        pos = end + 2;
        bytes += pos - start;
    }
    return bytes;
}

/// Finds `needle` where no `code span` encloses it.
fn findOutsideCode(line: []const u8, from: usize, needle: []const u8) ?usize {
    var pos = from;
    while (scan.findPos(line, pos, needle)) |at| : (pos = at + 1) {
        if (std.mem.countScalar(u8, line[0..at], '`') % 2 == 0) return at;
    }
    return null;
}

/// Whether a short text has the parts of a page: a heading or a link next to
/// other text, or a few sentences. A lone word or logo is what a shell shows.
fn looksWritten(page: types.ExtractResult) bool {
    if (page.text_len >= 100) return true;
    if (page.heading_count == 0 and scan.find(page.markdown, "](") == null) return false;
    var blocks: usize = 0;
    var lines = std.mem.tokenizeAny(u8, page.markdown, "\r\n");
    while (lines.next()) |line| {
        if (std.mem.trim(u8, line, line_markup).len > 0) blocks += 1;
    }
    return blocks >= 2;
}

/// A longer text that holds one of `notices` only mentions it.
const max_notice_chars = 500;

const line_markup = " \t#*->|[_`";

/// Whether a short text tells about the page instead of being it: a loading
/// screen, an error, a refusal, or a request to log in, consent or prove
/// humanity. Too wide a net only leaves the page `.thin`.
fn isNotice(page: types.ExtractResult, scripts_drew: bool) bool {
    for ([_][]const u8{ page.title, page.markdown }) |text| {
        for (notices) |notice| if (std.ascii.findIgnoreCase(text, notice) != null) return true;
        if (!scripts_drew) for (script_notices) |notice| if (std.ascii.findIgnoreCase(text, notice) != null) return true;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            const start = std.mem.trimStart(u8, line, line_markup);
            for (notice_starts) |notice| if (std.ascii.startsWithIgnoreCase(start, notice)) return true;
        }
        var prose: ProseLines = .of(text);
        while (prose.next()) |line| if (hasScriptMark(line) or slotBytes(line) > 0) return true;
    }
    return false;
}

/// Said by pages whose scripts did not run.
const script_notices = [_][]const u8{
    "enable javascript", "enable js",          "javascript is", "requires javascript",
    "need javascript",   "without javascript",
    "javascriptを",
    "javascript を",
};

const notices = [_][]const u8{
    // Loading
    "please wait",         "just a moment",         "one moment",          "redirecting",
    "お待ちください",
    "読み込み中",
    "読込中",
    "ロード中",
    // Refusals and checks
    "access denied",       "access to this page",   "permission",          "forbidden",
    "unauthorized",        "not authorized",        "blocked",             "captcha",
    "robot",               "human verification",    "re human",            "re a human",
    "your humanity",       "verify you",            "verifying",           "your browser",
    "security check",      "security verification", "unusual traffic",     "too many requests",
    "rate limit",
    "アクセスが拒否",
    "アクセスできません",
    "アクセスが集中",
    "アクセス集中",
    "混み合って",
    "混雑して",
    "ロボットではありません",
    // Errors
    "error",               "went wrong",            "not found",           "t be found",
    "t find",              "cannot be found",       "not exist",           "t exist",
    "unavailable",         "not available",         "no longer available", "try again",
    "timed out",           "expired",               "maintenance",
    "エラー",
    "問題が発生",
    "時間をおいて",
    "時間を置いて",
    "しばらくしてから",
    "しばらく待って",
    "見つかりません",
    "存在しません",
    "メンテナンス中",
    // Exceptions that an app draws instead of its page
    "is not defined",      "is not a function",     "cannot read propert", "undefined is not",
    // Logins
    "log in to",           "login to",              "sign in to",          "please log in",
    "please login",        "please sign in",        "login required",      "must be logged in",
    "ログインしてください",
    "ログインが必要",
    // Consent
    "use cookies",         "uses cookies",          "accept cookies",      "accept all",
    "before you continue", "your consent",          "your age",
    "cookieを",
    "cookie を",
    "同意する",
};

/// These words count only at the start of a line.
const notice_starts = [_][]const u8{ "loading", "now loading", "initializing", "403", "404", "cargando", "chargement", "wird geladen", "carregando" };

fn mayChangeIdentity(in: Input, found: Finding) bool {
    if (!in.identity_left or in.tier.atLeast(.browser) or in.remaining_ms < min_http_ms) return false;
    return found.kind == .blocked or (found.kind == .http_error and found.retry);
}

/// The cheapest untried tier that can help and fits the budget.
fn nextTier(in: Input, found: Finding) ?Tier {
    if (!found.retry or tried(in, .headed)) return null;
    if (in.tier == .http and in.scripts_runnable and in.remaining_ms >= min_js_ms and in.outcome == .page) {
        const may_draw = switch (in.outcome.page.response.status) {
            200 => found.kind == .thin or found.kind == .empty or found.automatic_check,
            // A host that is known to need a browser has already shown that its check does.
            202, 403, 521 => found.automatic_check and !@as(Tier, in.learned orelse .http).atLeast(.browser),
            else => false,
        };
        if (may_draw and in.outcome.page.response.body.len > 0) return .js;
    }

    const headed_helps = switch (found.kind) {
        // Only a 503 without a vendor name gets here as an HTTP error.
        .blocked, .empty, .http_error => true,
        .none, .needs_login, .thin, .timeout, .network_error, .invalid_url, .unsupported_type => false,
    };
    const headed_ok = headed_helps and in.headed_available and in.remaining_ms >= min_headed_ms;

    if (found.kind == .blocked and in.learned == .headed and headed_ok) return .headed;
    if (!tried(in, .browser)) return if (in.remaining_ms >= min_browser_ms) .browser else null;
    return if (headed_ok) .headed else null;
}

fn wasBlocked(attempts: []const Attempt) bool {
    for (attempts) |a| if (a.defect == .blocked and a.status != 429) return true;
    return false;
}

fn tried(in: Input, tier: Tier) bool {
    if (in.tier == tier) return true;
    for (in.attempts) |a| if (a.tier == tier) return true;
    return false;
}

// Tests

const testing = std.testing;

fn pageOutcome(status: u16, body: []const u8, defect: FailKind) Outcome {
    return .{ .page = .{
        .response = .{
            .status = status,
            .final_url = "https://example.com/watch?v=1",
            .content_type = "text/html",
            .headers_raw = "",
            .body = body,
            .elapsed_ms = 7,
        },
        .extract = .{
            .title = "",
            .markdown = "",
            .text_len = 0,
            .heading_count = 0,
            .used_rsc = false,
            .defect = defect,
        },
    } };
}

/// A page that the extractor found too short.
fn shortOutcome(title: []const u8, markdown: []const u8) Outcome {
    var outcome = pageOutcome(200, "", .thin);
    outcome.page.extract.title = title;
    outcome.page.extract.markdown = markdown;
    outcome.page.extract.text_len = markdown.len;
    outcome.page.extract.heading_count = std.mem.count(u8, markdown, "# ");
    return outcome;
}

/// A short page whose scripts all ran to the end.
fn cleanOutcome(markdown: []const u8) Outcome {
    var outcome = shortOutcome("", markdown);
    outcome.page.js_clean_idle = true;
    return outcome;
}

fn previous(tier: Tier) Attempt {
    return refusal(tier, 403, .none);
}

fn refusal(tier: Tier, status: u16, vendor: WafVendor) Attempt {
    return .{ .tier = tier, .status = status, .elapsed_ms = 1, .defect = .blocked, .waf_vendor = vendor };
}

/// A page that the extractor was content with.
fn textOutcome(body: []const u8, markdown: []const u8) Outcome {
    var outcome = shortOutcome("", markdown);
    outcome.page.response.body = body;
    outcome.page.extract.defect = .none;
    return outcome;
}

const px_page = "<div id=\"px-captcha\"></div>";
/// A check that the page's own scripts may pass.
const vercel_page = "<title>Vercel Security Checkpoint</title><script></script>";
const cf_page = "<title>Just a moment...</title><script>_cf_chl_opt</script>";

test "good content is accepted at every tier" {
    for (std.enums.values(Tier)) |tier| {
        const d = decide(.{ .tier = tier, .outcome = pageOutcome(200, "<p>hi</p>", .none), .remaining_ms = 0 });
        try testing.expectEqual(Action.accept, d.action);
        try testing.expect(d.cacheable);
    }
}

test "YouTube: an empty or thin page over HTTP always goes on to the browser" {
    const shell = "<title>YouTube</title><script>var ytInitialPlayerResponse={}</script>";
    for ([_]FailKind{ .empty, .thin }) |defect| {
        for ([_]?Tier{ null, .http, .browser, .headed }) |learned| {
            const d = decide(.{ .tier = .http, .outcome = pageOutcome(200, shell, defect), .learned = learned, .remaining_ms = 20_000 });
            try testing.expectEqual(Action.escalate_browser, d.action);
            try testing.expectEqual(Attempt{ .tier = .http, .status = 200, .elapsed_ms = 7, .defect = defect, .waf_vendor = .none }, d.attempt);
        }
    }
}

test "scripts are run without a browser first, and a browser follows when that is not enough" {
    const shell = "<script src=/app.js></script>";
    var in: Input = .{ .tier = .http, .outcome = pageOutcome(200, shell, .empty), .scripts_runnable = true, .remaining_ms = 20_000 };
    try testing.expectEqual(Action.escalate_js, decide(in).action);
    // Nothing to gain: too little time, a refusal, or a page that is complete.
    in.remaining_ms = min_js_ms - 1;
    try testing.expect(decide(in).action == .fail);
    in.remaining_ms = 20_000;
    in.outcome = pageOutcome(403, shell, .empty);
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    // Some shields send their check, or the script that sets their cookie, with an odd status.
    for ([_]u16{ 200, 521 }) |status| {
        in.outcome = pageOutcome(status, vercel_page, .empty);
        try testing.expectEqual(Action.escalate_js, decide(in).action);
    }
    in.outcome = pageOutcome(200, shell, .none);
    try testing.expectEqual(Action.accept, decide(in).action);

    const first: Attempt = .{ .tier = .http, .status = 200, .elapsed_ms = 1, .defect = .empty, .waf_vendor = .none };
    in = .{ .tier = .js, .outcome = shortOutcome("App", "# Sorry\n\nSomething went wrong while loading this list. Please reload the page and tell us when it happens again.\n"), .attempts = &.{first}, .remaining_ms = 20_000 };
    in.outcome.page.extract.defect = .none;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.outcome.page.extract.text_len = max_notice_chars;
    try testing.expectEqual(Action.accept, decide(in).action);

    // What a page says about disabled scripts is out of date once they drew it. Other notices are not.
    for ([_]struct { []const u8, bool, Action }{
        .{ "# Shop\n\nEnable JavaScript to see products\n\nHoodie $52\n", false, .escalate_browser },
        .{ "# Shop\n\nEnable JavaScript to see products\n\nHoodie $52\n", true, .accept },
        .{ "# Shop\n\nVerify you are human\n\nHoodie $52\n", true, .escalate_browser },
    }) |case| {
        in.outcome = shortOutcome("Shop", case[0]);
        in.outcome.page.extract.defect = .none;
        in.outcome.page.scripts_drew = case[1];
        try testing.expectEqual(case[2], decide(in).action);
    }
    in.outcome = .{ .failed = .{ .kind = .timeout, .elapsed_ms = 500 } };
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    try testing.expectEqual(Tier.http, startTier(.js, true));
}

test "a CAPTCHA seen by a browser with a window ends the run" {
    const over_http = decide(.{ .tier = .http, .outcome = pageOutcome(403, px_page, .none), .remaining_ms = 20_000 });
    try testing.expectEqual(Action.escalate_browser, over_http.action);
    const shown = decide(.{ .tier = .headed, .outcome = pageOutcome(403, px_page, .none), .attempts = &.{ previous(.http), previous(.browser) }, .remaining_ms = 20_000 });
    try testing.expectEqual(Action{ .fail = .{ .kind = .blocked, .vendor = .perimeterx } }, shown.action);
}

test "an unsolvable block ends the run at the first tier" {
    const sorry = "<form action=\"/sorry/index\"></form>";
    const d = decide(.{ .tier = .http, .outcome = pageOutcome(429, sorry, .none), .remaining_ms = 20_000 });
    try testing.expectEqual(Action{ .fail = .{ .kind = .blocked, .vendor = .google } }, d.action);
}

test "an automatic challenge climbs to headed, then fails" {
    var in: Input = .{ .tier = .browser, .outcome = pageOutcome(403, cf_page, .none), .attempts = &.{previous(.http)}, .remaining_ms = 20_000 };
    try testing.expectEqual(Action.escalate_headed, decide(in).action);
    in.headed_available = false;
    try testing.expectEqual(Action{ .fail = .{ .kind = .blocked, .vendor = .cloudflare } }, decide(in).action);
    in = .{ .tier = .headed, .outcome = pageOutcome(403, cf_page, .none), .remaining_ms = 20_000 };
    try testing.expectEqual(Action{ .fail = .{ .kind = .blocked, .vendor = .cloudflare } }, decide(in).action);
}

test "a host known to need headed skips the headless try when blocked" {
    const d = decide(.{ .tier = .http, .outcome = pageOutcome(403, cf_page, .none), .learned = .headed, .remaining_ms = 20_000 });
    try testing.expectEqual(Action.escalate_headed, d.action);
    try testing.expectEqual(Tier.http, startTier(null, true));
    try testing.expectEqual(Tier.headed, startTier(.headed, true));
    try testing.expectEqual(Tier.browser, startTier(.headed, false));
}

test "a short page is accepted only after a refusal and a passed check" {
    const refused = [_]Attempt{previous(.http)};
    for ([_]struct { []const Attempt, bool, FailKind, []const u8, bool }{
        .{ &refused, true, .thin, "<p>You passed</p>", true },
        .{ &refused, false, .thin, "<p>Loading</p>", false },
        .{ &.{}, true, .thin, "<p>Loading</p>", false },
        .{ &refused, true, .empty, "", false },
        .{ &refused, true, .thin, cf_page, false },
    }) |case| {
        const attempts, const cleared, const defect, const body, const accepted = case;
        var outcome = pageOutcome(200, body, defect);
        outcome.page.cleared = cleared;
        const d = decide(.{ .tier = .browser, .outcome = outcome, .attempts = attempts, .remaining_ms = 20_000 });
        try testing.expectEqual(accepted, d.action == .accept);
        try testing.expect(!d.cacheable);
    }
}

test "a short page is accepted once a browser has drawn it, a notice never is" {
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "Medium", "## Human stories & ideas\n\nA place to read, write, and deepen your understanding\n\n[Start reading](https://medium.com/m)\n", true },
        .{ "nowsecure.nl", "## NOWSECURE\n\n### by nodriver\n", true },
        .{ "", "Moved for good.\n\n[New address](https://example.org/)\n", true },
        .{ "", "One paragraph is a page as well, as long as it says enough. This one goes on for two whole sentences here.\n", true },
        // Shells, also behind a logo.
        .{ "App", "", false },
        .{ "App", "Acme\n", false },
        .{ "App", "# Acme\n", false },
        .{ "App", "# Acme\n\nLoading...\n", false },
        .{ "App", "# Acme\n\n読み込み中です\n", false },
        .{ "App", "# Acme\n\nYou need to enable JavaScript to run this app.\n", false },
        // Refusals, errors, logins and consent with status 200.
        .{ "", "# Access Denied\n\nYou don't have permission to view this.\n", false },
        .{ "Attention", "# example.com\n\nVerify you are human by completing the action below.\n", false },
        .{ "", "# Oops\n\nSomething went wrong.\n\n[Home](/)\n", false },
        .{ "Page not found", "# Hmm\n\nNothing here.\n\n[Home](/)\n", false },
        .{ "", "# 404\n\n[Home](/)\n", false },
        .{ "", "# Welcome back\n\nPlease log in\n", false },
        .{ "", "# Your privacy\n\nWe use cookies.\n\n[Settings](/c)\n", false },
    }) |case| {
        const title, const markdown, const accepted = case;
        errdefer std.debug.print("{s}: {s}\n", .{ title, markdown });
        const outcome = shortOutcome(title, markdown);
        const over_http = decide(.{ .tier = .http, .outcome = outcome, .remaining_ms = 20_000 });
        try testing.expectEqual(Action.escalate_browser, over_http.action);
        for ([_]Tier{ .browser, .headed }) |tier| {
            const drawn = decide(.{ .tier = tier, .outcome = outcome, .attempts = &.{over_http.attempt}, .remaining_ms = 20_000 });
            try testing.expectEqual(if (accepted) Action.accept else Action{ .fail = .{ .kind = .thin } }, drawn.action);
            try testing.expect(!drawn.cacheable);
        }
        // The engine of the `js` tier is not a browser, so a short text proves nothing there unless every script ran cleanly.
        for ([_]bool{ false, true }) |clean| {
            var ran = outcome;
            ran.page.js_clean_idle = clean;
            const drawn = decide(.{ .tier = .js, .outcome = ran, .attempts = &.{over_http.attempt}, .remaining_ms = 20_000 });
            try testing.expectEqual(@as(Action, if (accepted and clean) .accept else .escalate_browser), drawn.action);
            try testing.expect(!drawn.cacheable);
        }
    }
    // The same text with a refusal, in the status or in the markup.
    var refused = shortOutcome("nowsecure.nl", "## NOWSECURE\n\n### by nodriver\n");
    refused.page.response.status = 403;
    try testing.expectEqual(Action{ .fail = .{ .kind = .blocked } }, decide(.{ .tier = .headed, .outcome = refused, .remaining_ms = 20_000 }).action);
    refused.page.response.status = 200;
    refused.page.response.body = cf_page;
    try testing.expectEqual(Action{ .fail = .{ .kind = .blocked, .vendor = .cloudflare } }, decide(.{ .tier = .headed, .outcome = refused, .remaining_ms = 20_000 }).action);
}

test "clean scripts do not excuse a refusal, an empty page or lost content" {
    const base = cleanOutcome("## NOWSECURE\n\n### by nodriver\n");
    var in: Input = .{ .tier = .js, .outcome = base, .remaining_ms = 20_000 };
    try testing.expectEqual(Action.accept, decide(in).action);
    in.tier = .http;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.tier = .js;

    in.outcome.page.response.status = 403;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.outcome = base;
    in.outcome.page.response.body = cf_page;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.outcome = base;
    in.outcome.page.extract.defect = .empty;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.outcome = base;
    in.outcome.page.extract.text_len = max_notice_chars;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    // Harmless as the exceptions may have been, a page that shows one is broken.
    in.outcome = cleanOutcome("# Acme\n\nReferenceError: Intl is not defined\n");
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    // What a page says about disabled scripts is a notice here, also after they drew something.
    in.outcome = cleanOutcome("# Acme\n\nPlease enable JavaScript.\n");
    in.outcome.page.scripts_drew = true;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
}

test "a short text that a browser drew before is accepted over HTTP, a refusal is not" {
    var in: Input = .{ .tier = .http, .outcome = shortOutcome("", "You passed.\n"), .remaining_ms = 20_000 };
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.outcome.page.drawn_before = true;
    try testing.expectEqual(Action.accept, decide(in).action);
    try testing.expect(!decide(in).cacheable);
    in.outcome.page.response.body = cf_page;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.outcome.page.response.body = "";
    in.outcome.page.response.status = 403;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
}

test "a final answer from a public API starts no browser" {
    for ([_]FailKind{ .http_error, .invalid_url, .unsupported_type }) |kind| {
        for ([_]?Tier{ null, .headed }) |learned| {
            const d = decide(.{ .tier = .http, .outcome = .{ .failed = .{ .kind = kind, .elapsed_ms = 1 } }, .learned = learned, .remaining_ms = 60_000 });
            try testing.expectEqual(Action{ .fail = .{ .kind = kind } }, d.action);
        }
    }
    const refused = decide(.{ .tier = .http, .outcome = .{ .failed = .{ .kind = .blocked, .elapsed_ms = 1 } }, .remaining_ms = 60_000 });
    try testing.expectEqual(Action.escalate_browser, refused.action);
}

test "a missing page or a server error is an HTTP error and final" {
    for ([_]u16{ 404, 410, 500, 502, 504, 599 }) |status| {
        const d = decide(.{ .tier = .http, .outcome = pageOutcome(status, "", .none), .remaining_ms = 20_000 });
        try testing.expectEqual(Action{ .fail = .{ .kind = .http_error } }, d.action);
    }
    const removed_video = decide(.{ .tier = .http, .outcome = pageOutcome(200, "", .invalid_url), .remaining_ms = 20_000 });
    try testing.expectEqual(Action{ .fail = .{ .kind = .invalid_url } }, removed_video.action);
}

test "a 503 climbs to headed, whether or not it names a vendor" {
    for ([_]struct { []const u8, Failure }{
        .{ "", .{ .kind = .http_error } },
        .{ cf_page, .{ .kind = .blocked, .vendor = .cloudflare } },
    }) |case| {
        const body, const failure = case;
        var in: Input = .{ .tier = .http, .outcome = pageOutcome(503, body, .none), .remaining_ms = 20_000 };
        try testing.expectEqual(Action.escalate_browser, decide(in).action);
        in.tier = .browser;
        in.attempts = &.{previous(.http)};
        try testing.expectEqual(Action.escalate_headed, decide(in).action);
        in.tier = .headed;
        try testing.expectEqual(Action{ .fail = failure }, decide(in).action);
    }
}

inline fn repeat(comptime text: []const u8, comptime times: usize) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(10_000);
        var out: [text.len * times]u8 = undefined;
        for (0..times) |i| @memcpy(out[i * text.len ..][0..text.len], text);
        const done = out;
        break :blk &done;
    };
}

test "a page whose text the extractor lost is thin, a short page is not" {
    const words = repeat("word ", 299);
    const page = comptime "<title>Shop</title><nav>" ++ words ++ "</nav><script>f()</script><p>last</p>";
    const few = repeat("many ", 39);
    const url = "[a b](https://example.com/one-two?three=four) ";
    const japanese = repeat("日本語の本文", 14);
    for ([_]struct { []const u8, []const u8, bool }{
        .{ page, few, true },
        .{ page, few ++ "more", false },
        // The address of a link is no text.
        .{ page, repeat(url, 19), true },
        .{ page, repeat(url, 20), false },
        .{ page, japanese, false },
        .{ page, japanese[0 .. "日本語の本文".len * 13], true },
        // One word fewer on the page, also when a script or a hidden list holds many.
        .{ "<nav>" ++ words ++ "</nav>", few, false },
        .{ "<nav>" ++ words ++ "</nav><script>" ++ words ++ "</script><select><option>" ++ words ++ "</select><noscript>" ++ words ++ "</noscript>&nbsp; &nbsp;", few, false },
        .{ page ++ "\xff", few, false },
        .{ "", few, false },
    }) |case| {
        const body, const markdown, const lost = case;
        errdefer std.debug.print("{s}\n", .{markdown});
        const outcome = textOutcome(body, markdown);
        for ([_]Tier{ .http, .js }) |tier|
            try testing.expectEqual(@as(Action, if (lost) .escalate_browser else .accept), decide(.{ .tier = tier, .outcome = outcome, .remaining_ms = 20_000 }).action);
        // A browser shows the same page. What it drew is no proof that the extractor kept it.
        for ([_]FailKind{ .none, .thin }) |defect| {
            var drawn = outcome;
            drawn.page.extract.defect = defect;
            const d = decide(.{ .tier = .browser, .outcome = drawn, .remaining_ms = 20_000 });
            try testing.expectEqual(if (lost) Action{ .fail = .{ .kind = .thin } } else .accept, d.action);
        }
    }
    // A picture left out because the link next to it says the same was found all the same.
    var repeated = textOutcome(page, few);
    repeated.page.extract.repeated_words = 1;
    try testing.expectEqual(Action.accept, decide(.{ .tier = .http, .outcome = repeated, .remaining_ms = 20_000 }).action);
    var other = textOutcome(page, few);
    other.page.response.content_type = "application/json";
    try testing.expectEqual(Action.accept, decide(.{ .tier = .http, .outcome = other, .remaining_ms = 0 }).action);
    // Without scripts a browser has nothing to add.
    other = textOutcome("<nav>" ++ words ++ "word</nav>", few);
    try testing.expectEqual(Action{ .fail = .{ .kind = .thin } }, decide(.{ .tier = .http, .outcome = other, .remaining_ms = 20_000 }).action);
}

test "example.com is a complete page" {
    const body = "<!doctype html><html lang=\"en\"><head><title>Example Domain</title><style>body{width:60vw}</style></head><body><div><h1>Example Domain</h1>" ++
        "<p>This domain is for use in documentation examples without needing permission. Avoid use in operations.</p>" ++
        "<p><a href=\"https://iana.org/domains/example\">Learn more</a></p></div></body></html>";
    const markdown = "# Example Domain\n\nThis domain is for use in documentation examples without needing permission. Avoid use in operations.\n\n[Learn more](https://iana.org/domains/example)\n";
    const d = decide(.{ .tier = .http, .outcome = textOutcome(body, markdown), .remaining_ms = 20_000 });
    try testing.expectEqual(Action.accept, d.action);
    try testing.expect(d.cacheable);
}

const gtm_snippet = "(function(w,d,s,l){ w[l]=w[l]||[]; w[l].push({'gtm.start': new Date().getTime(), event:'gtm.js'}); var f=d.getElementsByTagName(s)[0], " ++
    "j=d.createElement(s); j.async=true; j.src='https://shop.example/gtm/?id=GTM-1'; f.parentNode.insertBefore(j,f); })(window,document,'script','dataLayer');\n";

test "a script or an unfilled template is never the content of a page" {
    const prose = "Tag managers load other scripts. This article explains what the snippet does and when you should avoid it on your own site.\n\n";
    for ([_]struct { []const u8, bool }{
        .{ gtm_snippet, true },
        .{ "window.dataLayer = window.dataLayer || [];\nfunction gtag(){dataLayer.push(arguments);}\ngtag('js', new Date());\n", true },
        .{ "# Shop\n\nwindow.__STATE__ = {\"items\":[]};\n", true },
        .{ "# {{ product.name }}\n\n{{ product.price }}\n\nAdd to cart\n", true },
        .{ "{{#each items}} {{title}} {{/each}}\n", true },
        // Pages about code, which they mark as code or only mention.
        .{ prose ++ "```js\n" ++ gtm_snippet ++ "```\n", false },
        .{ "```js\n" ++ gtm_snippet ++ "```\n", false },
        .{ "Call `window.dataLayer.push()` first, then write `{{ name }}` in the template.\n", false },
        .{ prose ++ prose ++ prose ++ prose ++ prose ++ prose ++ "The object window.dataLayer holds the events of a page.\n", false },
        .{ "Use a loop;\nthen print(x);\n", false },
    }) |case| {
        const markdown, const is_code = case;
        errdefer std.debug.print("{s}\n", .{markdown});
        for (std.enums.values(Tier)) |tier| for ([_]FailKind{ .none, .thin }) |defect| {
            var outcome = textOutcome("<body></body>", markdown);
            outcome.page.extract.defect = defect;
            outcome.page.js_clean_idle = true;
            const d = decide(.{ .tier = tier, .outcome = outcome, .remaining_ms = 0 });
            if (is_code) {
                try testing.expectEqual(Action{ .fail = .{ .kind = .thin } }, d.action);
            } else if (defect == .none) try testing.expectEqual(Action.accept, d.action);
        };
    }
    // Not a web page: the file is the script that was asked for.
    var file = textOutcome("x", gtm_snippet);
    file.page.response.content_type = "text/javascript";
    try testing.expectEqual(Action.accept, decide(.{ .tier = .http, .outcome = file, .remaining_ms = 0 }).action);

    for ([_][]const u8{
        "# Shop\n\nReferenceError: Intl is not defined\n\n[Home](/) [About](/about)\n",
        "# Welcome to the shop of the year\n\nHello {{ user.name }}, see the new arrivals of this week and the offers below\n",
    }) |markdown| {
        var outcome = textOutcome("<body></body>", markdown);
        try testing.expectEqual(Action.escalate_browser, decide(.{ .tier = .js, .outcome = outcome, .remaining_ms = 20_000 }).action);
        outcome.page.extract.defect = .thin;
        try testing.expectEqual(Action{ .fail = .{ .kind = .thin } }, decide(.{ .tier = .browser, .outcome = outcome, .remaining_ms = 20_000 }).action);
    }
}

test "a script seen over HTTP is run before a browser is started, and the finding outlives a run that drew nothing" {
    var in: Input = .{ .tier = .http, .outcome = textOutcome("<script></script>", gtm_snippet), .scripts_runnable = true, .remaining_ms = 20_000 };
    const first = decide(in);
    try testing.expectEqual(Action.escalate_js, first.action);
    // The caller passes on the extractor's defect, which was none.
    in = .{ .tier = .js, .outcome = .{ .failed = .{ .kind = .none, .elapsed_ms = 1 } }, .attempts = &.{first.attempt}, .remaining_ms = 0 };
    try testing.expectEqual(Action{ .fail = .{ .kind = .thin } }, decide(in).action);
    in.remaining_ms = 20_000;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
}

test "a rate limit waits on the same tier and never starts a browser" {
    const limited = refusal(.http, 429, .none);
    const cloudflare = "<div id=\"cf-error-details\">You are being rate limited</div>";
    for ([_]struct { []const Attempt, []const u8, u64, u64, bool }{
        .{ &.{}, "", 20_000, 1_000, true },
        .{ &.{limited}, "", 20_000, 4_000, true },
        .{ &.{ limited, limited }, "", 60_000, 16_000, false },
        .{ &.{ limited, limited, limited }, "", 60_000, 16_000, false },
        .{ &.{refusal(.browser, 429, .none)}, "", 20_000, 1_000, true },
        .{ &.{}, "HTTP/2 429\r\nRetry-After: 7\r\n", 20_000, 7_000, true },
        .{ &.{}, "retry-after: 0\r\n", 20_000, 1_000, true },
        .{ &.{}, "retry-after: 3600\r\n", 20_000, 3_600_000, false },
        // The wait, its jitter and the request itself must fit.
        .{ &.{}, "", 2_250, 1_000, true },
        .{ &.{}, "", 2_249, 1_000, false },
    }) |case| {
        const attempts, const headers, const remaining_ms, const wait_ms, const retry = case;
        for ([_][]const u8{ "", cloudflare, "<p>Too many requests</p><script></script>" }) |body| {
            var outcome = pageOutcome(429, body, .thin);
            outcome.page.response.headers_raw = headers;
            const d = decide(.{ .tier = .http, .outcome = outcome, .attempts = attempts, .remaining_ms = remaining_ms, .scripts_runnable = true });
            try testing.expectEqual(FailKind.blocked, d.action.fail.kind);
            try testing.expectEqual(RateLimit{ .wait_ms = wait_ms, .retry = retry }, d.rate_limit.?);
            try testing.expectEqual(429, d.attempt.status);
            try testing.expect(!d.cacheable);
        }
    }
    try testing.expectEqual(WafVendor.cloudflare, decide(.{ .tier = .http, .outcome = pageOutcome(429, cloudflare, .none), .remaining_ms = 0 }).attempt.waf_vendor);

    // A check stays a check with this status, and other refusals are no rate limit.
    const check = decide(.{ .tier = .http, .outcome = pageOutcome(429, cf_page, .none), .remaining_ms = 20_000 });
    try testing.expectEqual(Action.escalate_browser, check.action);
    try testing.expectEqual(null, check.rate_limit);
    try testing.expectEqual(null, decide(.{ .tier = .http, .outcome = pageOutcome(403, "", .none), .remaining_ms = 0 }).rate_limit);

    // A 429 before is not the refusal that a passed check would explain.
    var loading = shortOutcome("", "Loading");
    loading.page.cleared = true;
    try testing.expect(decide(.{ .tier = .browser, .outcome = loading, .attempts = &.{limited}, .remaining_ms = 0 }).action == .fail);
}

test "Retry-After is read as seconds or as a date" {
    const date = "Date: Sun, 06 Nov 1994 08:49:37 GMT\r\n";
    for ([_]struct { []const u8, ?u64 }{
        .{ "", null },
        .{ "Retry-After: 120\r\n", 120_000 },
        .{ "Retry-After: soon\r\n", null },
        .{ "Retry-After: -5\r\n", null },
        .{ date ++ "Retry-After: Sun, 06 Nov 1994 08:50:00 GMT\r\n", 23_000 },
        .{ date ++ "Retry-After: Sun, 06 Nov 1994 08:00:00 GMT\r\n", 0 },
        .{ "Date: Wed, 28 Feb 2024 23:59:59 GMT\r\nRetry-After: Fri, 01 Mar 2024 00:00:00 GMT\r\n", 86_401_000 },
        .{ "Date: Tue, 31 Dec 2024 23:59:30 GMT\r\nRetry-After: Wed, 01 Jan 2025 00:00:00 GMT\r\n", 30_000 },
        .{ date ++ "Retry-After: Sun, 06 Foo 1994 08:50:00 GMT\r\n", null },
        .{ date ++ "Retry-After: Sun, 00 Nov 1994 08:50:00 GMT\r\n", null },
        .{ "Retry-After: Sun, 06 Nov 1994 08:50:00 GMT\r\n", null },
        // Only the final response counts.
        .{ "HTTP/1.1 302 Found\r\nRetry-After: 9\r\n\r\nHTTP/2 429\r\n", null },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        try testing.expectEqual(case[1], retryAfterMs(case[0]));
    }
    try testing.expectEqual(784_111_777, httpDateSeconds("Sun, 06 Nov 1994 08:49:37 GMT"));
    try testing.expectEqual(4_000, withJitter(4_000, 0));
    for (0..3_000) |random| try testing.expect(withJitter(4_000, random) <= 5_000);
    try testing.expectEqual(std.math.maxInt(u64), withJitter(std.math.maxInt(u64), std.math.maxInt(u64)));
}

test "an automatic check is given to the page's own scripts first" {
    var in: Input = .{ .tier = .http, .outcome = pageOutcome(403, vercel_page, .none), .scripts_runnable = true, .remaining_ms = 20_000 };
    for ([_]u16{ 202, 403 }) |status| {
        in.outcome.page.response.status = status;
        try testing.expectEqual(Action.escalate_js, decide(in).action);
    }
    const check = decide(in).attempt;
    // Scripts that draw nothing do not lift the refusal, whatever the caller calls their failure.
    for ([_]FailKind{ .none, .thin, .empty, .timeout }) |kind| {
        const d = decide(.{ .tier = .js, .outcome = .{ .failed = .{ .kind = kind, .elapsed_ms = 20 } }, .attempts = &.{check}, .remaining_ms = 0 });
        try testing.expectEqual(Action{ .fail = .{ .kind = .blocked, .vendor = .vercel } }, d.action);
    }
    // Nor does a text that they drew while the status still says no.
    var drawn = textOutcome("<h1>Welcome</h1>", "# Welcome\n\nto the page\n");
    drawn.page.response.status = 403;
    try testing.expectEqual(Action.escalate_browser, decide(.{ .tier = .js, .outcome = drawn, .attempts = &.{check}, .remaining_ms = 20_000 }).action);

    // Nothing to run, a check for a person, a refusal without a check, or a host known to need a browser.
    in.scripts_runnable = false;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.scripts_runnable = true;
    in.learned = .browser;
    try testing.expectEqual(Action.escalate_browser, decide(in).action);
    in.learned = null;
    for ([_][]const u8{ px_page, cf_page, "<div id=\"sec-if-cpt-container\"></div>", "<script></script>Forbidden", "" }) |body| {
        in.outcome = pageOutcome(403, body, .none);
        try testing.expectEqual(Action.escalate_browser, decide(in).action);
    }
}

test "a refused headless browser is always followed by one with a window" {
    const dd_page = "<script>var dd={'rt':'i','host':'geo.captcha-delivery.com'}</script>";
    const akamai_page = "<div id=\"sec-if-cpt-container\"></div>";
    const wants_a_click = "<script>window._cf_chl_opt = {cType: 'interactive'}</script>";
    for ([_][]const u8{ cf_page, dd_page, akamai_page, wants_a_click, px_page }) |body| {
        for ([_]WafVendor{ .none, .datadome, .akamai, .cloudflare }) |first| {
            const d = decide(.{ .tier = .browser, .outcome = pageOutcome(403, body, .none), .attempts = &.{refusal(.http, 403, first)}, .remaining_ms = 20_000 });
            try testing.expectEqual(Action.escalate_headed, d.action);
        }
    }
}

test "every reachable state obeys the rules and ends" {
    const outcomes = [_]Outcome{
        pageOutcome(200, "", .none),                              pageOutcome(200, "", .thin),                                    pageOutcome(200, "", .empty),
        pageOutcome(200, "", .timeout),                           pageOutcome(403, "", .none),                                    pageOutcome(401, "", .none),
        pageOutcome(404, "", .none),                              pageOutcome(500, "", .none),                                    pageOutcome(503, "", .empty),
        pageOutcome(999, "", .none),                              pageOutcome(403, px_page, .none),                               pageOutcome(200, cf_page, .none),
        .{ .failed = .{ .kind = .timeout, .elapsed_ms = 1 } },    .{ .failed = .{ .kind = .network_error, .elapsed_ms = 1 } },    .{ .failed = .{ .kind = .invalid_url, .elapsed_ms = 1 } },
        .{ .failed = .{ .kind = .http_error, .elapsed_ms = 1 } }, .{ .failed = .{ .kind = .unsupported_type, .elapsed_ms = 1 } }, .{ .failed = .{ .kind = .blocked, .elapsed_ms = 1 } },
        pageOutcome(429, "", .none),                              pageOutcome(403, cf_page, .none),                               .{ .failed = .{ .kind = .thin, .elapsed_ms = 1 } },
        textOutcome("<script></script>", gtm_snippet),            pageOutcome(429, cf_page, .none),                               pageOutcome(202, cf_page, .thin),
        shortOutcome("", "# Short\n\nBut complete.\n"),           cleanOutcome("# Short\n\nBut complete.\n"),                     cleanOutcome("# Acme\n\nLoading...\n"),
    };
    var attempts: [max_attempts]Attempt = undefined;
    for ([_]?Tier{ null, .http, .js, .browser, .headed }) |learned| {
        for ([_]bool{ true, false }) |headed_available| {
            for ([_]u64{ 0, min_browser_ms, min_headed_ms, 60_000 }) |budget| {
                const tier = startTier(learned, headed_available);
                try explore(&attempts, 0, .{ .tier = tier, .outcome = undefined, .learned = learned, .scripts_runnable = true, .remaining_ms = budget, .headed_available = headed_available }, &outcomes);
            }
        }
    }
}

/// All four tiers, three of which may meet a 429.
const max_attempts = 4 + 3 * max_rate_limit_retries;

fn explore(attempts: *[max_attempts]Attempt, used: usize, base: Input, outcomes: []const Outcome) !void {
    for (outcomes) |outcome| {
        var in = base;
        in.outcome = outcome;
        in.attempts = attempts[0..used];
        const d = decide(in);
        try testing.expectEqual(d.action == .accept, d.attempt.defect == .none);
        try testing.expect(!d.cacheable or d.action == .accept);
        if (outcome == .page and outcome.page.extract.defect == .thin) {
            try testing.expect(!d.cacheable);
            if (!in.tier.atLeast(.browser) and !(in.tier == .js and outcome.page.js_clean_idle)) try testing.expect(d.action != .accept);
        }
        if (outcome == .failed) switch (outcome.failed.kind) {
            .http_error, .invalid_url, .unsupported_type => try testing.expect(d.action == .fail),
            else => {},
        };
        if (d.rate_limit) |limit| {
            try testing.expect(d.action == .fail and d.attempt.status == 429);
            if (limit.retry) {
                attempts[used] = d.attempt;
                in.remaining_ms -= limit.wait_ms;
                try explore(attempts, used + 1, in, &.{ outcome, pageOutcome(200, "", .thin), pageOutcome(200, "", .none) });
            }
            continue;
        }
        if (d.attempt.defect == .http_error and d.attempt.status != 503) try testing.expect(d.action == .fail);
        const next: Tier = switch (d.action) {
            .accept => continue,
            .change_identity => unreachable, // No case here has an identity left.
            .fail => |f| {
                try testing.expectEqual(d.attempt.defect, f.kind);
                continue;
            },
            .escalate_js => .js,
            .escalate_browser => .browser,
            .escalate_headed => .headed,
        };
        try testing.expect(@backingInt(next) > @backingInt(in.tier));
        try testing.expect(in.remaining_ms >= @as(u64, switch (next) {
            .http, .js => min_js_ms,
            .browser => min_browser_ms,
            .headed => min_headed_ms,
        }));
        try testing.expect(next != .headed or in.headed_available);
        attempts[used] = d.attempt;
        in.tier = next;
        try explore(attempts, used + 1, in, outcomes);
    }
}

test "a login form or a consent screen in place of the page is a typed failure" {
    const form = "<form><input type=\"password\"></form>";
    const cases = [_]struct { []const u8, []const u8, []const u8, ?Gate }{
        .{ "https://a.test/settings", "https://a.test/login?return_to=%2Fsettings", "", .login },
        .{ "https://a.test/settings", "https://a.test/users/sign_in", form, .login },
        .{ "https://a.test/doc/1", "https://login.b.test/v2?x=1", form, .login },
        .{ "https://a.test/n/1", "https://a.test/info/zustimmung/auswahl.html?from=https%3A%2F%2Fa.test%2Fn%2F1", "", .consent },
        .{ "https://a.test/n/1", "https://consent.a.test/v2/collect?continue=https://a.test/n/1", "", .consent },
        // Asked for, moved elsewhere, or only about the subject.
        .{ "https://a.test/login?next=/", "https://a.test/login?next=/", form, null },
        .{ "https://a.test/login", "https://a.test/session/login", form, null },
        .{ "https://a.test/old", "https://a.test/new", form, null },
        .{ "https://a.test/1", "https://a.test/blog/how-to-build-a-login", "", null },
        .{ "https://a.test/1", "https://a.test/docs/login", "<p>The login page.</p>", null },
        .{ "https://a.test/1", "https://a.test/news/informed-consent-explained", "", null },
        .{ "", "https://a.test/login?next=/", form, null },
    };
    for (cases) |case| {
        var outcome = pageOutcome(200, case[2], .none);
        outcome.page.response.final_url = case[1];
        try testing.expectEqual(case[3], gateOf(case[0], outcome.page.response));
        const decision = decide(.{ .tier = .http, .requested_url = case[0], .outcome = outcome, .remaining_ms = 30_000 });
        const expected: Action = if (case[3]) |gate| .{ .fail = .{ .kind = if (gate == .login) .needs_login else .blocked } } else .accept;
        try testing.expectEqual(expected, decision.action);
    }
}

test "a 401 asks for a login, and no other tier is tried" {
    const decision = decide(.{ .tier = .http, .outcome = pageOutcome(401, "", .none), .remaining_ms = 30_000 });
    try testing.expectEqual(Action{ .fail = .{ .kind = .needs_login } }, decision.action);
}

test "a page that only says the site is busy is not the page" {
    var outcome = shortOutcome("法令検索", "現在アクセスが集中しています。しばらく待ってから、もう一度アクセスしてください。法令検索のトップページへ戻るには、下のリンクを使ってください。");
    outcome.page.extract.defect = .none;
    try testing.expect(decide(.{ .tier = .js, .outcome = outcome, .remaining_ms = 30_000 }).action != .accept);
}

test "a refusal is answered as another browser before a real one is started" {
    var in: Input = .{ .tier = .http, .outcome = pageOutcome(403, "", .none), .identity_left = true, .remaining_ms = 30_000 };
    try testing.expectEqual(Action.change_identity, decide(in).action);
    // Whatever the refusal says and whoever sends it.
    in.outcome.page.extract.markdown = "Automated access to this site requires our prior written permission.";
    try testing.expectEqual(Action.change_identity, decide(in).action);
    in.outcome = pageOutcome(429, "<form action=\"/sorry/index\"></form>", .none);
    try testing.expectEqual(Action.change_identity, decide(in).action);
    in.outcome = pageOutcome(503, "", .none);
    try testing.expectEqual(Action.change_identity, decide(in).action);
    // The page's own scripts are cheaper still.
    in.outcome = pageOutcome(403, vercel_page, .none);
    in.scripts_runnable = true;
    try testing.expectEqual(Action.escalate_js, decide(in).action);
    in.tier = .js;
    in.outcome = .{ .failed = .{ .kind = .none, .elapsed_ms = 5 } };
    in.attempts = &.{refusal(.http, 403, .vercel)};
    try testing.expectEqual(Action.change_identity, decide(in).action);
    // Nobody refused, or the site wants fewer requests, or a real browser was refused already.
    for ([_]Outcome{ pageOutcome(404, "", .none), pageOutcome(401, "", .none), pageOutcome(429, "", .none), shortOutcome("", "") }) |outcome| {
        try testing.expect(decide(.{ .tier = .http, .outcome = outcome, .identity_left = true, .remaining_ms = 30_000 }).action != .change_identity);
    }
    try testing.expectEqual(Action.escalate_headed, decide(.{ .tier = .browser, .outcome = pageOutcome(403, "", .none), .identity_left = true, .remaining_ms = 30_000 }).action);
}

test "a refused PDF is a refusal, not an unreadable file" {
    const failed: Outcome = .{ .failed = .{ .kind = .unsupported_type, .elapsed_ms = 1 } };
    const refused = decide(.{ .tier = .browser, .outcome = failed, .attempts = &.{refusal(.http, 403, .none)}, .remaining_ms = 30_000 });
    try testing.expectEqual(Action{ .fail = .{ .kind = .blocked } }, refused.action);
    const unread = decide(.{ .tier = .browser, .outcome = failed, .remaining_ms = 30_000 });
    try testing.expectEqual(Action{ .fail = .{ .kind = .unsupported_type } }, unread.action);
}
