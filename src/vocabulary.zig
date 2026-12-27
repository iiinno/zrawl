//! What the class and id values of a page say.
//!
//! The extractor asks about a dozen vocabularies for each value, and a page repeats the same few values
//! on most of its elements. So a value is read once, for all vocabularies together, and the answer is kept.

const std = @import("std");
const names = @import("names.zig");
const scan = @import("scan.zig");

/// The vocabularies. The words of a value are the runs of letters and digits, cut where a capital begins:
/// `siteNav main-menu` gives `site`, `nav`, `main`, `menu`. Classes such as `has-sidebar` describe the page
/// around the thing they name and give no words.
pub const Set = enum(u6) {
    callout,
    /// Classes of what surrounds the posts of a thread.
    thread,
    /// Classes of what surrounds the description of a product.
    shop,
    /// Those of them that hold what customers wrote.
    review,
    /// Reviews that the shop has picked for the page.
    testimonial,
    /// Classes of the controls and columns around a list of products.
    list,
    /// Classes of the lines with the author and the date, also inside the text.
    stamp,
    byline,
    panel,
    modal,
    window,
    /// The same as `window` over the whole page. An `overlay` inside an article is on a picture.
    cover,
    gutter,
    caption,
    reference,
    // Kinds of boilerplate, see `Noise` in `extract.zig`.
    links,
    footer,
    teasers,
    share,
    companion,
    comments,
    control,
    banner,
    unseen,
    /// A `promo-bar` runs across the top of every page.
    bar,
    /// A word of `banner` other than `modal`, and other than `promo`.
    banner_but_modal,
    banner_but_promo,
    /// `article-body`, `entry-content` or `storyBody` name the text of an article.
    text_body,

    // What `metadata.zig` counts. Here a word is a run of letters only: `post12` has `post`.
    names_forum,
    names_thread,
    post,
    post_part,
    product,
    product_part,
    manual,
    cart,
};

pub const Facts = struct {
    bits: u64 = 0,

    pub fn has(self: Facts, set: Set) bool {
        return self.bits & bit(set) != 0;
    }
};

fn bit(set: Set) u64 {
    return @as(u64, 1) << @backingInt(set);
}

const vocabularies = .{
    .{ Set.callout, .{ "note", "tip", "warning", "callout", "admonition", "caution", "important", "alert" } },
    .{ Set.thread, .{ "signature", "sig", "avatar", "badge", "badges", "flair", "jumpbox", "teaser", "guest", "similar", "notice", "crumbs", "extras", "pairs", "toolbar", "likes", "reactions", "postprofile", "muted" } },
    .{ Set.shop, .{ "review", "reviews", "rating", "ratings", "feedback", "upsell", "upsells", "teaser", "teasers", "related", "recommendations", "recommended", "crosssell", "similar", "filter", "filters", "tooltip", "flyout", "yotpo", "okendo", "testimonials", "viewed", "disclaimer", "disclaimers", "carousel", "legal", "newsletter", "quantity" } },
    .{ Set.review, .{ "review", "reviews", "feedback", "testimonials" } },
    .{ Set.testimonial, .{ "testimonial", "testimonials" } },
    .{ Set.list, .{ "review", "reviews", "filter", "filters", "facet", "facets", "toolbar", "sorting", "quickview", "wishlist", "swatch", "swatches", "refinement", "refinements", "tooltip" } },
    .{ Set.stamp, .{ "byline", "timestamp", "dateline" } },
    .{ Set.byline, .{ "byline", "author", "authors", "date", "dateline", "published", "time", "meta", "updated", "timestamp", "datetime" } },
    .{ Set.panel, .{ "accordion", "accordian", "collapse", "collapsible", "faq", "faqs", "answer", "tab", "tabs", "tabpanel", "expander", "expandable", "toggle", "panel", "readmore" } },
    .{ Set.modal, .{ "modal", "popup", "dialog", "overlay", "lightbox", "cookie", "cookies", "consent", "login", "signin", "signup", "newsletter", "menu", "nav", "search", "cart", "tooltip" } },
    .{ Set.window, .{ "modal", "popup", "lightbox" } },
    .{ Set.cover, .{ "modal", "popup", "lightbox", "overlay" } },
    .{ Set.gutter, .{ "gutter", "linenos", "lineno", "linenumber", "linenumbers", "copy", "copybtn" } },
    .{ Set.caption, .{ "caption", "figcaption" } },
    .{ Set.reference, .{"reference"} },
    .{ Set.bar, .{"bar"} },
    .{ Set.links, .{ "nav", "navbar", "navigation", "menu", "submenu", "megamenu", "sidebar", "sidenav", "topbar", "masthead", "toc", "tableofcontents", "breadcrumb", "breadcrumbs", "pagination", "pager", "sitemap", "skip", "skiplink", "navbox", "banner" } },
    .{ Set.footer, .{"footer"} },
    .{ Set.teasers, .{ "related", "recommended", "recommend", "recommendations", "trending", "popular" } },
    .{ Set.share, .{ "share", "sharing", "social", "sns" } },
    .{ Set.companion, .{ "bio", "biography", "authorbox", "tags", "taglist", "recirculation", "recirc", "relatedposts", "outbrain", "taboola", "sharedaddy", "caption", "credit" } },
    .{ Set.comments, .{ "comment", "comments", "commentlist", "respond", "disqus" } },
    .{ Set.control, .{ "editsection", "votecell", "voting" } },
    .{ Set.banner, .{ "cookie", "cookies", "cookiebanner", "consent", "gdpr", "onetrust", "cookiebot", "ad", "ads", "advert", "advertisement", "adsbygoogle", "sponsored", "promo", "popup", "modal", "newsletter", "subscribe", "paywall" } },
    .{ Set.banner_but_modal, .{ "cookie", "cookies", "cookiebanner", "consent", "gdpr", "onetrust", "cookiebot", "ad", "ads", "advert", "advertisement", "adsbygoogle", "sponsored", "promo", "popup", "newsletter", "subscribe", "paywall" } },
    .{ Set.banner_but_promo, .{ "cookie", "cookies", "cookiebanner", "consent", "gdpr", "onetrust", "cookiebot", "ad", "ads", "advert", "advertisement", "adsbygoogle", "sponsored", "popup", "modal", "newsletter", "subscribe", "paywall" } },
};

const letter_vocabularies = .{
    .{ Set.names_forum, .{ "discussion", "discourse", "xenforo" } },
    .{ Set.names_thread, .{ "forum", "thread", "topic" } },
    .{ Set.post, .{ "post", "reply", "message", "answer", "topic" } },
    .{ Set.post_part, .{ "body", "content", "text", "post", "message", "reply", "answer" } },
    .{ Set.product, .{ "product", "products", "item" } },
    .{ Set.product_part, .{ "card", "tile", "item", "grid", "miniature", "list" } },
    .{ Set.manual, .{ "docs", "doc", "sphinxsidebar", "documentation", "toctree" } },
};

/// Whole classes, for screen readers or for paper only.
const unseen_classes = [_][]const u8{ "sr-only", "visually-hidden", "visuallyhidden", "screen-reader-text", "sronly", "print-header", "print-only", "printonly", "visible-print-block", "d-print-block" };

const cart_marks = [_][]const u8{ "add-to-cart", "add_to_cart", "addtocart", "AddToCart", "add-to-bag", "add-to-basket", "buy-now", "buynow" };

/// The words that make a `text_body`, in the same table as the vocabularies.
const kind_bit = 1 << 63;
const part_bit = 1 << 62;
const body_roles = .{
    .{ kind_bit, .{ "article", "entry", "post", "story" } },
    .{ part_bit, .{ "body", "content", "text" } },
    .{ bit(.text_body), .{ "articlebody", "articlecontent", "articletext", "storybody", "postbody", "postcontent" } },
};

const longest_word = 16;

/// The lower-case letters and digits of a word as one number.
fn wordKey(word: []const u8) u128 {
    const small: u128 = @bitCast(@as([longest_word]u8, @splat(0x20)));
    return names.keyOf(word) | small >> @intCast(8 * (longest_word - word.len));
}

fn slotOf(key: u128) usize {
    const half: u64 = @as(u64, @truncate(key)) ^ std.math.rotl(u64, @as(u64, @truncate(key >> 64)), 23);
    return @intCast(half *% 0x9E37_79B9_7F4A_7C15 >> (64 - 10));
}

/// Every word of the vocabularies with the bits of those that have it.
fn Table(comptime sources: anytype) type {
    return struct {
        const slots = 1 << 10;
        const built: struct { [slots]u128, [slots]u64, [32]u32 } = build: {
            @setEvalBranchQuota(2_000_000);
            var k: [slots]u128 = @splat(0);
            var m: [slots]u64 = @splat(0);
            var l: [32]u32 = @splat(0);
            for (sources) |source| for (source[1]) |word| {
                const key = wordKey(word);
                var at = slotOf(key);
                while (k[at] != 0 and k[at] != key) at = (at + 1) % slots;
                k[at] = key;
                m[at] |= if (@TypeOf(source[0]) == Set) bit(source[0]) else source[0];
                l[word[0] & 0x1f] |= 1 << word.len;
            };
            break :build .{ k, m, l };
        };

        const keys = built[0];
        const masks = built[1];
        /// The lengths of the words that begin with a letter. Most words of a page are turned away here.
        const lengths = built[2];

        fn get(word: []const u8) u64 {
            if (lengths[word[0] & 0x1f] >> @intCast(word.len) & 1 == 0) return 0;
            const key = wordKey(word);
            var at = slotOf(key);
            while (keys[at] != key) : (at = (at + 1) % slots) if (keys[at] == 0) return 0;
            return masks[at];
        }
    };
}

const table = Table(vocabularies ++ body_roles ++ letter_vocabularies);

/// The bits that a run of letters can set, whatever is around it. The others need a whole word.
const letter_bits: u64 = bits: {
    var bits: u64 = 0;
    for (letter_vocabularies) |vocabulary| bits |= bit(vocabulary[0]);
    break :bits bits;
};

const Byte = enum { other, small, capital, digit };
const byte_kinds: [256]Byte = kinds: {
    var kinds: [256]Byte = @splat(.other);
    for ('a'..'z' + 1) |c| kinds[c] = .small;
    for ('A'..'Z' + 1) |c| kinds[c] = .capital;
    for ('0'..'9' + 1) |c| kinds[c] = .digit;
    break :kinds kinds;
};

fn isQualifier(word: []const u8) bool {
    for ([_][]const u8{ "has", "no", "with", "without", "js", "not", "hide" }) |q| if (std.mem.eql(u8, word, q)) return true;
    return false;
}

fn lettersIn(word: []const u8) u64 {
    var bits: u64 = 0;
    var start: usize = 0;
    for (0..word.len + 1) |i| if (i == word.len or byte_kinds[word[i]] == .digit) {
        if (i > start and i - start <= longest_word) bits |= table.get(word[start..i]);
        start = i + 1;
    };
    return bits & letter_bits;
}

/// What a value has said so far about the words of `text_body`, which may be in two classes: `article body`.
const Course = struct {
    after_kind: bool = false,
    has_words: bool = false,
    begins_with_part: bool = false,

    /// Takes in one word and returns the bits it adds.
    inline fn word(self: *Course, said: u64) u64 {
        self.begins_with_part = self.begins_with_part or !self.has_words and said & part_bit != 0;
        self.has_words = true;
        defer self.after_kind = said & kind_bit != 0;
        return said & ~(letter_bits | kind_bit | part_bit) | if (said & part_bit != 0 and self.after_kind) bit(.text_body) else 0;
    }
};

/// The answers for the classes seen last. A page puts the same few together in many ways.
const Class = struct { hash: u64 = 0, bits: u64 = 0, course: Course = .{} };
threadlocal var classes_kept: [1 << kept_bits]Class = @splat(.{});

fn read(value: []const u8) Facts {
    var bits: u64 = 0;
    var after_kind = false;
    var start: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (i += 16) {
        const block: @Vector(16, u8) = if (value.len - i >= 16) value[i..][0..16].* else @bitCast(names.keyOf(value[i..]));
        var spaces = Masks.within(block, '\t', 5) | Masks.within(block, ' ', 1);
        while (spaces != 0) : (spaces &= spaces - 1) {
            const end = i + @ctz(spaces);
            bits |= readClass(value[start..end], &after_kind);
            start = end + 1;
        }
    }
    return .{ .bits = bits | readClass(value[start..], &after_kind) };
}

fn readClass(class: []const u8, after_kind: *bool) u64 {
    if (class.len == 0) return 0;
    const hash = hashOf(class) | 1;
    const slot = &classes_kept[@intCast(hash >> (64 - kept_bits))];
    if (slot.hash != hash) {
        var course: Course = .{};
        const bits = if (class.len <= 64) readShort(class, &course) else readLong(class, &course);
        slot.* = .{ .hash = hash, .bits = bits, .course = course };
    }
    const joins = after_kind.* and slot.course.begins_with_part;
    if (slot.course.has_words) after_kind.* = slot.course.after_kind;
    return slot.bits | if (joins) bit(.text_body) else 0;
}

/// One bit for each byte of up to 64.
const Masks = struct {
    small: u64 = 0,
    capital: u64 = 0,
    digit: u64 = 0,
    space: u64 = 0,
    /// Of the letters that every one of `cart_marks` has.
    d: u64 = 0,
    u: u64 = 0,
    y: u64 = 0,

    fn of(value: []const u8) Masks {
        const Block = @Vector(16, u8);
        var masks: Masks = .{};
        var i: usize = 0;
        while (i < value.len) : (i += 16) {
            var bytes: [16]u8 = @splat(0);
            if (value.len - i >= 16) bytes = value[i..][0..16].* else for (value[i..], bytes[0 .. value.len - i]) |c, *b| {
                b.* = c;
            }
            const block: Block = bytes;
            const shift: u6 = @intCast(i);
            masks.small |= within(block, 'a', 26) << shift;
            masks.capital |= within(block, 'A', 26) << shift;
            masks.digit |= within(block, '0', 10) << shift;
            masks.space |= (within(block, '\t', 5) | within(block, ' ', 1)) << shift;
            masks.d |= within(block, 'd', 1) << shift;
            masks.u |= within(block, 'u', 1) << shift;
            masks.y |= within(block, 'y', 1) << shift;
        }
        return masks;
    }

    fn within(block: @Vector(16, u8), first: u8, count: u8) u64 {
        const hits: u16 = @bitCast(block -% @as(@Vector(16, u8), @splat(first)) < @as(@Vector(16, u8), @splat(count)));
        return hits;
    }
};

/// The first bit from `from` on, or `len`.
fn nextBit(mask: u64, from: usize, len: usize) usize {
    if (from >= 64) return len;
    return @min(from + @ctz(mask >> @intCast(from)), len);
}

fn readShort(value: []const u8, course: *Course) u64 {
    const masks: Masks = .of(value);
    const word_bytes = masks.small | masks.capital | masks.digit;
    const cuts = masks.capital & masks.small << 1;
    var starts = word_bytes & (~(word_bytes << 1) | cuts);
    const ends = ~word_bytes | cuts;
    const class_starts = ~masks.space & (masks.space << 1 | 1);
    var qualified_until: usize = 0;
    var bits: u64 = 0;
    while (starts != 0) : (starts &= starts - 1) {
        const start: usize = @ctz(starts);
        const end = nextBit(ends, start + 1, value.len);
        const word = value[start..end];
        if (class_starts >> @intCast(start) & 1 != 0 and end < value.len and value[end] == '-' and isQualifier(word))
            qualified_until = nextBit(masks.space, end, value.len);
        const has_digits = nextBit(masks.digit, start, value.len) < end;
        if (has_digits) bits |= lettersIn(word);
        if (word.len > longest_word) continue;
        const said = table.get(word);
        if (!has_digits) bits |= said & letter_bits;
        if (start < qualified_until) continue;
        bits |= course.word(said);
    }
    var classes = class_starts;
    while (classes != 0) : (classes &= classes - 1) {
        const start: usize = @ctz(classes);
        if (start >= value.len) break;
        switch (value[start]) {
            's', 'v', 'p', 'd' => bits |= unseenBit(value[start..nextBit(masks.space, start, value.len)]),
            else => {},
        }
    }
    // `padding` has the letters of `add-to-cart` too, but not what comes next.
    var pairs = masks.d & masks.d << 1;
    const says_add = while (pairs != 0) : (pairs &= pairs - 1) {
        const next: usize = @ctz(pairs) + 1;
        if (next < value.len) switch (value[next]) {
            '-', '_', 't', 'T' => break true,
            else => {},
        };
    } else false;
    if (says_add or masks.y & masks.u << 1 != 0) bits |= cartBit(value);
    return bits;
}

/// The same for a class of more than 64 bytes.
fn readLong(value: []const u8, course: *Course) u64 {
    var bits: u64 = 0;
    var in_qualified = false;
    var at: usize = 0;
    while (at < value.len) {
        const start = at;
        var before: Byte = .other;
        var has_digits = false;
        while (at < value.len) : (at += 1) {
            const kind = byte_kinds[value[at]];
            switch (kind) {
                .other => break,
                .capital => if (before == .small) break,
                .digit => has_digits = true,
                .small => {},
            }
            before = kind;
        }
        if (at == start) {
            at += 1;
            continue;
        }
        const word = value[start..at];
        if (start == 0 and at < value.len and value[at] == '-' and isQualifier(word)) in_qualified = true;
        if (has_digits) bits |= lettersIn(word);
        if (word.len > longest_word) continue;
        const said = table.get(word);
        if (!has_digits) bits |= said & letter_bits;
        if (in_qualified) continue;
        bits |= course.word(said);
    }
    return bits | cartBit(value);
}

fn unseenBit(class: []const u8) u64 {
    for (unseen_classes) |unseen| if (std.mem.eql(u8, class, unseen)) return bit(.unseen);
    return 0;
}

fn cartBit(value: []const u8) u64 {
    for (cart_marks) |mark| if (scan.find(value, mark) != null) return bit(.cart);
    return 0;
}

/// The answers for the values seen last, by their hash. Pages of one site share them.
const Kept = struct { hash: u64 = 0, facts: Facts = .{} };
const kept_bits = 11;
threadlocal var kept: [1 << kept_bits]Kept = @splat(.{});

pub fn of(value: []const u8) Facts {
    if (value.len == 0) return .{};
    const hash = hashOf(value) | 1;
    const slot = &kept[@intCast(hash >> (64 - kept_bits))];
    if (slot.hash != hash) slot.* = .{ .hash = hash, .facts = read(value) };
    return slot.facts;
}

fn hashOf(value: []const u8) u64 {
    var sum: u64 = value.len;
    var rest = value;
    while (rest.len > 16) : (rest = rest[16..]) sum = mixed(sum ^ word64(rest[0..8]), word64(rest[8..16]));
    if (rest.len >= 8) return mixed(sum ^ word64(rest[0..8]), word64(rest[rest.len - 8 ..][0..8]));
    const half = std.mem.bytesToValue;
    const last: u64 = switch (rest.len) {
        0 => 0,
        1...3 => @as(u64, rest[0]) << 16 | @as(u64, rest[rest.len / 2]) << 8 | rest[rest.len - 1],
        else => @as(u64, half(u32, rest[0..4])) << 32 | half(u32, rest[rest.len - 4 ..][0..4]),
    };
    return mixed(sum ^ last, last);
}

fn word64(bytes: *const [8]u8) u64 {
    return @bitCast(bytes.*);
}

fn mixed(a: u64, b: u64) u64 {
    const product = @as(u128, a ^ 0x9E37_79B9_7F4A_7C15) * (b ^ 0xD6E8_FEB8_6659_FD93);
    return @as(u64, @truncate(product)) ^ @as(u64, @truncate(product >> 64));
}

test "a long value is read like its classes" {
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    const pieces = [_][]const u8{ "nav", "Menu", "has-", "no-", "x", "post", "-", "_", " ", "  ", "\t", "7", "article", "Body", "body", "add-to-cart", "buynow", "sr-only", "print-only", "averyveryveryverylongword", "Teaser", "comments", "é" };
    for (0..20_000) |_| {
        var buffer: [512]u8 = undefined;
        var value: std.ArrayList(u8) = .initBuffer(&buffer);
        for (0..r.uintAtMost(usize, 20)) |_| value.appendSliceAssumeCapacity(pieces[r.uintLessThan(usize, pieces.len)]);
        var bits: u64 = 0;
        var course: Course = .{};
        var classes = std.mem.tokenizeAny(u8, value.items, " \t");
        while (classes.next()) |class| bits |= readLong(class, &course) | unseenBit(class);
        try std.testing.expectEqual(bits, read(value.items).bits);
    }
}

test "the words of a value" {
    const same = std.testing.expectEqual;
    for ([_][2][]const u8{
        .{ "has-sidebar nav", "nav" }, .{ "with-post-body", "post" },           .{ "nav2 x", "x" },
        .{ "Nav-Bar", "nav bar" },     .{ "mainNAV", "nav" },                   .{ "xNav", "nav" },
        .{ "NAVx", "navx" },           .{ "averyveryverylongword nav", "nav" }, .{ "no-nav-menu footer", "footer" },
        .{ "x-has-nav", "nav" },       .{ "article\tbody", "article body" },    .{ "has nav", "nav" },
    }) |pair| try same(of(pair[1]).bits & ~letter_bits, of(pair[0]).bits & ~letter_bits);
    try std.testing.expect(of("with-post-body").has(.post) and of("with-reply7-x").has(.post));
    try std.testing.expect(!of("article-averyveryverylongword").has(.text_body) and of("article-averyveryverylongword-body").has(.text_body));
}

test "a value is read for all vocabularies at once" {
    const expect = std.testing.expect;
    try expect(of("siteNav main-menu").has(.links));
    try expect(!of("has-sidebar").has(.links));
    try expect(of("Post-body").has(.post) and of("Post-body").has(.post_part) and of("post-body").has(.text_body));
    try expect(of("post12").has(.post) and !of("body post").has(.text_body));
    try expect(of("promo-bar").has(.bar) and of("promo").has(.banner_but_modal) and !of("promo").has(.banner_but_promo));
    try expect(of("x sr-only").has(.unseen) and !of("sr-only-focusable").has(.unseen));
    try expect(of("btn-add-to-cart").has(.cart) and of("averyveryverylongword modal").has(.modal));
    try expect(of("").bits == 0 and of("x").bits == 0);
}
