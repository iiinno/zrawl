//! Decides whether a response is a WAF challenge or block page. Pure: no I/O,
//! no allocation.
//!
//! A marker counts only in the place where a real challenge page carries it
//! (title, tag or script, short visible text), so an article that writes about
//! "px-captcha" is not mistaken for one. A page whose status is not suspicious
//! must also be nearly free of visible text, and small unless it runs the
//! script that only a challenge runs.

const std = @import("std");
const text_scan = @import("scan.zig");
const types = @import("types.zig");

const HttpResponse = types.HttpResponse;
const WafVendor = types.WafVendor;

/// How the challenge can be passed, from easiest to impossible.
pub const Challenge = enum {
    /// A real browser may pass without help.
    automatic,
    /// Asks for a human once a real browser is shown it.
    interactive,
    /// No tier can pass: the address itself is refused.
    unsolvable,
};

pub const Verdict = struct {
    vendor: WafVendor = .none,
    challenge: Challenge = .automatic,
    /// Only names who guards the site. Nothing in the response is a check that a browser could pass,
    /// so a 429 with such a verdict is an ordinary rate limit.
    vendor_only: bool = false,

    pub fn blocked(self: Verdict) bool {
        return self.vendor != .none;
    }
};

const small_page_bytes = 32 * 1024;
const scan_limit_bytes = 256 * 1024;
/// Script of Cloudflare's challenge page. Once a browser has drawn that page it
/// is 45 KB, more than `small_page_bytes`. Pages served normally load
/// `scripts/jsd/` or `scripts/precursor/` from the same directory instead.
const cloudflare_challenge_script = "/orchestrate/chl_page/";
/// Holds the sum that Anubis has every visitor work out. Its page has a normal status, and the site may
/// put its own logo and text around it.
const anubis_challenge = "id=\"anubis_challenge\"";
/// Visible characters above which a page with a normal status has real content.
const max_text_normal_status = 600;
/// Visible characters above which a vendor's block sentence is only a quotation.
const max_text_block_sentence = 1500;

const Place = enum { title, markup, text };

const Weight = enum {
    /// Found only on challenge pages.
    challenge,
    /// Also found on protected pages that were served normally.
    suspicious_status_only,
    /// Says how hard a challenge is, not whose it is.
    detail,
};

const Marker = struct {
    vendor: WafVendor,
    place: Place,
    /// Lower case. Titles must start with it.
    needle: []const u8,
    weight: Weight = .challenge,
    challenge: Challenge = .automatic,
};

/// Earlier entries win when two vendors match.
const markers = [_]Marker{
    .{ .vendor = .google, .place = .text, .needle = "our systems have detected unusual traffic", .challenge = .unsolvable },
    .{ .vendor = .google, .place = .markup, .needle = "action=\"/sorry/", .challenge = .unsolvable },

    .{ .vendor = .cloudflare, .place = .markup, .needle = "_cf_chl_opt" },
    .{ .vendor = .cloudflare, .place = .markup, .needle = "id=\"challenge-error-text\"" },
    .{ .vendor = .cloudflare, .place = .markup, .needle = cloudflare_challenge_script },
    .{ .vendor = .cloudflare, .place = .title, .needle = "just a moment..." },
    .{ .vendor = .cloudflare, .place = .title, .needle = "attention required! | cloudflare" },
    .{ .vendor = .cloudflare, .place = .markup, .needle = "id=\"cf-error-details\"", .weight = .suspicious_status_only },
    .{ .vendor = .cloudflare, .place = .markup, .needle = "/cdn-cgi/challenge-platform/", .weight = .suspicious_status_only },
    // The site's own gate. Cloudflare's challenge page never writes this class, also once a browser has drawn it.
    .{ .vendor = .cloudflare, .place = .markup, .needle = "class=\"cf-turnstile", .weight = .suspicious_status_only, .challenge = .interactive },
    // This check always wants a click. Another browser is often let in without one.
    .{ .vendor = .cloudflare, .place = .markup, .needle = "ctype: 'interactive'", .weight = .detail, .challenge = .interactive },
    .{ .vendor = .cloudflare, .place = .markup, .needle = "ctype:'interactive'", .weight = .detail, .challenge = .interactive },

    .{ .vendor = .datadome, .place = .markup, .needle = "captcha-delivery.com" },
    .{ .vendor = .datadome, .place = .markup, .needle = "'rt':'c'", .weight = .detail, .challenge = .interactive },
    .{ .vendor = .datadome, .place = .markup, .needle = "'t':'bv'", .weight = .detail, .challenge = .unsolvable },

    .{ .vendor = .aws_waf, .place = .markup, .needle = "gokuprops" },
    .{ .vendor = .aws_waf, .place = .markup, .needle = "awswafintegration.savereferrer" },
    .{ .vendor = .aws_waf, .place = .markup, .needle = "awswaf.com", .weight = .suspicious_status_only },
    .{ .vendor = .aws_waf, .place = .markup, .needle = "awswafcaptcha.rendercaptcha", .weight = .detail, .challenge = .interactive },

    .{ .vendor = .perimeterx, .place = .markup, .needle = "px-captcha", .challenge = .interactive },
    .{ .vendor = .perimeterx, .place = .markup, .needle = "captcha.px-cdn.net", .challenge = .interactive },
    .{ .vendor = .perimeterx, .place = .markup, .needle = "captcha.px-cloud.net", .challenge = .interactive },
    .{ .vendor = .perimeterx, .place = .markup, .needle = "client.perimeterx.net", .weight = .suspicious_status_only },
    .{ .vendor = .perimeterx, .place = .markup, .needle = "_pxappid", .weight = .suspicious_status_only },

    .{ .vendor = .incapsula, .place = .text, .needle = "incapsula incident id" },
    .{ .vendor = .incapsula, .place = .markup, .needle = "/_incapsula_resource?swudnsai" },
    .{ .vendor = .incapsula, .place = .markup, .needle = "/_incapsula_resource", .weight = .suspicious_status_only },

    .{ .vendor = .akamai, .place = .text, .needle = "errors.edgesuite.net" },
    .{ .vendor = .akamai, .place = .text, .needle = "errors&#46;edgesuite&#46;net" },
    .{ .vendor = .akamai, .place = .markup, .needle = "sec-if-cpt-container" },
    .{ .vendor = .akamai, .place = .markup, .needle = "/_sec/cp_challenge/" },
    .{ .vendor = .akamai, .place = .markup, .needle = "bm-verify=" },
    .{ .vendor = .akamai, .place = .text, .needle = "reference&#32;&#35;", .weight = .suspicious_status_only },
    .{ .vendor = .akamai, .place = .text, .needle = "reference #18.", .weight = .suspicious_status_only },

    .{ .vendor = .anubis, .place = .markup, .needle = anubis_challenge },

    .{ .vendor = .vercel, .place = .title, .needle = "vercel security checkpoint" },
    .{ .vendor = .vercel, .place = .markup, .needle = "/.well-known/vercel/security/" },
};

comptime {
    @setEvalBranchQuota(10_000);
    for (markers) |m| for (m.needle) |c| std.debug.assert(c == std.ascii.toLower(c));
}

const Hits = std.StaticBitSet(markers.len);

pub fn detect(response: HttpResponse) Verdict {
    if (isGoogleSorryUrl(response.final_url)) return .{ .vendor = .google, .challenge = .unsolvable };

    const headers: Headers = .last(response.headers_raw);
    const from_headers = headerVerdict(response.status, headers);
    const suspicious = isSuspiciousStatus(response.status);

    const body = response.body[0..@min(response.body.len, scan_limit_bytes)];
    const large = response.body.len >= small_page_bytes;
    if (!from_headers.blocked() and !suspicious) {
        if (!mayBeHtml(response.content_type)) return .{};
        if (large and text_scan.find(body, cloudflare_challenge_script) == null) return .{};
    }

    // Nearly every page is done here. Only Anubis is looked for in a longer text.
    if (!from_headers.blocked() and !suspicious and showsText(body, max_text_normal_status) and !contains(body, anubis_challenge)) return .{};

    const page = scan(body);
    if (!from_headers.blocked() and !suspicious) {
        if (page.text_chars > max_text_normal_status and !page.has(anubis_challenge)) return .{};
        // The script's name may only be quoted there, next to another vendor's marker.
        if (large and !page.has(cloudflare_challenge_script)) return .{};
    }

    var verdict: Verdict = if (from_headers.blocked())
        from_headers
    else
        .{ .vendor = vendorFromMarkers(page, suspicious) orelse return .{}, .vendor_only = true };

    for (markers, 0..) |m, i| {
        if (m.vendor != verdict.vendor or !page.shows(i)) continue;
        if (@backingInt(m.challenge) > @backingInt(verdict.challenge)) verdict.challenge = m.challenge;
        // Whoever says how a check is passed is showing one.
        if (m.weight != .suspicious_status_only or m.challenge != .automatic) verdict.vendor_only = false;
    }
    return verdict;
}

fn vendorFromMarkers(page: Page, suspicious: bool) ?WafVendor {
    for (markers, 0..) |m, i| {
        if (!page.shows(i)) continue;
        switch (m.weight) {
            .challenge => return m.vendor,
            .suspicious_status_only => if (suspicious) return m.vendor,
            .detail => {},
        }
    }
    return null;
}

/// Statuses that WAFs answer a challenge or block with.
fn isSuspiciousStatus(status: u16) bool {
    return switch (status) {
        202, 403, 405, 429, 503 => true,
        else => false,
    };
}

pub fn mayBeHtml(content_type: []const u8) bool {
    return content_type.len == 0 or contains(content_type, "html");
}

fn isGoogleSorryUrl(url: []const u8) bool {
    const uri = std.Uri.parse(url) catch return false;
    const host = (uri.host orelse return false).percent_encoded;
    const path = uri.path.percent_encoded;
    const google = std.ascii.startsWithIgnoreCase(host, "google.") or contains(host, ".google.");
    return google and (std.mem.startsWith(u8, path, "/sorry/") or std.mem.eql(u8, path, "/sorry"));
}

// Headers

pub const Headers = struct {
    raw: []const u8,

    /// Keeps only the final response when `raw` holds one block per redirect.
    pub fn last(raw: []const u8) Headers {
        var start: usize = 0;
        var pos: usize = 0;
        while (text_scan.findPos(raw, pos, "HTTP/")) |at| : (pos = at + 1) {
            if (at == 0 or raw[at - 1] == '\n') start = at;
        }
        return .{ .raw = raw[start..] };
    }

    pub fn get(self: Headers, name: []const u8) ?[]const u8 {
        var it = self.iterate();
        while (it.next()) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    const Match = union(enum) { present, equals: []const u8, contains: []const u8 };

    fn has(self: Headers, name: []const u8, match: Match) bool {
        var it = self.iterate();
        while (it.next()) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            const ok = switch (match) {
                .present => h.value.len > 0,
                .equals => |v| std.ascii.eqlIgnoreCase(h.value, v),
                .contains => |v| contains(h.value, v),
            };
            if (ok) return true;
        }
        return false;
    }

    fn hasPrefix(self: Headers, prefix: []const u8) bool {
        var it = self.iterate();
        while (it.next()) |h| if (std.ascii.startsWithIgnoreCase(h.name, prefix)) return true;
        return false;
    }

    fn setsCookie(self: Headers, name: []const u8) bool {
        var it = self.iterate();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "set-cookie") and std.ascii.startsWithIgnoreCase(h.value, name)) return true;
        }
        return false;
    }

    fn iterate(self: Headers) Iterator {
        return .{ .lines = std.mem.splitScalar(u8, self.raw, '\n') };
    }

    const Iterator = struct {
        lines: std.mem.SplitIterator(u8, .scalar),

        fn next(self: *Iterator) ?struct { name: []const u8, value: []const u8 } {
            while (self.lines.next()) |line| {
                const name, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
                return .{ .name = std.mem.trim(u8, name, " \t"), .value = std.mem.trim(u8, value, " \t\r") };
            }
            return null;
        }
    };
};

fn headerVerdict(status: u16, h: Headers) Verdict {
    if (h.has("cf-mitigated", .{ .equals = "challenge" })) return .{ .vendor = .cloudflare };
    if (h.has("x-amzn-waf-action", .{ .equals = "captcha" })) return .{ .vendor = .aws_waf, .challenge = .interactive };
    if (h.has("x-amzn-waf-action", .present)) return .{ .vendor = .aws_waf };
    if (h.has("x-vercel-mitigated", .present)) return .{ .vendor = .vercel };

    // Protected sites send the headers below with normal pages too, so they
    // only name the vendor of a refusal.
    switch (status) {
        403, 405, 429 => {},
        else => return .{},
    }
    if (h.hasPrefix("x-datadome") or h.hasPrefix("x-dd-") or h.setsCookie("datadome=")) return .{ .vendor = .datadome, .vendor_only = true };
    if (h.hasPrefix("x-px-") or h.setsCookie("_px")) return .{ .vendor = .perimeterx, .vendor_only = true };
    if (h.has("x-iinfo", .present) or h.has("x-cdn", .{ .contains = "imperva" }) or
        h.has("x-cdn", .{ .contains = "incapsula" }) or h.setsCookie("incap_ses_") or h.setsCookie("visid_incap_"))
        return .{ .vendor = .incapsula, .vendor_only = true };
    if (h.has("server", .{ .contains = "akamai" }) or h.setsCookie("_abck=") or h.setsCookie("ak_bmsc=") or h.setsCookie("bm_sz="))
        return .{ .vendor = .akamai, .vendor_only = true };
    return .{};
}

// Body

const Page = struct {
    hits: Hits = .empty,
    text_chars: usize = 0,

    fn mark(self: *Page, place: Place, bytes: []const u8) void {
        for (markers, 0..) |m, i| {
            if (m.place != place or self.hits.isSet(i)) continue;
            const hit = switch (place) {
                .title => std.ascii.startsWithIgnoreCase(std.mem.trim(u8, bytes, &std.ascii.whitespace), m.needle),
                .markup, .text => contains(bytes, m.needle),
            };
            if (hit) self.hits.set(i);
        }
    }

    /// Whether marker `i` counts. A vendor's sentence in a long text is only a quotation.
    fn shows(self: Page, i: usize) bool {
        return self.hits.isSet(i) and (markers[i].place != .text or self.text_chars <= max_text_block_sentence);
    }

    fn has(self: Page, comptime needle: []const u8) bool {
        const index = comptime for (markers, 0..) |m, i| {
            if (std.mem.eql(u8, m.needle, needle)) break i;
        } else @compileError("not a marker: " ++ needle);
        return self.hits.isSet(index);
    }

    fn addText(self: *Page, bytes: []const u8) void {
        self.mark(.text, bytes);
        self.text_chars += textChars(bytes);
    }
};

/// Whether the page shows more than `enough` characters of text, as `Page.text_chars` counts them.
fn showsText(html: []const u8, enough: usize) bool {
    var chars: usize = 0;
    var segments: Segments = .{ .html = html };
    while (segments.next()) |segment| if (segment == .text) {
        chars += textChars(segment.text);
        if (chars > enough) return true;
    };
    return false;
}

fn textChars(bytes: []const u8) usize {
    var chars: usize = 0;
    for (bytes) |c| chars += @intFromBool(c & 0xC0 != 0x80 and !std.ascii.isWhitespace(c));
    return chars;
}

fn scan(html: []const u8) Page {
    var page: Page = .{};
    var segments: Segments = .{ .html = html };
    while (segments.next()) |segment| switch (segment) {
        .text => |text| page.addText(text),
        .tag => |tag| page.mark(.markup, tag),
        .raw => |raw| switch (raw.element) {
            .title => page.mark(.title, raw.content),
            .script => if (!isDataScript(raw.tag, raw.content)) page.mark(.markup, raw.content),
            .style, .textarea => {},
        },
    };
    return page;
}

/// Splits HTML into tags, the text between them, and the content of raw elements, which comes right
/// after its tag. Leaves comments out and tolerates truncated input.
pub const Segments = struct {
    html: []const u8,
    pos: usize = 0,
    /// The opening tag that `next` returned last, when a raw element's content follows it.
    raw: ?struct { element: RawElement, tag: []const u8 } = null,

    pub const Segment = union(enum) {
        text: []const u8,
        tag: []const u8,
        raw: struct { element: RawElement, tag: []const u8, content: []const u8 },
    };

    pub fn next(self: *Segments) ?Segment {
        const html = self.html;
        if (self.raw) |raw| {
            self.raw = null;
            const start = self.pos;
            self.pos = std.ascii.findIgnoreCasePos(html, start, raw.element.closeTag()) orelse html.len;
            return .{ .raw = .{ .element = raw.element, .tag = raw.tag, .content = html[start..self.pos] } };
        }
        while (self.pos < html.len) {
            const start = self.pos;
            const lt = std.mem.findScalarPos(u8, html, start, '<') orelse html.len;
            if (lt > start) {
                self.pos = lt;
                return .{ .text = html[start..lt] };
            }
            const rest = html[lt..];
            if (std.mem.startsWith(u8, rest, "<!--")) {
                self.pos = if (text_scan.findPos(html, lt + 4, "-->")) |end| end + 3 else html.len;
                continue;
            }
            if (rest.len < 2 or !(std.ascii.isAlphabetic(rest[1]) or rest[1] == '/' or rest[1] == '!' or rest[1] == '?')) {
                self.pos = lt + 1;
                return .{ .text = rest[0..1] };
            }
            self.pos = tagEnd(html, lt);
            const tag = html[lt..self.pos];
            if (RawElement.of(tag)) |element| self.raw = .{ .element = element, .tag = tag };
            return .{ .tag = tag };
        }
        return null;
    }
};

/// Elements whose content is not parsed as tags.
const RawElement = enum {
    title,
    script,
    style,
    textarea,

    fn of(tag: []const u8) ?RawElement {
        const tag_name = tagName(tag);
        inline for (@typeInfo(RawElement).@"enum".field_names) |name| {
            if (std.ascii.eqlIgnoreCase(tag_name, name)) return @field(RawElement, name);
        }
        return null;
    }

    fn closeTag(self: RawElement) []const u8 {
        return switch (self) {
            inline else => |e| "</" ++ @tagName(e),
        };
    }
};

/// The name in an opening tag. Empty for a closing tag, which starts with a slash.
pub fn tagName(tag: []const u8) []const u8 {
    return tag[1 .. std.mem.findAnyPos(u8, tag, 1, " \t\r\n/>") orelse tag.len];
}

/// Page data (JSON, React Server Components) may quote an article's text.
fn isDataScript(tag: []const u8, content: []const u8) bool {
    return contains(tag, "json") or contains(content, "__next_f");
}

/// Index just past the `>` that closes the tag, ignoring `>` inside quotes.
fn tagEnd(html: []const u8, start: usize) usize {
    var quote: u8 = 0;
    for (html[start..], start..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else switch (c) {
            '"', '\'' => quote = c,
            '>' => return i + 1,
            else => {},
        }
    }
    return html.len;
}

/// `needle` must be lower case.
fn contains(haystack: []const u8, needle: []const u8) bool {
    return text_scan.findIgnoreCasePos(haystack, 0, needle) != null;
}

// Tests

const testing = std.testing;

fn respond(status: u16, headers: []const u8, body: []const u8) HttpResponse {
    return .{
        .status = status,
        .final_url = "https://example.com/page",
        .content_type = "text/html; charset=utf-8",
        .headers_raw = headers,
        .body = body,
        .elapsed_ms = 1,
    };
}

fn expectVerdict(vendor: WafVendor, challenge: Challenge, response: HttpResponse) !void {
    const verdict = detect(response);
    try testing.expectEqual(vendor, verdict.vendor);
    try testing.expectEqual(challenge, verdict.challenge);
}

test "real challenge pages are attributed to their vendor" {
    const Case = struct { WafVendor, Challenge, u16, []const u8, []const u8 };
    const cases = [_]Case{
        .{ .cloudflare, .automatic, 403, "HTTP/2 403\r\ncf-mitigated: challenge\r\nserver: cloudflare\r\n", "" },
        .{ .cloudflare, .automatic, 200, "", "<html><head><title>Just a moment...</title></head><body><script>window._cf_chl_opt={cType:'managed'}</script></body></html>" },
        .{ .cloudflare, .automatic, 403, "server: cloudflare\r\n", "<title>Attention Required! | Cloudflare</title><div id=\"cf-error-details\">Sorry, you have been blocked</div>" },
        .{ .cloudflare, .interactive, 403, "cf-mitigated: challenge\r\n", "<title>Just a moment...</title><script>window._cf_chl_opt = {cvId: '3',cType: 'interactive'}</script>" },
        .{ .cloudflare, .automatic, 403, "cf-mitigated: challenge\r\n", "<title>Just a moment...</title><script>window._cf_chl_opt = {cvId: '3',cType: 'non-interactive'}</script>" },
        // Once drawn, the managed page loads Turnstile itself. It may still pass without a click.
        .{ .cloudflare, .automatic, 403, "", "<title>Just a moment...</title><script>window._cf_chl_opt={cType: 'managed'}</script>" ++
            "<script src=\"https://challenges.cloudflare.com/turnstile/v0/b/1/api.js\"></script><input type=hidden name=\"cf-turnstile-response\">" },
        .{ .cloudflare, .interactive, 403, "", "<h1>One more step</h1><form><div class=\"cf-turnstile\" data-sitekey=\"0x\"></div></form>" },
        .{ .datadome, .automatic, 403, "X-DataDome: protected\r\n", "<script>var dd={'rt':'i','cid':'x','host':'geo.captcha-delivery.com'}</script>" },
        .{ .datadome, .interactive, 403, "x-datadome: protected\r\n", "<script>var dd={'rt':'c','cid':'x','t':'fe','host':'geo.captcha-delivery.com'}</script>" },
        .{ .datadome, .unsolvable, 403, "x-datadome: protected\r\n", "<script>var dd={'rt':'c','cid':'x','t':'bv','host':'geo.captcha-delivery.com'}</script>" },
        .{ .akamai, .automatic, 403, "Server: AkamaiGHost\r\n", "<title>Access Denied</title>" },
        .{ .akamai, .automatic, 403, "", "<title>Access Denied</title><h1>Access Denied</h1>Reference&#32;&#35;18&#46;abc<p>https&#58;&#47;&#47;errors&#46;edgesuite&#46;net&#47;18" },
        .{ .akamai, .automatic, 200, "", "<div id=\"sec-if-cpt-container\"></div>" },
        .{ .perimeterx, .interactive, 403, "", "<div id=\"px-captcha\"></div>" },
        .{ .perimeterx, .automatic, 403, "x-px-blocked: 1\r\n", "denied" },
        .{ .aws_waf, .automatic, 202, "x-amzn-waf-action: challenge\r\n", "" },
        .{ .aws_waf, .interactive, 405, "x-amzn-waf-action: captcha\r\n", "" },
        .{ .aws_waf, .automatic, 202, "", "<script src=\"https://abc.token.awswaf.com/x/challenge.js\"></script>" },
        .{ .incapsula, .automatic, 200, "", "<body>Request unsuccessful. Incapsula incident ID: 42</body>" },
        .{ .vercel, .automatic, 429, "x-vercel-mitigated: challenge\r\n", "" },
        .{ .anubis, .automatic, 200, "", "<title>Making sure you&#39;re not a bot!</title><script id=\"anubis_challenge\" type=\"application/json\">{}</script><p>" ++ @as([700]u8, @splat('a')) },
        .{ .vercel, .automatic, 200, "", "<title>Vercel Security Checkpoint</title><p>We're verifying your browser" },
        .{ .google, .unsolvable, 429, "", "<form action=\"/sorry/index\"></form>Our systems have detected unusual traffic from your computer network." },
    };
    for (cases) |c| {
        expectVerdict(c[0], c[1], respond(c[2], c[3], c[4])) catch |err| {
            std.debug.print("case: {t} {d} {s}\n", .{ c[0], c[2], c[4] });
            return err;
        };
    }
}

test "google sorry redirect is recognised by its URL, on google hosts only" {
    var r = respond(200, "", "");
    r.final_url = "https://www.google.com/sorry/index?continue=x";
    try expectVerdict(.google, .unsolvable, r);
    r.final_url = "https://example.com/sorry/index";
    try expectVerdict(.none, .automatic, r);
}

/// Every marker of every vendor, as a security article would write it.
const quoted_markers = blk: {
    var s: []const u8 = "<p>captcha, bot, blocked, verify you are human, press &amp; hold, access denied, datadome, perimeterx, imperva";
    for (markers) |m| s = s ++ " " ++ m.needle;
    break :blk s ++ "</p>";
};

test "HTTP 200 articles about WAFs are never blocked" {
    const gpa = testing.allocator;
    const filler = "<p>This paragraph explains how bot management works in ordinary prose.</p>\n";
    for ([_]usize{ 10, 120, 500, 5000 }) |paragraphs| {
        for ([_][]const u8{ "", "server: cloudflare\r\ncf-ray: 1\r\n", "x-datadome: protected\r\n", "x-px-vid: 1\r\nset-cookie: _abck=1\r\n" }) |headers| {
            var body: std.ArrayList(u8) = .empty;
            defer body.deinit(gpa);
            try body.appendSlice(gpa, "<html><head><title>How px-captcha and Cloudflare work</title></head><body><article>");
            try body.appendSlice(gpa, quoted_markers);
            for (0..paragraphs) |_| try body.appendSlice(gpa, filler);
            // Protected sites load these on every normal page.
            try body.appendSlice(gpa, "</article><script src=\"https://client.perimeterx.net/a/main.min.js\"></script>" ++
                "<script src=\"/cdn-cgi/challenge-platform/scripts/jsd/main.js\"></script><div id=\"px-captcha\"></div></body></html>");
            try expectVerdict(.none, .automatic, respond(200, headers, body.items));
        }
    }
}

test "short normal pages with protection scripts are not blocked" {
    const pages = [_][]const u8{
        "<title>Shop</title><div id=root></div><script src=\"https://client.perimeterx.net/a/main.min.js\"></script>",
        "<title>Log in</title><form><div class=\"cf-turnstile\"></div><div class=\"g-recaptcha\"></div></form>",
        "<title>App</title><script src=\"/_Incapsula_Resource?SWJIYLWA=1\"></script><script src=\"https://x.token.awswaf.com/challenge.js\"></script>",
        "<title>Tip</title><pre>&lt;div id=\"px-captcha\"&gt; captcha.px-cdn.net _cf_chl_opt</pre>",
        "<title>Post</title><script type=\"application/json\">{\"text\":\"px-captcha _cf_chl_opt\"}</script>",
        "<title>Post</title><script>self.__next_f.push([1,\"captcha-delivery.com px-captcha\"])</script>",
        "<title>Post</title><!-- px-captcha --><style>#px-captcha{}</style>",
    };
    for (pages) |body| try expectVerdict(.none, .automatic, respond(200, "x-datadome: protected\r\n", body));
}

test "a large page with a normal status is not blocked even when its text is rendered later" {
    const code: [small_page_bytes]u8 = @splat('x');
    const app = "<title>App</title><div id=\"px-captcha\"></div><script>" ++ code ++ "</script>";
    try expectVerdict(.none, .automatic, respond(200, "", app));
}

test "a Cloudflare challenge with status 200 is found at any size, and its lookalikes are not" {
    const gpa = testing.allocator;
    const drawn = "<title>しばらくお待ちください...</title><h2>Performing security verification</h2>" ++
        "<p>This website uses a security service to protect against malicious bots.</p>" ++
        "<script src=\"/cdn-cgi/challenge-platform/h/g/orchestrate/chl_page/v1?ray=0\"></script>";
    const normal = "<title>Medium</title><h2>Human stories &amp; ideas</h2><a>Start reading</a>" ++
        "<script src=\"/cdn-cgi/challenge-platform/scripts/precursor/main.js?ray=0\"></script>" ++
        "<script src=\"/cdn-cgi/challenge-platform/scripts/jsd/main.js\"></script>";
    const widget = "<title>nowsecure.nl</title><h1>NOWSECURE</h1><div class=\"cf-turnstile\" data-sitekey=\"3x\"></div>" ++
        "<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js\"></script>";
    const quoted = "<title>Post</title><pre>/cdn-cgi/challenge-platform/h/g/orchestrate/chl_page/v1</pre><div id=\"px-captcha\"></div>";
    const padding: [small_page_bytes]u8 = @splat('x');
    for ([_]struct { WafVendor, []const u8 }{ .{ .cloudflare, drawn }, .{ .none, normal }, .{ .none, widget } }) |case| {
        for ([_][]const u8{ "", &padding }) |pad| {
            const body = try std.mem.concat(gpa, u8, &.{ case[1], "<style>", pad, "</style>" });
            defer gpa.free(body);
            try expectVerdict(case[0], .automatic, respond(200, "server: cloudflare\r\n", body));
        }
    }
    try expectVerdict(.none, .automatic, respond(200, "", quoted ++ "<style>" ++ padding ++ "</style>"));
    const article = try std.mem.concat(gpa, u8, &.{ drawn, "<p>", padding[0..max_text_normal_status], "</p>" });
    defer gpa.free(article);
    try expectVerdict(.none, .automatic, respond(200, "", article));
}

test "a refused page needs a vendor marker, not just the word captcha" {
    try expectVerdict(.none, .automatic, respond(403, "", "<title>Forbidden</title><p>captcha px-captcha bot blocked"));
}

test "a check is told from a refusal that only names its vendor" {
    for ([_]struct { bool, u16, []const u8, []const u8 }{
        .{ false, 429, "cf-mitigated: challenge\r\n", "" },
        .{ false, 429, "x-vercel-mitigated: challenge\r\n", "" },
        .{ false, 429, "", "<title>Just a moment...</title><script>_cf_chl_opt</script>" },
        .{ false, 429, "x-datadome: protected\r\n", "<script>var dd={'rt':'i','host':'geo.captcha-delivery.com'}</script>" },
        .{ false, 403, "", "<div class=\"cf-turnstile\"></div>" },
        .{ true, 429, "", "<title>Access denied</title><div id=\"cf-error-details\">You are being rate limited</div>" },
        .{ true, 429, "x-datadome: protected\r\n", "Too many requests" },
        .{ true, 429, "server: AkamaiGHost\r\n", "" },
    }) |case| {
        const vendor_only, const status, const headers, const body = case;
        const verdict = detect(respond(status, headers, body));
        errdefer std.debug.print("{d} {s}{s}\n", .{ status, headers, body });
        try testing.expect(verdict.blocked());
        try testing.expectEqual(vendor_only, verdict.vendor_only);
    }
}

test "non-HTML bodies are not scanned on a normal status" {
    var r = respond(200, "", "<div id=\"px-captcha\"></div>");
    r.content_type = "text/markdown";
    try expectVerdict(.none, .automatic, r);
}

test "only the last header block of a redirect chain counts" {
    const chain = "HTTP/1.1 302 Found\r\ncf-mitigated: challenge\r\n\r\nHTTP/2 200\r\ncontent-type: text/html\r\n\r\n";
    try expectVerdict(.none, .automatic, respond(200, chain, "<p>hello</p>"));
}

test "every truncation of a page is scanned safely" {
    const html = "<!doctype html><title>Just a moment...</title><!-- c --><a href='x>y'>1 < 2</a><script>_cf_chl_opt</script><style>x</style>";
    for (0..html.len + 1) |n| _ = detect(respond(200, "HTTP/", html[0..n]));
}
