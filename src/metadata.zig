//! What kind of page a document is, and the facts that it states about itself.

const std = @import("std");
const scan = @import("scan.zig");
const vocabulary = @import("vocabulary.zig");
const extract = @import("extract.zig");
const lxb = @import("c_lexbor.zig");
const hostOf = @import("url.zig").hostOf;

const Allocator = std.mem.Allocator;
const Node = lxb.Node;

/// The kinds that differ in where their content is and in what surrounds it.
pub const PageType = enum { article, documentation, service, forum, collection, listing, product };

/// What `classify` looks at, collected in one walk over the document.
pub const Signals = struct {
    og: enum { none, article, product, product_group, website, other } = .none,
    json: Json = .{},
    /// Classes of `<html>` and `<body>`, item types and generators that name a forum.
    forum_marks: usize = 0,
    /// Elements that hold a post of a thread.
    posts: usize = 0,
    /// Elements that are a product, by class or item type.
    products: usize = 0,
    carts: usize = 0,
    prices: usize = 0,
    code_blocks: usize = 0,
    articles: usize = 0,
    links: usize = 0,
    /// Letters inside and outside links, scripts and the like left out.
    link_text: usize = 0,
    text: usize = 0,
    /// Letters of `<p>` outside links.
    paragraph_text: usize = 0,
    headings: usize = 0,
    forms: usize = 0,
    /// Classes that name the navigation of a manual.
    manual_marks: usize = 0,
    times: usize = 0,
    has_article_body: bool = false,
    path: Path = .none,
    /// The same for the address that the page gives as its own.
    stated: Path = .none,

    pub const Json = packed struct {
        article: bool = false,
        product: bool = false,
        forum: bool = false,
        collection: bool = false,
        item_list: bool = false,
        faq: bool = false,
        service: bool = false,
        organization: bool = false,
        documentation: bool = false,
        offers: bool = false,
        course: bool = false,
    };

    pub const Path = enum { none, front, article, documentation, forum, collection, listing, product, service };
};

const json_types = std.StaticStringMap(std.meta.FieldEnum(Signals.Json)).initComptime(.{
    .{ "Article", .article },              .{ "NewsArticle", .article },          .{ "BlogPosting", .article },
    .{ "ReportageNewsArticle", .article }, .{ "TechArticle", .documentation },    .{ "Product", .product },
    .{ "ProductGroup", .product },         .{ "DiscussionForumPosting", .forum }, .{ "QAPage", .forum },
    .{ "CollectionPage", .collection },    .{ "OfferCatalog", .collection },      .{ "ItemList", .item_list },
    .{ "FAQPage", .faq },                  .{ "Service", .service },              .{ "LocalBusiness", .service },
    .{ "ProfessionalService", .service },  .{ "SoftwareApplication", .service },  .{ "Organization", .organization },
    .{ "AggregateOffer", .offers },        .{ "Course", .course },                .{ "APIReference", .documentation },
});

pub fn collect(doc: lxb.Document, url: []const u8) Signals {
    return survey(doc, url, null) catch unreachable; // Only `Facts` allocates.
}

/// Walks the tree once, for the signals and, when asked, for the facts. The signals leave out what is inside
/// scripts, pictures and the like, the facts do not.
fn survey(doc: lxb.Document, url: []const u8, facts: ?*Facts) Error!Signals {
    var s: Signals = .{ .path = pathKind(url) };
    const root = doc.root();
    var at: *Node = root;
    var link_depth: usize = 0;
    var paragraph_depth: usize = 0;
    var pre_depth: usize = 0;
    var left_out: ?*Node = null;
    walk: while (true) {
        if (facts) |f| if (at.element()) |element| try f.read(element);
        if (left_out == null) {
            if (!enter(&s, at, link_depth > 0, paragraph_depth > 0, pre_depth > 0)) left_out = at else if (at.first_child != null) switch (at.tag()) {
                .a => link_depth += 1,
                .p => paragraph_depth += 1,
                .pre => pre_depth += 1,
                else => {},
            };
        }
        if (left_out == null or facts != null) if (at.first_child) |child| {
            at = child;
            continue;
        };
        while (true) {
            if (left_out == at) left_out = null;
            if (at.next) |next| {
                at = next;
                break;
            }
            at = at.parent orelse break :walk;
            if (at == root) break :walk;
            if (left_out == null) switch (at.tag()) {
                .a => link_depth -= 1,
                .p => paragraph_depth -= 1,
                .pre => pre_depth -= 1,
                else => {},
            };
        }
    }
    if (s.path == .none) s.path = s.stated;
    return s;
}

/// The first rule that fits decides. Addresses come before markup, because a
/// shop also marks up its articles and its lists as products.
pub fn classify(s: Signals) PageType {
    const own = s.text + 1;
    const says_article = s.og == .article or s.json.article or s.has_article_body;
    const sells = s.prices >= 5 or s.products >= 12 or s.carts >= 3;
    if (s.json.forum or s.path == .forum or s.forum_marks >= 2 or
        (s.forum_marks == 1 and s.posts >= 3 and s.path != .article)) return .forum;
    if (s.path == .documentation or s.manual_marks >= 100) return .documentation;
    if (s.og == .product_group or s.json.offers and s.json.collection) return .collection;
    // Some shops write the same `og:type` on every page, their lists included.
    if (s.path == .product or s.og == .product and !(s.path == .collection and sells)) return .product;
    if (s.path == .collection and (sells or s.json.collection or s.json.item_list)) return .collection;
    if (s.path == .article) return .article;
    if (s.json.product and !s.json.article and s.path != .front and s.path != .listing)
        return if (s.products >= 30 and s.carts != 1) .collection else .product;
    if (s.path == .listing) return .listing;
    if (s.path != .front and says_article) return .article;
    if (s.code_blocks >= 4 and s.path == .none) return .documentation;
    if (s.prices >= 10 and s.products >= 5) return .collection;
    if (s.path == .none and s.paragraph_text * 5 >= own * 4) return .article;
    if (s.link_text >= own * 2 and s.paragraph_text < 1500) return .listing;
    if (s.path == .front and s.articles >= 8) return .listing;
    return .service;
}

/// Whether to look at what is inside.
fn enter(s: *Signals, node: *Node, in_link: bool, in_paragraph: bool, in_pre: bool) bool {
    if (node.type == .text) {
        const text = node.data();
        const letters = node.textWeight().letters;
        if (in_link) s.link_text += letters else {
            s.text += letters;
            if (in_paragraph) s.paragraph_text += letters;
        }
        if (letters > 0 and letters < 24) s.prices += @intFromBool(isPrice(text));
        return false;
    }
    const element = node.element() orelse return node.type == .document;
    switch (node.tag()) {
        .script => {
            if (std.ascii.eqlIgnoreCase(element.attr("type") orelse "", "application/ld+json"))
                if (node.first_child) |child| readJson(s, child.data());
            return false;
        },
        .style, .svg, .template, .iframe => return false,
        .meta => {
            readMeta(s, element);
            return false;
        },
        .link => if (std.ascii.eqlIgnoreCase(element.attr("rel") orelse "", "canonical")) {
            const kind = pathKind(element.attr("href") orelse "");
            if (kind != .front) s.stated = kind;
        },
        .a => s.links += 1,
        .article => s.articles += 1,
        .pre => s.code_blocks += 1,
        .code => s.code_blocks += @intFromBool(!in_pre),
        .form => s.forms += 1,
        .h1, .h2, .h3 => s.headings += 1,
        else => {},
    }
    const is_page = node.tag() == .html or node.tag() == .body;
    if (element.attr("itemtype")) |kind| {
        const kind_name = kind[if (std.mem.findScalarLast(u8, kind, '/')) |slash| slash + 1 else 0..];
        if (std.mem.eql(u8, kind_name, "DiscussionForumPosting") or std.mem.eql(u8, kind_name, "QAPage")) s.json.forum = true;
        if (std.mem.eql(u8, kind_name, "Product")) s.products += 1;
    }
    if (std.mem.eql(u8, element.attr("itemprop") orelse "", "articleBody")) s.has_article_body = true;
    var attrs = element.attrs();
    while (attrs.next()) |a| {
        const id = a.id;
        const value = a.value;
        if (id != lxb.attr_class and id != lxb.attr_id) continue;
        // The first post and the replies in one element. `category-open-thread` is a blog.
        if (node.tag() == .article and id == lxb.attr_class and std.ascii.startsWithIgnoreCase(value, "thread")) s.forum_marks += 2;
        const named = a.facts orelse vocabulary.of(value);
        if (a.keep) |facts| facts.* = named;
        if (is_page) {
            // Forum software names itself or the page; `topic` may be a tag of a blog.
            if (named.has(.names_forum)) s.forum_marks += 2 else if (named.has(.names_thread)) s.forum_marks += 1;
        } else {
            if (named.has(.post) and named.has(.post_part)) s.posts += 1;
            if (id == lxb.attr_class and named.has(.product) and named.has(.product_part)) s.products += 1;
            if (named.has(.cart)) s.carts += 1;
            if (named.has(.manual)) s.manual_marks += 1;
        }
    }
    return true;
}

pub fn isPrice(text: []const u8) bool {
    var rest = text;
    while (std.mem.findAny(u8, rest, "0123456789")) |digit| {
        const before = std.mem.trimEnd(u8, rest[0..digit], " \u{a0}");
        for ([_][]const u8{ "$", "€", "£", "¥", "￥", "₹" }) |sign| if (std.mem.endsWith(u8, before, sign)) return true;
        rest = rest[digit..];
        const after = std.mem.trimStart(u8, rest[std.mem.findNone(u8, rest, "0123456789.,") orelse return false ..], " \u{a0}");
        for ([_][]const u8{ "€", "円", "kr", "zł" }) |sign| if (std.mem.startsWith(u8, after, sign)) return true;
        rest = after;
    }
    return false;
}

fn readMeta(s: *Signals, element: *lxb.Element) void {
    const content = element.attr("content") orelse return;
    if (std.mem.eql(u8, element.attr("property") orelse "", "og:type")) {
        s.og = if (std.ascii.eqlIgnoreCase(content, "article"))
            .article
        else if (std.ascii.eqlIgnoreCase(content, "product.group") or std.ascii.eqlIgnoreCase(content, "product:group"))
            .product_group
        else if (std.ascii.findIgnoreCase(content, "product") != null)
            .product
        else if (std.ascii.eqlIgnoreCase(content, "website"))
            .website
        else
            .other;
    } else if (std.ascii.eqlIgnoreCase(element.attr("name") orelse "", "generator")) {
        if (containsAny(content, &.{ "Discourse", "phpBB", "vBulletin", "XenForo", "Flarum", "NodeBB", "MyBB", "Simple Machines" })) s.forum_marks += 2;
        if (containsAny(content, &.{ "Docusaurus", "MkDocs", "Sphinx", "GitBook", "VitePress", "mdBook", "Starlight", "Docutils", "Antora" })) s.manual_marks += 100;
    }
}

/// The values of `"@type"`, without parsing: pages often carry broken JSON.
fn readJson(s: *Signals, json: []const u8) void {
    var rest = json;
    while (std.mem.cut(u8, rest, "\"@type\"")) |parts| {
        rest = std.mem.trimStart(u8, parts[1], " \t\r\n:[");
        while (std.mem.startsWith(u8, rest, "\"")) {
            const name, rest = std.mem.cutScalar(u8, rest[1..], '"') orelse return;
            if (json_types.get(name)) |kind| switch (kind) {
                inline else => |field| @field(s.json, @tagName(field)) = true,
            };
            rest = std.mem.trimStart(u8, rest, " \t\r\n");
            if (!std.mem.startsWith(u8, rest, ",")) break;
            rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
            // The next member of the object is not another type.
            const end = std.mem.findScalarPos(u8, rest, @min(1, rest.len), '"') orelse break;
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, rest[end + 1 ..], " \t\r\n"), ":")) break;
        }
    }
}

fn containsAny(text: []const u8, parts: []const []const u8) bool {
    for (parts) |part| if (scan.find(text, part) != null) return true;
    return false;
}

/// What the words of an address say. Only words that many sites use count.
fn pathKind(url: []const u8) Signals.Path {
    const host = hostOf(url) orelse return .none;
    const after = url[@intFromPtr(host.ptr) - @intFromPtr(url.ptr) + host.len ..];
    const path = after[std.mem.findScalar(u8, after, '/') orelse after.len ..];
    const only_path = path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len];
    const label = host[0 .. std.mem.findScalar(u8, host, '.') orelse host.len];
    if (isOne(label, &.{ "forum", "forums", "community", "discuss", "discussion", "discussions", "boards", "answers", "talk" })) return .forum;

    var segments = std.mem.tokenizeScalar(u8, only_path, '/');
    var count: usize = 0;
    var kind: Signals.Path = .none;
    var last: []const u8 = "";
    while (segments.next()) |segment| : (count += 1) {
        last = segment;
        const found: Signals.Path = if (isOne(segment, &.{ "forum", "forums", "thread", "threads", "questions", "discussion", "discussions", "comments", "showthread.php", "viewtopic.php", "ShowTopic", "talk" }))
            .forum
        else if (isOne(segment, &.{ "t", "topic" }) and hasNumber(segments.rest()))
            .forum
        else if (isOne(segment, &.{ "docs", "doc", "documentation", "reference", "manual", "api", "handbook", "man" }))
            .documentation
        else if (isOne(segment, &.{ "product", "products", "p", "dp", "itm", "pdp", "pd", "item", "ip", "app" }))
            .product
        else if (isOne(segment, &.{ "collections", "collection", "category", "categories", "c", "cat", "shop", "browse", "b", "departments" }))
            .collection
        else if (isOne(segment, &.{ "tag", "tags", "topics", "search", "jobs", "list", "lists", "chart" }))
            .listing
        else if (isOne(segment, &.{ "blog", "blogs", "news", "article", "articles", "post", "posts", "story", "stories", "insights", "learn", "guides", "wiki" }))
            .article
        else if (isOne(segment, &.{ "services", "service", "solutions", "pricing", "features", "platform", "about" }))
            .service
        else
            .none;
        // `/collections/x/products/y` is a product, `/blog/tag/x` a list.
        if (found == .none) continue;
        if (kind == .forum or kind == .documentation or kind == .article and found != .listing and found != .collection) continue;
        kind = found;
    }
    if (count == 0) {
        if (isOne(label, &.{ "docs", "doc", "developer", "developers" })) return .documentation;
        // `/?p=12` is a page of its own.
        return if (std.mem.findScalar(u8, path, '?') == null) .front else .none;
    }
    // The word itself at the end is the page of all of them.
    if (kind == .product and isOne(last, &.{ "product", "products" })) return .collection;
    if (kind == .article and count == 1 and isOne(last, &.{ "blog", "news", "articles", "insights" })) return .listing;
    if (kind == .none and isOne(label, &.{ "docs", "doc", "developer", "developers" })) return .documentation;
    if (kind == .none and std.mem.countScalar(u8, last, '-') >= 4) return .article;
    return kind;
}

/// Whether a segment of `path` is or begins with a number, as the threads of a forum have.
fn hasNumber(path: []const u8) bool {
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    while (segments.next()) |segment| if (std.ascii.isDigit(segment[0])) return true;
    return false;
}

fn isOne(word: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.eqlIgnoreCase(word, w)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// What the page states about itself

/// Null where the page says nothing; nothing here is guessed. Dates are written
/// as the page has them. Release with `deinit`.
pub const Metadata = struct {
    arena: std.heap.ArenaAllocator,
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    /// Several names are joined by `, `.
    author: ?[]const u8 = null,
    published_at: ?[]const u8 = null,
    modified_at: ?[]const u8 = null,
    canonical_url: ?[]const u8 = null,
    language: ?[]const u8 = null,
    site_name: ?[]const u8 = null,
    image: ?[]const u8 = null,
    license: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    page_type: PageType = .article,
    /// The length of what `extractLinks` returns.
    links_count: usize = 0,

    pub fn deinit(self: Metadata) void {
        self.arena.deinit();
    }
};

pub const Error = lxb.Document.Error;

/// `html` is UTF-8, or names its encoding in a `<meta>`.
pub fn extractMetadata(gpa: Allocator, html: []const u8, url: []const u8) Error!Metadata {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    const doc = try extract.parseLean(try utf8Of(scratch, html));
    defer doc.deinit();
    return extractFromDoc(gpa, doc, url);
}

/// Extract metadata from an already-parsed `doc`, avoiding a second DOM parse.
pub fn extractFromDoc(gpa: Allocator, doc: lxb.Document, url: []const u8) Error!Metadata {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    var facts: Facts = .{ .arena = scratch };
    const signals = try survey(doc, url, &facts);
    const json = facts.mainObject();
    const base: Base = try .of(scratch, url, facts.base_href);

    var result: Metadata = .{
        .arena = .init(gpa),
        .page_type = classify(signals),
        .links_count = try countLinks(scratch, facts.hrefs.items, base),
    };
    errdefer result.deinit();
    const arena = result.arena.allocator();
    const meta = &facts.meta;
    result.title = try cleaned(arena, &.{ meta.get(.og_title), try markupFree(scratch, textMember(json, "headline")), facts.title, try markupFree(scratch, textMember(json, "name")) });
    result.description = try cleaned(arena, &.{ meta.get(.description), meta.get(.og_description), try markupFree(scratch, textMember(json, "description")) });
    result.author = try cleaned(arena, &.{ try facts.names(member(json, "author")), try facts.joined(facts.meta_authors.items), try facts.joined(facts.marked_authors.items) });
    result.published_at = try cleaned(arena, &.{ dateMember(json, "datePublished"), meta.get(.published), facts.marked_published, meta.get(.date) });
    result.modified_at = try cleaned(arena, &.{ dateMember(json, "dateModified"), meta.get(.modified), facts.marked_modified });
    result.canonical_url = try firstUrl(arena, base, &.{ facts.canonical, meta.get(.og_url) });
    result.language = try languageTag(arena, &.{ facts.language, meta.get(.language), meta.get(.og_locale) });
    result.site_name = try cleaned(arena, &.{ meta.get(.site_name), try markupFree(scratch, facts.siteName()), meta.get(.application_name), try facts.names(member(json, "publisher")) });
    result.image = try firstUrl(arena, base, &.{ meta.get(.og_image), imageMember(json) });
    result.license = try firstUrl(arena, base, &.{ facts.license, textMember(json, "license") });
    result.tags = try facts.tagList(arena, member(json, "keywords"));
    return result;
}

fn utf8Of(arena: Allocator, html: []const u8) Error![]const u8 {
    return if (std.unicode.utf8ValidateSlice(html)) html else lxb.decodeToUtf8(arena, html, "");
}

/// The descendants of `root` in document order.
const Walk = struct {
    root: *Node,
    at: *Node,

    fn next(self: *Walk) ?*Node {
        if (self.at.first_child) |child| {
            self.at = child;
            return child;
        }
        return self.nextOutside();
    }

    /// Like `next`, but leaves out what is inside the current node.
    fn nextOutside(self: *Walk) ?*Node {
        while (self.at != self.root) {
            if (self.at.next) |sibling| {
                self.at = sibling;
                return sibling;
            }
            self.at = self.at.parent orelse return null;
        }
        return null;
    }
};

const Fact = enum {
    og_title,
    description,
    og_description,
    published,
    modified,
    date,
    og_url,
    language,
    og_locale,
    site_name,
    application_name,
    og_image,
    author,
    tag,
    keywords,
};

const meta_names = std.StaticStringMapWithEql(Fact, std.ascii.eqlIgnoreCase).initComptime(.{
    .{ "og:title", .og_title },
    .{ "description", .description },
    .{ "og:description", .og_description },
    .{ "article:published_time", .published },
    .{ "og:published_time", .published },
    .{ "article:modified_time", .modified },
    .{ "og:updated_time", .modified },
    .{ "last-modified", .modified },
    .{ "dcterms.modified", .modified },
    .{ "date", .date },
    .{ "pubdate", .date },
    .{ "publish-date", .date },
    .{ "dc.date", .date },
    .{ "dc.date.issued", .date },
    .{ "dcterms.created", .date },
    .{ "dcterms.issued", .date },
    .{ "citation_publication_date", .date },
    .{ "parsely-pub-date", .date },
    .{ "og:url", .og_url },
    .{ "content-language", .language },
    .{ "og:locale", .og_locale },
    .{ "og:site_name", .site_name },
    .{ "application-name", .application_name },
    .{ "og:image", .og_image },
    .{ "author", .author },
    .{ "article:author", .author },
    .{ "dc.creator", .author },
    .{ "citation_author", .author },
    .{ "parsely-author", .author },
    .{ "article:tag", .tag },
    .{ "keywords", .keywords },
});

const Facts = struct {
    arena: Allocator,
    /// The first value of each.
    meta: std.EnumMap(Fact, []const u8) = .{},
    title: ?[]const u8 = null,
    base_href: ?[]const u8 = null,
    canonical: ?[]const u8 = null,
    license: ?[]const u8 = null,
    language: ?[]const u8 = null,
    marked_published: ?[]const u8 = null,
    marked_modified: ?[]const u8 = null,
    meta_authors: std.ArrayList([]const u8) = .empty,
    marked_authors: std.ArrayList([]const u8) = .empty,
    tags: std.ArrayList([]const u8) = .empty,
    /// The objects at the top of each JSON-LD script, `@graph` opened.
    objects: std.ArrayList(std.json.ObjectMap) = .empty,
    /// Where `<a>` and `<area>` lead to, places on the page itself left out.
    hrefs: std.ArrayList([]const u8) = .empty,

    fn read(self: *Facts, element: *lxb.Element) Error!void {
        const node = &element.node;
        if (hrefOf(element)) |href| try self.hrefs.append(self.arena, href);
        switch (node.tag()) {
            .html => self.language = element.attr("lang") orelse element.attr("xml:lang"),
            .title => if (self.title == null and !isInSvg(node)) {
                self.title = try visibleText(self.arena, node);
            },
            .base => if (self.base_href == null) {
                self.base_href = element.attr("href");
            },
            .link => {
                const href = element.attr("href") orelse return;
                if (hasToken(element.attr("rel"), "canonical") and self.canonical == null) self.canonical = href;
                if (hasToken(element.attr("rel"), "license") and self.license == null) self.license = href;
            },
            .meta => try self.readMetaElement(element),
            .script => if (std.ascii.eqlIgnoreCase(element.attr("type") orelse "", "application/ld+json")) {
                if (node.first_child) |text| try self.readJsonLd(text.data());
            },
            .a => {
                if (hasToken(element.attr("rel"), "license") and self.license == null) self.license = element.attr("href");
                if (hasToken(element.attr("rel"), "author")) try self.addName(&self.marked_authors, try visibleText(self.arena, node));
            },
            else => {},
        }
        const property = element.attr("itemprop") orelse return;
        const value = element.attr("content") orelse element.attr("datetime") orelse return;
        if (hasToken(property, "datePublished") and self.marked_published == null and isDate(value)) self.marked_published = value;
        if (hasToken(property, "dateModified") and self.marked_modified == null and isDate(value)) self.marked_modified = value;
    }

    fn readMetaElement(self: *Facts, element: *lxb.Element) Error!void {
        const content = std.mem.trim(u8, element.attr("content") orelse return, whitespace);
        if (content.len == 0) return;
        for ([_]?[]const u8{ element.attr("property"), element.attr("name"), element.attr("http-equiv") }) |name| {
            const fact = meta_names.get(name orelse continue) orelse continue;
            switch (fact) {
                .author => try self.addName(&self.meta_authors, content),
                .tag => try self.tags.append(self.arena, content),
                .published, .modified, .date => if (!isDate(content)) continue,
                else => {},
            }
            if (!self.meta.contains(fact)) self.meta.put(fact, content);
        }
    }

    /// Some sites give the address of a profile where a name belongs.
    fn addName(self: *Facts, list: *std.ArrayList([]const u8), raw: []const u8) Error!void {
        const name = std.mem.trim(u8, raw, whitespace ++ ",;");
        if (name.len == 0 or scan.find(name, "://") != null) return;
        for (list.items) |known| if (std.mem.eql(u8, known, name)) return;
        try list.append(self.arena, name);
    }

    fn joined(self: *Facts, list: []const []const u8) Error!?[]const u8 {
        return if (list.len == 0) null else try std.mem.join(self.arena, ", ", list);
    }

    /// Broken JSON is left out.
    fn readJsonLd(self: *Facts, text: []const u8) Error!void {
        const value = std.json.parseFromSliceLeaky(std.json.Value, self.arena, text, .{ .duplicate_field_behavior = .use_first }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        try self.addObjects(value, 0);
    }

    fn addObjects(self: *Facts, value: std.json.Value, depth: usize) Error!void {
        if (depth > 3) return;
        switch (value) {
            .array => |list| for (list.items) |item| try self.addObjects(item, depth + 1),
            .object => |object| {
                try self.objects.append(self.arena, object);
                for ([_][]const u8{ "@graph", "mainEntity" }) |inner| {
                    if (object.get(inner)) |found| try self.addObjects(found, depth + 1);
                }
            },
            else => {},
        }
    }

    /// The object that describes what the page is about. Null when there are
    /// several with different names: a list, where none of them is the page.
    fn mainObject(self: *const Facts) ?std.json.ObjectMap {
        for ([_][]const []const u8{
            &.{ "Article", "Posting", "Report" },
            &.{ "Product", "ProductGroup", "Recipe", "Course", "Event", "Book", "Movie", "Dataset", "QAPage", "Question", "HowTo", "VideoObject", "SoftwareApplication", "SoftwareSourceCode" },
            &.{ "WebPage", "CollectionPage", "ItemPage", "FAQPage", "AboutPage", "ProfilePage" },
        }) |kinds| {
            var found: ?std.json.ObjectMap = null;
            for (self.objects.items) |object| {
                if (!isOfType(object, kinds)) continue;
                const first = found orelse {
                    found = object;
                    continue;
                };
                const a = textMember(first, "headline") orelse textMember(first, "name") orelse "";
                const b = textMember(object, "headline") orelse textMember(object, "name") orelse "";
                if (!std.mem.eql(u8, a, b)) return null;
            }
            if (found) |object| return object;
        }
        return null;
    }

    fn siteName(self: *const Facts) ?[]const u8 {
        for (self.objects.items) |object| {
            if (isOfType(object, &.{"WebSite"})) if (textMember(object, "name")) |name| return name;
        }
        return null;
    }

    /// The names in a string, an object or a list of them. An object may only
    /// refer to another one by `@id`.
    fn names(self: *Facts, value: ?std.json.Value) Error!?[]const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        const items: []const std.json.Value = switch (value orelse return null) {
            .array => |array| array.items,
            else => &.{value.?},
        };
        for (items) |item| switch (item) {
            .string => |name| try self.addName(&list, (try markupFree(self.arena, name)).?),
            .object => |object| if (textMember(object, "name")) |name| {
                try self.addName(&list, (try markupFree(self.arena, name)).?);
            } else if (textMember(object, "@id")) |id| for (self.objects.items) |other| {
                if (std.mem.eql(u8, id, textMember(other, "@id") orelse continue))
                    if (textMember(other, "name")) |name| try self.addName(&list, name);
            },
            else => {},
        };
        return self.joined(list.items);
    }

    fn tagList(self: *Facts, arena: Allocator, json: ?std.json.Value) Error![]const []const u8 {
        if (self.tags.items.len == 0) if (json) |value| switch (value) {
            .string => |text| try self.splitTags(text),
            .array => |array| for (array.items) |item| if (item == .string) try self.splitTags(item.string),
            else => {},
        };
        if (self.tags.items.len == 0) if (self.meta.get(.keywords)) |text| try self.splitTags(text);
        var list: std.ArrayList([]const u8) = .empty;
        next: for (self.tags.items) |raw| {
            const tag = try cleaned(arena, &.{raw}) orelse continue;
            for (list.items) |known| if (std.mem.eql(u8, known, tag)) continue :next;
            try list.append(arena, tag);
        }
        return list.items;
    }

    fn splitTags(self: *Facts, text: []const u8) Error!void {
        var parts = std.mem.splitScalar(u8, text, ',');
        while (parts.next()) |part| try self.tags.append(self.arena, part);
    }
};

const whitespace = " \t\r\n\u{0C}";

fn member(object: ?std.json.ObjectMap, name: []const u8) ?std.json.Value {
    return (object orelse return null).get(name);
}

fn textMember(object: ?std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (member(object, name) orelse return null) {
        .string => |text| text,
        else => null,
    };
}

/// Many sites put HTML into their JSON: `Research &amp; Development`.
fn markupFree(arena: Allocator, value: ?[]const u8) Error!?[]const u8 {
    const text = value orelse return null;
    if (std.mem.findScalar(u8, text, '&') == null and scan.find(text, "</") == null) return text;
    const doc: lxb.Document = try .parse(text);
    defer doc.deinit();
    return try visibleText(arena, doc.root());
}

fn dateMember(object: ?std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const text = textMember(object, name) orelse return null;
    return if (isDate(text)) text else null;
}

/// An address, an `ImageObject`, or the first of a list of them.
fn imageMember(object: ?std.json.ObjectMap) ?[]const u8 {
    var value = member(object, "image") orelse return null;
    if (value == .array) value = if (value.array.items.len > 0) value.array.items[0] else return null;
    return switch (value) {
        .string => |text| text,
        .object => |inner| textMember(inner, "url") orelse textMember(inner, "contentUrl"),
        else => null,
    };
}

/// Whether `@type` ends with one of `kinds`: `NewsArticle` is an `Article`.
fn isOfType(object: std.json.ObjectMap, kinds: []const []const u8) bool {
    const value = object.get("@type") orelse return false;
    const items: []const std.json.Value = if (value == .array) value.array.items else &.{value};
    for (items) |item| {
        if (item != .string) continue;
        for (kinds) |kind| if (std.mem.endsWith(u8, item.string, kind)) return true;
    }
    return false;
}

/// Templates leave words such as `null` or `{{date}}` in place of a date.
fn isDate(text: []const u8) bool {
    var digits: usize = 0;
    for (text) |c| digits += @intFromBool(std.ascii.isDigit(c));
    return digits >= 4 and scan.find(text, "{{") == null;
}

fn hasToken(value: ?[]const u8, wanted: []const u8) bool {
    var tokens = std.mem.tokenizeAny(u8, value orelse return false, whitespace);
    while (tokens.next()) |token| if (std.ascii.eqlIgnoreCase(token, wanted)) return true;
    return false;
}

fn isInSvg(node: *Node) bool {
    var at = node.parent;
    while (at) |around| : (at = around.parent) if (around.tag() == .svg) return true;
    return false;
}

/// The first value with text in it, on one line.
fn cleaned(arena: Allocator, values: []const ?[]const u8) Error!?[]const u8 {
    for (values) |value| {
        var out: std.ArrayList(u8) = .empty;
        try appendWords(arena, &out, value orelse continue);
        const text = std.mem.trimEnd(u8, out.items, " ");
        if (text.len > 0) return text;
    }
    return null;
}

fn languageTag(arena: Allocator, values: []const ?[]const u8) Error!?[]const u8 {
    for (values) |value| {
        // `Content-Language` may be a list.
        const tag = std.mem.trim(u8, std.mem.sliceTo(value orelse continue, ','), whitespace);
        if (tag.len < 2 or tag.len > 35 or !std.ascii.isAlphabetic(tag[0]) or !std.ascii.isAlphabetic(tag[1])) continue;
        for (tag) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') break;
        } else {
            const copy = try arena.dupe(u8, tag);
            std.mem.replaceScalar(u8, copy, '_', '-');
            return copy;
        }
    }
    return null;
}

/// Append `text` with every run of white space as one space, also across calls.
fn appendWords(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) {
        const no_break = std.mem.startsWith(u8, text[i..], "\u{A0}");
        if (no_break or text[i] <= ' ') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
            i += if (no_break) 2 else 1;
        } else {
            try out.append(arena, text[i]);
            i += 1;
        }
    }
}

/// The text of an element on one line, scripts and styles left out.
fn visibleText(arena: Allocator, node: *Node) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var walk: Walk = .{ .root = node, .at = node };
    var next = walk.next();
    while (next) |at| {
        if (at.type == .text) try appendWords(arena, &out, at.data());
        next = if (at.type == .element) switch (at.tag()) {
            .script, .style, .template, .svg, .noscript => walk.nextOutside(),
            else => next: {
                if (isWordBreak(at.tag())) try appendWords(arena, &out, " ");
                break :next walk.next();
            },
        } else walk.next();
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

/// Whether the element starts a line of its own.
fn isWordBreak(tag: lxb.Tag) bool {
    return switch (tag) {
        .br, .div, .p, .li, .h1, .h2, .h3, .h4, .h5, .h6, .td, .th, .tr, .dt, .dd, .section, .article, .figcaption => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Links

pub const Link = struct { url: []const u8, text: []const u8 = "" };

pub fn freeLinks(gpa: Allocator, links: []const Link) void {
    for (links) |link| {
        gpa.free(link.url);
        gpa.free(link.text);
    }
    gpa.free(links);
}

/// The http and https addresses that `<a>` and `<area>` lead to, absolute, in
/// document order, each one once and without its fragment. Links to places on
/// the page itself are left out. Release with `freeLinks`.
pub fn extractLinks(gpa: Allocator, html: []const u8, base_url: []const u8) Error![]Link {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc: lxb.Document = try .parse(try utf8Of(arena, html));
    defer doc.deinit();

    var links: std.ArrayList(Link) = .empty;
    errdefer {
        for (links.items) |link| {
            gpa.free(link.url);
            gpa.free(link.text);
        }
        links.deinit(gpa);
    }
    const found = try linksOf(arena, doc, base_url);
    try links.ensureTotalCapacityPrecise(gpa, found.len);
    for (found) |link| {
        const url = try gpa.dupe(u8, link.url);
        errdefer gpa.free(url);
        links.appendAssumeCapacity(.{ .url = url, .text = try gpa.dupe(u8, link.text) });
    }
    return links.toOwnedSlice(gpa);
}

/// Null for what is no link, and for a place on the page itself.
fn hrefOf(element: *lxb.Element) ?[]const u8 {
    if (element.node.tag() != .a and element.node.tag() != .area) return null;
    const href = std.mem.trim(u8, element.attr("href") orelse return null, whitespace);
    return if (href.len == 0 or href[0] == '#') null else href;
}

fn countLinks(arena: Allocator, hrefs: []const []const u8, base: Base) Error!usize {
    // Menus, and pictures next to their captions, write the same address several times.
    var written: std.StringHashMapUnmanaged(void) = .empty;
    try written.ensureTotalCapacity(arena, @intCast(hrefs.len));
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.ensureTotalCapacity(arena, @intCast(hrefs.len));
    for (hrefs) |href| {
        if (written.getOrPutAssumeCapacity(href).found_existing) continue;
        // A path on the site of the page stands for the whole address.
        const path = switch (Base.shapeOf(href)) {
            .rooted => |path| if (base.origin.len > 0) path else null,
            else => null,
        };
        const url = path orelse try base.resolve(arena, href) orelse continue;
        const after = if (base.origin.len > 0) std.mem.cutPrefix(u8, url, base.origin) else null;
        seen.putAssumeCapacity(if (after) |rest| if (rest.len > 0 and rest[0] == '/') rest else url else url, {});
    }
    return seen.count();
}

fn linksOf(arena: Allocator, doc: lxb.Document, base_url: []const u8) Error![]const Link {
    var base_href: ?[]const u8 = null;
    var walk: Walk = .{ .root = doc.root(), .at = doc.root() };
    while (walk.next()) |node| if (node.type == .element and node.tag() == .base) {
        base_href = node.element().?.attr("href") orelse continue;
        break;
    };
    const base: Base = try .of(arena, base_url, base_href);

    var links: std.array_hash_map.String([]const u8) = .empty;
    walk = .{ .root = doc.root(), .at = doc.root() };
    while (walk.next()) |node| {
        const element = node.element() orelse continue;
        const href = hrefOf(element) orelse continue;
        const url = try base.resolve(arena, href) orelse continue;
        const entry = try links.getOrPut(arena, url);
        // A picture and its caption often lead to the same place.
        if (!entry.found_existing) entry.value_ptr.* = "";
        if (entry.value_ptr.len == 0) entry.value_ptr.* = try linkLabel(arena, element);
    }
    const list = try arena.alloc(Link, links.count());
    for (list, links.keys(), links.values()) |*link, url, text| link.* = .{ .url = url, .text = text };
    return list;
}

/// What a reader sees of a link: its text, else its picture, else its name for
/// screen readers.
fn linkLabel(arena: Allocator, element: *lxb.Element) Error![]const u8 {
    const text = try visibleText(arena, &element.node);
    if (text.len > 0) return text;
    if (try cleaned(arena, &.{element.anyAttr("alt")})) |alt| return alt;
    var walk: Walk = .{ .root = &element.node, .at = &element.node };
    while (walk.next()) |node| {
        if (node.type != .element or node.tag() != .img) continue;
        if (try cleaned(arena, &.{node.element().?.anyAttr("alt")})) |alt| return alt;
    }
    return try cleaned(arena, &.{ element.anyAttr("aria-label"), element.anyAttr("title") }) orelse "";
}

fn firstUrl(arena: Allocator, base: Base, values: []const ?[]const u8) Error!?[]const u8 {
    for (values) |value| if (try base.resolve(arena, value orelse continue)) |url| return try arena.dupe(u8, url);
    return null;
}

const Base = struct {
    /// Null when the address of the page is not known.
    uri: ?std.Uri,
    /// `https://example.com:8080`, empty when unknown.
    origin: []const u8,

    /// `base_href` is that of the first `<base>`, relative to the page.
    fn of(arena: Allocator, page_url: []const u8, base_href: ?[]const u8) Error!Base {
        const page = std.Uri.parse(page_url) catch null;
        const uri = try join(arena, page, base_href orelse "") orelse page;
        const known = uri orelse return .{ .uri = null, .origin = "" };
        const is_web = std.ascii.eqlIgnoreCase(known.scheme, "http") or std.ascii.eqlIgnoreCase(known.scheme, "https");
        const origin = try arena.print("{f}", .{known.fmt(.{ .scheme = true, .authentication = true, .authority = true })});
        return .{ .uri = uri, .origin = if (is_web and hostOf(origin) != null) origin else "" };
    }

    /// Null unless it leads to an http or https address. The result may point into `reference`.
    fn resolve(self: Base, arena: Allocator, reference: []const u8) Error!?[]const u8 {
        return switch (shapeOf(reference)) {
            .whole => |url| url,
            .rooted => |path| if (self.origin.len > 0) try std.mem.concat(arena, u8, &.{ self.origin, path }) else self.resolveAny(arena, reference),
            .other => self.resolveAny(arena, reference),
        };
    }

    /// Most links are written the way `resolveAny` would write them.
    const Shape = union(enum) { whole: []const u8, rooted: []const u8, other };

    fn shapeOf(reference: []const u8) Shape {
        const text = std.mem.sliceTo(std.mem.trim(u8, reference, whitespace), '#');
        if (!isPlain(text)) return .other;
        if (text.len > 1 and text[0] == '/' and text[1] != '/') {
            const path = text[0 .. std.mem.findScalar(u8, text, '?') orelse text.len];
            return if (scan.find(path, "/.") == null and scan.find(path, "//") == null) .{ .rooted = text } else .other;
        }
        const after = std.mem.cutPrefix(u8, text, "https://") orelse std.mem.cutPrefix(u8, text, "http://") orelse return .other;
        const host = after[0 .. std.mem.findScalar(u8, after, '/') orelse return .other];
        for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return .other;
        return if (host.len > 0) .{ .whole = text } else .other;
    }

    fn isPlain(text: []const u8) bool {
        const Block = @Vector(16, u8);
        var i: usize = 0;
        while (i + 16 <= text.len) : (i += 16) {
            const block: Block = text[i..][0..16].*;
            // From `[` to backquote only `_` is plain, from `{` on only `~`.
            const others = (block <= @as(Block, @splat(' '))) | (block == @as(Block, @splat('"'))) | (block == @as(Block, @splat('#'))) |
                (block == @as(Block, @splat('<'))) | (block == @as(Block, @splat('>'))) |
                (block -% @as(Block, @splat('[')) < @as(Block, @splat(4))) | (block == @as(Block, @splat('`'))) |
                (block -% @as(Block, @splat('{')) < @as(Block, @splat(3))) | (block >= @as(Block, @splat(0x7f)));
            if (@reduce(.Or, others)) return false;
        }
        for (text[i..]) |c| if (!plain_bytes[c]) return false;
        return true;
    }

    test isPlain {
        for (0..256) |c| {
            const text: [16]u8 = @splat(@intCast(c));
            try std.testing.expectEqual(plain_bytes[c], isPlain(&text));
        }
    }

    /// Bytes that stay as they are in a path and a query.
    const plain_bytes: [256]bool = table: {
        var table: [256]bool = @splat(false);
        for (0..128) |c| table[c] = std.ascii.isAlphanumeric(c);
        for ("-._~/:?=&%+,;@!$'()*") |c| table[c] = true;
        break :table table;
    };

    fn resolveAny(self: Base, arena: Allocator, reference: []const u8) Error!?[]const u8 {
        const uri = try join(arena, self.uri, reference) orelse return null;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "http") and !std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
        const url = try arena.print("{f}", .{uri.fmt(.{ .scheme = true, .authentication = true, .authority = true, .path = true, .query = true })});
        return if (hostOf(url) != null) url else null;
    }

    fn join(arena: Allocator, base: ?std.Uri, reference: []const u8) Error!?std.Uri {
        var target: std.ArrayList(u8) = .empty;
        const text = std.mem.trim(u8, reference, whitespace);
        if (text.len == 0) return null;
        for (std.mem.sliceTo(text, '#')) |c| switch (c) {
            '\t', '\r', '\n' => {},
            0...8, 11, 12, 14...' ', '"', '<', '>', '\\', '^', '`', '{', '|', '}', 127...255 => try target.print(arena, "%{X:0>2}", .{c}),
            else => try target.append(arena, c),
        };
        // `resolveInPlace` reads a broken absolute address as a path.
        const around = if (hasScheme(target.items)) null else base;
        if (around == null) return std.Uri.parse(target.items) catch null;
        const buffer = try arena.alloc(u8, target.items.len * 2 + around.?.path.percent_encoded.len + 1);
        @memcpy(buffer[0..target.items.len], target.items);
        var rest = buffer;
        return around.?.resolveInPlace(target.items.len, &rest) catch null;
    }
};

fn hasScheme(reference: []const u8) bool {
    const end = std.mem.findAny(u8, reference, ":/?") orelse return false;
    return end > 0 and reference[end] == ':' and std.ascii.isAlphabetic(reference[0]);
}

// ---------------------------------------------------------------------------
// Selection

pub const SelectError = Error || error{ InvalidSelector, NoMatch };

/// Markdown of the elements that match a CSS selector list, in document order.
/// Nothing is removed as boilerplate, and an element inside another match is not
/// repeated. Relative links are resolved against `url`. Finding nothing, or only
/// elements without text such as `<script>`, is `error.NoMatch`.
pub fn selectCss(gpa: Allocator, html: []const u8, selector: []const u8, url: []const u8) SelectError![]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const doc: lxb.Document = try .parse(try utf8Of(arena, html));
    defer doc.deinit();

    const matches = try lxb.findSelectors(arena, doc.root(), selector, std.math.maxInt(usize));
    if (matches.len == 0) return error.NoMatch;
    const markdown = try extract.renderNodes(gpa, doc, matches, url);
    if (markdown.len > 0) return markdown;
    gpa.free(markdown);
    return error.NoMatch;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

fn expectType(expected: PageType, url: []const u8, html: []const u8) !void {
    const doc: lxb.Document = try .parse(html);
    defer doc.deinit();
    try testing.expectEqual(expected, classify(collect(doc, url)));
}

test "each kind of page is told from its address and markup" {
    try expectType(.article, "https://a.example/blog/how-we-built-it", "<p>Text</p>");
    try expectType(.article, "https://a.example/x", "<meta property='og:type' content='article'><p>Text</p>");
    try expectType(.documentation, "https://a.example/docs/install", "<p>Text</p>");
    try expectType(.documentation, "https://a.example/x", "<meta name='generator' content='Docusaurus v3'><p>Text</p>");
    try expectType(.forum, "https://a.example/threads/12", "<p>Text</p>");
    try expectType(.forum, "https://a.example/x", "<script type='application/ld+json'>{\"@type\":\"QAPage\"}</script>");
    try expectType(.forum, "https://a.example/x", "<article class='thread-page wide'><p>Text</p></article>");
    try expectType(.article, "https://a.example/x", "<meta property='og:type' content='article'><article class='post category-open-thread'><p>Text</p></article>");
    try expectType(.product, "https://a.example/products/sock", "<p>Text</p>");
    try expectType(.collection, "https://a.example/collections/socks", "<script type='application/ld+json'>{\"@type\": [\"CollectionPage\"]}</script>");
    const goods = "<meta property='og:type' content='product'>" ++ "<p>$12</p><p>$14</p><p>$9</p><p>$21</p>";
    try expectType(.collection, "https://a.example/categories/socks", goods ++ "<p>$18</p>");
    try expectType(.product, "https://a.example/categories/socks", goods);
    try expectType(.product, "https://a.example/x", goods ++ "<p>$18</p>");
    try expectType(.listing, "https://a.example/tags/zig", "<a href=/1>One</a>");
    try expectType(.service, "https://a.example/pricing", "<h1>Plans</h1><a href=/1>One</a>");
}

const article_page =
    \\<!doctype html><html lang="en_GB"><head><title>Page | Site</title>
    \\<base href="/en/"><link rel="shortcut canonical" href="story?id=1#top">
    \\<meta name="Description" content=" What
    \\ happened &amp; why ">
    \\<meta property="article:modified_time" content="2026-12-02">
    \\<meta property="article:author" content="https://site.example/people/1">
    \\<meta property="og:site_name" content="Site">
    \\<meta property="og:image" content="//cdn.example/a b.png">
    \\<meta name="keywords" content="zig, parsing, zig,">
    \\<script type="application/ld+json">{"@graph":[
    \\ {"@type":"WebSite","name":"Other"},
    \\ {"@type":"Person","@id":"#p","name":"Ann Lee"},
    \\ {"@type":"NewsArticle","headline":"Real &amp; <b>true</b> title","datePublished":"2026-12-01T09:00:00+09:00","author":[{"@id":"#p"},{"name":", Bo"},"Bo"]}]}</script>
    \\<script type="application/ld+json">{broken</script></head>
    \\<body><p>Text</p><a href="next">Next</a></body></html>
;

test "the canonical address speaks for one that says nothing" {
    const shop = "<link rel=canonical href=https://example.com/products/tea><p>Tea</p>";
    const cases = [_]struct { []const u8, []const u8, Signals.Path }{
        .{ "https://example.com/8812", shop, .product },
        // The address itself comes first, and a site that names its front page everywhere says nothing.
        .{ "https://example.com/blog/tea", shop, .article },
        .{ "https://example.com/8812", "<link rel=canonical href=https://example.com/><p>Tea</p>", .none },
        // `t` and `topic` are forums only with the number of a thread.
        .{ "https://example.com/t/green-tea/4512", "", .forum },
        .{ "https://example.com/topic/4512-green-tea", "", .forum },
        .{ "https://example.com/t/green-tea-cup/AB-12", "", .none },
        .{ "https://example.com/topic/tea", "", .none },
    };
    for (cases) |case| {
        const url, const html, const path = case;
        const doc: lxb.Document = try .parse(html);
        defer doc.deinit();
        try testing.expectEqual(path, collect(doc, url).path);
    }
}

test "metadata comes from JSON-LD, meta elements and links" {
    const m = try extractMetadata(testing.allocator, article_page, "https://site.example/a/b");
    defer m.deinit();
    try testing.expectEqualStrings("Real & true title", m.title.?);
    try testing.expectEqualStrings("What happened & why", m.description.?);
    try testing.expectEqualStrings("Ann Lee, Bo", m.author.?);
    try testing.expectEqualStrings("2026-12-01T09:00:00+09:00", m.published_at.?);
    try testing.expectEqualStrings("2026-12-02", m.modified_at.?);
    try testing.expectEqualStrings("https://site.example/en/story?id=1", m.canonical_url.?);
    try testing.expectEqualStrings("en-GB", m.language.?);
    try testing.expectEqualStrings("Site", m.site_name.?);
    try testing.expectEqualStrings("https://cdn.example/a%20b.png", m.image.?);
    try testing.expectEqual(null, m.license);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "zig", "parsing" }), m.tags);
    try testing.expectEqual(PageType.article, m.page_type);
    try testing.expectEqual(1, m.links_count);
}

test "a page that says nothing has no metadata, and a list does not take that of its items" {
    const empty = try extractMetadata(testing.allocator, "<p>Text", "");
    defer empty.deinit();
    inline for (.{ "title", "description", "author", "published_at", "modified_at", "canonical_url", "language", "site_name", "image", "license" }) |name|
        try testing.expectEqual(null, @field(empty, name));
    try testing.expectEqual(0, empty.tags.len);

    const list = try extractMetadata(testing.allocator,
        \\<script type="application/ld+json">[{"@type":"Article","headline":"A","author":"Ann","datePublished":"2026-01-01"},
        \\{"@type":"Article","headline":"B","author":"Bo","datePublished":"2026-01-02"}]</script>
        \\<meta name="date" content="{{ 2026 }}">
    , "https://site.example/");
    defer list.deinit();
    try testing.expectEqual(null, list.author);
    try testing.expectEqual(null, list.published_at);
}

test "links are absolute, listed once, and carry the text that a reader sees" {
    const links = try extractLinks(testing.allocator,
        \\<a href="/p"><img src="p.png"></a><a href="../q?x=1&amp;y=2#s"> A <b>bold</b>
        \\ <script>no</script>link</a><a href="/p#top">Caption</a><a href="#here">Here</a>
        \\<a href="mailto:a@b.example">Mail</a><a href="javascript:void(0)">Run</a><a href="">Empty</a><a>None</a>
        \\<a href="https://other.example/日本"><img alt="Logo"></a><map><area href="/m" alt="Map"></map>
        \\<a href="/n" aria-label="Named"></a><a href="http://[bad">Bad</a>
    , "https://site.example/a/b/c");
    defer freeLinks(testing.allocator, links);
    try testing.expectEqualDeep(@as([]const Link, &.{
        .{ .url = "https://site.example/p", .text = "Caption" },
        .{ .url = "https://site.example/a/q?x=1&y=2", .text = "A bold link" },
        .{ .url = "https://other.example/%E6%97%A5%E6%9C%AC", .text = "Logo" },
        .{ .url = "https://site.example/m", .text = "Map" },
        .{ .url = "https://site.example/n", .text = "Named" },
    }), links);
    const none = try extractLinks(testing.allocator, "<a href='/p'>No base</a>", "");
    defer freeLinks(testing.allocator, none);
    try testing.expectEqual(0, none.len);
}

test "a selection holds every match once, in document order" {
    const html = "<main><p class=a>One</p><div class=a>Two <p class=a>in</p></div></main><nav class=b><a href=/m>Menu</a></nav><aside class=ad>Ad</aside>";
    const picked = try selectCss(testing.allocator, html, "nav, .a, p.a, div", "https://site.example/x");
    defer testing.allocator.free(picked);
    try testing.expectEqualStrings("One\n\nTwo\n\nin\n\n[Menu](https://site.example/m)\n", picked);
    for ([_][]const u8{ "table", "hr, script" }) |nothing|
        try testing.expectError(error.NoMatch, selectCss(testing.allocator, html ++ "<script>x</script>", nothing, ""));
    const parts = try selectCss(testing.allocator, "<ul><li>A<li>B</ul><table><tr><td>C<td>D</table>", "li, td", "");
    defer testing.allocator.free(parts);
    try testing.expectEqualStrings("- A\n- B\n\nC\n\nD\n", parts);
    try testing.expectError(error.InvalidSelector, selectCss(testing.allocator, html, "p[", ""));
}

test "running out of memory leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            (try extractMetadata(gpa, article_page, "https://site.example/a/b")).deinit();
            freeLinks(gpa, try extractLinks(gpa, "<a href=/a>A</a><a href=/b>B</a>", "https://site.example/"));
            gpa.free(try selectCss(gpa, article_page, "p, a", "https://site.example/"));
        }
    }.run, .{});
}

test "a link written the usual way resolves as any other" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][2][]const u8{ .{ "https://example.com/a/b?c=d", "" }, .{ "http://user@example.com:8080/a/", "" }, .{ "https://example.com/a/", "/other/x" }, .{ "https://example.com", "https://cdn.test/y/" }, .{ "file:///a", "" }, .{ "", "" } }) |place| {
        const base: Base = try .of(arena, place[0], place[1]);
        var fast: usize = 0;
        for ([_][]const u8{
            "/",               "/a",                     "/a/b?x=1&y=%20#z", "/a/../b",        "/a/./b",              "//cdn.test/a",         "/a//b",                "/a?u=/../b",
            "/日本",
            "https://x.test/", "https://x.test/a?b=c#d", "HTTPS://X.test/a", "https://x.test", "https://x.test:80/a", "https://u:p@x.test/a", "http://x.test/a/../b", "https:///a",
            "b",               "../b",                   "?q=1",             " /a ",           "/a b",                "mailto:a@x.test",      "javascript:void(0)",   "/a;b=(1),*'!$@:c",
            "/.well-known/x",  "https://x.test/%",
        }) |reference| {
            errdefer std.debug.print("{s} {s}\n", .{ place[0], reference });
            const slow = try base.resolveAny(arena, reference);
            const quick = try base.resolve(arena, reference);
            try testing.expectEqual(slow == null, quick == null);
            if (slow) |url| try testing.expectEqualStrings(url, quick.?);
            fast += @intFromBool(Base.shapeOf(reference) != .other);
        }
        try testing.expect(fast >= 7);
    }
}
