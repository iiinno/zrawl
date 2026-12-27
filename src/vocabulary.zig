//! What the class and id values of a page say.
//!
//! The extractor asks about a dozen vocabularies for each value, and a page repeats the same few values
//! on most of its elements. So a value is read once, for all vocabularies together, and the answer is kept.

const std = @import("std");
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

const BodyPart = enum { kind, part, body };
const body_words = std.StaticStringMap(BodyPart).initComptime(.{
    .{ "article", .kind },
    .{ "entry", .kind },
    .{ "post", .kind },
    .{ "story", .kind },
    .{ "body", .part },
    .{ "content", .part },
    .{ "text", .part },
    .{ "articlebody", .body },
    .{ "articlecontent", .body },
    .{ "articletext", .body },
    .{ "storybody", .body },
    .{ "postbody", .body },
    .{ "postcontent", .body },
});

const longest_word = 16;

/// The lower-case letters of a word as one number.
fn wordKey(word: []const u8) u128 {
    var bytes: [longest_word]u8 = @splat(0);
    for (word, bytes[0..word.len]) |c, *b| b.* = std.ascii.toLower(c);
    return @bitCast(bytes);
}

fn slotOf(key: u128) usize {
    const half: u64 = @as(u64, @truncate(key)) ^ std.math.rotl(u64, @as(u64, @truncate(key >> 64)), 23);
    return @intCast(half *% 0x9E37_79B9_7F4A_7C15 >> (64 - 10));
}

/// Every word of the vocabularies with the bits of those that have it.
fn Table(comptime sources: anytype) type {
    return struct {
        const slots = 1 << 10;
        const built: struct { [slots]u128, [slots]u64 } = build: {
            @setEvalBranchQuota(2_000_000);
            var k: [slots]u128 = @splat(0);
            var m: [slots]u64 = @splat(0);
            for (sources) |source| for (source[1]) |word| {
                const key = wordKey(word);
                var at = slotOf(key);
                while (k[at] != 0 and k[at] != key) at = (at + 1) % slots;
                k[at] = key;
                m[at] |= bit(source[0]);
            };
            break :build .{ k, m };
        };

        const keys = built[0];
        const masks = built[1];

        fn get(word: []const u8) u64 {
            const key = wordKey(word);
            var at = slotOf(key);
            while (keys[at] != key) : (at = (at + 1) % slots) if (keys[at] == 0) return 0;
            return masks[at];
        }
    };
}

const words_table = Table(vocabularies);
const letters_table = Table(letter_vocabularies);

const Words = struct {
    text: []const u8,
    at: usize = 0,

    fn next(self: *Words) ?[]const u8 {
        while (self.at < self.text.len) {
            const start = self.at;
            while (self.at < self.text.len and std.ascii.isAlphanumeric(self.text[self.at]) and
                !(self.at > start and std.ascii.isUpper(self.text[self.at]) and std.ascii.isLower(self.text[self.at - 1]))) self.at += 1;
            const word = self.text[start..self.at];
            if (word.len == 0) {
                self.at += 1;
                continue;
            }
            const starts_class = start == 0 or std.ascii.isWhitespace(self.text[start - 1]);
            if (starts_class and self.at < self.text.len and self.text[self.at] == '-' and isQualifier(word)) {
                while (self.at < self.text.len and !std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
                continue;
            }
            if (word.len > longest_word) continue;
            return word;
        }
        return null;
    }

    fn isQualifier(word: []const u8) bool {
        for ([_][]const u8{ "has", "no", "with", "without", "js", "not", "hide" }) |q| if (std.mem.eql(u8, word, q)) return true;
        return false;
    }
};

fn read(value: []const u8) Facts {
    var bits: u64 = 0;
    var words: Words = .{ .text = value };
    var after_kind = false;
    while (words.next()) |word| {
        bits |= words_table.get(word);
        var buffer: [longest_word]u8 = undefined;
        const role = body_words.get(std.ascii.lowerString(&buffer, word));
        if (role == .body or role == .part and after_kind) bits |= bit(.text_body);
        after_kind = role == .kind;
    }
    var classes = std.mem.tokenizeAny(u8, value, " \t\r\n");
    while (classes.next()) |class| for (unseen_classes) |unseen| if (std.mem.eql(u8, class, unseen)) {
        bits |= bit(.unseen);
    };
    var start: usize = 0;
    while (start < value.len) {
        if (!std.ascii.isAlphabetic(value[start])) {
            start += 1;
            continue;
        }
        var end = start + 1;
        while (end < value.len and std.ascii.isAlphabetic(value[end]) and
            !(std.ascii.isUpper(value[end]) and std.ascii.isLower(value[end - 1]))) end += 1;
        if (end - start <= longest_word) bits |= letters_table.get(value[start..end]);
        start = end;
    }
    for (cart_marks) |mark| if (scan.find(value, mark) != null) {
        bits |= bit(.cart);
    };
    return .{ .bits = bits };
}

/// The answers for the values seen last, by their hash. Pages of one site share them.
const Kept = struct { hash: u64 = 0, facts: Facts = .{} };
threadlocal var kept: [1024]Kept = @splat(.{});

pub fn of(value: []const u8) Facts {
    if (value.len == 0) return .{};
    const hash = std.hash.Wyhash.hash(0, value) | 1;
    const slot = &kept[@intCast(hash >> (64 - 10))];
    if (slot.hash != hash) slot.* = .{ .hash = hash, .facts = read(value) };
    return slot.facts;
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
