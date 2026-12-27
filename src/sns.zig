//! HTML を開かずに公開 JSON から本文を作れるサイトの取得手順と整形。
//!
//! 通信はしない。`Job.request` が次に取るべき URL を返し、呼び出し側が取った応答を
//! `Job.feed` に渡すと、続きが要るか結果が出たかが分かる。取れなかったときは
//! `ExtractResult.defect` に理由が入り、ログイン壁や形の違う JSON を成功にはしない。

const std = @import("std");
const extract = @import("extract.zig");
const lxb = @import("c_lexbor.zig");
const types = @import("types.zig");
const hostOf = @import("url.zig").hostOf;
const isWithin = @import("url.zig").isWithin;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const FailKind = types.FailKind;
const ExtractResult = types.ExtractResult;

pub const Error = extract.Error;

pub const SourceKind = enum {
    none,
    youtube_watch,
    x_status,
    x_profile,
    bluesky_post,
    bluesky_profile,
    reddit_post,
    reddit_listing,
    reddit_user,
    reddit_wiki,
    stackexchange_question,
    jma_amedas,
    jma_forecast,
    nhk_top,
    egov_law,
    npm_package,
};

/// 応答の読み方。同じサイトでも API ごとに形が違う。
pub const Format = enum {
    fxtwitter,
    vxtwitter,
    x_conversation,
    x_profile,
    x_user,
    bluesky_thread,
    bluesky_handle,
    bluesky_profile,
    bluesky_feed,
    youtube_html,
    youtube_player,
    youtube_captions,
    reddit_post,
    /// 途中で切れた枝。投稿と同じ形で、枝の先だけが入っている。
    reddit_branch,
    reddit_more,
    reddit_listing,
    reddit_about,
    reddit_wiki,
    stackexchange_question,
    stackexchange_answers,
    jma_latest_time,
    jma_map,
    jma_forecast,
    jma_overview,
    nhk_settings,
    nhk_news,
    egov_law,
    npm_manifest,
    /// JSON ではなく、パッケージの中の README.md そのもの。
    npm_readme,
    /// 全部の版が入った JSON。README だけを読む。
    npm_document,
};

pub const Endpoint = struct {
    url: []const u8,
    format: Format,
    /// null なら GET。あれば、この JSON を `Content-Type: application/json` で POST する。
    post_json: ?[]const u8 = null,
    /// この宛先が求める `Name: Value`。利用者のヘッダとは別のもので、`http.FetchOptions.extra_headers` にそのまま渡せる。
    headers: []const []const u8 = &.{},
};

/// Reddit は、リンクの見出しを作るロボットにだけ、ログインなしで JSON を返す。試す順。
const reddit_agents = [_][]const []const u8{
    &.{"User-Agent: Twitterbot/1.0"},
    &.{"User-Agent: facebookexternalhit/1.1"},
    &.{"User-Agent: Mozilla/5.0 (compatible; Discordbot/2.0; +https://discordapp.com)"},
};

pub const Route = struct {
    kind: SourceKind = .none,
    /// 試す順。最大 3 件。YouTube の字幕や Reddit の続きのコメントのように、応答を見て決まる URL は含まない。
    endpoints: []const Endpoint = &.{},
};

/// ログインなしで読める経路がないと分かっている URL。どの段で取っても、ログイン画面か空の画面しか返らない。
pub const Refusal = enum {
    x_search,
    x_list,
    x_article,
    reddit_search,

    pub fn failKind(self: Refusal) FailKind {
        return switch (self) {
            .x_article => .blocked,
            .x_search, .x_list, .reddit_search => .unsupported_type,
        };
    }

    pub fn message(self: Refusal) []const u8 {
        return switch (self) {
            .x_search => "X の検索は、ログインなしでは読めません",
            .x_list => "X のリストは、ログインなしでは読めません",
            .x_article => "X の記事の番号だけの URL は、ログインなしでは読めません。記事を載せたポストの URL を指定してください",
            .reddit_search => "Reddit の検索は、ログインなしでは読めません",
        };
    }
};

/// 取りに行く前に断るべき URL なら、その理由。
pub fn refusal(url: []const u8) ?Refusal {
    const address = Address.parse(url) orelse return null;
    const segments = address.segments();
    if (segments.len == 0) return null;
    const first = segments[0];
    switch (address.site() orelse return null) {
        .x => {
            if (std.mem.eql(u8, first, "search") or (segments.len == 2 and std.mem.eql(u8, first, "hashtag"))) return .x_search;
            if (segments.len < 3 or !std.mem.eql(u8, first, "i")) return null;
            if (std.mem.eql(u8, segments[1], "lists")) return .x_list;
            return if (std.mem.eql(u8, segments[1], "article")) .x_article else null;
        },
        .reddit => {
            const last = segments[segments.len - 1];
            const is_scoped = segments.len == 3 and std.mem.eql(u8, first, "r");
            const is_search = std.mem.eql(u8, last, "search") or std.mem.eql(u8, last, "search.json");
            return if (is_search and (segments.len == 1 or is_scoped)) .reddit_search else null;
        },
        else => return null,
    }
}

/// URL から取得元と、叩く URL の候補を決める。文字列は `arena` か `url` を指す。
pub fn route(arena: Allocator, url: []const u8) Allocator.Error!Route {
    const target: Target = .parse(url);
    return .{ .kind = target, .endpoints = (try target.endpoints(arena)).items };
}

// ---------------------------------------------------------------------------
// URL

const Site = enum { youtube, youtu_be, x, bluesky, reddit, redd_it, jma, nhk, egov, npm };

const Address = struct {
    host: []const u8,
    /// これより深いパスは切り捨てる。
    buffer: [8][]const u8 = undefined,
    count: usize = 0,
    query: []const u8,
    fragment: []const u8,

    const sites = [_]struct { []const u8, Site }{
        .{ "youtube.com", .youtube },   .{ "youtu.be", .youtu_be },
        .{ "x.com", .x },               .{ "twitter.com", .x },
        .{ "fxtwitter.com", .x },       .{ "api.fxtwitter.com", .x },
        .{ "vxtwitter.com", .x },       .{ "api.vxtwitter.com", .x },
        .{ "fixupx.com", .x },          .{ "fixvx.com", .x },
        .{ "bsky.app", .bluesky },      .{ "reddit.com", .reddit },
        .{ "old.reddit.com", .reddit }, .{ "new.reddit.com", .reddit },
        .{ "redd.it", .redd_it },       .{ "jma.go.jp", .jma },
        .{ "nhk.or.jp", .nhk },         .{ "npmjs.com", .npm },
        .{ "laws.e-gov.go.jp", .egov }, .{ "elaws.e-gov.go.jp", .egov },
    };

    fn parse(url: []const u8) ?Address {
        const scheme, const rest = std.mem.cut(u8, url, "://") orelse return null;
        if (!std.ascii.eqlIgnoreCase(scheme, "https") and !std.ascii.eqlIgnoreCase(scheme, "http")) return null;
        const authority_end = std.mem.findAny(u8, rest, "/?#") orelse rest.len;
        const before_fragment, const fragment = std.mem.cutScalar(u8, rest[authority_end..], '#') orelse .{ rest[authority_end..], "" };
        const path, const query = std.mem.cutScalar(u8, before_fragment, '?') orelse .{ before_fragment, "" };
        var self: Address = .{ .host = hostOf(url) orelse return null, .query = query, .fragment = fragment };
        var parts = std.mem.tokenizeScalar(u8, path, '/');
        while (parts.next()) |part| : (self.count += 1) {
            if (self.count == self.buffer.len) break;
            self.buffer[self.count] = part;
        }
        return self;
    }

    fn segments(self: *const Address) []const []const u8 {
        return self.buffer[0..self.count];
    }

    fn site(self: *const Address) ?Site {
        var host = self.host;
        for ([_][]const u8{ "www.", "m.", "mobile.", "music." }) |prefix| if (std.ascii.startsWithIgnoreCase(host, prefix)) {
            host = host[prefix.len..];
            break;
        };
        for (sites) |known| if (std.ascii.eqlIgnoreCase(host, known[0])) return known[1];
        return null;
    }
};

/// 2026 年のコメントの番号は 13 文字ある。
const max_reddit_id = 16;

const Target = union(SourceKind) {
    none,
    /// 動画 ID
    youtube_watch: []const u8,
    x_status: struct { user: []const u8, id: []const u8 },
    /// ハンドル
    x_profile: []const u8,
    bluesky_post: struct { actor: []const u8, rkey: []const u8 },
    /// ハンドルか DID
    bluesky_profile: []const u8,
    reddit_post: struct { id: []const u8, comment: ?[]const u8, query: []const u8 },
    /// `sort` は、URL になければ空。
    reddit_listing: struct { sub: []const u8, sort: []const u8, query: []const u8 },
    /// `tab` は、URL になければ空。
    reddit_user: struct { name: []const u8, tab: []const u8, query: []const u8 },
    reddit_wiki: struct { sub: []const u8, page: []const u8 },
    stackexchange_question: struct { host: []const u8, id: []const u8 },
    jma_amedas,
    /// 府県予報区の番号。全国なら null。
    jma_forecast: ?[]const u8,
    nhk_top,
    /// 法令 ID。改正の時点を指した URL なら `revision` もある。
    egov_law: struct { id: []const u8, revision: ?[]const u8 },
    /// `version` は、URL になければ `latest`。
    npm_package: struct { name: []const u8, version: []const u8 },

    fn parse(url: []const u8) Target {
        const address = Address.parse(url) orelse return .none;
        const segments = address.segments();
        if (stackExchange(address.host, segments)) |question| return question;
        return switch (address.site() orelse return .none) {
            .youtube => youtube(segments, address.query),
            .youtu_be => if (segments.len > 0) video(segments[0]) else .none,
            .x => xStatus(segments) orelse xProfile(segments),
            .bluesky => bluesky(segments),
            .reddit => reddit(segments, address.query),
            .redd_it => if (segments.len == 1 and isId(segments[0], max_reddit_id)) .{ .reddit_post = .{ .id = segments[0], .comment = null, .query = "" } } else .none,
            .jma => jma(segments, address.fragment),
            .nhk => if (segments.len == 0) .nhk_top else .none,
            .egov => egovLaw(segments, address.query),
            .npm => npmPackage(segments, address.query),
        };
    }

    /// `/law/<法令 ID>`、`/law/<法令 ID>/<改正>`、`/document?lawid=<法令 ID>`。
    fn egovLaw(segments: []const []const u8, query: []const u8) Target {
        if (segments.len == 1 and std.mem.eql(u8, segments[0], "document")) {
            var params = std.mem.tokenizeScalar(u8, query, '&');
            while (params.next()) |param| if (std.mem.cutPrefix(u8, param, "lawid=")) |id| {
                const law, const revision = std.mem.cutScalar(u8, id, '_') orelse .{ id, null };
                return lawId(law, revision);
            };
            return .none;
        }
        if (segments.len < 2 or segments.len > 3 or !std.mem.eql(u8, segments[0], "law")) return .none;
        return lawId(segments[1], if (segments.len == 3) segments[2] else null);
    }

    fn lawId(id: []const u8, revision: ?[]const u8) Target {
        if (id.len != 15 or !isId(id, 15)) return .none;
        if (revision) |r| if (!isId(r, 40)) return .none;
        return .{ .egov_law = .{ .id = id, .revision = revision } };
    }

    /// `/package/<名前>`、`/package/@<組織>/<名前>`、その後ろの `/v/<版>`。ほかのタブは別の中身なので扱わない。
    fn npmPackage(segments: []const []const u8, query: []const u8) Target {
        if (segments.len < 2 or !std.mem.eql(u8, segments[0], "package")) return .none;
        if (std.mem.find(u8, query, "activeTab=") != null and std.mem.find(u8, query, "activeTab=readme") == null) return .none;
        const is_scoped = segments[1][0] == '@';
        const end: usize = if (is_scoped) 3 else 2;
        if (segments.len < end) return .none;
        for (segments[1..], 1..) |part, i| {
            const text = if (i == 1 and is_scoped) part[1..] else part;
            if (text.len == 0 or text.len > 214 or isOneOf(text, &.{ ".", ".." })) return .none;
            for (text) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "-._~+", c) == null) return .none;
        }
        const version = switch (segments.len - end) {
            0 => "latest",
            2 => if (std.mem.eql(u8, segments[end], "v")) segments[end + 1] else return .none,
            else => return .none,
        };
        const start = segments[1].ptr;
        const last = segments[end - 1];
        return .{ .npm_package = .{ .name = start[0 .. @intFromPtr(last.ptr) - @intFromPtr(start) + last.len], .version = version } };
    }

    fn youtube(segments: []const []const u8, query: []const u8) Target {
        if (segments.len == 1 and std.mem.eql(u8, segments[0], "watch")) {
            var params = std.mem.tokenizeScalar(u8, query, '&');
            while (params.next()) |param| if (std.mem.cutPrefix(u8, param, "v=")) |id| return video(id);
            return .none;
        }
        if (segments.len < 2) return .none;
        for ([_][]const u8{ "shorts", "live", "embed", "v" }) |kind| if (std.mem.eql(u8, segments[0], kind)) return video(segments[1]);
        return .none;
    }

    fn video(id: []const u8) Target {
        return if (id.len == 11 and isId(id, 11)) .{ .youtube_watch = id } else .none;
    }

    /// `/<user>/status/<id>`、`/i/web/status/<id>`、`/status/<id>` など。どれでもなければ null。
    /// `/<user>/article/<id>` の番号も、記事を載せたポストのもの。`/i/article/<id>` だけは記事の番号になる。
    fn xStatus(segments: []const []const u8) ?Target {
        for (segments, 0..) |segment, i| {
            const is_article = i == 1 and std.mem.eql(u8, segment, "article") and !std.mem.eql(u8, segments[0], "i");
            if (!is_article and !std.mem.eql(u8, segment, "status") and !std.mem.eql(u8, segment, "statuses")) continue;
            if (i + 1 == segments.len) return .none;
            const id = segments[i + 1];
            if (id.len > 20 or !isNumber(id)) return .none;
            // `i` は利用者名の代わりに使える。`2` は fxtwitter の API の版。
            const user = if (i == 1 and isId(segments[0], 15) and !std.mem.eql(u8, segments[0], "2")) segments[0] else "i";
            return .{ .x_status = .{ .user = user, .id = id } };
        }
        return null;
    }

    fn xProfile(segments: []const []const u8) Target {
        const is_profile = segments.len == 1 or (segments.len == 2 and std.mem.eql(u8, segments[1], "with_replies"));
        if (!is_profile or segments[0].len == 0 or segments[0].len > 15) return .none;
        for (segments[0]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return .none;
        const reserved = std.StaticStringMapWithEql(void, std.ascii.eqlIgnoreCase).initComptime(.{
            .{"i"},       .{"home"},   .{"explore"}, .{"search"},   .{"settings"}, .{"notifications"}, .{"messages"},
            .{"login"},   .{"logout"}, .{"signup"},  .{"tos"},      .{"privacy"},  .{"about"},         .{"jobs"},
            .{"compose"}, .{"intent"}, .{"share"},   .{"download"}, .{"hashtag"},  .{"account"},       .{"status"},
        });
        return if (reserved.has(segments[0])) .none else .{ .x_profile = segments[0] };
    }

    fn bluesky(segments: []const []const u8) Target {
        if (segments.len < 2 or !std.mem.eql(u8, segments[0], "profile")) return .none;
        for (segments[1]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, ".-_:", c) == null) return .none;
        if (segments.len == 2) return .{ .bluesky_profile = segments[1] };
        if (segments.len != 4 or !std.mem.eql(u8, segments[2], "post") or !isId(segments[3], 64)) return .none;
        return .{ .bluesky_post = .{ .actor = segments[1], .rkey = segments[3] } };
    }

    fn reddit(segments: []const []const u8, query: []const u8) Target {
        // `/r/<sub>/comments/<id>/<slug>/<comment>`、`/user/<name>/comments/<id>`、`/comments/<id>`。
        for (segments, 0..) |segment, i| {
            if (i > 2 or !std.mem.eql(u8, segment, "comments")) continue;
            if (i + 1 == segments.len) break;
            if (!isId(segments[i + 1], max_reddit_id)) return .none;
            const comment = if (i + 3 < segments.len and isId(segments[i + 3], max_reddit_id)) segments[i + 3] else null;
            return .{ .reddit_post = .{ .id = segments[i + 1], .comment = comment, .query = query } };
        }
        if (segments.len < 2) return .none;
        const kind, const name = segments[0..2].*;
        if (std.mem.eql(u8, kind, "user") or std.mem.eql(u8, kind, "u")) {
            const tab = if (segments.len == 2) "" else segments[2];
            if (segments.len > 3 or !isId(name, 32) or !isOneOf(tab, &.{ "", "overview", "submitted", "comments" })) return .none;
            return .{ .reddit_user = .{ .name = name, .tab = tab, .query = query } };
        }
        if (!std.mem.eql(u8, kind, "r")) return .none;
        // `a+b` は 2 つをまとめた一覧。
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '+') return .none;
        const page = if (segments.len == 2) "" else segments[2];
        if (std.mem.eql(u8, page, "wiki")) {
            // 切り捨てたパスがあるかもしれないので、別のページを返さないように任せる。
            if (segments.len == 8) return .none;
            for (segments[3..]) |part| {
                for (part) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "_-%.", c) == null) return .none;
                if (isOneOf(part, &.{ ".", "..", "pages", "revisions" }) or std.mem.endsWith(u8, part, ".json")) return .none;
            }
            if (segments.len == 3) return .{ .reddit_wiki = .{ .sub = name, .page = "index" } };
            // `segments` は呼び出し側の配列なので、URL のほうを指す。
            const start = segments[3].ptr;
            const last = segments[segments.len - 1];
            return .{ .reddit_wiki = .{ .sub = name, .page = start[0 .. @intFromPtr(last.ptr) - @intFromPtr(start) + last.len] } };
        }
        if (segments.len > 3 or !isOneOf(page, &.{ "", "hot", "new", "top", "rising", "controversial" })) return .none;
        return .{ .reddit_listing = .{ .sub = name, .sort = page, .query = query } };
    }

    /// `/questions/<id>/<slug>` か `/q/<id>`。Stack Exchange でなければ null。
    fn stackExchange(address_host: []const u8, segments: []const []const u8) ?Target {
        const host = if (std.ascii.startsWithIgnoreCase(address_host, "www.")) address_host["www.".len..] else address_host;
        const is_network = for ([_][]const u8{
            "stackoverflow.com", "stackexchange.com", "superuser.com", "serverfault.com", "askubuntu.com", "stackapps.com", "mathoverflow.net",
        }) |domain| {
            if (isWithin(host, domain)) break true;
        } else false;
        if (!is_network) return null;
        if (segments.len < 2 or !isOneOf(segments[0], &.{ "questions", "q" }) or !isNumber(segments[1]) or segments[1].len > 12) return .none;
        for (host) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return .none;
        return .{ .stackexchange_question = .{ .host = host, .id = segments[1] } };
    }

    /// アメダスは全国の表だけを扱う。地域や 1 地点を指定した URL に全国の表を返すと、頼まれたものと違ってしまう。
    fn jma(segments: []const []const u8, fragment: []const u8) Target {
        const is_page = segments.len == 2 or (segments.len == 3 and std.mem.eql(u8, segments[2], "index.html"));
        if (!is_page or !std.mem.eql(u8, segments[0], "bosai")) return .none;
        if (std.mem.eql(u8, segments[1], "forecast")) return jmaForecast(fragment);
        if (!std.mem.eql(u8, segments[1], "amedas")) return .none;
        if (std.mem.find(u8, fragment, "amdno=") != null) return .none;
        if (std.mem.find(u8, fragment, "area_type=") != null and std.mem.find(u8, fragment, "area_type=japan") == null) return .none;
        return .jma_amedas;
    }

    /// 全国と府県予報区だけを扱う。市町村などの番号は、別の表がないと府県予報区に直せない。
    fn jmaForecast(fragment: []const u8) Target {
        var area_type: []const u8 = "japan";
        var code: []const u8 = "";
        var params = std.mem.tokenizeScalar(u8, fragment, '&');
        while (params.next()) |param| {
            const name, const value = std.mem.cutScalar(u8, param, '=') orelse continue;
            if (std.mem.eql(u8, name, "area_type")) area_type = value;
            if (std.mem.eql(u8, name, "area_code")) code = value;
            if (std.mem.eql(u8, name, "lang") and !std.mem.eql(u8, value, "ja")) return .none;
        }
        if (std.mem.eql(u8, area_type, "japan")) return .{ .jma_forecast = null };
        if (!std.mem.eql(u8, area_type, "offices") or code.len != 6) return .none;
        for (code) |c| if (!std.ascii.isDigit(c)) return .none;
        // 十勝と奄美は、隣の予報区のファイルに入っていて、自分のファイルがない。
        for ([_][]const u8{ "014030", "460040" }) |shared| if (std.mem.eql(u8, code, shared)) return .none;
        return .{ .jma_forecast = code };
    }

    fn isOneOf(text: []const u8, names: []const []const u8) bool {
        for (names) |name| if (std.mem.eql(u8, text, name)) return true;
        return false;
    }

    fn isNumber(text: []const u8) bool {
        for (text) |c| if (!std.ascii.isDigit(c)) return false;
        return text.len > 0;
    }

    fn isId(text: []const u8, max: usize) bool {
        if (text.len == 0 or text.len > max) return false;
        for (text) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
        return true;
    }

    fn endpoints(self: Target, arena: Allocator) Allocator.Error!std.ArrayList(Endpoint) {
        var out: std.ArrayList(Endpoint) = .empty;
        switch (self) {
            .none => {},
            .youtube_watch => |id| {
                try out.append(arena, .{ .format = .youtube_html, .url = try std.fmt.allocPrint(arena, "https://www.youtube.com/watch?v={s}", .{id}) });
                for ([_]InnerTubeClient{ .ios, .android }) |client| try out.append(arena, try playerRequest(arena, id, client));
            },
            .x_status => |x| {
                try out.append(arena, .{ .format = .fxtwitter, .url = try std.fmt.allocPrint(arena, "https://api.fxtwitter.com/{s}/status/{s}", .{ x.user, x.id }) });
                try out.append(arena, .{ .format = .vxtwitter, .url = try std.fmt.allocPrint(arena, "https://api.vxtwitter.com/{s}/status/{s}", .{ x.user, x.id }) });
            },
            .bluesky_post => |b| {
                try out.append(arena, try blueskyThread(arena, b.actor, b.rkey));
                // スレッドの API はハンドルのままでも通る。引けなかったときだけ DID に直してやり直す。
                if (!std.mem.startsWith(u8, b.actor, "did:")) try out.append(arena, .{
                    .format = .bluesky_handle,
                    .url = try std.fmt.allocPrint(arena, "https://public.api.bsky.app/xrpc/com.atproto.identity.resolveHandle?handle={s}", .{b.actor}),
                });
            },
            .bluesky_profile => |actor| try out.append(arena, .{
                .format = .bluesky_profile,
                .url = try std.fmt.allocPrint(arena, "https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile?actor={s}", .{actor}),
            }),
            .x_profile => |handle| {
                try out.append(arena, try xProfilePage(arena, handle, ""));
                try out.append(arena, .{ .format = .x_user, .url = try std.fmt.allocPrint(arena, "https://api.fxtwitter.com/{s}", .{handle}) });
            },
            .reddit_post, .reddit_listing, .reddit_user, .reddit_wiki => {
                const format: Format, const path = switch (self) {
                    .reddit_post => |r| .{ .reddit_post, try std.fmt.allocPrint(arena, "comments/{s}/{s}{s}{s}.json?limit=200{s}", .{
                        r.id,
                        if (r.comment != null) "_/" else "",
                        r.comment orelse "",
                        if (r.comment != null) "/" else "",
                        try redditParams(arena, r.query, &.{"sort"}),
                    }) },
                    .reddit_listing, .reddit_wiki => .{ if (self == .reddit_wiki) .reddit_wiki else .reddit_listing, try self.redditPath(arena) },
                    .reddit_user => |r| .{ .reddit_about, try std.fmt.allocPrint(arena, "user/{s}/about/.json", .{r.name}) },
                    else => unreachable,
                };
                const url = try std.mem.concat(arena, u8, &.{ reddit_origin, path });
                for (reddit_agents) |headers| try out.append(arena, .{ .format = format, .url = url, .headers = headers });
            },
            .stackexchange_question => |q| try out.append(arena, .{ .format = .stackexchange_question, .url = try stackExchangeUrl(arena, q.host, q.id, "?") }),
            .jma_amedas => try out.append(arena, .{ .format = .jma_latest_time, .url = "https://www.jma.go.jp/bosai/amedas/data/latest_time.txt" }),
            .jma_forecast => |code| {
                const data = "https://www.jma.go.jp/bosai/forecast/data/";
                try out.append(arena, .{ .format = .jma_forecast, .url = try std.fmt.allocPrint(arena, data ++ "forecast/{s}.json", .{code orelse "010000"}) });
                if (code) |c| try out.append(arena, .{ .format = .jma_overview, .url = try std.fmt.allocPrint(arena, data ++ "overview_forecast/{s}.json", .{c}) });
            },
            .nhk_top => {
                try out.append(arena, .{ .format = .nhk_settings, .url = "https://www.nhk.or.jp/assets/settings/noltopv2.json" });
                try out.append(arena, .{ .format = .nhk_news, .url = "https://api.nhk.jp/r8/l/newsarticle/pl/news-nwa-main-nationwide.json?size=7" });
            },
            .egov_law => |law| try out.append(arena, .{ .format = .egov_law, .url = try std.fmt.allocPrint(arena, "https://laws.e-gov.go.jp/api/2/law_data/{s}{s}{s}", .{
                law.id, if (law.revision != null) "_" else "", law.revision orelse "",
            }) }),
            .npm_package => |p| try out.append(arena, .{ .format = .npm_manifest, .url = try std.fmt.allocPrint(arena, "https://registry.npmjs.org/{s}/{s}", .{ p.name, p.version }) }),
        }
        return out;
    }

    /// 一覧と Wiki の JSON。`.json` は、パスの最後の `/` の後に付ける。Wiki だけは、付けると HTML になるので、名前に続ける。
    fn redditPath(self: Target, arena: Allocator) Allocator.Error![]const u8 {
        return switch (self) {
            .reddit_wiki => |r| std.fmt.allocPrint(arena, "r/{s}/wiki/{s}.json", .{ r.sub, r.page }),
            .reddit_listing => |r| std.fmt.allocPrint(arena, "{s}.json?limit=100{s}", .{ try self.redditFolder(arena), try redditParams(arena, r.query, &reddit_list_params) }),
            .reddit_user => |r| std.fmt.allocPrint(arena, "{s}.json?limit=100{s}", .{ try self.redditFolder(arena), try redditParams(arena, r.query, &reddit_list_params) }),
            else => unreachable,
        };
    }

    /// 一覧のページのパス。末尾は `/`。
    fn redditFolder(self: Target, arena: Allocator) Allocator.Error![]const u8 {
        const kind, const name, const page = switch (self) {
            .reddit_listing => |r| .{ "r", r.sub, r.sort },
            .reddit_user => |r| .{ "user", r.name, r.tab },
            else => unreachable,
        };
        return std.fmt.allocPrint(arena, "{s}/{s}/{s}{s}", .{ kind, name, page, if (page.len > 0) "/" else "" });
    }
};

/// `www` は、どの UA でも 403 を返す。
const reddit_origin = "https://old.reddit.com/";

const reddit_list_params = [_][]const u8{ "sort", "t", "after", "before" };

/// 利用者の URL にあった並べ方とページの位置。落とすと、別のページの中身を返してしまう。
fn redditParams(arena: Allocator, query: []const u8, names: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var params = std.mem.tokenizeScalar(u8, query, '&');
    while (params.next()) |param| {
        const name, const value = std.mem.cutScalar(u8, param, '=') orelse continue;
        if (Target.isOneOf(name, names) and Target.isId(value, 32)) try out.print(arena, "&{s}={s}", .{ name, value });
    }
    return out.items;
}

/// `with_replies=1` がないと、必ず 500 が返る(2026-12)。
fn xProfilePage(arena: Allocator, handle: []const u8, cursor: []const u8) Allocator.Error!Endpoint {
    return .{ .format = .x_profile, .url = try std.fmt.allocPrint(arena, "https://api.fxtwitter.com/2/profile/{s}/statuses?with_replies=1{s}{s}", .{
        handle, if (cursor.len > 0) "&cursor=" else "", try percentEncode(arena, cursor),
    }) };
}

fn xConversationPage(arena: Allocator, id: []const u8, cursor: []const u8) Allocator.Error!Endpoint {
    return .{ .format = .x_conversation, .url = try std.fmt.allocPrint(arena, "https://api.fxtwitter.com/2/conversation/{s}{s}{s}", .{
        id, if (cursor.len > 0) "?cursor=" else "", try percentEncode(arena, cursor),
    }) };
}

pub fn percentEncode(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.findScalar(u8, "-._~", c) != null) try out.append(arena, c) else try out.print(arena, "%{X:0>2}", .{c});
    }
    return out.items;
}

/// `stackoverflow.com` は `stackoverflow`、`math.stackexchange.com` は `math` と呼ぶ。`.com` でないサイトは、ドメインのまま。
fn stackExchangeUrl(arena: Allocator, host: []const u8, id: []const u8, comptime rest: []const u8) Allocator.Error![]const u8 {
    const site = for ([_][]const u8{ ".stackexchange.com", ".com" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(host, suffix)) break host[0 .. host.len - suffix.len];
    } else host;
    return std.fmt.allocPrint(arena, "https://api.stackexchange.com/2.3/questions/{s}" ++ rest ++ "site={s}&filter=withbody", .{ id, site });
}

fn blueskyThread(arena: Allocator, actor: []const u8, rkey: []const u8) Allocator.Error!Endpoint {
    return .{ .format = .bluesky_thread, .url = try std.fmt.allocPrint(
        arena,
        "https://public.api.bsky.app/xrpc/app.bsky.feed.getPostThread?uri=at://{s}/app.bsky.feed.post/{s}&depth=4&parentHeight=5",
        .{ actor, rkey },
    ) };
}

// ---------------------------------------------------------------------------
// 取得の進行

/// Reddit の投稿は題名も本文のうちで、題名しかないものも多い。
pub fn isTitlePartOfPost(url: []const u8) bool {
    return isWithin(hostOf(url) orelse return false, "reddit.com");
}

test isTitlePartOfPost {
    try testing.expect(isTitlePartOfPost("https://www.reddit.com/r/a/comments/b/c/"));
    try testing.expect(!isTitlePartOfPost("https://notreddit.com/r/a/comments/b/c/"));
    try testing.expect(!isTitlePartOfPost("not a url"));
}

/// 1 件の取得。使い方:
///
///     var job = try sns.Job.init(arena, url) orelse return 通常の取得;
///     const result = while (job.request()) |endpoint| {
///         if (try job.feed(gpa, 取得(endpoint))) |result| break result;
///     } else unreachable;
///
/// 応答は、続きを読むもの(`Limits`)を除いて、多くても 5 回で終わる。続きが途中で取れなくなっても、
/// それまでに取れた分で結果を作り、足りないことを本文と `coverage` に書く。
/// `arena` は job より長く生かしておくこと。
pub const Job = struct {
    arena: Allocator,
    target: Target,
    limits: Limits,
    queue: std.ArrayList(Endpoint),
    at: usize = 0,
    /// 返信やコメントを、どこまで載せたか。結果が出た後に読む。それらのない種類なら null。
    coverage: ?Coverage = null,
    /// 続きを取るのをやめた理由。
    stop: ?Incomplete = null,
    /// これまでの失敗のうち、いちばん確かなもの。
    failure: ?FailKind = null,
    /// 投稿やページが無いと答えた候補があった。ほかの候補が拒否しても、結論は変わらない。
    absent: bool = false,
    /// 続きの応答を待つ間の、最初に取れた応答。ポスト、投稿、質問、プロフィール、天気予報。
    held: Value = .null,
    replies: Replies = .{},
    x: XPages = .{},
    reddit: RedditMore = .{},
    /// Stack Exchange の回答。
    answers: []const Value = &.{},
    overview: Value = .null,
    readme: []const u8 = "",
    nhk: Nhk = .{},
    video: Video = .{},
    /// `requests` が渡した要求のうち、応答をまだ受け取っていない数。
    in_flight: usize = 0,

    /// この URL を JSON から取る手順がなければ null。
    pub fn init(arena: Allocator, url: []const u8) Allocator.Error!?Job {
        return initWithin(arena, url, .{});
    }

    pub fn initWithin(arena: Allocator, url: []const u8, limits: Limits) Allocator.Error!?Job {
        const target: Target = .parse(url);
        if (target == .none) return null;
        return .{ .arena = arena, .target = target, .limits = limits, .queue = try target.endpoints(arena) };
    }

    pub fn kind(self: *const Job) SourceKind {
        return self.target;
    }

    /// 次に取る URL。`feed` が結果を返した後に呼んではいけない。
    pub fn request(self: *const Job) ?Endpoint {
        return if (self.at < self.queue.items.len) self.queue.items[self.at] else null;
    }

    /// 同時に取ってよい要求。応答は、結果が返るまで、この順に 1 件ずつ `feed` へ渡す。
    /// `request` だけを使っても結果は作れるが、Reddit の続きは 1 件ずつになり、読み切れないスレッドでは 1 件で終わる。
    pub fn requests(self: *Job) Allocator.Error![]const Endpoint {
        const first = self.request() orelse return &.{};
        if (self.in_flight == 0) {
            if (first.format == .reddit_more or first.format == .reddit_branch) {
                const room = @min(self.limits.reddit_requests - self.reddit.requests, max_parallel);
                while (self.queue.items.len - self.at < room and !self.reddit.isDone())
                    try self.queue.append(self.arena, try self.reddit.next(self.arena, self.target.reddit_post.id, first.headers));
                self.in_flight = self.queue.items.len - self.at;
            } else self.in_flight = 1;
        }
        // `feed` は `queue` を伸ばすことがある。
        return self.arena.dupe(Endpoint, self.queue.items[self.at..][0..self.in_flight]);
    }

    /// 1 つのサイトへ同時に送る要求の数。
    const max_parallel = 6;

    /// `request` か `requests` の応答を渡す。応答が届かなかったときは null を渡す。
    /// 続きがあれば null を返す。結果は `gpa` で確保し、`extract.deinit` で放す。
    pub fn feed(self: *Job, gpa: Allocator, response: ?types.HttpResponse) Error!?ExtractResult {
        const endpoint = self.queue.items[self.at];
        self.at += 1;
        self.in_flight -|= 1;
        var step: Step = if (response) |r| switch (r.status) {
            200 => try self.read(gpa, endpoint, r),
            else => try self.refused(endpoint.format, r),
        } else .{ .failed = .network_error };
        if (self.isContinuation(endpoint.format)) switch (step) {
            .missing, .gone, .absent, .failed => {
                self.stop = if (response != null and response.?.status == 429) .rate_limited else .refused;
                step = if (endpoint.format == .npm_readme) .part else self.proceed();
            },
            .done, .follow, .part => {},
        };

        switch (step) {
            .done => |result| return result,
            .follow => |next| try self.queue.insert(self.arena, self.at, next),
            .missing => return try failed(gpa, .invalid_url),
            .absent => self.absent = true,
            .gone => return try failed(gpa, .http_error),
            .failed => |reason| if (self.failure == null or certainty(reason) > certainty(self.failure.?)) {
                self.failure = reason;
            },
            .part => {},
        }
        if (self.at < self.queue.items.len) return null;
        if (self.target == .nhk_top) if (try self.nhk.finish(gpa, self.arena)) |result| return result;
        if (self.target == .jma_forecast and self.held != .null) {
            var doc: Doc = .{ .arena = self.arena };
            const reason = if (self.target.jma_forecast != null) try writeOffice(&doc, self.held, self.overview) else try writeNationwide(&doc, self.held);
            return if (reason == .none) try doc.finish(gpa) else try failed(gpa, reason);
        }
        if (self.video.about != null) return try self.video.finish(gpa);
        if (self.held != .null or self.x.posts.count() > 0) if (try self.assemble()) |ready| {
            var doc = ready;
            return try doc.finish(gpa);
        };
        if (self.absent) return try failed(gpa, .http_error);
        const reason = self.failure orelse .network_error;
        // 写しを返すサービスが止まっていても、x.com のページはブラウザ段で開ける。
        const is_x = self.target == .x_status or self.target == .x_profile;
        return try failed(gpa, if (is_x and reason == .http_error) .network_error else reason);
    }

    /// 本文になるものはもう取れていて、足りない分を取っている要求か。
    fn isContinuation(self: *const Job, format: Format) bool {
        return switch (format) {
            .x_conversation, .reddit_branch, .reddit_more, .stackexchange_answers, .npm_readme, .npm_document => true,
            .x_profile, .x_user => self.x.posts.count() > 0,
            .reddit_listing => self.target == .reddit_user and self.redditHasNoPosts(),
            else => false,
        };
    }

    /// 停止された利用者は、情報だけがあって一覧がない。
    fn redditHasNoPosts(self: *const Job) bool {
        return isTrue(self.held, "is_suspended");
    }

    /// 欲しいものが取れたので、まだ送っていない候補を捨てる。続けて `then` を呼ばなければ、ここで組み立てに移る。
    fn proceed(self: *Job) Step {
        self.queue.shrinkRetainingCapacity(self.at + self.in_flight);
        return .part;
    }

    fn then(self: *Job, next: Endpoint) Allocator.Error!Step {
        _ = self.proceed();
        try self.queue.append(self.arena, next);
        return .part;
    }

    /// 取れた分から本文を作る。`held` だけでは結果にならないものなら null。
    fn assemble(self: *Job) Error!?Doc {
        const arena = self.arena;
        var doc: Doc = .{ .arena = arena };
        switch (self.target) {
            .x_status => {
                const post = try fxPost(arena, self.held, 0);
                try writePost(&doc, post, "X ポスト");
                if (self.x.ancestors.len > 0) {
                    try doc.heading(2, "これより前の投稿");
                    for (self.x.ancestors) |ancestor| {
                        const reply = try xReply(arena, ancestor);
                        try doc.comment(0, reply.who, reply.score, reply.text);
                    }
                }
                try self.writeReplies(&doc, "返信", int(self.held, "replies"));
            },
            .x_profile => |handle| if (!try writeXProfile(&doc, self.held, &self.x, handle)) return null,
            .reddit_post => |r| {
                try writeRedditPost(&doc, self.held);
                // 1 件のコメントを指す URL なら、スレッド全体の件数とは比べられない。
                try self.writeReplies(&doc, "コメント", if (r.comment == null) int(self.held, "num_comments") else null);
            },
            // 一覧が取れなかった利用者。
            .reddit_user => {
                if (!self.redditHasNoPosts()) return null;
                try writeRedditUser(&doc, self.held);
                try doc.paragraph("(このアカウントは停止されています)");
            },
            .stackexchange_question => |q| {
                try writeQuestion(&doc, self.held, q.host);
                const reported = int(self.held, "answer_count") orelse 0;
                const answers = self.answers;
                if (answers.len > 0) try doc.heading(2, "回答");
                for (answers) |answer| try writeAnswer(&doc, answer, q.host);
                try self.cover(&doc, "回答", answers.len, reported);
            },
            .npm_package => try writePackage(&doc, self.held, self.readme),
            else => return null,
        }
        return doc;
    }

    fn writeReplies(self: *Job, doc: *Doc, label: []const u8, reported: ?i64) Allocator.Error!void {
        if (self.replies.nodes.count() > 0) try doc.heading(2, label);
        try self.cover(doc, label, try self.replies.write(doc), reported);
    }

    /// 載せた数を記録し、足りなければ本文にも書く。
    fn cover(self: *Job, doc: *Doc, label: []const u8, shown: usize, reported: ?i64) Allocator.Error!void {
        const total: ?usize = if (reported) |n| std.math.cast(usize, n) orelse 0 else null;
        const is_short = if (total) |n| shown < n else self.reddit.lost > 0;
        self.coverage = .{ .shown = shown, .reported = total, .incomplete = self.stop orelse if (is_short) .withheld else null };
        const why = self.coverage.?.incomplete orelse return;
        const arena = doc.arena;
        const out_of = if (total) |n| try std.fmt.allocPrint(arena, " {s} 件のうち", .{try grouped(arena, @intCast(n))}) else "は";
        try doc.print("\n({s}{s} {s} 件を載せています。{s})\n", .{ label, out_of, try grouped(arena, @intCast(shown)), why.message() });
    }

    const Step = union(enum) {
        done: ExtractResult,
        /// 先にこれを取る。
        follow: Endpoint,
        /// ページが無いと取得元が答えた。ほかを試しても変わらない。
        missing,
        /// 同じく、取得元が 404 などで答えた。
        gone,
        /// この候補には無い。ほかの候補では見つかることがある。
        absent,
        /// 次の候補を試す。
        failed: FailKind,
        /// 全部そろってから組み立てる。
        part,
    };

    fn read(self: *Job, gpa: Allocator, endpoint: Endpoint, response: types.HttpResponse) Error!Step {
        const arena = self.arena;
        const body = response.body;
        switch (endpoint.format) {
            .jma_latest_time => return if (try jmaMap(arena, body)) |map| .{ .follow = map } else mismatch(body),
            .youtube_html => {
                const page = try watchPage(arena, body) orelse return mismatch(body);
                return self.readVideo(gpa, body, page.player, page.data);
            },
            .youtube_captions => {
                self.video.transcript = try parseCaptions(arena, body);
                return if (self.video.transcript.len > 0) .{ .done = try self.video.finish(gpa) } else mismatch(body);
            },
            else => {},
        }

        // JSON を頼んで HTML が返るのは、エラーの画面かログイン画面のとき。中身が何に見えても読まない。
        if (isHtml(response.content_type)) return .{ .failed = .blocked };
        if (endpoint.format == .npm_readme) {
            self.readme = try arena.dupe(u8, std.mem.trim(u8, body, " \t\r\n"));
            return if (self.readme.len > 0) self.proceed() else .part;
        }

        const json = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return mismatch(body),
        };
        var doc: Doc = .{ .arena = arena };
        const reason: FailKind = switch (endpoint.format) {
            .fxtwitter => reason: {
                // 投稿が無いと答えても、もう一方では見つかることがある。
                const tweet = field(json, "tweet") orelse field(json, "status") orelse return refusedWith(int(json, "code"));
                if (!(try fxPost(arena, tweet, 0)).isUsable()) break :reason .empty;
                self.held = tweet;
                const has_context = (int(tweet, "replies") orelse 0) > 0 or field(tweet, "replying_to") != null;
                if (!has_context) return self.proceed();
                if (self.limits.x_conversation_pages == 0) {
                    self.stop = .request_limit;
                    return self.proceed();
                }
                return self.then(try xConversationPage(arena, self.target.x_status.id, ""));
            },
            .x_conversation => return self.readConversation(json),
            .x_profile => return self.readProfile(json),
            .x_user => {
                const user = field(json, "user") orelse return refusedWith(int(json, "code"));
                if (string(user, "screen_name").len == 0) return mismatch(body);
                self.held = user;
                if (self.x.posts.count() > 0 or !xHasPosts(user) or self.x.retried) return self.proceed();
                // 一覧の API は、初めて聞かれた利用者に 404 を返すことがあり、2 回目には通る。
                self.x.retried = true;
                return self.then(try xProfilePage(arena, self.target.x_profile, ""));
            },
            .reddit_post, .reddit_branch, .reddit_more => return self.readReddit(endpoint, json, response),
            .reddit_about => {
                const about = field(json, "data") orelse return mismatch(body);
                if (string(about, "name").len == 0) return mismatch(body);
                self.held = about;
                return self.then(.{ .format = .reddit_listing, .url = try std.mem.concat(arena, u8, &.{ reddit_origin, try self.target.redditPath(arena) }), .headers = endpoint.headers });
            },
            .reddit_listing => reason: {
                const listing = field(json, "data") orelse return mismatch(body);
                if (self.target == .reddit_user) {
                    try writeRedditUser(&doc, self.held);
                } else {
                    const r = self.target.reddit_listing;
                    if (list(listing, "children").len == 0) return mismatch(body);
                    doc.title = try std.fmt.allocPrint(arena, "r/{s}{s}{s}", .{ r.sub, if (r.sort.len > 0) " " else "", r.sort });
                    try doc.heading(1, doc.title);
                }
                if (!try writeRedditListing(&doc, listing)) return mismatch(body);
                const after = string(listing, "after");
                if (after.len > 0) {
                    const query = switch (self.target) {
                        inline .reddit_listing, .reddit_user => |r| r.query,
                        else => unreachable,
                    };
                    try doc.print("\n(次のページ: {s}{s}?after={s}{s})\n", .{ reddit_origin, try self.target.redditFolder(arena), after, try redditParams(arena, query, &.{ "sort", "t" }) });
                }
                break :reason .none;
            },
            .reddit_wiki => try writeRedditWiki(&doc, json, self.target.reddit_wiki.sub, self.target.reddit_wiki.page),
            .stackexchange_question => {
                if (json != .object or !json.object.contains("items")) return mismatch(body);
                const items = list(json, "items");
                if (items.len == 0) return .gone;
                if (string(items[0], "title").len == 0) return mismatch(body);
                self.held = items[0];
                if ((int(items[0], "answer_count") orelse 0) == 0) return self.proceed();
                const q = self.target.stackexchange_question;
                return self.then(.{ .format = .stackexchange_answers, .url = try stackExchangeUrl(arena, q.host, q.id, "/answers?pagesize=100&sort=votes&order=desc&") });
            },
            .stackexchange_answers => {
                self.answers = list(json, "items");
                if (self.answers.len == 0) return mismatch(body);
                if (isTrue(json, "has_more")) self.stop = .request_limit;
                return self.proceed();
            },
            .vxtwitter => try writeTweet(&doc, vxPost(arena, json, 0)),
            .bluesky_thread => try writeThread(&doc, field(json, "thread") orelse .null),
            .bluesky_handle => {
                const did = string(json, "did");
                if (!std.mem.startsWith(u8, did, "did:")) return mismatch(body);
                return .{ .follow = try blueskyThread(arena, did, self.target.bluesky_post.rkey) };
            },
            .bluesky_profile => {
                const did = string(json, "did");
                if (!std.mem.startsWith(u8, did, "did:")) return mismatch(body);
                // ログインした人にだけ見せると決めた人の投稿は、ページにも出ない。
                for (list(json, "labels")) |label| if (std.mem.eql(u8, string(label, "val"), "!no-unauthenticated")) return .{ .failed = .blocked };
                self.held = json;
                return .{ .follow = .{
                    .format = .bluesky_feed,
                    .url = try std.fmt.allocPrint(arena, "https://public.api.bsky.app/xrpc/app.bsky.feed.getAuthorFeed?actor={s}&limit=30&filter=posts_no_replies", .{did}),
                } };
            },
            // プロフィールだけを取れても、成功にはしない。
            .bluesky_feed => try writeProfile(&doc, self.held, field(json, "feed") orelse return mismatch(body)),
            .jma_forecast => {
                if (json != .array or json.array.items.len == 0) return mismatch(body);
                self.held = json;
                return .part;
            },
            .jma_overview => {
                self.overview = json;
                return .part;
            },
            .youtube_player => return self.readVideo(gpa, body, json, .null),
            .jma_map => try writeAmedas(&doc, json, endpoint.url),
            .nhk_settings => return if (try self.nhk.addSettings(arena, json)) .part else mismatch(body),
            .nhk_news => return if (try self.nhk.addNews(arena, json)) .part else mismatch(body),
            .egov_law => try writeLaw(&doc, json, self.target.egov_law.revision != null),
            .npm_manifest => {
                const name = string(json, "name");
                const version = string(json, "version");
                if (name.len == 0 or version.len == 0) return mismatch(body);
                self.held = json;
                _ = try self.then(.{ .format = .npm_readme, .url = try std.fmt.allocPrint(arena, "https://unpkg.com/{s}@{s}/README.md", .{ name, version }) });
                // README.md という名前でなければ、登録簿が持っているものを読む。最新の版のものしかない。
                if (std.mem.eql(u8, self.target.npm_package.version, "latest"))
                    try self.queue.append(arena, .{ .format = .npm_document, .url = try std.fmt.allocPrint(arena, "https://registry.npmjs.org/{s}", .{name}) });
                return .part;
            },
            .npm_document => {
                const readme = string(json, "readme");
                if (!std.mem.startsWith(u8, readme, "ERROR: No README")) self.readme = readme;
                return self.proceed();
            },
            .jma_latest_time, .youtube_html, .youtube_captions, .npm_readme => unreachable,
        };
        return switch (reason) {
            .none => .{ .done = try doc.finish(gpa) },
            .invalid_url => .missing,
            // JSON ではあるが、知っている形ではない。
            .empty => mismatch(body),
            else => .{ .failed = reason },
        };
    }

    /// 動画の情報は最初に読めた応答のものを使い、字幕の本文はアプリ向けの応答にある URL から取る。
    fn readVideo(self: *Job, gpa: Allocator, body: []const u8, player: Value, page: Value) Allocator.Error!Step {
        const arena = self.arena;
        const captions = captionTracks(player);
        if (self.video.about == null) {
            var doc: Doc = .{ .arena = arena };
            switch (try writeVideo(&doc, player, page)) {
                .none => self.video.about = doc,
                .invalid_url => return .missing,
                .empty => return mismatch(body),
                else => |reason| return .{ .failed = reason },
            }
            self.video.tracks = try trackList(arena, captions);
            const status = string(field(player, "playabilityStatus") orelse .null, "status");
            if (captions.len == 0 and std.mem.eql(u8, status, "OK")) return .{ .done = try self.video.finish(gpa) };
        }
        // ページ向けの URL は、200 と 0 バイトしか返さない。
        if (self.queue.items[self.at - 1].format == .youtube_html) return .part;
        const track = pickTrack(player) orelse return .part;
        const url = try captionUrl(arena, string(track, "baseUrl")) orelse return .part;
        self.video.track = try trackLabel(arena, track);
        self.video.others = try otherLanguages(arena, captions, string(track, "languageCode"));
        return .{ .follow = .{ .format = .youtube_captions, .url = url } };
    }

    fn readConversation(self: *Job, json: Value) Allocator.Error!Step {
        const arena = self.arena;
        const id = self.target.x_status.id;
        const replies = field(json, "replies") orelse return .{ .failed = .empty };
        if (replies != .array) return .{ .failed = .empty };
        self.x.pages += 1;
        if (self.x.pages == 1) {
            // 最後は頼んだ投稿そのもの。
            const thread = list(json, "thread");
            const end = for (thread, 0..) |post, i| {
                if (std.mem.eql(u8, string(post, "id"), id)) break i;
            } else 0;
            self.x.ancestors = thread[0..end];
        }
        const before = self.replies.nodes.count();
        for (replies.array.items) |post| {
            const reply_id = string(post, "id");
            if (reply_id.len > 0 and !std.mem.eql(u8, reply_id, id)) _ = try self.replies.add(arena, reply_id, try xReply(arena, post));
        }
        const cursor = string(field(json, "cursor") orelse .null, "bottom");
        if (cursor.len == 0 or self.replies.nodes.count() == before) return self.proceed();
        if (self.x.pages < self.limits.x_conversation_pages) return self.then(try xConversationPage(arena, id, cursor));
        self.stop = .request_limit;
        return self.proceed();
    }

    fn readProfile(self: *Job, json: Value) Allocator.Error!Step {
        const arena = self.arena;
        const handle = self.target.x_profile;
        const before = self.x.posts.count();
        for (list(json, "results")) |post| {
            const id = string(post, "id");
            if (id.len == 0) continue;
            const slot = try self.x.posts.getOrPut(arena, id);
            if (!slot.found_existing) slot.value_ptr.* = post;
            const author = field(post, "author") orelse continue;
            if (self.held == .null and std.ascii.eqlIgnoreCase(string(author, "screen_name"), handle)) self.held = author;
        }
        if (self.x.posts.count() == before) return .{ .failed = .empty };
        self.x.pages += 1;
        const cursor = string(field(json, "cursor") orelse .null, "bottom");
        if (cursor.len > 0 and self.x.pages < self.limits.x_profile_pages) return self.then(try xProfilePage(arena, handle, cursor));
        // リポストだけの一覧には、本人の情報がない。次の候補から取る。
        return if (self.held == .null) .part else self.proceed();
    }

    fn readReddit(self: *Job, endpoint: Endpoint, json: Value, response: types.HttpResponse) Allocator.Error!Step {
        const arena = self.arena;
        const comments = switch (endpoint.format) {
            .reddit_more => list(dig(json, &.{ "json", "data" }) orelse return .{ .failed = .empty }, "things"),
            else => comments: {
                if (json != .array or json.array.items.len < 2) return .{ .failed = .empty };
                const post = list(field(json.array.items[0], "data") orelse .null, "children");
                if (post.len == 0) return .{ .failed = .empty };
                if (endpoint.format == .reddit_post) {
                    const data = field(post[0], "data") orelse .null;
                    if (string(data, "title").len == 0) return .{ .failed = .empty };
                    self.held = data;
                }
                break :comments list(field(json.array.items[1], "data") orelse .null, "children");
            },
        };
        const added = try self.reddit.collect(arena, &self.replies, comments);
        if (endpoint.format == .reddit_post) {
            // 無いコメントを頼んでも、スレッド全体が 200 で返る。
            if (self.target.reddit_post.comment) |comment| if (!self.replies.nodes.contains(comment)) {
                self.held = .null;
                return .gone;
            };
        } else {
            self.reddit.requests += 1;
        }
        if (endpoint.format == .reddit_more) try self.reddit.settle(arena, &self.replies, RedditMore.idsIn(endpoint.url), added > 0);
        if (self.in_flight > 0) return .part;
        if (self.stop != null or self.reddit.isDone()) return self.proceed();
        if (isNearRateLimit(response.headers_raw)) {
            self.stop = .rate_limited;
            return self.proceed();
        }
        // 読み切れないスレッドには、続きを 1 度だけ頼む。応答の時間は回ごとに揺れるので、時間で決めると載る件数が大きく変わる。
        const requests_left = self.limits.reddit_requests - self.reddit.requests;
        if (requests_left == 0 or (self.reddit.requests > 0 and self.reddit.requestsLeft() > requests_left)) {
            self.stop = .request_limit;
            return self.proceed();
        }
        return self.then(try self.reddit.next(arena, self.target.reddit_post.id, endpoint.headers));
    }

    /// JSON を頼んで HTML が返るのは、確認画面かログイン壁のとき。
    fn mismatch(body: []const u8) Step {
        const text = std.mem.trimStart(u8, body, " \t\r\n\u{FEFF}");
        return .{ .failed = if (std.mem.startsWith(u8, text, "<")) .blocked else .empty };
    }

    fn refused(self: *Job, format: Format, response: types.HttpResponse) Allocator.Error!Step {
        switch (format) {
            // 利用者がいても 404 や 500 を返すことがある。いるかどうかは、次の候補で分かる。
            .x_profile => return .{ .failed = .empty },
            .reddit_post, .reddit_listing, .reddit_about, .reddit_wiki => {
                // 無いサブレディットは、名前の検索へ送られる。検索は、ログインなしでは 403 になる。
                if (std.mem.find(u8, response.final_url, "/subreddits/search") != null) return .gone;
                if (isHtml(response.content_type)) return .{ .failed = .blocked };
                const json = std.json.parseFromSliceLeaky(Value, self.arena, response.body, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return refusedWith(response.status),
                };
                const is_closed = std.mem.eql(u8, string(json, "reason"), "WIKI_DISABLED");
                return if (is_closed or (response.status == 404 and json == .object)) .gone else refusedWith(response.status);
            },
            else => {},
        }
        // Bluesky は「投稿が無い」も「入力が悪い」も 400 で返す。
        if ((format == .bluesky_thread or format == .bluesky_profile) and response.status == 400) {
            const json = std.json.parseFromSliceLeaky(Value, self.arena, response.body, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return mismatch(response.body),
            };
            // 凍結や停止の知らせは、ページが別の言い方で出すので、上の段に任せる。
            const absent = if (format == .bluesky_profile) std.mem.eql(u8, string(json, "message"), "Profile not found") else std.mem.eql(u8, string(json, "error"), "NotFound");
            return if (absent) .missing else .{ .failed = .empty };
        }
        return refusedWith(response.status);
    }

    fn refusedWith(code: ?i64) Step {
        return switch (code orelse 200) {
            200 => .{ .failed = .empty },
            404, 410 => .absent,
            500...502, 504...599 => .{ .failed = .http_error },
            else => .{ .failed = .blocked },
        };
    }

    /// 複数の候補が別々の理由で失敗したとき、どれを報告するか。
    fn certainty(reason: FailKind) u8 {
        return switch (reason) {
            .blocked => 3,
            .empty, .thin => 2,
            // 取得元の障害が全部の候補で起きたときだけ、障害と報告する。ほかの理由なら、上の段で取れる見込みがある。
            .http_error => 0,
            else => 1,
        };
    }

    fn failed(gpa: Allocator, reason: FailKind) Allocator.Error!ExtractResult {
        const title = try gpa.dupe(u8, "");
        errdefer gpa.free(title);
        return .{ .title = title, .markdown = try gpa.dupe(u8, ""), .text_len = 0, .heading_count = 0, .used_rsc = false, .defect = reason };
    }
};

// ---------------------------------------------------------------------------
// 続きのある取得

/// 1 件の取得で、続きをどこまで読むか。0 なら読まない。
pub const Limits = struct {
    /// 最初の 1 回に足す要求の数。1 回に約 0.8 秒かかり、コメントが約 90 件増える。`requests` なら 6 件を同時に送れる。
    /// 最初の 1 回は、頼む件数が多いほど遅い。200 件なら約 1.8 秒、500 件なら約 3.4 秒かかる。
    /// この回数でも読み切れないスレッドでは、続きを 1 度頼んだところでやめる。
    reddit_requests: u8 = 12,
    /// 1 ページに返信が約 33 件ある。
    x_conversation_pages: u8 = 3,
    /// 1 ページに投稿が約 24 件ある。1 ページ目は必ず読む。
    x_profile_pages: u8 = 1,
};

pub const Coverage = struct {
    shown: usize,
    /// 取得元が言う件数。コメント 1 件を指す URL では、比べられる数がないので null。
    reported: ?usize,
    /// 全部を載せられなかった理由。
    incomplete: ?Incomplete,
};

pub const Incomplete = enum {
    /// `Limits` の回数に達した。
    request_limit,
    /// 取得元の利用枠が残り少ない。
    rate_limited,
    /// 続きを頼んだが、断られたか、時間内に届かなかった。
    refused,
    /// 取得元が件数には数えるが、中身を返さない。
    withheld,

    fn message(self: Incomplete) []const u8 {
        return switch (self) {
            .request_limit => "続きは、1 回の取得で読む上限を超えるため省きました",
            .rate_limited => "取得元の利用枠が残り少ないため、途中で止めました",
            .refused => "続きは取得できませんでした",
            .withheld => "残りは、削除されたものなど、取得元が返さないものです",
        };
    }
};

/// 親の番号だけが分かっている返信を集め、木にして書く。
const Replies = struct {
    nodes: std.array_hash_map.String(Comment) = .empty,

    const Comment = struct { parent: []const u8, who: []const u8, score: ?i64, text: []const u8 };

    /// 新しい返信なら true。
    fn add(self: *Replies, arena: Allocator, id: []const u8, reply: Comment) Allocator.Error!bool {
        const slot = try self.nodes.getOrPut(arena, id);
        if (!slot.found_existing) slot.value_ptr.* = reply;
        return !slot.found_existing;
    }

    /// 書いた数を返す。親が見つからない返信は、いちばん上の段に置く。
    fn write(self: *const Replies, doc: *Doc) Allocator.Error!usize {
        const arena = doc.arena;
        const replies = self.nodes.values();
        const Links = struct { child: ?usize = null, next: ?usize = null };
        const links = try arena.alloc(Links, replies.len);
        @memset(links, .{});
        var top: ?usize = null;
        var i = replies.len;
        while (i > 0) {
            i -= 1;
            const parent = self.nodes.getIndex(replies[i].parent);
            const first = if (parent != null and parent.? != i) &links[parent.?].child else &top;
            links[i].next = first.*;
            first.* = i;
        }
        var above: std.ArrayList(struct { usize, usize }) = .empty;
        var at = top;
        var depth: usize = 0;
        var shown: usize = 0;
        while (true) {
            const index = at orelse {
                at, depth = above.pop() orelse return shown;
                continue;
            };
            try doc.comment(@min(depth, max_reply_depth), replies[index].who, replies[index].score, replies[index].text);
            shown += 1;
            if (links[index].next) |next| try above.append(arena, .{ next, depth });
            at = links[index].child;
            depth += 1;
        }
    }
};

/// 省かれたコメントの番号と、それを頼む要求。
const RedditMore = struct {
    /// これから頼む番号。`at` より前は頼み終えた。
    pending: std.ArrayList([]const u8) = .empty,
    at: usize = 0,
    /// 一度でも列に入れた番号。
    known: std.StringHashMapUnmanaged(void) = .empty,
    /// 深すぎて切られた枝の、根元のコメント。
    branches: std.ArrayList([]const u8) = .empty,
    requests: usize = 0,
    /// 頼んでも返らなかった番号の数。
    lost: usize = 0,

    /// これより多く頼んでも、1 回に返る数は変わらない。
    const max_batch = 100;

    /// 一覧にあるコメントを `replies` に移し、省かれた分を覚える。新しく増えた数を返す。
    fn collect(self: *RedditMore, arena: Allocator, replies: *Replies, comments: []const Value) Allocator.Error!usize {
        var added: usize = 0;
        // 入れ子の深さは取得元が決めるので、再帰しない。
        var levels: std.ArrayList([]const Value) = .empty;
        try levels.append(arena, comments);
        var i: usize = 0;
        while (i < levels.items.len) : (i += 1) for (levels.items[i]) |item| {
            const data = field(item, "data") orelse continue;
            const parent = withoutPrefix(string(data, "parent_id"));
            if (std.mem.eql(u8, string(item, "kind"), "more")) {
                const ids = list(data, "children");
                if (ids.len == 0 and replies.nodes.contains(parent) and Target.isId(parent, max_reddit_id)) try self.want(arena, parent, &self.branches);
                for (ids) |id| if (id == .string and Target.isId(id.string, max_reddit_id) and !replies.nodes.contains(id.string))
                    try self.want(arena, id.string, &self.pending);
                continue;
            }
            const id = string(data, "id");
            if (id.len == 0 or !std.mem.eql(u8, string(item, "kind"), "t1")) continue;
            if (try replies.add(arena, id, .{
                .parent = parent,
                .who = try std.fmt.allocPrint(arena, "u/{s}{s}", .{ string(data, "author"), if (isTrue(data, "is_submitter")) " [投稿者]" else "" }),
                .score = if (isTrue(data, "score_hidden")) null else int(data, "score"),
                .text = try unescape(arena, string(data, "body")),
            })) added += 1;
            const below = list(dig(data, &.{ "replies", "data" }) orelse .null, "children");
            if (below.len > 0) try levels.append(arena, below);
        };
        return added;
    }

    /// 初めて見る番号だけを列に足す。
    fn want(self: *RedditMore, arena: Allocator, id: []const u8, queue: *std.ArrayList([]const u8)) Allocator.Error!void {
        if (!(try self.known.getOrPut(arena, id)).found_existing) try queue.append(arena, id);
    }

    /// 1 回に返る数には上限があり、あふれた番号は黙って捨てられる。返らなかった番号を列に戻す。
    fn settle(self: *RedditMore, arena: Allocator, replies: *const Replies, asked: []const u8, progressed: bool) Allocator.Error!void {
        var ids = std.mem.splitScalar(u8, asked, ',');
        while (ids.next()) |id| {
            if (replies.nodes.contains(id)) continue;
            // 1 件も増えなかったなら、あふれたのではなく、もう無い。
            if (progressed) try self.pending.append(arena, id) else self.lost += 1;
        }
    }

    /// `next` が URL に並べた番号。
    fn idsIn(url: []const u8) []const u8 {
        return std.mem.cut(u8, url, children_param).?[1];
    }

    const children_param = "&children=";

    /// いま分かっている分を全部頼むのに要る回数。
    fn requestsLeft(self: *const RedditMore) usize {
        return (self.pending.items.len - self.at + max_batch - 1) / max_batch + self.branches.items.len;
    }

    fn isDone(self: *const RedditMore) bool {
        return self.at == self.pending.items.len and self.branches.items.len == 0;
    }

    /// `isDone` でないときに呼ぶ。
    fn next(self: *RedditMore, arena: Allocator, post: []const u8, headers: []const []const u8) Allocator.Error!Endpoint {
        if (self.at == self.pending.items.len) return .{
            .format = .reddit_branch,
            .url = try std.fmt.allocPrint(arena, reddit_origin ++ "comments/{s}/_/{s}/.json?limit=500", .{ post, self.branches.pop().? }),
            .headers = headers,
        };
        const waiting = self.pending.items[self.at..];
        const asked = waiting[0..@min(waiting.len, max_batch)];
        self.at += asked.len;
        return .{
            .format = .reddit_more,
            .url = try std.fmt.allocPrint(arena, reddit_origin ++ "api/morechildren.json?api_type=json&link_id=t3_{s}" ++ children_param ++ "{s}", .{ post, try std.mem.join(arena, ",", asked) }),
            .headers = headers,
        };
    }

    /// `t1_abc` の `abc`。
    fn withoutPrefix(name: []const u8) []const u8 {
        return if (std.mem.cutScalar(u8, name, '_')) |parts| parts[1] else name;
    }
};

/// 利用枠の残りが 5% を切ったか。同じ回線のほかの取得まで止めないように、使い切る前にやめる。
fn isNearRateLimit(headers_raw: []const u8) bool {
    const remaining = headerNumber(headers_raw, "x-ratelimit-remaining") orelse return false;
    const used = headerNumber(headers_raw, "x-ratelimit-used") orelse 0;
    return remaining < 1 or remaining < (remaining + used) * 0.05;
}

/// リダイレクトの分もあるときは、最後の応答のもの。
fn headerNumber(headers_raw: []const u8, name: []const u8) ?f64 {
    var found: ?f64 = null;
    var lines = std.mem.tokenizeAny(u8, headers_raw, "\r\n");
    while (lines.next()) |line| {
        const key, const value = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (!std.ascii.eqlIgnoreCase(key, name)) continue;
        const n = std.fmt.parseFloat(f64, std.mem.trim(u8, value, " \t")) catch continue;
        found = if (n >= 0 and n < 1e12) n else null;
    }
    return found;
}

const XPages = struct {
    /// 頼んだポストがさかのぼる会話。古い順。
    ancestors: []const Value = &.{},
    /// プロフィールの一覧。番号で引く。返信の相手のポストも混ざっている。
    posts: std.array_hash_map.String(Value) = .empty,
    pages: usize = 0,
    retried: bool = false,
};

// ---------------------------------------------------------------------------
// JSON の読み取り。無い項目や型の違う項目は、空として扱う。

fn isTrue(value: Value, key: []const u8) bool {
    const found = field(value, key) orelse return false;
    return found == .bool and found.bool;
}

fn isHtml(content_type: []const u8) bool {
    const essence = std.mem.trim(u8, std.mem.sliceTo(content_type, ';'), " ");
    return std.ascii.eqlIgnoreCase(essence, "text/html") or std.ascii.eqlIgnoreCase(essence, "application/xhtml+xml");
}

fn field(value: Value, key: []const u8) ?Value {
    if (value != .object) return null;
    const found = value.object.get(key) orelse return null;
    return if (found == .null) null else found;
}

fn dig(value: Value, keys: []const []const u8) ?Value {
    var at = value;
    for (keys) |key| at = field(at, key) orelse return null;
    return at;
}

fn string(value: Value, key: []const u8) []const u8 {
    const found = field(value, key) orelse return "";
    return if (found == .string) found.string else "";
}

/// YouTube は数を文字列で返す。
fn int(value: Value, key: []const u8) ?i64 {
    return switch (field(value, key) orelse return null) {
        .integer => |i| i,
        .float => |f| if (@abs(f) < 1e15) @intFromFloat(f) else null,
        .string => |s| std.fmt.parseInt(i64, s, 10) catch null,
        else => null,
    };
}

fn number(value: Value) ?f64 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn list(value: Value, key: []const u8) []const Value {
    const found = field(value, key) orelse return &.{};
    return if (found == .array) found.array.items else &.{};
}

// ---------------------------------------------------------------------------
// Markdown

const Doc = struct {
    arena: Allocator,
    out: std.ArrayList(u8) = .empty,
    title: []const u8 = "",
    headings: usize = 0,

    fn print(self: *Doc, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try self.out.print(self.arena, fmt, args);
    }

    fn heading(self: *Doc, comptime level: usize, text: []const u8) Allocator.Error!void {
        if (self.out.items.len > 0) try self.print("\n", .{});
        try self.print("{s} {s}\n\n", .{ "######"[0..level], try oneLine(self.arena, text, std.math.maxInt(usize)) });
        self.headings += 1;
    }

    /// 空の値は書かない。
    fn item(self: *Doc, label: []const u8, value: []const u8) Allocator.Error!void {
        if (value.len > 0) try self.print("- {s}: {s}\n", .{ label, value });
    }

    fn paragraph(self: *Doc, text: []const u8) Allocator.Error!void {
        if (text.len == 0) return;
        try self.print("\n", .{});
        try self.lines("", text);
    }

    /// 各行の頭に `prefix` を付けて書く。
    fn lines(self: *Doc, prefix: []const u8, text: []const u8) Allocator.Error!void {
        var rest = std.mem.splitScalar(u8, text, '\n');
        while (rest.next()) |line| {
            const clean = std.mem.trimEnd(u8, line, " \t\r");
            try self.print("{s}{s}\n", .{ if (clean.len > 0) prefix else std.mem.trimEnd(u8, prefix, " "), clean });
        }
    }

    /// 返信の木の 1 件。深さは入れ子の箇条書きで表す。
    fn comment(self: *Doc, depth: usize, who: []const u8, likes: ?i64, text: []const u8) Allocator.Error!void {
        const indent = try self.arena.alloc(u8, depth * 2 + 2);
        @memset(indent, ' ');
        try self.print("{s}- **{s}**", .{ indent[2..], who });
        if (likes) |n| if (n != 0) try self.print(" ({s}{s})", .{ if (n > 0) "+" else "", try grouped(self.arena, n) });
        const body = if (text.len > 0) text else "(本文なし)";
        // 引用や箇条書きは、行の途中に置くとその印が効かない。
        if (std.mem.findScalar(u8, ">#-*+|`", body[0]) != null) {
            try self.print(":\n\n", .{});
            return self.lines(indent, body);
        }
        const first, const rest = std.mem.cutScalar(u8, body, '\n') orelse .{ body, "" };
        try self.print(": {s}\n", .{std.mem.trimEnd(u8, first, " \t\r")});
        if (rest.len > 0) try self.lines(indent, rest);
    }

    fn finish(self: *Doc, gpa: Allocator) Allocator.Error!ExtractResult {
        const markdown = std.mem.trimEnd(u8, self.out.items, "\n");
        const title = try gpa.dupe(u8, self.title);
        errdefer gpa.free(title);
        return .{
            .title = title,
            .markdown = try std.mem.concat(gpa, u8, &.{ markdown, "\n" }),
            .text_len = extract.measure(markdown).chars,
            .heading_count = self.headings,
            .used_rsc = false,
            .defect = .none,
        };
    }
};

/// HTML の文字参照を 1 回だけ戻す。知らない参照はそのまま残す。
fn unescape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, text, '&') == null) return text;
    const named = std.StaticStringMap([]const u8).initComptime(.{
        .{ "amp", "&" }, .{ "lt", "<" }, .{ "gt", ">" }, .{ "quot", "\"" }, .{ "apos", "'" }, .{ "nbsp", " " },
    });
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    while (std.mem.cutScalar(u8, rest, '&')) |parts| {
        try out.appendSlice(arena, parts[0]);
        rest = parts[1];
        const name = if (std.mem.findScalar(u8, rest[0..@min(rest.len, 10)], ';')) |end| rest[0..end] else "";
        var buffer: [4]u8 = undefined;
        const decoded = named.get(name) orelse character(name, &buffer) orelse {
            try out.append(arena, '&');
            continue;
        };
        try out.appendSlice(arena, decoded);
        rest = rest[name.len + 1 ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// `#39` や `#x27` の文字。
fn character(name: []const u8, buffer: *[4]u8) ?[]const u8 {
    const digits = std.mem.cutPrefix(u8, name, "#") orelse return null;
    const is_hex = digits.len > 0 and (digits[0] == 'x' or digits[0] == 'X');
    const code = std.fmt.parseInt(u21, if (is_hex) digits[1..] else digits, if (is_hex) 16 else 10) catch return null;
    if (code == 0) return null;
    return buffer[0 .. std.unicode.utf8Encode(code, buffer) catch return null];
}

/// `1:03:33` か `3:33`。
fn clock(arena: Allocator, seconds: u64) Allocator.Error![]const u8 {
    if (seconds >= 3600) return std.fmt.allocPrint(arena, "{d}:{d:0>2}:{d:0>2}", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 });
    return std.fmt.allocPrint(arena, "{d}:{d:0>2}", .{ seconds / 60, seconds % 60 });
}

/// 改行を空白にし、`max` 文字で切る。
fn oneLine(arena: Allocator, text: []const u8, max: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var chars: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = @min(std.unicode.utf8ByteSequenceLength(text[i]) catch 1, text.len - i);
        if (text[i] <= ' ') {
            if (out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
        } else {
            if (chars == max) {
                try out.appendSlice(arena, "…");
                break;
            }
            try out.appendSlice(arena, text[i..][0..len]);
        }
        chars += 1;
        i += len;
    }
    return std.mem.trimEnd(u8, out.items, " ");
}

fn grouped(arena: Allocator, value: i64) Allocator.Error![]const u8 {
    var buffer: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d}", .{@abs(value)}) catch unreachable;
    var out: std.ArrayList(u8) = .empty;
    if (value < 0) try out.append(arena, '-');
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) try out.append(arena, ',');
        try out.append(arena, c);
    }
    return out.items;
}

fn isoTime(arena: Allocator, seconds: ?i64) Allocator.Error![]const u8 {
    const s = std.math.cast(u64, seconds orelse return "") orelse return "";
    if (s == 0 or s > 253_402_300_799) return "";
    const at: std.time.epoch.EpochSeconds = .{ .secs = s };
    const year_day = at.getEpochDay().calculateYearDay();
    const day = year_day.calculateMonthDay();
    const time = at.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,          day.month.numeric(),       day.day_index + 1,
        time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    });
}

// ---------------------------------------------------------------------------
// 投稿(X と Bluesky)

const Stat = struct { []const u8, ?i64 };

const Post = struct {
    name: []const u8 = "",
    handle: []const u8 = "",
    text: []const u8 = "",
    time: []const u8 = "",
    url: []const u8 = "",
    stats: []const Stat = &.{},
    reply_to: []const u8 = "",
    /// 投票の選択肢、記事の本文、コミュニティノートなど、見出しを付けて載せるもの。
    sections: []const struct { []const u8, []const u8 } = &.{},
    /// 画像・動画・リンク。1 件が 1 行。
    attachments: []const []const u8 = &.{},
    quote: ?*const Post = null,

    fn who(self: Post, arena: Allocator) Allocator.Error![]const u8 {
        const name = try oneLine(arena, self.name, 60);
        if (name.len == 0) return std.fmt.allocPrint(arena, "@{s}", .{self.handle});
        return std.fmt.allocPrint(arena, "{s} (@{s})", .{ name, self.handle });
    }

    /// 投稿として読めたか。本文だけ、添付だけの投稿もある。
    fn isUsable(self: Post) bool {
        return self.handle.len > 0 and (self.text.len > 0 or self.attachments.len > 0 or self.sections.len > 0 or self.quote != null);
    }
};

/// `いいね 5 / 返信 2`。分からない数は書かない。
fn statLine(arena: Allocator, stats: []const Stat) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (stats) |stat| if (stat[1]) |n| {
        try out.print(arena, "{s}{s} {s}", .{ if (out.items.len > 0) " / " else "", stat[0], try grouped(arena, n) });
    };
    return out.items;
}

fn writePost(doc: *Doc, post: Post, source: []const u8) Allocator.Error!void {
    const arena = doc.arena;
    const who = try post.who(arena);
    const summary = try oneLine(arena, post.text, 60);
    doc.title = if (summary.len > 0) try std.fmt.allocPrint(arena, "{s}: {s}", .{ who, summary }) else who;
    try doc.heading(1, try std.fmt.allocPrint(arena, "{s} の {s}", .{ who, source }));
    try doc.item("日時", post.time);
    try doc.item("反応", try statLine(arena, post.stats));
    try doc.item("返信先", post.reply_to);
    try doc.item("URL", post.url);
    try doc.paragraph(post.text);
    for (post.sections) |section| {
        try doc.heading(2, section[0]);
        try doc.lines("", section[1]);
    }
    if (post.attachments.len > 0) {
        try doc.heading(2, "添付");
        for (post.attachments) |line| try doc.print("- {s}\n", .{line});
    }
    if (post.quote) |quote| {
        try doc.heading(2, "引用");
        try doc.print("> {s}", .{try quote.who(arena)});
        for ([_][]const u8{ quote.time, quote.url }) |part| if (part.len > 0) try doc.print(" · {s}", .{part});
        try doc.print("\n>\n", .{});
        if (quote.text.len > 0) try doc.lines("> ", quote.text);
        for (quote.sections) |section| {
            try doc.print(">\n> {s}\n", .{section[0]});
            try doc.lines("> ", section[1]);
        }
        for (quote.attachments) |line| try doc.print("> - {s}\n", .{line});
        if (quote.quote) |inner| try doc.print("> - 引用: {s} {s}\n", .{ try inner.who(arena), inner.url });
    }
}

const max_quotes = 2;

fn writeTweet(doc: *Doc, read: Allocator.Error!Post) Allocator.Error!FailKind {
    const post = try read;
    if (!post.isUsable()) return .empty;
    try writePost(doc, post, "X ポスト");
    return .none;
}

/// URL のないものは載せない。載せると、中身のない投稿が添付のある投稿に見える。
fn attach(arena: Allocator, out: *std.ArrayList([]const u8), media_type: []const u8, url: []const u8, alt: []const u8) Allocator.Error!void {
    if (url.len == 0) return;
    const names = std.StaticStringMap([]const u8).initComptime(.{
        .{ "photo", "画像" },
        .{ "image", "画像" },
        .{ "video", "動画" },
        .{ "gif", "GIF" },
    });
    const text = try oneLine(arena, alt, 1000);
    const name = names.get(media_type) orelse if (media_type.len > 0) media_type else "メディア";
    try out.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}{s}{s}", .{ name, url, if (text.len > 0) " — " else "", text }));
}

/// fxtwitter の `/<user>/status/<id>`(`tweet`)と `/2/status/<id>`(`status`)の両方を読む。
fn fxPost(arena: Allocator, tweet: Value, depth: usize) Allocator.Error!Post {
    const author = field(tweet, "author") orelse .null;
    var sections: std.ArrayList(@typeInfo(@FieldType(Post, "sections")).pointer.child) = .empty;
    if (field(tweet, "poll")) |poll| {
        var text: std.ArrayList(u8) = .empty;
        for (list(poll, "choices")) |choice| {
            try text.print(arena, "- {s}: {d}% ({s} 票)\n", .{ string(choice, "label"), number(field(choice, "percentage") orelse .null) orelse 0, try grouped(arena, int(choice, "count") orelse 0) });
        }
        if (text.items.len > 0) try sections.append(arena, .{ "投票", text.items });
    }
    if (field(tweet, "article")) |article| {
        var text = try articleText(arena, article);
        const title = string(article, "title");
        const preview = string(article, "preview_text");
        if (text.items.len == 0 and preview.len > 0) try text.print(arena, "{s}\n\n(記事の書き出しだけです)", .{preview});
        if (text.items.len > 0) try sections.append(arena, .{ if (title.len > 0) title else "記事", text.items });
    }
    const note = string(field(tweet, "community_note") orelse .null, "text");
    if (note.len > 0) try sections.append(arena, .{ "コミュニティノート", note });

    var attachments: std.ArrayList([]const u8) = .empty;
    if (field(tweet, "media")) |media| for (list(media, "all")) |m| {
        try attach(arena, &attachments, string(m, "type"), string(m, "url"), string(m, "altText"));
    };

    const parent = field(tweet, "replying_to") orelse .null;
    const parent_name = if (parent == .string) parent.string else string(parent, "screen_name");
    const parent_id = if (parent == .string) string(tweet, "replying_to_status") else string(parent, "status");
    // `text` は文字参照を戻してあり、`raw_text` は X の応答のまま。
    const raw = try unescape(arena, string(field(tweet, "raw_text") orelse .null, "text"));
    const text = string(tweet, "text");
    return .{
        .name = string(author, "name"),
        .handle = string(author, "screen_name"),
        .text = if (text.len > 0) text else raw,
        .time = try isoTime(arena, int(tweet, "created_timestamp")),
        .url = string(tweet, "url"),
        .stats = try arena.dupe(Stat, &.{
            .{ "いいね", int(tweet, "likes") },
            .{ "返信", int(tweet, "replies") },
            .{ "リポスト", int(tweet, "retweets") orelse int(tweet, "reposts") },
            .{ "引用", int(tweet, "quotes") },
            .{ "ブックマーク", int(tweet, "bookmarks") },
            .{ "表示", int(tweet, "views") },
        }),
        .reply_to = try replyTo(arena, parent_name, parent_id),
        .sections = sections.items,
        .attachments = attachments.items,
        .quote = if (field(tweet, "quote")) |q| try nested(arena, fxPost, q, depth) else null,
    };
}

/// 記事の本文。Draft.js の段落の並びを Markdown に直す。
fn articleText(arena: Allocator, article: Value) Allocator.Error!std.ArrayList(u8) {
    const Prefix = struct { []const u8, []const u8 };
    const prefixes = std.StaticStringMap(Prefix).initComptime(.{
        .{ "header-one", Prefix{ "### ", "\n\n" } },      .{ "header-two", Prefix{ "#### ", "\n\n" } },
        .{ "header-three", Prefix{ "##### ", "\n\n" } },  .{ "blockquote", Prefix{ "> ", "\n\n" } },
        .{ "unordered-list-item", Prefix{ "- ", "\n" } }, .{ "ordered-list-item", Prefix{ "1. ", "\n" } },
    });
    var out: std.ArrayList(u8) = .empty;
    var in_list = false;
    for (list(field(article, "content") orelse .null, "blocks")) |block| {
        const block_type = string(block, "type");
        const prefix: Prefix = prefixes.get(block_type) orelse .{ "", "\n\n" };
        const text = if (std.mem.eql(u8, block_type, "atomic")) try articleEmbed(arena, article, block) else try linkedText(arena, article, block);
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) continue;
        const is_item = prefix[1].len == 1;
        if (in_list and !is_item) try out.append(arena, '\n');
        in_list = is_item;
        if (std.mem.eql(u8, block_type, "code-block")) {
            try out.print(arena, "```\n{s}\n```\n\n", .{text});
            continue;
        }
        const body = if (prefix[0].len == 0) text else try std.mem.replaceOwned(u8, arena, text, "\n", if (prefix[0][0] == '>') "\n> " else if (is_item) "\n  " else " ");
        try out.print(arena, "{s}{s}{s}", .{ prefix[0], body, prefix[1] });
    }
    return out;
}

/// 段落の `entityRanges` が指すもの。番号は文字列でも数でも来る。
fn articleEntity(article: Value, range: Value) Value {
    const key = int(range, "key") orelse return .null;
    for (list(field(article, "content") orelse .null, "entityMap")) |entry| {
        if (int(entry, "key") == key) return field(entry, "value") orelse .null;
    }
    return .null;
}

/// 本文に、省かれているリンク先を戻す。範囲は UTF-16 の単位で数える。
fn linkedText(arena: Allocator, article: Value, block: Value) Allocator.Error![]const u8 {
    const text = string(block, "text");
    var out: std.ArrayList(u8) = .empty;
    var written: usize = 0;
    for (list(block, "entityRanges")) |range| {
        const url = string(field(articleEntity(article, range), "data") orelse .null, "url");
        const offset = std.math.cast(usize, int(range, "offset") orelse continue) orelse continue;
        const length = std.math.cast(usize, int(range, "length") orelse continue) orelse continue;
        const start = utf16Offset(text, offset);
        const end = utf16Offset(text, offset +| length);
        if (url.len == 0 or start < written or end <= start or std.mem.eql(u8, text[start..end], url)) continue;
        try out.print(arena, "{s}[{s}]({s})", .{ text[written..start], text[start..end], url });
        written = end;
    }
    if (written == 0) return text;
    try out.appendSlice(arena, text[written..]);
    return out.items;
}

/// UTF-16 で `units` 番目の文字の、UTF-8 での位置。
fn utf16Offset(text: []const u8, units: usize) usize {
    var at: usize = 0;
    var left = units;
    while (at < text.len and left > 0) {
        const len = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        left -|= if (len == 4) 2 else 1;
        at = @min(at + len, text.len);
    }
    return at;
}

/// 本文に挟まった画像、コード、ポスト、区切り線。
fn articleEmbed(arena: Allocator, article: Value, block: Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list(block, "entityRanges")) |range| {
        const entity = articleEntity(article, range);
        const data = field(entity, "data") orelse .null;
        if (std.mem.eql(u8, string(entity, "type"), "DIVIDER")) try out.appendSlice(arena, "---\n");
        if (string(data, "markdown").len > 0) try out.print(arena, "{s}\n", .{string(data, "markdown")});
        if (string(data, "tweetId").len > 0) try out.print(arena, "https://x.com/i/status/{s}\n", .{string(data, "tweetId")});
        for (list(data, "mediaItems")) |media_item| for (list(article, "media_entities")) |media| {
            const id = string(media, "media_id");
            const url = string(field(media, "media_info") orelse .null, "original_img_url");
            if (id.len > 0 and url.len > 0 and std.mem.eql(u8, id, string(media_item, "mediaId"))) try out.print(arena, "![]({s})\n", .{url});
        };
    }
    return std.mem.trimEnd(u8, out.items, "\n");
}

fn xReply(arena: Allocator, tweet: Value) Allocator.Error!Replies.Comment {
    const post = try fxPost(arena, tweet, max_quotes);
    return .{
        .parent = string(field(tweet, "replying_to") orelse .null, "status"),
        .who = try post.who(arena),
        .score = int(tweet, "likes"),
        .text = try replyText(arena, post),
    };
}

/// 誰でも読める投稿があるはずの利用者か。
fn xHasPosts(user: Value) bool {
    return !isTrue(user, "protected") and (int(user, "statuses") orelse int(user, "tweets") orelse 1) > 0;
}

/// 投稿があるはずなのに 1 件も読めなければ false。
fn writeXProfile(doc: *Doc, user: Value, pages: *const XPages, requested: []const u8) Allocator.Error!bool {
    const arena = doc.arena;
    const handle = if (string(user, "screen_name").len > 0) string(user, "screen_name") else requested;
    const who = try (Post{ .name = string(user, "name"), .handle = handle }).who(arena);
    doc.title = who;
    try doc.heading(1, try std.fmt.allocPrint(arena, "{s} の X プロフィール", .{who}));
    for ([_]Stat{
        .{ "フォロワー", int(user, "followers") },
        .{ "フォロー中", int(user, "following") },
        .{ "投稿", int(user, "statuses") orelse int(user, "tweets") },
    }) |stat| if (stat[1]) |n| try doc.item(stat[0], try grouped(arena, n));
    try doc.item("登録日", string(user, "joined"));
    try doc.item("場所", string(user, "location"));
    try doc.item("サイト", string(field(user, "website") orelse .null, "url"));
    try doc.item("URL", try std.fmt.allocPrint(arena, "https://x.com/{s}", .{handle}));
    try doc.paragraph(string(user, "description"));
    if (isTrue(user, "protected")) try doc.paragraph("(投稿は非公開です)");

    var shown: usize = 0;
    for (pages.posts.values()) |tweet| {
        const post = try fxPost(arena, tweet, 0);
        if (!post.isUsable()) continue;
        const is_own = std.ascii.eqlIgnoreCase(post.handle, handle);
        // 本人のものでもリポストでもないのは、返信の相手のポスト。返信のほうに添える。
        if (!is_own and field(tweet, "reposted_by") == null) continue;
        if (shown == 0) try doc.heading(2, "最近の投稿");
        shown += 1;
        try writeFeedPost(doc, post, is_own);
        const parent = string(field(tweet, "replying_to") orelse .null, "status");
        if (pages.posts.get(parent)) |found| {
            const original = try fxPost(arena, found, max_quotes);
            try doc.print("- 返信先: {s}: {s} {s}\n", .{ try original.who(arena), try oneLine(arena, original.text, 300), original.url });
        } else try doc.item("返信先", post.reply_to);
        try doc.item("反応", try statLine(arena, post.stats));
        try doc.item("URL", post.url);
    }
    return shown > 0 or !xHasPosts(user);
}

fn vxPost(arena: Allocator, tweet: Value, depth: usize) Allocator.Error!Post {
    var sections: std.ArrayList(@typeInfo(@FieldType(Post, "sections")).pointer.child) = .empty;
    if (field(tweet, "pollData")) |poll| {
        var text: std.ArrayList(u8) = .empty;
        for (list(poll, "options")) |option| {
            try text.print(arena, "- {s}: {d}% ({s} 票)\n", .{ string(option, "name"), number(field(option, "percent") orelse .null) orelse 0, try grouped(arena, int(option, "votes") orelse 0) });
        }
        if (text.items.len > 0) try sections.append(arena, .{ "投票", text.items });
    }
    if (field(tweet, "article")) |article| {
        const title = string(article, "title");
        const preview = string(article, "preview_text");
        if (preview.len > 0) try sections.append(arena, .{
            if (title.len > 0) title else "記事",
            try std.fmt.allocPrint(arena, "{s}\n\n(記事の書き出しだけです)", .{preview}),
        });
    }
    const note = string(tweet, "communityNote");
    if (note.len > 0) try sections.append(arena, .{ "コミュニティノート", note });

    var attachments: std.ArrayList([]const u8) = .empty;
    for (list(tweet, "media_extended")) |m| {
        try attach(arena, &attachments, string(m, "type"), string(m, "url"), string(m, "altText"));
    }
    return .{
        .name = string(tweet, "user_name"),
        .handle = string(tweet, "user_screen_name"),
        .text = try unescape(arena, string(tweet, "text")),
        .time = try isoTime(arena, int(tweet, "date_epoch")),
        .url = string(tweet, "tweetURL"),
        .stats = try arena.dupe(Stat, &.{
            .{ "いいね", int(tweet, "likes") },
            .{ "返信", int(tweet, "replies") },
            .{ "リポスト", int(tweet, "retweets") },
        }),
        .reply_to = try replyTo(arena, string(tweet, "replyingTo"), string(tweet, "replyingToID")),
        .sections = sections.items,
        .attachments = attachments.items,
        .quote = if (field(tweet, "qrt")) |q| try nested(arena, vxPost, q, depth) else null,
    };
}

fn nested(arena: Allocator, comptime read: anytype, value: Value, depth: usize) Allocator.Error!?*const Post {
    if (depth == max_quotes) return null;
    const post = try arena.create(Post);
    post.* = try read(arena, value, depth + 1);
    return if (post.handle.len > 0) post else null;
}

fn replyTo(arena: Allocator, handle: []const u8, id: []const u8) Allocator.Error![]const u8 {
    if (handle.len == 0) return "";
    if (id.len == 0) return std.fmt.allocPrint(arena, "@{s}", .{handle});
    return std.fmt.allocPrint(arena, "@{s} https://x.com/{s}/status/{s}", .{ handle, handle, id });
}

/// 返信は量が読めないので、本文を埋もれさせない数で止める。
const max_replies = 100;
const max_reply_depth = 10;

fn writeThread(doc: *Doc, thread: Value) Allocator.Error!FailKind {
    const arena = doc.arena;
    const kind = string(thread, "$type");
    if (std.mem.endsWith(u8, kind, "#notFoundPost")) return .invalid_url;
    if (std.mem.endsWith(u8, kind, "#blockedPost")) return .blocked;
    const view = field(thread, "post") orelse return .empty;
    var post = try blueskyPost(arena, view, field(view, "record") orelse .null, field(view, "embed"), 0);
    const parent = field(thread, "parent") orelse .null;
    if (field(parent, "post")) |p| post.reply_to = try (try blueskyPost(arena, p, .null, null, 0)).who(arena);
    if (!post.isUsable()) return .empty;
    try writePost(doc, post, "Bluesky ポスト");

    // 返信だけを読んでも話が分からないので、さかのぼれた分を古い順に載せる。
    var ancestors: std.ArrayList(Value) = .empty;
    var above = parent;
    while (ancestors.items.len < max_reply_depth) : (above = field(above, "parent") orelse .null) {
        try ancestors.append(arena, field(above, "post") orelse break);
    }
    if (ancestors.items.len > 0) {
        try doc.heading(2, "これより前の投稿");
        while (ancestors.pop()) |p| try blueskyComment(doc, 0, p);
    }

    const replies = list(thread, "replies");
    if (replies.len == 0) return .none;
    try doc.heading(2, "返信");
    var left: usize = max_replies;
    const shown = try blueskyReplies(doc, replies, 0, &left);
    const total = int(view, "replyCount") orelse 0;
    if (total > shown) try doc.print("\n(直接の返信 {d} 件のうち {d} 件を載せています)\n", .{ total, shown });
    return .none;
}

/// 載せた直接の返信の数を返す。
fn blueskyReplies(doc: *Doc, replies: []const Value, depth: usize, left: *usize) Allocator.Error!usize {
    if (depth == max_reply_depth) return 0;
    var shown: usize = 0;
    for (replies) |reply| {
        if (left.* == 0) break;
        const post = field(reply, "post") orelse continue;
        left.* -= 1;
        shown += 1;
        try blueskyComment(doc, depth, post);
        _ = try blueskyReplies(doc, list(reply, "replies"), depth + 1, left);
    }
    return shown;
}

/// 本文の後に添付を 1 行ずつ続ける。
fn replyText(arena: Allocator, post: Post) Allocator.Error![]const u8 {
    if (post.attachments.len == 0) return post.text;
    const attachments = try std.mem.join(arena, "\n", post.attachments);
    return if (post.text.len == 0) attachments else std.mem.concat(arena, u8, &.{ post.text, "\n", attachments });
}

fn blueskyComment(doc: *Doc, depth: usize, view: Value) Allocator.Error!void {
    const arena = doc.arena;
    const post = try blueskyPost(arena, view, field(view, "record") orelse .null, field(view, "embed"), max_quotes);
    try doc.comment(depth, try post.who(arena), int(view, "likeCount"), try replyText(arena, post));
}

fn blueskyPost(arena: Allocator, view: Value, record: Value, embed: ?Value, depth: usize) Allocator.Error!Post {
    const author = field(view, "author") orelse .null;
    // ドメインとの対応が切れたハンドルは、どの利用者でも `handle.invalid` になる。
    var handle = string(author, "handle");
    if (handle.len == 0 or std.mem.eql(u8, handle, "handle.invalid")) handle = string(author, "did");
    const text = try std.mem.replaceOwned(u8, arena, string(record, "text"), "\u{2028}", "\n");

    var attachments: std.ArrayList([]const u8) = .empty;
    // 本文中のリンクは途中で省かれていることがある。
    for (list(record, "facets")) |facet| for (list(facet, "features")) |feature| {
        const uri = string(feature, "uri");
        if (uri.len > 0 and std.mem.find(u8, text, uri) == null) try attachments.append(arena, try std.fmt.allocPrint(arena, "リンク: {s}", .{uri}));
    };
    var quote: ?*const Post = null;
    if (embed) |e| {
        const media = field(e, "media") orelse e;
        for (list(media, "images")) |image| {
            try attach(arena, &attachments, "image", string(image, "fullsize"), string(image, "alt"));
        }
        try attach(arena, &attachments, "video", string(media, "playlist"), string(media, "alt"));
        if (field(media, "external")) |link| if (string(link, "uri").len > 0) {
            const line = try std.fmt.allocPrint(arena, "リンク: {s} — {s} {s}", .{ string(link, "uri"), string(link, "title"), string(link, "description") });
            try attachments.append(arena, try oneLine(arena, line, 1000));
        };
        if (field(e, "record")) |outer| {
            // 画像付きの引用では、1 段深いところに入っている。
            const quoted = field(outer, "record") orelse outer;
            const value = field(quoted, "value") orelse .null;
            const embeds = list(quoted, "embeds");
            if (field(quoted, "author") == null or value == .null) {
                try attachments.append(arena, "引用: 表示できない投稿、または投稿以外のもの");
            } else if (depth < max_quotes) {
                const post = try arena.create(Post);
                post.* = try blueskyPost(arena, quoted, value, if (embeds.len > 0) embeds[0] else null, depth + 1);
                quote = post;
            }
        }
    }

    const rkey = if (std.mem.cutScalarLast(u8, string(view, "uri"), '/')) |parts| parts[1] else "";
    return .{
        .name = string(author, "displayName"),
        .handle = handle,
        .text = text,
        .time = string(record, "createdAt"),
        .url = if (rkey.len > 0 and handle.len > 0) try std.fmt.allocPrint(arena, "https://bsky.app/profile/{s}/post/{s}", .{ handle, rkey }) else "",
        .stats = try arena.dupe(Stat, &.{
            .{ "いいね", int(view, "likeCount") },
            .{ "返信", int(view, "replyCount") },
            .{ "リポスト", int(view, "repostCount") },
            .{ "引用", int(view, "quoteCount") },
        }),
        .attachments = attachments.items,
        .quote = quote,
    };
}

/// プロフィールに並べる 1 件の、見出しから引用まで。
fn writeFeedPost(doc: *Doc, post: Post, is_own: bool) Allocator.Error!void {
    const arena = doc.arena;
    try doc.heading(3, try std.fmt.allocPrint(arena, "{s}{s}", .{ if (is_own) "" else try std.fmt.allocPrint(arena, "リポスト: {s} ", .{try post.who(arena)}), post.time }));
    if (post.text.len > 0) try doc.print("{s}\n\n", .{std.mem.trimEnd(u8, post.text, " \t\r\n")});
    for (post.sections) |section| try doc.print("**{s}**\n\n{s}\n\n", .{ section[0], std.mem.trimEnd(u8, section[1], "\n") });
    for (post.attachments) |line| try doc.print("- {s}\n", .{line});
    if (post.quote) |quote| try doc.print("- 引用: {s}: {s} {s}\n", .{ try quote.who(arena), try oneLine(arena, quote.text, 300), quote.url });
}

fn writeProfile(doc: *Doc, profile: Value, feed: Value) Allocator.Error!FailKind {
    const arena = doc.arena;
    if (feed != .array) return .empty;
    const did = string(profile, "did");
    var handle = string(profile, "handle");
    if (handle.len == 0 or std.mem.eql(u8, handle, "handle.invalid")) handle = did;
    const who = try (Post{ .name = string(profile, "displayName"), .handle = handle }).who(arena);
    doc.title = who;
    try doc.heading(1, try std.fmt.allocPrint(arena, "{s} の Bluesky プロフィール", .{who}));
    for ([_]Stat{
        .{ "フォロワー", int(profile, "followersCount") },
        .{ "フォロー中", int(profile, "followsCount") },
        .{ "投稿", int(profile, "postsCount") },
    }) |stat| if (stat[1]) |n| try doc.item(stat[0], try grouped(arena, n));
    try doc.item("登録日", string(profile, "createdAt"));
    try doc.item("サイト", string(profile, "website"));
    try doc.item("URL", try std.fmt.allocPrint(arena, "https://bsky.app/profile/{s}", .{handle}));
    try doc.paragraph(string(profile, "description"));

    if (feed.array.items.len == 0) return .none;
    try doc.heading(2, "最近の投稿");
    var shown: usize = 0;
    for (feed.array.items) |entry| {
        const view = field(entry, "post") orelse continue;
        const post = try blueskyPost(arena, view, field(view, "record") orelse .null, field(view, "embed"), 0);
        if (!post.isUsable()) continue;
        shown += 1;
        try writeFeedPost(doc, post, std.mem.eql(u8, string(field(view, "author") orelse .null, "did"), did));
        try doc.item("いいね", if (post.stats[0][1]) |n| try grouped(arena, n) else "");
        try doc.item("URL", post.url);
    }
    // 投稿があるはずなのに 1 件も読めないなら、知っている形ではない。
    return if (shown > 0) .none else .empty;
}

// ---------------------------------------------------------------------------
// Reddit。本文は Markdown で、文字参照だけが付いている。

fn redditUrl(arena: Allocator, item: Value) Allocator.Error![]const u8 {
    const path = string(item, "permalink");
    return if (std.mem.startsWith(u8, path, "/")) std.mem.concat(arena, u8, &.{ "https://www.reddit.com", path }) else "";
}

/// 投稿の、題名の下に並べる項目。
fn writeRedditFacts(doc: *Doc, post: Value) Allocator.Error!void {
    const arena = doc.arena;
    try doc.item("投稿者", try std.fmt.allocPrint(arena, "u/{s}", .{string(post, "author")}));
    try doc.item("日時", try isoTime(arena, int(post, "created_utc")));
    try doc.item("反応", try statLine(arena, &.{ .{ "スコア", int(post, "score") }, .{ "コメント", int(post, "num_comments") } }));
    try doc.item("フレア", try unescape(arena, string(post, "link_flair_text")));
    if (!isTrue(post, "is_self")) try doc.item("リンク", try unescape(arena, string(post, "url")));
    try doc.item("URL", try redditUrl(arena, post));
}

fn writeRedditPost(doc: *Doc, post: Value) Allocator.Error!void {
    const arena = doc.arena;
    doc.title = try unescape(arena, string(post, "title"));
    try doc.heading(1, doc.title);
    try doc.item("サブレディット", string(post, "subreddit_name_prefixed"));
    try writeRedditFacts(doc, post);
    const removed_by = string(post, "removed_by_category");
    if (removed_by.len > 0) try doc.item("状態", try std.fmt.allocPrint(arena, "削除済み ({s})", .{removed_by}));
    try doc.paragraph(try unescape(arena, string(post, "selftext")));

    var attachments: std.ArrayList([]const u8) = .empty;
    if (field(post, "media_metadata")) |media| if (media == .object) for (media.object.values()) |entry| {
        const source = field(entry, "s") orelse continue;
        const url = if (string(source, "u").len > 0) string(source, "u") else string(source, "gif");
        try attach(arena, &attachments, "image", try unescape(arena, url), "");
    };
    try attach(arena, &attachments, "video", try unescape(arena, string(dig(post, &.{ "media", "reddit_video" }) orelse .null, "fallback_url")), "");
    if (attachments.items.len > 0) {
        try doc.heading(2, "添付");
        for (attachments.items) |line| try doc.print("- {s}\n", .{line});
    }
    for (list(field(post, "poll_data") orelse .null, "options"), 0..) |option, i| {
        if (i == 0) try doc.heading(2, "投票");
        try doc.item(string(option, "text"), if (int(option, "vote_count")) |n| try std.fmt.allocPrint(arena, "{s} 票", .{try grouped(arena, n)}) else "票数は非公開");
    }
    const originals = list(post, "crosspost_parent_list");
    if (originals.len > 0) {
        try doc.heading(2, "元の投稿");
        try doc.print("**{s}**\n\n", .{try unescape(arena, string(originals[0], "title"))});
        try writeRedditFacts(doc, originals[0]);
        try doc.paragraph(try unescape(arena, string(originals[0], "selftext")));
    }
}

const max_excerpt = 500;

/// 投稿とコメントの一覧。読めるものが 1 件もなければ false。
fn writeRedditListing(doc: *Doc, listing: Value) Allocator.Error!bool {
    const arena = doc.arena;
    const children = list(listing, "children");
    var shown: usize = 0;
    for (children) |child| {
        const item = field(child, "data") orelse continue;
        const kind = string(child, "kind");
        if (std.mem.eql(u8, kind, "t1")) {
            try doc.heading(2, try std.fmt.allocPrint(arena, "コメント: {s}", .{try unescape(arena, string(item, "link_title"))}));
            try doc.item("サブレディット", string(item, "subreddit_name_prefixed"));
            try doc.item("投稿者", try std.fmt.allocPrint(arena, "u/{s}", .{string(item, "author")}));
            try doc.item("日時", try isoTime(arena, int(item, "created_utc")));
            try doc.item("反応", try statLine(arena, &.{.{ "スコア", int(item, "score") }}));
            try doc.item("URL", try redditUrl(arena, item));
            try doc.paragraph(try unescape(arena, string(item, "body")));
        } else if (std.mem.eql(u8, kind, "t3")) {
            try doc.heading(2, try unescape(arena, string(item, "title")));
            try doc.item("サブレディット", string(item, "subreddit_name_prefixed"));
            try writeRedditFacts(doc, item);
            try doc.paragraph(try oneLine(arena, try unescape(arena, string(item, "selftext")), max_excerpt));
        } else continue;
        shown += 1;
    }
    return shown > 0 or children.len == 0;
}

fn writeRedditUser(doc: *Doc, user: Value) Allocator.Error!void {
    const arena = doc.arena;
    doc.title = try std.fmt.allocPrint(arena, "u/{s}", .{string(user, "name")});
    try doc.heading(1, try std.fmt.allocPrint(arena, "{s} の Reddit プロフィール", .{doc.title}));
    for ([_]Stat{
        .{ "カルマ", int(user, "total_karma") },
        .{ "投稿のカルマ", int(user, "link_karma") },
        .{ "コメントのカルマ", int(user, "comment_karma") },
    }) |stat| if (stat[1]) |n| try doc.item(stat[0], try grouped(arena, n));
    try doc.item("登録日", try isoTime(arena, int(user, "created_utc")));
    try doc.item("URL", try std.fmt.allocPrint(arena, "https://www.reddit.com/user/{s}/", .{string(user, "name")}));
    try doc.paragraph(try unescape(arena, string(field(user, "subreddit") orelse .null, "public_description")));
}

fn writeRedditWiki(doc: *Doc, json: Value, sub: []const u8, page: []const u8) Allocator.Error!FailKind {
    const arena = doc.arena;
    const data = field(json, "data") orelse return .empty;
    const text = try unescape(arena, string(data, "content_md"));
    if (std.mem.trim(u8, text, " \t\r\n").len == 0) return .empty;
    doc.title = try std.fmt.allocPrint(arena, "r/{s} wiki: {s}", .{ sub, page });
    try doc.heading(1, doc.title);
    try doc.item("更新", try isoTime(arena, int(data, "revision_date")));
    try doc.paragraph(text);
    return .none;
}

// ---------------------------------------------------------------------------
// Stack Exchange。本文は HTML で、題名と名前には文字参照が付いている。

fn htmlToMarkdown(arena: Allocator, html: []const u8, url: []const u8) Error![]const u8 {
    const doc: lxb.Document = try .parse(html);
    defer doc.deinit();
    const body = lxb.findSelectors(arena, doc.root(), "body", 1) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ParseFailed,
    };
    return std.mem.trim(u8, try extract.renderNodes(arena, doc, body, url), "\n");
}

fn writeStackExchangePost(doc: *Doc, post: Value, url: []const u8) Error!void {
    const arena = doc.arena;
    try doc.item("投稿者", try unescape(arena, string(field(post, "owner") orelse .null, "display_name")));
    try doc.item("日時", try isoTime(arena, int(post, "creation_date")));
    try doc.item("URL", url);
    try doc.paragraph(try htmlToMarkdown(arena, string(post, "body"), url));
}

fn writeQuestion(doc: *Doc, question: Value, host: []const u8) Error!void {
    const arena = doc.arena;
    doc.title = try unescape(arena, string(question, "title"));
    try doc.heading(1, doc.title);
    try doc.item("反応", try statLine(arena, &.{
        .{ "スコア", int(question, "score") },
        .{ "回答", int(question, "answer_count") },
        .{ "表示", int(question, "view_count") },
    }));
    var tags: std.ArrayList(u8) = .empty;
    for (list(question, "tags")) |tag| if (tag == .string) try tags.print(arena, "{s}{s}", .{ if (tags.items.len > 0) ", " else "", tag.string });
    try doc.item("タグ", tags.items);
    try doc.item("受付終了", try unescape(arena, string(question, "closed_reason")));
    const link = string(question, "link");
    try writeStackExchangePost(doc, question, if (link.len > 0) link else try std.fmt.allocPrint(arena, "https://{s}/q/{d}", .{ host, int(question, "question_id") orelse 0 }));
}

fn writeAnswer(doc: *Doc, answer: Value, host: []const u8) Error!void {
    const arena = doc.arena;
    try doc.heading(3, try std.fmt.allocPrint(arena, "スコア {s}{s}", .{ try grouped(arena, int(answer, "score") orelse 0), if (isTrue(answer, "is_accepted")) " (採用された回答)" else "" }));
    try writeStackExchangePost(doc, answer, try std.fmt.allocPrint(arena, "https://{s}/a/{d}", .{ host, int(answer, "answer_id") orelse 0 }));
}

// ---------------------------------------------------------------------------
// YouTube

/// InnerTube に名乗るアプリ。WEB として頼むと、字幕の URL が 200 と 0 バイトしか返さない。
/// 版はアプリのもので、ページにある `INNERTUBE_CLIENT_VERSION`(WEB の版)を送ると 404 になる。古すぎる版は
/// 400 になる(2026-12-25 に確認)。字幕の本文が取れなくなったら、まずこの版を上げる。
const InnerTubeClient = enum {
    ios,
    android,

    fn nameAndVersion(self: InnerTubeClient) struct { []const u8, []const u8 } {
        return switch (self) {
            .ios => .{ "IOS", "21.50.0" },
            .android => .{ "ANDROID", "21.50.35" },
        };
    }
};

/// `id` は `Target.video` が確かめたもの。
fn playerRequest(arena: Allocator, id: []const u8, client: InnerTubeClient) Allocator.Error!Endpoint {
    const name, const version = client.nameAndVersion();
    return .{
        .format = .youtube_player,
        .url = "https://www.youtube.com/youtubei/v1/player?prettyPrint=false",
        .post_json = try std.fmt.allocPrint(arena,
            \\{{"videoId":"{s}","context":{{"client":{{"clientName":"{s}","clientVersion":"{s}"}}}}}}
        , .{ id, name, version }),
    };
}

/// 動画ページの HTML に埋め込まれた JSON から動画の情報を作る。動画の情報も、再生できない理由もなければ null。
/// 結果は `gpa` で確保し、`extract.deinit` で放す。
pub fn extractYouTubeFromHtml(gpa: Allocator, html: []const u8) Error!?ExtractResult {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const page = try watchPage(arena, html) orelse return null;
    var doc: Doc = .{ .arena = arena };
    switch (try writeVideo(&doc, page.player, page.data)) {
        .none => {},
        .empty => return null,
        else => |reason| return try Job.failed(gpa, reason),
    }
    const video: Video = .{ .about = doc, .tracks = try trackList(arena, captionTracks(page.player)) };
    return try video.finish(gpa);
}

const WatchPage = struct { player: Value, data: Value };

fn watchPage(arena: Allocator, html: []const u8) Allocator.Error!?WatchPage {
    const player = try embeddedJson(arena, html, "ytInitialPlayerResponse") orelse return null;
    // もう一方の JSON は大きいので、再生用の JSON に動画の情報が無いときだけ読む。
    const data = if (dig(player, &.{ "videoDetails", "title" }) == null) try embeddedJson(arena, html, "ytInitialData") else null;
    return .{ .player = player, .data = data orelse .null };
}

/// `name = {...}` の値。文字列の中の波括弧は数えない。
fn embeddedJson(arena: Allocator, html: []const u8, name: []const u8) Allocator.Error!?Value {
    var rest = html;
    while (std.mem.cut(u8, rest, name)) |parts| {
        rest = parts[1];
        const assigned = std.mem.cutPrefix(u8, std.mem.trimStart(u8, std.mem.trimStart(u8, rest, "\"']"), " "), "=") orelse continue;
        const json = balanced(std.mem.trimStart(u8, assigned, " \t\r\n")) orelse continue;
        return std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
    }
    return null;
}

fn balanced(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, "{")) return null;
    var depth: usize = 0;
    var i: usize = 0;
    while (std.mem.findAnyPos(u8, text, i, "{}\"")) |at| : (i += 1) {
        i = at;
        switch (text[i]) {
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return text[0 .. i + 1];
            },
            else => {
                i += 1;
                while (i < text.len and text[i] != '"') i += if (text[i] == '\\') 2 else 1;
            },
        }
    }
    return null;
}

fn writeVideo(doc: *Doc, player: Value, page: Value) Allocator.Error!FailKind {
    const arena = doc.arena;
    const details = field(player, "videoDetails") orelse .null;
    const meta = dig(player, &.{ "microformat", "playerMicroformatRenderer" }) orelse .null;
    const primary = findKey(page, "videoPrimaryInfoRenderer", 0) orelse .null;
    const secondary = findKey(page, "videoSecondaryInfoRenderer", 0) orelse .null;

    var title = string(details, "title");
    if (title.len == 0) title = try runs(arena, field(primary, "title"));
    const status = string(field(player, "playabilityStatus") orelse .null, "status");
    if (title.len == 0) {
        if (std.mem.eql(u8, status, "ERROR")) return .invalid_url;
        // 年齢確認、非公開、ボットの疑いなど。
        return if (status.len > 0 and !std.mem.eql(u8, status, "OK")) .blocked else .empty;
    }

    doc.title = try oneLine(arena, title, 300);
    try doc.heading(1, title);
    const owner = dig(secondary, &.{ "owner", "videoOwnerRenderer" }) orelse .null;
    var channel = string(details, "author");
    if (channel.len == 0) channel = try runs(arena, field(owner, "title"));
    const channel_url = string(meta, "ownerProfileUrl");
    try doc.item("チャンネル", if (channel_url.len > 0) try std.fmt.allocPrint(arena, "{s} ({s})", .{ channel, channel_url }) else channel);
    const published = string(meta, "publishDate");
    try doc.item("公開日", if (published.len > 0) published else try runs(arena, field(primary, "dateText")));
    if (int(details, "lengthSeconds")) |s| if (s > 0) {
        try doc.item("長さ", try clock(arena, @intCast(s)));
    };
    const views = dig(primary, &.{ "viewCount", "videoViewCountRenderer", "viewCount" });
    try doc.item("再生数", if (int(details, "viewCount")) |n| try grouped(arena, n) else try runs(arena, views));
    if (int(meta, "likeCount")) |n| try doc.item("高評価", try grouped(arena, n));
    try doc.item("カテゴリ", string(meta, "category"));
    const id = string(details, "videoId");
    if (id.len > 0) try doc.item("URL", try std.fmt.allocPrint(arena, "https://www.youtube.com/watch?v={s}", .{id}));

    var description = string(details, "shortDescription");
    if (description.len == 0) description = string(field(secondary, "attributedDescription") orelse .null, "content");
    if (description.len > 0) {
        try doc.heading(2, "概要欄");
        try doc.lines("", description);
    }
    return .none;
}

/// 動画の情報と字幕。文字列はどれも `Job.arena` にあり、応答を放した後も使える。
const Video = struct {
    about: ?Doc = null,
    /// 字幕の本文が取れなかったときに載せる一覧。
    tracks: []const u8 = "",
    track: []const u8 = "",
    others: []const u8 = "",
    transcript: []const Cue = &.{},

    /// `about` があるときだけ呼ぶ。
    fn finish(self: *const Video, gpa: Allocator) Allocator.Error!ExtractResult {
        var doc = self.about.?;
        if (self.transcript.len > 0) {
            try doc.heading(2, "字幕");
            try doc.item("言語", self.track);
            try doc.item("ほかの言語", self.others);
            try writeTranscript(&doc, self.transcript);
        } else if (self.tracks.len > 0) {
            try doc.heading(2, "字幕(本文は含みません)");
            try doc.lines("", self.tracks);
        }
        return doc.finish(gpa);
    }
};

const Cue = struct { start_ms: u64, text: []const u8 };

fn captionTracks(player: Value) []const Value {
    return list(dig(player, &.{ "captions", "playerCaptionsTracklistRenderer" }) orelse .null, "captionTracks");
}

fn isAutomatic(track: Value) bool {
    return std.mem.eql(u8, string(track, "kind"), "asr");
}

fn trackLabel(arena: Allocator, track: Value) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s} ({s}{s})", .{
        try runs(arena, field(track, "name")), string(track, "languageCode"),
        if (isAutomatic(track)) "、自動生成" else "",
    });
}

fn trackList(arena: Allocator, tracks: []const Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (tracks) |track| try out.print(arena, "- {s}\n", .{try trackLabel(arena, track)});
    return std.mem.trimEnd(u8, out.items, "\n");
}

fn otherLanguages(arena: Allocator, tracks: []const Value, chosen: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (tracks) |track| {
        const code = string(track, "languageCode");
        if (code.len == 0 or isAutomatic(track) or std.mem.eql(u8, code, chosen)) continue;
        try out.print(arena, "{s}{s}", .{ if (out.items.len > 0) ", " else "", code });
    }
    return out.items;
}

/// 話している言語の字幕。人が付けたものがあれば、自動生成より先に選ぶ。自動生成は話している言語にだけ付く。
fn pickTrack(player: Value) ?Value {
    const tracks = captionTracks(player);
    if (tracks.len == 0) return null;
    const automatic = for (tracks) |track| {
        if (isAutomatic(track)) break track;
    } else {
        // 話している言語が分からないので、YouTube の既定に従う。
        const renderer = dig(player, &.{ "captions", "playerCaptionsTracklistRenderer" }) orelse return tracks[0];
        const audio = itemAt(list(renderer, "audioTracks"), int(renderer, "defaultAudioTrackIndex")) orelse return tracks[0];
        return itemAt(tracks, int(audio, "defaultCaptionTrackIndex")) orelse tracks[0];
    };
    const spoken = std.mem.sliceTo(string(automatic, "languageCode"), '-');
    for (tracks) |track| {
        if (!isAutomatic(track) and std.mem.eql(u8, std.mem.sliceTo(string(track, "languageCode"), '-'), spoken)) return track;
    }
    return automatic;
}

fn itemAt(items: []const Value, index: ?i64) ?Value {
    const i = std.math.cast(usize, index orelse 0) orelse return null;
    return if (i < items.len) items[i] else null;
}

/// 形式を JSON3 に決め、翻訳の指定を外す。字幕の URL でなければ null。
fn captionUrl(arena: Allocator, base: []const u8) Allocator.Error!?[]const u8 {
    const prefix = "https://www.youtube.com/api/timedtext?";
    var params = std.mem.tokenizeScalar(u8, std.mem.cutPrefix(u8, base, prefix) orelse return null, '&');
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, prefix);
    while (params.next()) |param| {
        if (std.mem.startsWith(u8, param, "fmt=") or std.mem.startsWith(u8, param, "tlang=")) continue;
        try out.print(arena, "{s}&", .{param});
    }
    try out.appendSlice(arena, "fmt=json3");
    return out.items;
}

/// 字幕の本文。JSON3 を頼んでも、相手のアプリによっては XML(`<text start dur>` か `<p t d>`)で返る。
/// 読めなければ空。
fn parseCaptions(arena: Allocator, body: []const u8) Allocator.Error![]const Cue {
    var cues: std.ArrayList(Cue) = .empty;
    const text = std.mem.trimStart(u8, body, " \t\r\n\u{FEFF}");
    if (std.mem.startsWith(u8, text, "{")) {
        const json = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        for (list(json, "events")) |event| {
            var line: std.ArrayList(u8) = .empty;
            for (list(event, "segs")) |seg| try line.appendSlice(arena, string(seg, "utf8"));
            try addCue(arena, &cues, @intCast(@max(int(event, "tStartMs") orelse 0, 0)), line.items);
        }
        return cues.items;
    }

    // `<text>` の中身は二重に、`<p>` の中身は 1 回だけエスケープされている。
    const is_old = std.mem.find(u8, text, "<transcript") != null;
    if (!is_old and std.mem.find(u8, text, "<timedtext") == null) return &.{};
    const open: []const u8, const close: []const u8, const start: []const u8 =
        if (is_old) .{ "<text ", "</text>", "start=\"" } else .{ "<p ", "</p>", "t=\"" };
    var rest = text;
    while (std.mem.cut(u8, rest, open)) |parts| {
        const head, const after = std.mem.cutScalar(u8, parts[1], '>') orelse break;
        rest = after;
        if (std.mem.endsWith(u8, head, "/")) continue;
        const inner, rest = std.mem.cut(u8, after, close) orelse break;

        var line: std.ArrayList(u8) = .empty;
        var pieces = std.mem.splitScalar(u8, inner, '<');
        try line.appendSlice(arena, pieces.first());
        while (pieces.next()) |piece| try line.appendSlice(arena, if (std.mem.cutScalar(u8, piece, '>')) |p| p[1] else "");
        const once = try unescape(arena, line.items);
        try addCue(arena, &cues, startMs(head, start, is_old), if (is_old) try unescape(arena, once) else once);
    }
    return cues.items;
}

fn addCue(arena: Allocator, cues: *std.ArrayList(Cue), start_ms: u64, text: []const u8) Allocator.Error!void {
    const clean = std.mem.trim(u8, text, " \t\r\n");
    if (clean.len > 0) try cues.append(arena, .{ .start_ms = start_ms, .text = clean });
}

fn startMs(head: []const u8, name: []const u8, in_seconds: bool) u64 {
    var attributes = std.mem.tokenizeAny(u8, head, " \t\r\n");
    const value = while (attributes.next()) |attribute| {
        if (std.mem.cutPrefix(u8, attribute, name)) |v| break std.mem.sliceTo(v, '"');
    } else return 0;
    const parsed = std.fmt.parseFloat(f64, value) catch return 0;
    const ms = if (in_seconds) parsed * 1000 else parsed;
    return if (ms > 0 and ms < 1e12) @intFromFloat(@round(ms)) else 0;
}

/// 字幕は 1 件が数語しかない。この長さごとに 1 段落にまとめ、時刻は段落の頭にだけ付ける。
const transcript_paragraph_ms = 30_000;

fn writeTranscript(doc: *Doc, cues: []const Cue) Allocator.Error!void {
    const out = &doc.out;
    var paragraph_start: ?u64 = null;
    for (cues) |cue| {
        const is_new = if (paragraph_start) |start| cue.start_ms -| start >= transcript_paragraph_ms else true;
        if (is_new) {
            if (paragraph_start != null) try doc.print("\n", .{});
            try doc.print("\n[{s}] ", .{try clock(doc.arena, cue.start_ms / 1000)});
            paragraph_start = cue.start_ms;
        }
        var words = std.mem.tokenizeAny(u8, cue.text, " \t\r\n");
        var is_first = is_new;
        while (words.next()) |word| : (is_first = false) {
            if (!is_first and !(isUnspaced(lastCharacter(out.items)) and isUnspaced(firstCharacter(word)))) try out.append(doc.arena, ' ');
            try out.appendSlice(doc.arena, word);
        }
    }
    try doc.print("\n", .{});
}

fn firstCharacter(text: []const u8) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[0]) catch return 0;
    return if (len <= text.len) std.unicode.utf8Decode(text[0..len]) catch 0 else 0;
}

fn lastCharacter(text: []const u8) u21 {
    var i = text.len - 1;
    while (i > 0 and text[i] & 0xC0 == 0x80) i -= 1;
    return firstCharacter(text[i..]);
}

/// 日本語と中国語の文字。行をつなぐときに空白を挟まない。
fn isUnspaced(c: u21) bool {
    return switch (c) {
        0x2E80...0xA4CF, 0xF900...0xFAFF, 0xFF00...0xFFEF, 0x20000...0x3FFFF => true,
        else => false,
    };
}

/// YouTube の文字列。`simpleText` か、`runs` に分かれて入っている。
fn runs(arena: Allocator, value: ?Value) Allocator.Error![]const u8 {
    const v = value orelse return "";
    const simple = string(v, "simpleText");
    if (simple.len > 0) return simple;
    var out: std.ArrayList(u8) = .empty;
    for (list(v, "runs")) |run| try out.appendSlice(arena, string(run, "text"));
    return out.items;
}

fn findKey(value: Value, key: []const u8, depth: usize) ?Value {
    if (depth > 32) return null;
    switch (value) {
        .object => |map| {
            if (map.get(key)) |found| return found;
            for (map.values()) |child| if (findKey(child, key, depth + 1)) |found| return found;
        },
        .array => |items| for (items.items) |child| if (findKey(child, key, depth + 1)) |found| return found,
        else => {},
    }
    return null;
}

// ---------------------------------------------------------------------------
// 気象庁アメダス

/// `2026-12-25T21:40:00+09:00` から、その時刻の全国の観測値の URL を作る。
fn jmaMap(arena: Allocator, latest_time: []const u8) Allocator.Error!?Endpoint {
    const text = std.mem.trim(u8, latest_time, " \t\r\n\u{FEFF}");
    if (text.len < 19) return null;
    var stamp: [14]u8 = undefined;
    for (text[0..19], 0..) |c, i| switch (i) {
        4, 7 => if (c != '-') return null,
        10 => if (c != 'T') return null,
        13, 16 => if (c != ':') return null,
        else => {
            if (!std.ascii.isDigit(c)) return null;
            stamp[i - (@as(usize, @intFromBool(i > 4)) + @intFromBool(i > 7) + @intFromBool(i > 10) + @intFromBool(i > 13) + @intFromBool(i > 16))] = c;
        },
    };
    return .{ .format = .jma_map, .url = try std.fmt.allocPrint(arena, "https://www.jma.go.jp/bosai/amedas/data/map/{s}.json", .{stamp}) };
}

/// 主要地点。番号は `bosai/amedas/const/amedastable.json` による。同じ名前の地点が別の県にもある。
const stations = [_]struct { []const u8, []const u8 }{
    .{ "11016", "稚内" },
    .{ "12442", "旭川" },
    .{ "14163", "札幌" },
    .{ "19432", "釧路" },
    .{ "23232", "函館" },
    .{ "31312", "青森" },
    .{ "33431", "盛岡" },
    .{ "34392", "仙台" },
    .{ "32402", "秋田" },
    .{ "35426", "山形" },
    .{ "36127", "福島" },
    .{ "40201", "水戸" },
    .{ "41277", "宇都宮" },
    .{ "42251", "前橋" },
    .{ "43241", "さいたま" },
    .{ "45212", "千葉" },
    .{ "44132", "東京" },
    .{ "46106", "横浜" },
    .{ "49142", "甲府" },
    .{ "48156", "長野" },
    .{ "54232", "新潟" },
    .{ "55102", "富山" },
    .{ "56227", "金沢" },
    .{ "57066", "福井" },
    .{ "50331", "静岡" },
    .{ "51106", "名古屋" },
    .{ "52586", "岐阜" },
    .{ "53133", "津" },
    .{ "60216", "大津" },
    .{ "61286", "京都" },
    .{ "62078", "大阪" },
    .{ "63518", "神戸" },
    .{ "64036", "奈良" },
    .{ "65042", "和歌山" },
    .{ "69122", "鳥取" },
    .{ "68132", "松江" },
    .{ "66408", "岡山" },
    .{ "67437", "広島" },
    .{ "81286", "山口" },
    .{ "71106", "徳島" },
    .{ "72086", "高松" },
    .{ "73166", "松山" },
    .{ "74182", "高知" },
    .{ "82182", "福岡" },
    .{ "85142", "佐賀" },
    .{ "84496", "長崎" },
    .{ "86141", "熊本" },
    .{ "83216", "大分" },
    .{ "87376", "宮崎" },
    .{ "88317", "鹿児島" },
    .{ "88837", "名瀬" },
    .{ "91197", "那覇" },
    .{ "94081", "石垣島" },
    .{ "44301", "父島" },
};

const wind_directions = [_][]const u8{
    "静穏",
    "北北東",
    "北東",
    "東北東",
    "東",
    "東南東",
    "南東",
    "南南東",
    "南",
    "南南西",
    "南西",
    "西南西",
    "西",
    "西北西",
    "北西",
    "北北西",
    "北",
};

const columns = [_][]const u8{ "temp", "precipitation1h", "precipitation24h", "windDirection", "wind", "humidity", "sun1h", "snow" };

fn writeAmedas(doc: *Doc, map: Value, url: []const u8) Allocator.Error!FailKind {
    if (map != .object) return .empty;
    var rows: usize = 0;
    var has_snow = false;
    var has_value = false;
    for (stations) |station| if (field(map, station[0])) |observed| {
        rows += 1;
        has_snow = has_snow or measured(observed, "snow") != null;
        for (columns) |key| has_value = has_value or measured(observed, key) != null;
    };
    // すべてが欠測の表は、観測値が取れたことにしない。
    if (!has_value) return .empty;

    const stamp = url[url.len - "20261225214000.json".len ..];
    doc.title = "気象庁 アメダス";
    try doc.heading(1, "気象庁 アメダス 全国の主要地点の観測値");
    try doc.print("- 観測時刻: {s}-{s}-{s} {s}:{s} (日本時間)\n- 地点: 全 {d} 地点のうち {d} 地点\n\n", .{
        stamp[0..4], stamp[4..6], stamp[6..8], stamp[8..10], stamp[10..12], map.object.count(), rows,
    });
    try doc.print("| 地点 | 気温 ℃ | 降水量 1時間 mm | 降水量 24時間 mm | 風向 | 風速 m/s | 湿度 % | 日照 1時間 h |{s}\n", .{if (has_snow) " 積雪 cm |" else ""});
    try doc.print("| --- | --- | --- | --- | --- | --- | --- | --- |{s}\n", .{if (has_snow) " --- |" else ""});
    for (stations) |station| {
        const observed = field(map, station[0]) orelse continue;
        try doc.print("| {s} |", .{station[1]});
        for (columns) |key| {
            if (!has_snow and std.mem.eql(u8, key, "snow")) continue;
            const value = measured(observed, key) orelse {
                try doc.print(" - |", .{});
                continue;
            };
            if (std.mem.eql(u8, key, "windDirection")) {
                const known = value >= 0 and value < wind_directions.len;
                try doc.print(" {s} |", .{if (known) wind_directions[@intFromFloat(value)] else "-"});
            } else if (std.mem.eql(u8, key, "humidity") or std.mem.eql(u8, key, "snow")) {
                try doc.print(" {d:.0} |", .{value});
            } else try doc.print(" {d:.1} |", .{value});
        }
        try doc.print("\n", .{});
    }
    return .none;
}

/// 値は `[値, 品質]`。品質 0 は正常、1 は準正常で、それ以外は値を信用できない。
fn measured(observed: Value, key: []const u8) ?f64 {
    const pair = list(observed, key);
    if (pair.len != 2 or pair[1] != .integer or pair[1].integer < 0 or pair[1].integer > 1) return null;
    return number(pair[0]);
}

// ---------------------------------------------------------------------------
// 気象庁の天気予報

/// 天気の番号の読み。予報のページのスクリプトにある `TELOPS` による。
const telops = [_]struct { []const u8, []const u8 }{
    .{ "100", "晴" },
    .{ "101", "晴時々曇" },
    .{ "102", "晴一時雨" },
    .{ "103", "晴時々雨" },
    .{ "104", "晴一時雪" },
    .{ "105", "晴時々雪" },
    .{ "106", "晴一時雨か雪" },
    .{ "107", "晴時々雨か雪" },
    .{ "108", "晴一時雨か雷雨" },
    .{ "110", "晴後時々曇" },
    .{ "111", "晴後曇" },
    .{ "112", "晴後一時雨" },
    .{ "113", "晴後時々雨" },
    .{ "114", "晴後雨" },
    .{ "115", "晴後一時雪" },
    .{ "116", "晴後時々雪" },
    .{ "117", "晴後雪" },
    .{ "118", "晴後雨か雪" },
    .{ "119", "晴後雨か雷雨" },
    .{ "120", "晴朝夕一時雨" },
    .{ "121", "晴朝の内一時雨" },
    .{ "122", "晴夕方一時雨" },
    .{ "123", "晴山沿い雷雨" },
    .{ "124", "晴山沿い雪" },
    .{ "125", "晴午後は雷雨" },
    .{ "126", "晴昼頃から雨" },
    .{ "127", "晴夕方から雨" },
    .{ "128", "晴夜は雨" },
    .{ "130", "朝の内霧後晴" },
    .{ "131", "晴明け方霧" },
    .{ "132", "晴朝夕曇" },
    .{ "140", "晴時々雨で雷を伴う" },
    .{ "160", "晴一時雪か雨" },
    .{ "170", "晴時々雪か雨" },
    .{ "181", "晴後雪か雨" },
    .{ "200", "曇" },
    .{ "201", "曇時々晴" },
    .{ "202", "曇一時雨" },
    .{ "203", "曇時々雨" },
    .{ "204", "曇一時雪" },
    .{ "205", "曇時々雪" },
    .{ "206", "曇一時雨か雪" },
    .{ "207", "曇時々雨か雪" },
    .{ "208", "曇一時雨か雷雨" },
    .{ "209", "霧" },
    .{ "210", "曇後時々晴" },
    .{ "211", "曇後晴" },
    .{ "212", "曇後一時雨" },
    .{ "213", "曇後時々雨" },
    .{ "214", "曇後雨" },
    .{ "215", "曇後一時雪" },
    .{ "216", "曇後時々雪" },
    .{ "217", "曇後雪" },
    .{ "218", "曇後雨か雪" },
    .{ "219", "曇後雨か雷雨" },
    .{ "220", "曇朝夕一時雨" },
    .{ "221", "曇朝の内一時雨" },
    .{ "222", "曇夕方一時雨" },
    .{ "223", "曇日中時々晴" },
    .{ "224", "曇昼頃から雨" },
    .{ "225", "曇夕方から雨" },
    .{ "226", "曇夜は雨" },
    .{ "228", "曇昼頃から雪" },
    .{ "229", "曇夕方から雪" },
    .{ "230", "曇夜は雪" },
    .{ "231", "曇海上海岸は霧か霧雨" },
    .{ "240", "曇時々雨で雷を伴う" },
    .{ "250", "曇時々雪で雷を伴う" },
    .{ "260", "曇一時雪か雨" },
    .{ "270", "曇時々雪か雨" },
    .{ "281", "曇後雪か雨" },
    .{ "300", "雨" },
    .{ "301", "雨時々晴" },
    .{ "302", "雨時々止む" },
    .{ "303", "雨時々雪" },
    .{ "304", "雨か雪" },
    .{ "306", "大雨" },
    .{ "308", "雨で暴風を伴う" },
    .{ "309", "雨一時雪" },
    .{ "311", "雨後晴" },
    .{ "313", "雨後曇" },
    .{ "314", "雨後時々雪" },
    .{ "315", "雨後雪" },
    .{ "316", "雨か雪後晴" },
    .{ "317", "雨か雪後曇" },
    .{ "320", "朝の内雨後晴" },
    .{ "321", "朝の内雨後曇" },
    .{ "322", "雨朝晩一時雪" },
    .{ "323", "雨昼頃から晴" },
    .{ "324", "雨夕方から晴" },
    .{ "325", "雨夜は晴" },
    .{ "326", "雨夕方から雪" },
    .{ "327", "雨夜は雪" },
    .{ "328", "雨一時強く降る" },
    .{ "329", "雨一時みぞれ" },
    .{ "340", "雪か雨" },
    .{ "350", "雨で雷を伴う" },
    .{ "361", "雪か雨後晴" },
    .{ "371", "雪か雨後曇" },
    .{ "400", "雪" },
    .{ "401", "雪時々晴" },
    .{ "402", "雪時々止む" },
    .{ "403", "雪時々雨" },
    .{ "405", "大雪" },
    .{ "406", "風雪強い" },
    .{ "407", "暴風雪" },
    .{ "409", "雪一時雨" },
    .{ "411", "雪後晴" },
    .{ "413", "雪後曇" },
    .{ "414", "雪後雨" },
    .{ "420", "朝の内雪後晴" },
    .{ "421", "朝の内雪後曇" },
    .{ "422", "雪昼頃から雨" },
    .{ "423", "雪夕方から雨" },
    .{ "425", "雪一時強く降る" },
    .{ "426", "雪後みぞれ" },
    .{ "427", "雪一時みぞれ" },
    .{ "450", "雪で雷を伴う" },
};

fn telop(code: []const u8) []const u8 {
    for (telops) |known| if (std.mem.eql(u8, code, known[0])) return known[1];
    return code;
}

/// 予報の表の 1 つ。`timeSeries[index]` で、時刻の並びと、地域ごとの値の並びからなる。
const Series = struct {
    times: []const Value,
    /// 全国のファイルでは、配列でなく 1 つの地域だけが入っている。
    areas: []const Value,

    fn of(arena: Allocator, report: ?Value, index: usize) Allocator.Error!Series {
        const all = list(report orelse .null, "timeSeries");
        if (index >= all.len) return .{ .times = &.{}, .areas = &.{} };
        const areas = field(all[index], "areas") orelse .null;
        return .{ .times = list(all[index], "timeDefines"), .areas = if (areas == .object) try arena.dupe(Value, &.{areas}) else list(all[index], "areas") };
    }

    fn time(self: Series, i: usize) []const u8 {
        return if (i < self.times.len and self.times[i] == .string and self.times[i].string.len >= 16) self.times[i].string else "";
    }

    /// `12/26`
    fn day(self: Series, arena: Allocator, i: usize) Allocator.Error![]const u8 {
        const text = self.time(i);
        if (text.len == 0) return "";
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ text[5..7], text[8..10] });
    }

    /// 同じ日の列。地点によって発表の日が違うことがあるので、番号でなく日付で引く。
    fn column(self: Series, text: []const u8) ?usize {
        if (text.len < 10) return null;
        for (0..self.times.len) |i| if (std.mem.startsWith(u8, self.time(i), text[0..10])) return i;
        return null;
    }

    fn areaWith(self: Series, code: []const u8) Value {
        for (self.areas) |area| if (std.mem.eql(u8, string(field(area, "area") orelse .null, "code"), code)) return area;
        return .null;
    }
};

fn areaName(area: Value) []const u8 {
    return string(field(area, "area") orelse .null, "name");
}

/// 値がなければ空。
fn valueAt(area: Value, key: []const u8, index: ?usize) []const u8 {
    const values = list(area, key);
    const i = index orelse return "";
    return if (i < values.len and values[i] == .string) values[i].string else "";
}

/// 予想気温は、17 時の発表では明日の最低と最高の 2 つ、5 時と 11 時の発表では先頭に今日の 2 つが付く。
/// 今日の分は最高だけが有効で、ページもそう読んでいる。
const Temperatures = struct {
    today_high: []const u8 = "",
    low: []const u8 = "",
    high: []const u8 = "",

    fn of(area: Value) Temperatures {
        const temps = "temps";
        return switch (list(area, temps).len) {
            2 => .{ .low = valueAt(area, temps, 0), .high = valueAt(area, temps, 1) },
            4 => .{ .today_high = valueAt(area, temps, 0), .low = valueAt(area, temps, 2), .high = valueAt(area, temps, 3) },
            else => .{},
        };
    }
};

fn orDash(text: []const u8) []const u8 {
    return if (text.len > 0) text else "-";
}

fn jmaTime(arena: Allocator, report: ?Value) Allocator.Error![]const u8 {
    const text = string(report orelse .null, "reportDatetime");
    return if (text.len < 16) "" else std.fmt.allocPrint(arena, "{s} {s} (日本時間)", .{ text[0..10], text[11..16] });
}

/// 全国の主要地点の表。
fn writeNationwide(doc: *Doc, cities: Value) Allocator.Error!FailKind {
    const arena = doc.arena;
    const items = cities.array.items;
    const first: Series = try .of(arena, field(items[0], "srf"), 0);
    const week: Series = try .of(arena, field(items[0], "week"), 0);
    if (first.times.len < 2 or first.time(0).len == 0 or first.time(1).len == 0) return .empty;
    const today, const tomorrow = .{ try first.day(arena, 0), try first.day(arena, 1) };

    doc.title = "気象庁 全国の天気予報";
    try doc.heading(1, "全国の天気予報");
    try doc.item("発表", try jmaTime(arena, field(items[0], "srf")));
    try doc.item("出典", "https://www.jma.go.jp/bosai/forecast/");
    try doc.print("\n| 地点 | {s} の天気 | 最高 ℃ | {s} の天気 | 最低 ℃ | 最高 ℃ |\n| --- | --- | --- | --- | --- | --- |\n", .{ today, tomorrow });
    var known: usize = 0;
    for (items) |city| {
        const short = field(city, "srf");
        const weather: Series = try .of(arena, short, 0);
        const points: Series = try .of(arena, short, 2);
        if (string(city, "name").len == 0 or weather.areas.len == 0) continue;
        const codes = .{
            valueAt(weather.areas[0], "weatherCodes", weather.column(first.time(0))),
            valueAt(weather.areas[0], "weatherCodes", weather.column(first.time(1))),
        };
        known += @intFromBool(codes[0].len > 0 or codes[1].len > 0);
        const temps: Temperatures = if (points.areas.len > 0) .of(points.areas[0]) else .{};
        try doc.print("| {s} | {s} | {s} | {s} | {s} | {s} |\n", .{
            string(city, "name"), orDash(telop(codes[0])), orDash(temps.today_high), orDash(telop(codes[1])), orDash(temps.low), orDash(temps.high),
        });
    }
    if (known == 0) return .empty;

    if (week.times.len == 0) return .none;
    try doc.heading(2, "週間天気予報");
    try doc.print("天気、降水確率、最低/最高気温。\n\n| 地点 |", .{});
    for (0..week.times.len) |i| try doc.print(" {s} |", .{orDash(try week.day(arena, i))});
    try doc.print("\n| --- |", .{});
    for (0..week.times.len) |_| try doc.print(" --- |", .{});
    try doc.print("\n", .{});
    for (items) |city| {
        const weather: Series = try .of(arena, field(city, "week"), 0);
        const points: Series = try .of(arena, field(city, "week"), 1);
        if (string(city, "name").len == 0 or weather.areas.len == 0) continue;
        try doc.print("| {s} |", .{string(city, "name")});
        const point = if (points.areas.len > 0) points.areas[0] else .null;
        for (0..week.times.len) |i| {
            const at = weather.column(week.time(i));
            const temps_at = points.column(week.time(i));
            const pop = valueAt(weather.areas[0], "pops", at);
            try doc.print(" {s}", .{orDash(telop(valueAt(weather.areas[0], "weatherCodes", at)))});
            if (pop.len > 0) try doc.print(" {s}%", .{pop});
            const low, const high = .{ valueAt(point, "tempsMin", temps_at), valueAt(point, "tempsMax", temps_at) };
            if (low.len + high.len > 0) try doc.print(" {s}/{s}℃", .{ orDash(low), orDash(high) });
            try doc.print(" |", .{});
        }
        try doc.print("\n", .{});
    }
    return .none;
}

/// 府県予報区 1 つの予報。`overview` は、取れなければ null。
fn writeOffice(doc: *Doc, reports: Value, overview: Value) Allocator.Error!FailKind {
    const arena = doc.arena;
    const short = reports.array.items[0];
    const weather: Series = try .of(arena, short, 0);
    const rain: Series = try .of(arena, short, 1);
    const points: Series = try .of(arena, short, 2);

    const target = string(overview, "targetArea");
    const name = if (target.len > 0) target else string(short, "publishingOffice");
    doc.title = try std.fmt.allocPrint(arena, "気象庁 {s}の天気予報", .{name});
    try doc.heading(1, try std.fmt.allocPrint(arena, "{s}の天気予報", .{name}));
    try doc.item("発表", try std.mem.concat(arena, u8, &.{ string(short, "publishingOffice"), " ", try jmaTime(arena, short) }));
    try doc.item("出典", "https://www.jma.go.jp/bosai/forecast/");
    try doc.heading(2, "天気概況");
    var about: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "headlineText", "text" }) |key| {
        const text = std.mem.trim(u8, string(overview, key), " \r\n");
        if (text.len > 0) try about.print(arena, "{s}{s}", .{ if (about.items.len > 0) "\n\n" else "", text });
    }
    try doc.lines("", if (about.items.len > 0) try spaced(arena, about.items) else "取得できませんでした。");

    var known: usize = 0;
    for (weather.areas) |area| {
        try doc.heading(2, areaName(area));
        for (0..weather.times.len) |i| {
            const words = valueAt(area, "weathers", i);
            const text = if (words.len > 0) words else telop(valueAt(area, "weatherCodes", i));
            if (text.len == 0) continue;
            known += 1;
            try doc.print("- {s}: {s}", .{ try weather.day(arena, i), try spaced(arena, text) });
            for ([_][2][]const u8{ .{ "風", "winds" }, .{ "波", "waves" } }) |part| {
                const value = valueAt(area, part[1], i);
                if (value.len > 0) try doc.print(" / {s}: {s}", .{ part[0], try spaced(arena, value) });
            }
            try doc.print("\n", .{});
        }
        const chances = rain.areaWith(string(field(area, "area") orelse .null, "code"));
        var line: std.ArrayList(u8) = .empty;
        for (0..rain.times.len) |i| {
            const pop = valueAt(chances, "pops", i);
            if (pop.len == 0 or rain.time(i).len == 0) continue;
            try line.print(arena, "{s}{s} {s}時から {s}%", .{ if (line.items.len > 0) "、" else "", try rain.day(arena, i), rain.time(i)[11..13], pop });
        }
        try doc.item("降水確率", line.items);
    }
    if (known == 0) return .empty;

    if (points.areas.len > 0) {
        try doc.heading(2, "予想気温");
        for (points.areas) |point| {
            const temps: Temperatures = .of(point);
            var line: std.ArrayList(u8) = .empty;
            if (temps.today_high.len > 0) try line.print(arena, "{s} 最高 {s}℃", .{ try weather.day(arena, 0), temps.today_high });
            if (temps.low.len + temps.high.len > 0) try line.print(arena, "{s}{s} 最低 {s}℃ 最高 {s}℃", .{
                if (line.items.len > 0) "、" else "",
                try weather.day(arena, 1),
                orDash(temps.low),
                orDash(temps.high),
            });
            try doc.item(areaName(point), line.items);
        }
    }

    if (reports.array.items.len < 2) return .none;
    const week: Series = try .of(arena, reports.array.items[1], 0);
    const week_points: Series = try .of(arena, reports.array.items[1], 1);
    for (week.areas) |area| {
        try doc.heading(2, try std.fmt.allocPrint(arena, "週間天気予報 {s}", .{areaName(area)}));
        try doc.print("| 日付 | 天気 | 降水確率 % | 信頼度 |\n| --- | --- | --- | --- |\n", .{});
        for (0..week.times.len) |i| try doc.print("| {s} | {s} | {s} | {s} |\n", .{
            orDash(try week.day(arena, i)),
            orDash(telop(valueAt(area, "weatherCodes", i))),
            orDash(valueAt(area, "pops", i)),
            orDash(valueAt(area, "reliabilities", i)),
        });
    }
    for (week_points.areas) |point| {
        try doc.heading(2, try std.fmt.allocPrint(arena, "週間の気温 {s}", .{areaName(point)}));
        try doc.print("| 日付 | 最低 ℃ | 最高 ℃ |\n| --- | --- | --- |\n", .{});
        for (0..week_points.times.len) |i| try doc.print("| {s} | {s} | {s} |\n", .{
            orDash(try week_points.day(arena, i)), orDash(valueAt(point, "tempsMin", i)), orDash(valueAt(point, "tempsMax", i)),
        });
    }
    return .none;
}

/// 気象庁の文は、語の区切りと段落の頭に全角の空白を使う。
fn spaced(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const plain = try std.mem.replaceOwned(u8, arena, text, "\u{3000}", " ");
    var out: std.ArrayList(u8) = .empty;
    var rest = std.mem.splitScalar(u8, plain, '\n');
    while (rest.next()) |line| try out.print(arena, "{s}{s}", .{ if (out.items.len > 0) "\n" else "", std.mem.trim(u8, line, " \r") });
    return out.items;
}

// ---------------------------------------------------------------------------
// NHK トップ

/// トップページは JS が 2 つの JSON から組み立てる。同じ順の HTML に戻し、ふつうのページと同じ規則で
/// Markdown にする。放送中の番組と地域の情報は、見る人の地域で変わるので含まない。
const Nhk = struct {
    before_news: []const u8 = "",
    news: []const u8 = "",
    after_news: []const u8 = "",

    /// 設定 JSON の区画と、区画自身が見出しを持たないときの見出し。
    const lead = [_]Section{
        .{ "topv2_important_info", "重要なお知らせ" },
        .{ "topv2_banner", "" },
        .{ "topv2_info", "お知らせ" },
        .{ "topv2_left_special", "" },
        .{ "topv2_right_special", "" },
    };
    const rest = [_]Section{
        .{ "topv2_chumoku", "注目" },
        .{ "topv2_playlist", "NHK ONE プレイリスト" },
        .{ "topv2_tatebnr", "番組" },
        .{ "carousel-pr", "NHK_PR" },
        .{ "topv2_yokobnr", "ご案内" },
        .{ "topv2_bottom_info", "お知らせ" },
    };
    const Section = struct { []const u8, []const u8 };

    fn addSettings(self: *Nhk, arena: Allocator, json: Value) Allocator.Error!bool {
        self.before_news = try sectionsHtml(arena, json, &lead);
        self.after_news = try sectionsHtml(arena, json, &rest);
        return self.before_news.len + self.after_news.len > 0;
    }

    fn addNews(self: *Nhk, arena: Allocator, json: Value) Allocator.Error!bool {
        var out: std.ArrayList(u8) = .empty;
        for (list(json, "result")) |article| {
            const name = string(article, "name");
            if (name.len == 0) continue;
            var text: std.ArrayList(u8) = .empty;
            for ([_][]const u8{ "dateModified", "abstract" }) |key| {
                const value = string(article, key);
                if (value.len > 0) try text.print(arena, "<p>{s}</p>", .{try plainHtml(arena, value)});
            }
            try itemHtml(arena, &out, try plainHtml(arena, name), string(article, "canonical"), text.items);
        }
        self.news = out.items;
        return out.items.len > 0;
    }

    /// 記事の一覧は、設定 JSON と違って HTML ではない。
    fn plainHtml(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
        const escaped = try std.mem.replaceOwned(u8, arena, text, "&", "&amp;");
        return std.mem.replaceOwned(u8, arena, escaped, "<", "&lt;");
    }

    fn sectionsHtml(arena: Allocator, json: Value, sections: []const Section) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (sections) |section| {
            const contents = list(field(json, section[0]) orelse .null, "contents");
            if (contents.len == 0) continue;
            const own = string(contents[0], "heading");
            const heading = if (own.len > 0) own else section[1];
            if (heading.len > 0) try out.print(arena, "<h2>{s}</h2>", .{heading});
            for (contents) |content| {
                const items = list(content, "list");
                for (if (items.len > 0) items else &.{content}) |item| {
                    var name: []const u8 = "";
                    for ([_][]const u8{ "title", "playlist_name", "noltopText", "alt" }) |key| if (name.len == 0) {
                        name = string(item, key);
                    };
                    try itemHtml(arena, &out, name, string(item, "url"), string(item, "text"));
                }
            }
        }
        return out.items;
    }

    /// `text` は HTML の断片。名前と本文の両方があれば見出しと段落に、名前だけなら箇条書きに、本文だけなら
    /// 段落にする。
    fn itemHtml(arena: Allocator, out: *std.ArrayList(u8), name: []const u8, url: []const u8, text: []const u8) Allocator.Error!void {
        const label = if (name.len > 0) name else text;
        if (label.len == 0) return;
        const open: []const u8, const close: []const u8 = if (name.len == 0)
            .{ "<p>", "</p>" }
        else if (text.len > 0) .{ "<h3>", "</h3>" } else .{ "<li>", "</li></ul>" };
        // 続く箇条書きは 1 つのリストにまとめる。
        if (open[1] == 'l') {
            if (std.mem.endsWith(u8, out.items, "</ul>")) out.items.len -= "</ul>".len else try out.appendSlice(arena, "<ul>");
        }
        if (url.len > 0 and std.mem.findAny(u8, url, "\"<>") == null) {
            try out.print(arena, "{s}<a href=\"{s}\">{s}</a>{s}", .{ open, url, label, close });
        } else try out.print(arena, "{s}{s}{s}", .{ open, label, close });
        if (name.len > 0 and text.len > 0) try out.print(arena, "<div>{s}</div>", .{text});
    }

    /// どちらか一方でも取れていれば結果になる。取れなかった方は本文に書く。
    fn finish(self: *const Nhk, gpa: Allocator, arena: Allocator) Error!?ExtractResult {
        const has_page = self.before_news.len + self.after_news.len > 0;
        if (!has_page and self.news.len == 0) return null;
        const html = try std.mem.concat(arena, u8, &.{
            "<title>NHK | 日本放送協会</title><main><h1>NHK | 日本放送協会</h1><p>放送中の番組と地域の情報は含みません。</p>",
            if (has_page) self.before_news else "<p>特集とお知らせは取得できませんでした。</p>",
            "<h2>NHK ONE ニュース</h2>",
            if (self.news.len > 0) self.news else "<p>ニュースの一覧は取得できませんでした。</p>",
            self.after_news,
            "</main>",
        });
        return try extract.extract(gpa, html, .{ .url = "https://www.nhk.or.jp/", .content_type = "text/html; charset=utf-8" });
    }
};

// ---------------------------------------------------------------------------
// e-Gov 法令検索。本文は、法令標準 XML を `tag`、`attr`、`children` の JSON にしたもの。

fn writeLaw(doc: *Doc, json: Value, is_revision: bool) Allocator.Error!FailKind {
    const text = field(json, "law_full_text") orelse return .empty;
    const revision = field(json, "revision_info") orelse return .empty;
    doc.title = string(revision, "law_title");
    if (doc.title.len == 0) return .empty;
    try doc.heading(1, doc.title);
    try doc.item("法令番号", string(field(json, "law_info") orelse .null, "law_num"));
    try doc.item("改正", string(revision, "amendment_law_num"));
    try doc.item("施行日", string(revision, "amendment_enforcement_date"));
    const status = string(revision, "current_revision_status");
    if (is_revision or !std.mem.eql(u8, status, "CurrentEnforced")) try doc.item("版", if (std.mem.eql(u8, status, "CurrentEnforced")) "現行" else if (std.mem.eql(u8, status, "UnEnforced")) "未施行" else "現行ではない版");
    const repealed = string(revision, "repeal_date");
    try doc.item("廃止", repealed);
    const before = doc.out.items.len;
    try writeLawNode(doc, text, 2, 0);
    return if (doc.out.items.len == before) .empty else .none;
}

const LawTag = enum {
    Part,
    Chapter,
    Section,
    Subsection,
    Division,
    SupplProvision,
    Article,
    Paragraph,
    Item,
    Subitem1,
    Subitem2,
    Subitem3,
    Subitem4,
    Subitem5,
    Subitem6,
    Subitem7,
    Subitem8,
    Subitem9,
    Subitem10,
    Table,
    /// 見出しと同じものなので載せない。
    TOC,
    LawNum,
    LawTitle,
    /// 親が書く。
    PartTitle,
    ChapterTitle,
    SectionTitle,
    SubsectionTitle,
    DivisionTitle,
    SupplProvisionLabel,
    ArticleCaption,
    ArticleTitle,
    ParagraphNum,
    ItemTitle,

    fn of(node: Value) ?LawTag {
        return std.meta.stringToEnum(LawTag, string(node, "tag"));
    }
};

fn lawChild(node: Value, tag: []const u8) Value {
    for (list(node, "children")) |child| if (std.mem.eql(u8, string(child, "tag"), tag)) return child;
    return .null;
}

/// `level` は次の見出しの深さ、`depth` は号の入れ子の深さ。
fn writeLawNode(doc: *Doc, node: Value, level: usize, depth: usize) Allocator.Error!void {
    const arena = doc.arena;
    const tag = LawTag.of(node) orelse {
        const name = string(node, "tag");
        // 中に条や項や表を持つ入れ物と、文だけのものがある。
        const is_container = for (list(node, "children")) |child| {
            if (child != .object) break false;
        } else !std.mem.endsWith(u8, name, "Sentence") and !std.mem.eql(u8, name, "Column");
        if (is_container) {
            for (list(node, "children")) |child| try writeLawNode(doc, child, level, depth);
            return;
        }
        const text = try lawText(arena, node);
        if (text.len == 0) return;
        // 別表、別記、様式の題。
        if (std.mem.startsWith(u8, name, "Appdx") or std.mem.startsWith(u8, name, "SupplProvisionAppdx")) return lawHeading(doc, 2, text);
        return doc.paragraph(text);
    };
    switch (tag) {
        .TOC, .LawNum, .LawTitle, .PartTitle, .ChapterTitle, .SectionTitle, .SubsectionTitle, .DivisionTitle, .SupplProvisionLabel, .ArticleCaption, .ArticleTitle, .ParagraphNum, .ItemTitle => return,
        .Part, .Chapter, .Section, .Subsection, .Division => {
            const title = try lawText(arena, lawChild(node, try std.fmt.allocPrint(arena, "{t}Title", .{tag})));
            try lawHeading(doc, level, title);
            for (list(node, "children")) |child| try writeLawNode(doc, child, @min(level + 1, 6), 0);
        },
        .SupplProvision => {
            const amended = string(field(node, "attr") orelse .null, "AmendLawNum");
            try lawHeading(doc, 2, if (amended.len > 0) try std.fmt.allocPrint(arena, "附則({s})", .{amended}) else "附則");
            for (list(node, "children")) |child| try writeLawNode(doc, child, 3, 0);
        },
        .Article => {
            try lawHeading(doc, level, try std.fmt.allocPrint(arena, "{s}{s}", .{ try lawText(arena, lawChild(node, "ArticleTitle")), try lawText(arena, lawChild(node, "ArticleCaption")) }));
            for (list(node, "children")) |child| try writeLawNode(doc, child, @min(level + 1, 6), 0);
        },
        .Paragraph => {
            if (lawChild(node, "ParagraphCaption") != .null) try doc.paragraph(try lawText(arena, lawChild(node, "ParagraphCaption")));
            const number_text = try lawText(arena, lawChild(node, "ParagraphNum"));
            const text = try lawText(arena, lawChild(node, "ParagraphSentence"));
            try doc.paragraph(try std.fmt.allocPrint(arena, "{s}{s}{s}", .{ number_text, if (number_text.len > 0 and text.len > 0) "　" else "", text }));
            for (list(node, "children")) |child| {
                const name = string(child, "tag");
                if (std.mem.eql(u8, name, "ParagraphCaption") or std.mem.eql(u8, name, "ParagraphSentence")) continue;
                try writeLawNode(doc, child, level, 0);
            }
        },
        .Item, .Subitem1, .Subitem2, .Subitem3, .Subitem4, .Subitem5, .Subitem6, .Subitem7, .Subitem8, .Subitem9, .Subitem10 => {
            const title_tag = try std.fmt.allocPrint(arena, "{t}Title", .{tag});
            const sentence_tag = try std.fmt.allocPrint(arena, "{t}Sentence", .{tag});
            const mark = try lawText(arena, lawChild(node, title_tag));
            const text = try lawText(arena, lawChild(node, sentence_tag));
            if (std.mem.endsWith(u8, doc.out.items, "\n") and depth == 0 and !lawInList(doc.out.items)) try doc.print("\n", .{});
            try doc.out.appendNTimes(arena, ' ', depth * 2);
            try doc.print("- {s}{s}{s}\n", .{ mark, if (mark.len > 0 and text.len > 0) "　" else "", text });
            for (list(node, "children")) |child| {
                const name = string(child, "tag");
                if (std.mem.eql(u8, name, title_tag) or std.mem.eql(u8, name, sentence_tag)) continue;
                try writeLawNode(doc, child, level, depth + 1);
            }
        },
        .Table => try writeLawTable(doc, node),
    }
}

/// 直前の行が箇条書きか。
fn lawInList(text: []const u8) bool {
    const body = std.mem.trimEnd(u8, text, "\n");
    if (text.len != body.len + 1) return false;
    const line = body[if (std.mem.findScalarLast(u8, body, '\n')) |i| i + 1 else 0..];
    return std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "- ");
}

fn lawHeading(doc: *Doc, level: usize, text: []const u8) Allocator.Error!void {
    if (text.len == 0) return;
    try doc.print("\n{s} {s}\n", .{ "######"[0..level], text });
    doc.headings += 1;
}

fn writeLawTable(doc: *Doc, table: Value) Allocator.Error!void {
    const arena = doc.arena;
    var is_first = true;
    for (list(table, "children")) |row| {
        const cells = list(row, "children");
        if (cells.len == 0) continue;
        try doc.print("{s}|", .{if (is_first) "\n" else ""});
        var width: usize = 0;
        for (cells) |cell| {
            try doc.print(" {s} |", .{try std.mem.replaceOwned(u8, arena, try lawText(arena, cell), "|", "\\|")});
            width += 1;
            const span = @min(int(field(cell, "attr") orelse .null, "colspan") orelse 1, 100);
            var extra: i64 = 1;
            while (extra < span) : (extra += 1) {
                try doc.print("  |", .{});
                width += 1;
            }
        }
        try doc.print("\n", .{});
        if (is_first) {
            try doc.print("|", .{});
            for (0..width) |_| try doc.print(" --- |", .{});
            try doc.print("\n", .{});
        }
        is_first = false;
    }
}

/// 中の文をつないだ 1 行。欄と号の間だけを空ける。ルビの読みは除く。
fn lawText(arena: Allocator, node: Value) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try addLawText(arena, &out, node);
    return std.mem.trim(u8, out.items, " \n");
}

fn addLawText(arena: Allocator, out: *std.ArrayList(u8), node: Value) Allocator.Error!void {
    if (node == .string) {
        for (node.string) |c| try out.append(arena, if (c == '\n' or c == '\r') ' ' else c);
        return;
    }
    const tag = string(node, "tag");
    if (std.mem.eql(u8, tag, "Rt")) return;
    if (std.mem.eql(u8, tag, "Fig")) return out.appendSlice(arena, "(図)");
    // 文字と、文と、文の中の飾りは続けて書く。
    const is_inline = for ([_][]const u8{ "Sentence", "Ruby", "Sup", "Sub", "Line", "QuoteStruct", "ArithFormula" }) |name| {
        if (std.mem.eql(u8, tag, name)) break true;
    } else false;
    if (!is_inline and out.items.len > 0 and out.items[out.items.len - 1] != ' ') try out.append(arena, ' ');
    for (list(node, "children")) |child| try addLawText(arena, out, child);
}

// ---------------------------------------------------------------------------
// npm

fn writePackage(doc: *Doc, manifest: Value, readme: []const u8) Allocator.Error!void {
    const arena = doc.arena;
    const name = string(manifest, "name");
    doc.title = name;
    try doc.heading(1, name);
    try doc.item("説明", try oneLine(arena, string(manifest, "description"), 1000));
    try doc.item("版", string(manifest, "version"));
    try doc.item("非推奨", try oneLine(arena, string(manifest, "deprecated"), 1000));
    try doc.item("ライセンス", string(manifest, "license"));
    try doc.item("ホームページ", string(manifest, "homepage"));
    const repository = field(manifest, "repository") orelse .null;
    const source = if (repository == .string) repository.string else string(repository, "url");
    try doc.item("リポジトリ", std.mem.cutPrefix(u8, source, "git+") orelse source);
    for ([_][2][]const u8{ .{ "動作環境", "engines" }, .{ "依存", "dependencies" }, .{ "利用側に要る依存", "peerDependencies" } }) |entry| {
        const table = field(manifest, entry[1]) orelse continue;
        if (table != .object) continue;
        var out: std.ArrayList(u8) = .empty;
        var it = table.object.iterator();
        while (it.next()) |pair| if (pair.value_ptr.* == .string)
            try out.print(arena, "{s}{s} {s}", .{ if (out.items.len > 0) ", " else "", pair.key_ptr.*, pair.value_ptr.string });
        try doc.item(entry[0], out.items);
    }
    try doc.paragraph(if (readme.len > 0) readme else "(README は載っていないか、取得できませんでした)");
}

// テスト。応答は実物から要る項目だけを残したもの。

const testing = std.testing;

fn expectRoute(url: []const u8, kind: SourceKind, urls: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("{s}\n", .{url});
    const found = try route(arena.allocator(), url);
    try testing.expectEqual(kind, found.kind);
    try testing.expectEqual(urls.len, found.endpoints.len);
    for (urls, found.endpoints) |expected, endpoint| try testing.expectEqualStrings(expected, endpoint.url);
}

test "URL から取得元と候補を決める" {
    const x = [_][]const u8{ "https://api.fxtwitter.com/jack/status/20", "https://api.vxtwitter.com/jack/status/20" };
    for ([_][]const u8{ "https://x.com/jack/status/20", "http://mobile.twitter.com/jack/status/20?s=21", "https://X.com/jack/status/20/photo/1", "https://api.vxtwitter.com/jack/status/20#a" }) |url|
        try expectRoute(url, .x_status, &x);
    const no_user = [_][]const u8{ "https://api.fxtwitter.com/i/status/20", "https://api.vxtwitter.com/i/status/20" };
    for ([_][]const u8{ "https://x.com/i/web/status/20", "https://api.fxtwitter.com/2/status/20", "https://x.com/i/status/20" }) |url|
        try expectRoute(url, .x_status, &no_user);

    const player = "https://www.youtube.com/youtubei/v1/player?prettyPrint=false";
    const video = [_][]const u8{ "https://www.youtube.com/watch?v=dQw4w9WgXcQ", player, player };
    for ([_][]const u8{ "https://www.youtube.com/watch?list=PL1&v=dQw4w9WgXcQ&t=3", "https://youtu.be/dQw4w9WgXcQ?si=x", "https://m.youtube.com/shorts/dQw4w9WgXcQ" }) |url|
        try expectRoute(url, .youtube_watch, &video);

    try expectRoute("https://bsky.app/profile/bsky.app/post/3n3fbpqxoj227", .bluesky_post, &.{
        "https://public.api.bsky.app/xrpc/app.bsky.feed.getPostThread?uri=at://bsky.app/app.bsky.feed.post/3n3fbpqxoj227&depth=4&parentHeight=5",
        "https://public.api.bsky.app/xrpc/com.atproto.identity.resolveHandle?handle=bsky.app",
    });
    for ([_]struct { []const u8, SourceKind, []const u8 }{
        .{ "https://www.reddit.com/r/zig/comments/1abc2d/some_title/", .reddit_post, "comments/1abc2d/.json?limit=200" },
        .{ "https://redd.it/1abc2d", .reddit_post, "comments/1abc2d/.json?limit=200" },
        .{ "https://www.reddit.com/user/bob/comments/1abc2d/title/", .reddit_post, "comments/1abc2d/.json?limit=200" },
        // コメントの番号は 13 文字ある。取り落とすと、スレッド全体が返る。
        .{ "https://www.reddit.com/r/zig/comments/1abc2d/some_title/19tes141e4s4j/?sort=top&utm_source=x", .reddit_post, "comments/1abc2d/_/19tes141e4s4j/.json?limit=200&sort=top" },
        .{ "https://www.reddit.com/r/zig/", .reddit_listing, "r/zig/.json?limit=100" },
        .{ "https://new.reddit.com/r/zig+rust/top/?t=week&after=t3_1abc2d&x=1", .reddit_listing, "r/zig+rust/top/.json?limit=100&t=week&after=t3_1abc2d" },
        .{ "https://www.reddit.com/user/spez/", .reddit_user, "user/spez/about/.json" },
        .{ "https://www.reddit.com/u/spez/comments/", .reddit_user, "user/spez/about/.json" },
        .{ "https://www.reddit.com/r/zig/wiki/", .reddit_wiki, "r/zig/wiki/index.json" },
        .{ "https://www.reddit.com/r/zig/wiki/faq/setup", .reddit_wiki, "r/zig/wiki/faq/setup.json" },
    }) |case| {
        const same = try std.mem.concat(testing.allocator, u8, &.{ "https://old.reddit.com/", case[2] });
        defer testing.allocator.free(same);
        try expectRoute(case[0], case[1], &.{ same, same, same });
    }
    for ([_][]const u8{ "https://x.com/jack", "https://twitter.com/jack/with_replies?lang=ja" }) |url|
        try expectRoute(url, .x_profile, &.{ "https://api.fxtwitter.com/2/profile/jack/statuses?with_replies=1", "https://api.fxtwitter.com/jack" });
    try expectRoute("https://x.com/jack/article/20", .x_status, &x);
    for ([_][2][]const u8{
        .{ "https://stackoverflow.com/questions/11227809/why-is-it?noredirect=1#comment1", "stackoverflow" },
        .{ "https://www.superuser.com/q/11227809", "superuser" },
        .{ "https://music.stackexchange.com/questions/11227809/a/22", "music" },
        .{ "https://ja.stackoverflow.com/questions/11227809", "ja.stackoverflow" },
        .{ "https://mathoverflow.net/questions/11227809", "mathoverflow.net" },
    }) |case| {
        const url = try std.fmt.allocPrint(testing.allocator, "https://api.stackexchange.com/2.3/questions/11227809?site={s}&filter=withbody", .{case[1]});
        defer testing.allocator.free(url);
        try expectRoute(case[0], .stackexchange_question, &.{url});
    }
    for ([_][]const u8{ "https://www.jma.go.jp/bosai/amedas/", "https://www.jma.go.jp/bosai/amedas/index.html#area_type=japan&area_code=010000" }) |url|
        try expectRoute(url, .jma_amedas, &.{"https://www.jma.go.jp/bosai/amedas/data/latest_time.txt"});
    try expectRoute("https://bsky.app/profile/bsky.app/", .bluesky_profile, &.{"https://public.api.bsky.app/xrpc/app.bsky.actor.getProfile?actor=bsky.app"});
    for ([_][]const u8{ "https://www.jma.go.jp/bosai/forecast/", "https://www.jma.go.jp/bosai/forecast/index.html#area_type=japan&area_code=010000&lang=ja" }) |url|
        try expectRoute(url, .jma_forecast, &.{"https://www.jma.go.jp/bosai/forecast/data/forecast/010000.json"});
    try expectRoute("https://www.jma.go.jp/bosai/forecast/#area_type=offices&area_code=130000", .jma_forecast, &.{
        "https://www.jma.go.jp/bosai/forecast/data/forecast/130000.json",
        "https://www.jma.go.jp/bosai/forecast/data/overview_forecast/130000.json",
    });
    try expectRoute("https://www.nhk.or.jp/", .nhk_top, &.{
        "https://www.nhk.or.jp/assets/settings/noltopv2.json",
        "https://api.nhk.jp/r8/l/newsarticle/pl/news-nwa-main-nationwide.json?size=7",
    });
}

test "法令とパッケージの URL" {
    const law = "https://laws.e-gov.go.jp/api/2/law_data/415AC0000000057";
    for ([_][]const u8{ "https://laws.e-gov.go.jp/law/415AC0000000057#Mp-At_1", "https://elaws.e-gov.go.jp/document?lawid=415AC0000000057" }) |url|
        try expectRoute(url, .egov_law, &.{law});
    for ([_][]const u8{ "https://laws.e-gov.go.jp/law/415AC0000000057/20260401_505AC0000000047", "https://laws.e-gov.go.jp/document?lawid=415AC0000000057_20260401_505AC0000000047" }) |url|
        try expectRoute(url, .egov_law, &.{law ++ "_20260401_505AC0000000047"});
    for ([_][2][]const u8{
        .{ "https://www.npmjs.com/package/express", "express/latest" },
        .{ "https://www.npmjs.com/package/@types/node?activeTab=readme", "@types/node/latest" },
        .{ "https://npmjs.com/package/@types/node/v/20.1.0", "@types/node/20.1.0" },
    }) |case| {
        const url = try std.mem.concat(testing.allocator, u8, &.{ "https://registry.npmjs.org/", case[1] });
        defer testing.allocator.free(url);
        try expectRoute(case[0], .npm_package, &.{url});
    }
}

test "法令は、章・条・項・号・表・附則の形を残して読む" {
    const url = "https://laws.e-gov.go.jp/law/415AC0000000057";
    try expectPlay(url, &.{.{
        200,
        \\{"law_info":{"law_num":"平成十五年法律第五十七号"},"revision_info":{"law_title":"見本法","amendment_law_num":"令和五年法律第四十七号","amendment_enforcement_date":"2026-04-01","repeal_date":null,"current_revision_status":"CurrentEnforced"},"law_full_text":{"tag":"Law","attr":{},"children":[
        \\{"tag":"LawNum","attr":{},"children":["平成十五年法律第五十七号"]},{"tag":"LawBody","attr":{},"children":[{"tag":"LawTitle","attr":{},"children":["見本法"]},
        \\{"tag":"TOC","attr":{},"children":[{"tag":"TOCLabel","attr":{},"children":["目次"]}]},
        \\{"tag":"MainProvision","attr":{},"children":[{"tag":"Chapter","attr":{"Num":"1"},"children":[{"tag":"ChapterTitle","attr":{},"children":["第一章　総則"]},
        \\{"tag":"Article","attr":{"Num":"1"},"children":[{"tag":"ArticleCaption","attr":{},"children":["（定義）"]},{"tag":"ArticleTitle","attr":{},"children":["第一条"]},
        \\{"tag":"Paragraph","attr":{"Num":"1"},"children":[{"tag":"ParagraphNum","attr":{},"children":[]},{"tag":"ParagraphSentence","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["次の失",{"tag":"Ruby","attr":{},"children":["踪",{"tag":"Rt","attr":{},"children":["そう"]}]},"をいう。"]},{"tag":"Sentence","attr":{},"children":["ただし、除く。"]}]},
        \\{"tag":"Item","attr":{},"children":[{"tag":"ItemTitle","attr":{},"children":["一"]},{"tag":"ItemSentence","attr":{},"children":[{"tag":"Column","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["土地"]}]},{"tag":"Column","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["五年"]}]}]},
        \\{"tag":"Subitem1","attr":{},"children":[{"tag":"Subitem1Title","attr":{},"children":["イ"]},{"tag":"Subitem1Sentence","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["山林"]}]}]}]},
        \\{"tag":"Item","attr":{},"children":[{"tag":"ItemTitle","attr":{},"children":["二"]},{"tag":"ItemSentence","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["建物"]}]}]}]},
        \\{"tag":"Paragraph","attr":{"Num":"2"},"children":[{"tag":"ParagraphNum","attr":{},"children":["２"]},{"tag":"ParagraphSentence","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["前項の表"]}]},
        \\{"tag":"TableStruct","attr":{},"children":[{"tag":"Table","attr":{},"children":[{"tag":"TableRow","attr":{},"children":[{"tag":"TableColumn","attr":{"colspan":"2"},"children":[{"tag":"Sentence","attr":{},"children":["甲"]}]}]},{"tag":"TableRow","attr":{},"children":[{"tag":"TableColumn","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["乙"]}]},{"tag":"TableColumn","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["丙"]}]}]}]}]}]}]}]}]},
        \\{"tag":"SupplProvision","attr":{"AmendLawNum":"令和五年法律第一号"},"children":[{"tag":"SupplProvisionLabel","attr":{},"children":["附　則"]},{"tag":"Paragraph","attr":{},"children":[{"tag":"ParagraphNum","attr":{},"children":[]},{"tag":"ParagraphSentence","attr":{},"children":[{"tag":"Sentence","attr":{},"children":["公布の日から施行する。"]}]}]}]},
        \\{"tag":"AppdxTable","attr":{},"children":[{"tag":"AppdxTableTitle","attr":{},"children":["別表第一"]}]}]}]}}
    }}, "見本法",
        \\# 見本法
        \\
        \\- 法令番号: 平成十五年法律第五十七号
        \\- 改正: 令和五年法律第四十七号
        \\- 施行日: 2026-04-01
        \\
        \\## 第一章　総則
        \\
        \\### 第一条（定義）
        \\
        \\次の失踪をいう。ただし、除く。
        \\
        \\- 一　土地 五年
        \\  - イ　山林
        \\- 二　建物
        \\
        \\２　前項の表
        \\
        \\| 甲 |  |
        \\| --- | --- |
        \\| 乙 | 丙 |
        \\
        \\## 附則(令和五年法律第一号)
        \\
        \\公布の日から施行する。
        \\
        \\## 別表第一
        \\
    );
    // 本文のない応答と、無い法令を、成功にしない。
    try expectFailure(url, &.{.{ 200, "{\"law_info\":{},\"revision_info\":{\"law_title\":\"見本法\"},\"law_full_text\":{\"tag\":\"Law\",\"children\":[]}}" }}, .empty);
    try expectFailure(url, &.{.{ 404, "{\"code\":\"404004\",\"message\":\"存在しません。\"}" }}, .http_error);
}

test "npm のパッケージは、版の情報と README を合わせて読む" {
    const url = "https://www.npmjs.com/package/express";
    const manifest =
        \\{"name":"express","version":"5.3.0","description":"Fast web framework","license":"MIT","deprecated":"使わないでください","repository":{"type":"git","url":"git+https://github.com/expressjs/express.git"},"engines":{"node":">= 18"},"dependencies":{"qs":"^6.16.0","etag":"^1.8.1"}}
    ;
    const facts =
        \\# express
        \\
        \\- 説明: Fast web framework
        \\- 版: 5.3.0
        \\- 非推奨: 使わないでください
        \\- ライセンス: MIT
        \\- リポジトリ: https://github.com/expressjs/express.git
        \\- 動作環境: node >= 18
        \\- 依存: qs ^6.16.0, etag ^1.8.1
        \\
        \\
    ;
    try expectPlay(url, &.{ .{ 200, manifest }, .{ 200, "## Install\n\nnpm install express\n" } }, "express", facts ++ "## Install\n\nnpm install express\n");
    try expectPlay(url, &.{ .{ 200, manifest }, .{ 404, "" }, .{ 200, "{\"readme\":\"登録簿の README\"}" } }, "express", facts ++ "登録簿の README\n");
    for ([_]?Reply{ .{ 200, "{\"readme\":\"ERROR: No README data found!\"}" }, null }) |last|
        try expectPlay(url, &.{ .{ 200, manifest }, null, last }, "express", facts ++ "(README は載っていないか、取得できませんでした)\n");
    try expectPlay(url ++ "/v/5.3.0", &.{ .{ 200, manifest }, .{ 404, "" } }, "express", facts ++ "(README は載っていないか、取得できませんでした)\n");
    try expectFailure(url, &.{.{ 404, "{\"error\":\"Not found\"}" }}, .http_error);
}

test "ポートや認証情報が付いた URL も同じ取得元と読む" {
    for ([_]struct { []const u8, SourceKind }{
        .{ "https://www.youtube.com:443/watch?v=dQw4w9WgXcQ", .youtube_watch },
        .{ "https://user:pw@x.com/jack/status/20", .x_status },
        .{ "https://x.com:8080/jack/status/20", .x_status },
        .{ "https://x.com@example.com/jack/status/20", .none },
        .{ "https:///jack/status/20", .none },
    }) |case| {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        try testing.expectEqual(case[1], (try route(arena_state.allocator(), case[0])).kind);
    }
}

test "Reddit の候補だけが、ロボットの User-Agent を順に送る" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const agents = [_][]const u8{ "User-Agent: Twitterbot/1.0", "User-Agent: facebookexternalhit/1.1", "User-Agent: Mozilla/5.0 (compatible; Discordbot/2.0; +https://discordapp.com)" };
    for (agents, (try route(arena, "https://www.reddit.com/r/zig/")).endpoints) |agent, endpoint| {
        try testing.expectEqual(1, endpoint.headers.len);
        try testing.expectEqualStrings(agent, endpoint.headers[0]);
        try testing.expect(@import("headers.zig").validateHeaderLine(endpoint.headers[0]));
    }
    for ((try route(arena, x_url)).endpoints) |endpoint| try testing.expectEqual(0, endpoint.headers.len);
}

test "ログインなしで読めない URL を、種類を付けて断る" {
    for ([_]struct { []const u8, Refusal, FailKind }{
        .{ "https://x.com/search?q=zig&f=live", .x_search, .unsupported_type },
        .{ "https://twitter.com/hashtag/zig", .x_search, .unsupported_type },
        .{ "https://x.com/i/lists/123", .x_list, .unsupported_type },
        .{ "https://x.com/i/article/2136253222922981376", .x_article, .blocked },
        .{ "https://www.reddit.com/search/?q=zig", .reddit_search, .unsupported_type },
        .{ "https://old.reddit.com/r/zig/search.json?q=a", .reddit_search, .unsupported_type },
    }) |case| {
        try testing.expectEqual(case[1], refusal(case[0]).?);
        try testing.expectEqual(case[2], refusal(case[0]).?.failKind());
        try expectRoute(case[0], .none, &.{});
    }
    for ([_][]const u8{ x_url, reddit_url, "https://x.com/jack", "https://x.com/jack/article/20", "https://www.reddit.com/r/search/", "https://example.com/search", "" }) |url|
        try testing.expectEqual(null, refusal(url));
}

test "手順のない URL は通常の取得に任せる" {
    for ([_][]const u8{
        "",                                                                         "x.com/jack/status/20",                                                     "ftp://x.com/jack/status/20",
        "https://x.com/settings",                                                   "https://x.com/jack/likes",                                                 "https://x.com/",
        "https://x.com/jack/status/",                                               "https://x.com/jack/status/20x",                                            "https://example.com/jack/status/20",
        "https://notx.com/jack/status/20",                                          "https://x.com.example.com/jack/status/20",                                 "https://www.youtube.com/@RickAstleyYT",
        "https://www.youtube.com/watch?v=short",                                    "https://www.youtube.com/watch?v=dQw4w9WgX%22",                             "https://bsky.app/profile/bsky.app/followers",
        "https://bsky.app/profile/a&b/post/3n3f",                                   "https://bsky.app/profile/a/post/3n3f?x",                                   "https://www.reddit.com/",
        "https://www.reddit.com/r/rust/hot.json",                                   "https://www.reddit.com/r/zig/wiki/../../search",                           "https://www.reddit.com/user/a/saved/",
        "https://stackoverflow.com/questions/tagged/zig",                           "https://stackexchange.com/questions/1x",                                   "https://notstackoverflow.com/questions/1",
        "https://www.reddit.com/r/zig/comments/",                                   "https://www.nhk.or.jp/kouhaku/",                                           "https://www.jma.go.jp/bosai/amedas/#amdno=44132",
        "https://www.jma.go.jp/bosai/amedas/#area_type=offices&area_code=1",        "https://www.jma.go.jp/bosai/forecast/#lang=en",                            "https://www.jma.go.jp/bosai/forecast/#area_type=class20s&area_code=1310100",
        "https://www.jma.go.jp/bosai/forecast/#area_type=offices&area_code=014030", "https://www.jma.go.jp/bosai/forecast/#area_type=offices&area_code=13000/", "https://bsky.app/profile/",
        "https://bsky.app/profile/a&b",                                             "https://laws.e-gov.go.jp/",                                                "https://laws.e-gov.go.jp/law/415AC0000000057/a/b",
        "https://laws.e-gov.go.jp/law/..%2f..%2fapi00",                             "https://www.npmjs.com/search?q=express",                                   "https://www.npmjs.com/package/express?activeTab=versions",
        "https://www.npmjs.com/package/@types",                                     "https://www.npmjs.com/package/express/v",                                  "https://www.npmjs.com/package/a%2fb",
        "https://www.npmjs.com/package/..",
    }) |url| {
        if (std.mem.endsWith(u8, url, "?x")) continue;
        try expectRoute(url, .none, &.{});
    }
}

const Reply = struct { u16, []const u8 };

/// 応答を順に渡し、結果が出るまで進める。null は応答が届かなかったことを表す。
fn play(gpa: Allocator, url: []const u8, replies: []const ?Reply) !ExtractResult {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var job = (try Job.init(arena.allocator(), url)).?;
    return playJob(gpa, &job, replies);
}

fn playJob(gpa: Allocator, job: *Job, replies: []const ?Reply) !ExtractResult {
    for (replies, 1..) |reply, n| {
        const endpoint = job.request().?;
        // 呼び出し側は、渡した応答をすぐに放す。
        const body = try testing.allocator.dupe(u8, if (reply) |r| r[1] else "");
        defer testing.allocator.free(body);
        const response: ?types.HttpResponse = if (reply) |r| .{
            .status = r[0],
            .final_url = endpoint.url,
            .content_type = "",
            .headers_raw = "",
            .body = body,
            .elapsed_ms = 0,
        } else null;
        if (try job.feed(gpa, response)) |result| {
            errdefer extract.deinit(gpa, result);
            try testing.expectEqual(replies.len, n);
            return result;
        }
    }
    return error.UnfinishedJob;
}

fn expectPlay(url: []const u8, replies: []const ?Reply, title: []const u8, markdown: []const u8) !void {
    const result = try play(testing.allocator, url, replies);
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(.none, result.defect);
    try testing.expectEqualStrings(markdown, result.markdown);
    try testing.expectEqualStrings(title, result.title);
}

fn expectFailure(url: []const u8, replies: []const ?Reply, defect: FailKind) !void {
    const result = try play(testing.allocator, url, replies);
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(defect, result.defect);
    try testing.expectEqualStrings("", result.markdown);
}

const x_url = "https://x.com/jack/status/20";
const cloudflare = "<!DOCTYPE html><html><title>Just a moment...</title>";
const fx_tweet =
    \\{"code":200,"message":"OK","tweet":{"url":"https://x.com/jack/status/20","id":"20","text":"just setting up my twttr",
    \\"author":{"screen_name":"jack","name":"jack"},"replies":0,"retweets":125172,"likes":327013,"bookmarks":25470,"quotes":8138,
    \\"created_timestamp":1142974214,"views":null,"replying_to":null,"replying_to_status":null}}
;

test "X: fxtwitter の応答を読む" {
    try expectPlay(x_url, &.{.{ 200, fx_tweet }}, "jack (@jack): just setting up my twttr",
        \\# jack (@jack) の X ポスト
        \\
        \\- 日時: 2006-03-21T20:50:14Z
        \\- 反応: いいね 327,013 / 返信 0 / リポスト 125,172 / 引用 8,138 / ブックマーク 25,470
        \\- URL: https://x.com/jack/status/20
        \\
        \\just setting up my twttr
        \\
    );
}

test "X: fxtwitter の新しい形の応答と、引用・添付・投票・返信先を読む" {
    try expectPlay(x_url, &.{
        .{
            200,
            \\{"code":200,"status":{"url":"https://x.com/a/status/2","text":"二行の\n本文","author":{"screen_name":"a","name":"A さん"},
            \\"likes":5,"reposts":0,"created_timestamp":1577820376,"replying_to":{"screen_name":"b","status":"1"},
            \\"media":{"all":[{"type":"photo","url":"https://pbs.twimg.com/1.jpg","altText":"空の\n写真"},{"type":"video","url":"https://video.twimg.com/1.mp4"}]},
            \\"poll":{"choices":[{"label":"はい","count":1200,"percentage":60.5}]},
            \\"quote":{"url":"https://x.com/c/status/3","text":"元の投稿\n2 行目","author":{"screen_name":"c","name":"C"},"created_timestamp":1577820000}}}
        },
        .{ 200, "{\"replies\":[]}" },
    }, "A さん (@a): 二行の 本文",
        \\# A さん (@a) の X ポスト
        \\
        \\- 日時: 2019-12-31T19:26:16Z
        \\- 反応: いいね 5 / リポスト 0
        \\- 返信先: @b https://x.com/b/status/1
        \\- URL: https://x.com/a/status/2
        \\
        \\二行の
        \\本文
        \\
        \\## 投票
        \\
        \\- はい: 60.5% (1,200 票)
        \\
        \\
        \\## 添付
        \\
        \\- 画像: https://pbs.twimg.com/1.jpg — 空の 写真
        \\- 動画: https://video.twimg.com/1.mp4
        \\
        \\## 引用
        \\
        \\> C (@c) · 2019-12-31T19:20:00Z · https://x.com/c/status/3
        \\>
        \\> 元の投稿
        \\> 2 行目
        \\
    );
}

test "X: fxtwitter が駄目なら vxtwitter を使う" {
    const vx =
        \\{"date_epoch":1142974214,"likes":324461,"media_extended":[{"altText":null,"type":"image","url":"https://pbs.twimg.com/1.jpg"}],"pollData":null,
        \\"qrt":{"text":"引用元","tweetURL":"https://twitter.com/c/status/3","user_name":"C","user_screen_name":"c"},"replies":19261,"replyingTo":null,
        \\"retweets":125147,"text":"just setting up my twttr","tweetURL":"https://twitter.com/jack/status/20","user_name":"jack","user_screen_name":"jack"}
    ;
    // 形の変わった応答も、届かなかった応答も、次の候補へ進む。
    for ([_]?Reply{ null, .{ 500, "" }, .{ 200, "{\"code\":200}" }, .{ 200, cloudflare } }) |first| try expectPlay(x_url, &.{ first, .{ 200, vx } }, "jack (@jack): just setting up my twttr",
        \\# jack (@jack) の X ポスト
        \\
        \\- 日時: 2006-03-21T20:50:14Z
        \\- 反応: いいね 324,461 / 返信 19,261 / リポスト 125,147
        \\- URL: https://twitter.com/jack/status/20
        \\
        \\just setting up my twttr
        \\
        \\## 添付
        \\
        \\- 画像: https://pbs.twimg.com/1.jpg
        \\
        \\## 引用
        \\
        \\> C (@c) · https://twitter.com/c/status/3
        \\>
        \\> 引用元
        \\
    );
}

test "X: どれも取れなければ理由を付けて失敗する" {
    const missing = "{\"status\":null,\"thread\":null,\"author\":null,\"code\":404}";
    try expectFailure(x_url, &.{ .{ 404, missing }, .{ 403, cloudflare } }, .http_error);
    try expectFailure(x_url, &.{ .{ 200, missing }, .{ 200, "{}" } }, .http_error);
    try expectFailure(x_url, &.{ .{ 410, "" }, null }, .http_error);
    try expectFailure(x_url, &.{ .{ 500, "" }, .{ 502, "" } }, .network_error);
    // 片方の障害は、もう片方の拒否や不通を隠さない。
    try expectFailure(x_url, &.{ .{ 500, "" }, .{ 403, cloudflare } }, .blocked);
    try expectFailure(x_url, &.{ .{ 500, "" }, null }, .network_error);
    try expectFailure(x_url, &.{ .{ 500, "" }, .{ 503, "" } }, .blocked);
    try expectFailure(x_url, &.{ null, .{ 403, cloudflare } }, .blocked);
    try expectFailure(x_url, &.{ .{ 200, "{\"tweet\":{\"text\":\"\",\"author\":{\"screen_name\":\"jack\"}}}" }, .{ 200, "[]" } }, .empty);
    try expectFailure(x_url, &.{ null, null }, .network_error);
}

test "X: 文字参照を戻し、空の項目は書かない" {
    const markdown = "# @a の X ポスト\n\n\nQ&A: 1 < 2 &amp; &unknown;\n";
    const title = "@a: Q&A: 1 < 2 &amp; &unknown;";
    const text = "Q&amp;A: 1 &lt; 2 &amp;amp; &unknown;";
    try expectPlay(x_url, &.{.{ 200, "{\"tweet\":{\"text\":\"\",\"raw_text\":{\"text\":\"" ++ text ++ "\"},\"author\":{\"screen_name\":\"a\",\"name\":null}," ++
        "\"media\":{\"all\":[{\"type\":\"photo\",\"url\":\"\"}]},\"poll\":{\"choices\":[]},\"article\":{\"title\":\"t\"},\"quote\":{}}}" }}, title, markdown);
    try expectPlay(x_url, &.{ null, .{ 200, "{\"text\":\"" ++ text ++ "\",\"user_screen_name\":\"a\",\"media_extended\":[{}],\"pollData\":{},\"article\":{},\"qrt\":{}}" } }, title, markdown);
}

test "X: 中身のない投票・記事・添付だけの投稿を成功にしない" {
    const empty = "\"article\":{\"title\":\"\",\"preview_text\":null}";
    try expectFailure(x_url, &.{
        .{ 200, "{\"tweet\":{\"author\":{\"screen_name\":\"a\"},\"poll\":{},\"media\":{\"all\":[{\"type\":\"photo\"}]}," ++ empty ++ "}}" },
        .{ 200, "{\"user_screen_name\":\"a\",\"pollData\":{\"options\":[]},\"media_extended\":[{\"type\":\"image\"}]," ++ empty ++ "}" },
    }, .empty);
}

const bluesky_url = "https://bsky.app/profile/bsky.app/post/3n3f";
const bluesky_json =
    \\{"thread":{"$type":"app.bsky.feed.defs#threadViewPost","post":{"uri":"at://did:plc:z/app.bsky.feed.post/3n3f",
    \\"author":{"handle":"bsky.app","displayName":"Bluesky"},"record":{"createdAt":"2026-11-28T17:58:10.156Z","text":"See xkcd.com/33…",
    \\"facets":[{"features":[{"$type":"app.bsky.richtext.facet#link","uri":"https://xkcd.com/3338/"}]}]},
    \\"embed":{"$type":"app.bsky.embed.recordWithMedia#view","media":{"$type":"app.bsky.embed.images#view","images":[{"fullsize":"https://cdn.bsky.app/1","alt":"A sunset"}]},
    \\"record":{"record":{"uri":"at://did:plc:e/app.bsky.feed.post/3n3e","author":{"handle":"andrew.example","displayName":"Andrew"},"value":{"text":"Faster than shockwaves.","createdAt":"2026-11-28T17:55:23.430Z"}}}},
    \\"replyCount":3,"repostCount":519,"likeCount":8080,"quoteCount":6},
    \\"parent":{"post":{"uri":"at://did:plc:p/app.bsky.feed.post/3n3d","author":{"handle":"parent.example","displayName":""},"record":{"text":"The start"}}},
    \\"replies":[{"post":{"author":{"handle":"fia.example","displayName":"Fia"},"record":{"text":"First\nsecond line"},"likeCount":44},
    \\"replies":[{"post":{"author":{"handle":"bender.example"},"record":{"text":"Deeper"},"likeCount":0},"replies":[]}]},
    \\{"$type":"app.bsky.feed.defs#blockedPost","blocked":true}]}}
;

test "Bluesky: 投稿・引用・前後の投稿を読む" {
    const did = "{\"did\":\"did:plc:z\"}";
    // ハンドルで引けないときは、DID を調べてやり直す。
    for ([_][]const ?Reply{ &.{.{ 200, bluesky_json }}, &.{ .{ 502, "" }, .{ 200, did }, .{ 200, bluesky_json } } }) |replies| try expectPlay(bluesky_url, replies, "Bluesky (@bsky.app): See xkcd.com/33…",
        \\# Bluesky (@bsky.app) の Bluesky ポスト
        \\
        \\- 日時: 2026-11-28T17:58:10.156Z
        \\- 反応: いいね 8,080 / 返信 3 / リポスト 519 / 引用 6
        \\- 返信先: @parent.example
        \\- URL: https://bsky.app/profile/bsky.app/post/3n3f
        \\
        \\See xkcd.com/33…
        \\
        \\## 添付
        \\
        \\- リンク: https://xkcd.com/3338/
        \\- 画像: https://cdn.bsky.app/1 — A sunset
        \\
        \\## 引用
        \\
        \\> Andrew (@andrew.example) · 2026-11-28T17:55:23.430Z · https://bsky.app/profile/andrew.example/post/3n3e
        \\>
        \\> Faster than shockwaves.
        \\
        \\## これより前の投稿
        \\
        \\- **@parent.example**: The start
        \\
        \\## 返信
        \\
        \\- **Fia (@fia.example)** (+44): First
        \\  second line
        \\  - **@bender.example**: Deeper
        \\
        \\(直接の返信 3 件のうち 1 件を載せています)
        \\
    );
}

test "Bluesky: 欠けた項目を飛ばし、本文の文字参照はそのまま残す" {
    try expectPlay(bluesky_url, &.{.{
        200,
        \\{"thread":{"post":{"uri":"at://did:plc:z/app.bsky.feed.post/3n3f","author":{"did":"did:plc:z","handle":"handle.invalid","displayName":""},
        \\"record":{"text":"Write &amp; for &","facets":[{"features":[{}]},{}]},"embed":{"images":[{"alt":"no url"}],"external":{"title":"no uri"}}},
        \\"parent":{"$type":"app.bsky.feed.defs#notFoundPost"},"replies":[{"post":{"author":{"handle":"b.example"},"record":{"text":""}}}]}}
    }}, "@did:plc:z: Write &amp; for &",
        \\# @did:plc:z の Bluesky ポスト
        \\
        \\- URL: https://bsky.app/profile/did:plc:z/post/3n3f
        \\
        \\Write &amp; for &
        \\
        \\## 返信
        \\
        \\- **@b.example**: (本文なし)
        \\
    );
    const empty = "{\"thread\":{\"post\":{\"author\":{\"handle\":\"a\"},\"record\":{\"text\":\"\"},\"embed\":{\"images\":[{}]}}}}";
    try expectFailure(bluesky_url, &.{ .{ 200, empty }, null }, .empty);
}

test "Bluesky: 無い投稿は 1 回で失敗する" {
    try expectFailure(bluesky_url, &.{.{ 400, "{\"error\":\"NotFound\",\"message\":\"Post not found\"}" }}, .invalid_url);
    try expectFailure(bluesky_url, &.{.{ 200, "{\"thread\":{\"$type\":\"app.bsky.feed.defs#notFoundPost\"}}" }}, .invalid_url);
    try expectFailure(bluesky_url, &.{ .{ 400, "{\"error\":\"InvalidRequest\"}" }, .{ 400, "{\"error\":\"InvalidRequest\"}" } }, .blocked);
}

const profile_url = "https://bsky.app/profile/bsky.app";
const profile_json =
    \\{"did":"did:plc:z","handle":"bsky.app","displayName":"Bluesky","followersCount":36436053,"followsCount":72,"postsCount":980,"createdAt":"2023-04-12T04:53:57.057Z",
    \\"labels":[],"description":"official Bluesky account\n\nsupport@bsky.app"}
;
const feed_json =
    \\{"feed":[{"post":{"uri":"at://did:plc:z/app.bsky.feed.post/3n4x","author":{"did":"did:plc:z","handle":"bsky.app","displayName":"Bluesky"},"record":{"text":"No cheating.","createdAt":"2026-12-18T18:27:28.952Z"},"likeCount":1877}},
    \\{"post":{"uri":"at://did:plc:t/app.bsky.feed.post/3n5y","author":{"did":"did:plc:t","handle":"t.example"},"record":{"text":"the bucket","createdAt":"2026-12-24T17:33:41Z"}},"reason":{"$type":"app.bsky.feed.defs#reasonRepost"}},{}]}
;

test "Bluesky: プロフィールと最近の投稿を読む" {
    try expectPlay(profile_url, &.{ .{ 200, profile_json }, .{ 200, feed_json } }, "Bluesky (@bsky.app)",
        \\# Bluesky (@bsky.app) の Bluesky プロフィール
        \\
        \\- フォロワー: 36,436,053
        \\- フォロー中: 72
        \\- 投稿: 980
        \\- 登録日: 2023-04-12T04:53:57.057Z
        \\- URL: https://bsky.app/profile/bsky.app
        \\
        \\official Bluesky account
        \\
        \\support@bsky.app
        \\
        \\## 最近の投稿
        \\
        \\
        \\### 2026-12-18T18:27:28.952Z
        \\
        \\No cheating.
        \\
        \\- いいね: 1,877
        \\- URL: https://bsky.app/profile/bsky.app/post/3n4x
        \\
        \\### リポスト: @t.example 2026-12-24T17:33:41Z
        \\
        \\the bucket
        \\
        \\- URL: https://bsky.app/profile/t.example/post/3n5y
        \\
    );
}

test "Bluesky: 投稿の一覧が取れない・非公開・無いプロフィールを成功にしない" {
    try expectFailure(profile_url, &.{ .{ 200, profile_json }, .{ 502, "" } }, .http_error);
    try expectFailure(profile_url, &.{ .{ 200, profile_json }, null }, .network_error);
    try expectFailure(profile_url, &.{ .{ 200, profile_json }, .{ 200, "{}" } }, .empty);
    try expectFailure(profile_url, &.{ .{ 200, profile_json }, .{ 200, "{\"feed\":[{}]}" } }, .empty);
    try expectFailure(profile_url, &.{.{ 200, "{\"did\":\"did:plc:z\",\"labels\":[{\"val\":\"!no-unauthenticated\"}]}" }}, .blocked);
    try expectFailure(profile_url, &.{.{ 400, "{\"error\":\"InvalidRequest\",\"message\":\"Profile not found\"}" }}, .invalid_url);
    try expectFailure(profile_url, &.{.{ 400, "{\"error\":\"AccountTakedown\",\"message\":\"Account has been suspended\"}" }}, .empty);
    try expectFailure(profile_url, &.{.{ 429, "" }}, .blocked);
}

const reddit_url = "https://www.reddit.com/r/zig/comments/1abc2d/title/";

const reddit_post_json =
    \\{"kind":"Listing","data":{"children":[{"kind":"t3","data":{"id":"1abc2d","title":"Zig &amp; C","author":"alice","subreddit_name_prefixed":"r/Zig","score":1080,
    \\"num_comments":6,"created_utc":1796016455.0,"is_self":true,"selftext":"本文 &lt;T&gt;\n\n2 段落目","permalink":"/r/Zig/comments/1abc2d/title/","url":"https://old.reddit.com/x"}}]}}
;
const reddit_json = "[" ++ reddit_post_json ++
    \\,{"kind":"Listing","data":{"children":[
    \\{"kind":"t1","data":{"id":"c1","parent_id":"t3_1abc2d","author":"bob","score":18,"body":"&gt; 引用\n\n返事","replies":{"kind":"Listing","data":{"children":[
    \\{"kind":"t1","data":{"id":"c2","parent_id":"t1_c1","author":"alice","is_submitter":true,"score":3,"body":"ありがとう","replies":{"data":{"children":[
    \\{"kind":"more","data":{"count":0,"id":"_","parent_id":"t1_c2","children":[]}}]}}}}]}}}},
    \\{"kind":"more","data":{"count":3,"id":"c3","parent_id":"t3_1abc2d","children":["c3","c4","gone1"]}}]}}]
;
/// `c4` は、頼んだのに黙って捨てられた。
const reddit_more_json =
    \\{"json":{"errors":[],"data":{"things":[{"kind":"t1","data":{"id":"c3","parent_id":"t3_1abc2d","author":"carol","score":0,"body":"三つ目","replies":""}},
    \\{"kind":"t1","data":{"id":"c5","parent_id":"t1_c3","author":"dave","score":-2,"body":"その返信","replies":""}}]}}}
;
const reddit_branch_json = "[" ++ reddit_post_json ++
    \\,{"data":{"children":[{"kind":"t1","data":{"id":"c2","parent_id":"t1_c1","author":"alice","body":"ありがとう","replies":{"data":{"children":[
    \\{"kind":"t1","data":{"id":"c6","parent_id":"t1_c2","author":"erin","score":1,"body":"深い返信","replies":""}}]}}}}]}}]
;
const reddit_nothing_json = "{\"json\":{\"errors\":[],\"data\":{\"things\":[]}}}";

fn redditJob(arena: Allocator, url: []const u8, limits: Limits) !Job {
    return (try Job.initWithin(arena, url, limits)).?;
}

test "Reddit: 拒否とログイン壁を成功にせず、UA を替えて試す" {
    const refused = "<body><p>You've been blocked by network security.</p></body>";
    const login = "<title>Welcome to Reddit</title><h1>Please log in</h1>";
    for ([_]Reply{ .{ 403, refused }, .{ 200, refused }, .{ 200, login }, .{ 429, "" } }) |reply|
        try expectFailure(reddit_url, &.{ reply, reply, reply }, .blocked);
    try expectFailure(reddit_url, &.{ .{ 500, "" }, .{ 500, "" }, .{ 500, "" } }, .http_error);
    try expectFailure(reddit_url, &.{ .{ 200, "[]" }, .{ 200, "{}" }, .{ 200, "[{},{}]" } }, .empty);
    // 無いと答えたら、ほかの UA では聞かない。
    try expectFailure(reddit_url, &.{.{ 404, "{\"message\": \"Not Found\", \"error\": 404}" }}, .http_error);
    try expectFailure("https://www.reddit.com/r/zig/wiki/", &.{.{ 403, "{\"reason\":\"WIKI_DISABLED\",\"message\":\"Forbidden\"}" }}, .http_error);
}

test "JSON を頼んで HTML と名乗る応答が返ったら、中身を読まない" {
    for ([_][2][]const u8{ .{ x_url, fx_tweet }, .{ reddit_url, reddit_json }, .{ question_url, question_json } }) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var job = (try Job.init(arena.allocator(), case[0])).?;
        const result = while (job.request()) |endpoint| {
            if (try job.feed(testing.allocator, .{ .status = 200, .final_url = endpoint.url, .content_type = "text/html; charset=UTF-8", .headers_raw = "", .body = case[1], .elapsed_ms = 0 })) |found| break found;
        } else unreachable;
        defer extract.deinit(testing.allocator, result);
        try testing.expectEqual(.blocked, result.defect);
    }
}

test "Reddit: 省かれたコメントを取り寄せ、返らない番号は頼み直す" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var job = try redditJob(arena.allocator(), reddit_url, .{});
    var asked: std.ArrayList([]const u8) = .empty;
    const c4 =
        \\{"json":{"errors":[],"data":{"things":[{"kind":"t1","data":{"id":"c4","parent_id":"t1_c1","author":"[deleted]","score_hidden":true,"score":1,"body":"[removed]"}}]}}}
    ;
    const result = for ([_][]const u8{ reddit_json, reddit_more_json, c4, reddit_nothing_json, reddit_branch_json }) |body| {
        const endpoint = job.request().?;
        try asked.append(arena.allocator(), endpoint.url);
        try testing.expectEqualStrings("User-Agent: Twitterbot/1.0", endpoint.headers[0]);
        if (try job.feed(testing.allocator, .{ .status = 200, .final_url = endpoint.url, .content_type = "application/json; charset=UTF-8", .headers_raw = "", .body = body, .elapsed_ms = 0 })) |found| break found;
    } else return error.UnfinishedJob;
    defer extract.deinit(testing.allocator, result);
    const more = "https://old.reddit.com/api/morechildren.json?api_type=json&link_id=t3_1abc2d&children=";
    for ([_][]const u8{ "https://old.reddit.com/comments/1abc2d/.json?limit=200", more ++ "c3,c4,gone1", more ++ "c4,gone1", more ++ "gone1", "https://old.reddit.com/comments/1abc2d/_/c2/.json?limit=500" }, asked.items) |expected, url|
        try testing.expectEqualStrings(expected, url);
    try testing.expectEqualStrings("Zig & C", result.title);
    try testing.expectEqualStrings(
        \\# Zig & C
        \\
        \\- サブレディット: r/Zig
        \\- 投稿者: u/alice
        \\- 日時: 2026-11-30T05:27:35Z
        \\- 反応: スコア 1,080 / コメント 6
        \\- URL: https://www.reddit.com/r/Zig/comments/1abc2d/title/
        \\
        \\本文 <T>
        \\
        \\2 段落目
        \\
        \\## コメント
        \\
        \\- **u/bob** (+18):
        \\
        \\  > 引用
        \\
        \\  返事
        \\  - **u/alice [投稿者]** (+3): ありがとう
        \\    - **u/erin** (+1): 深い返信
        \\  - **u/[deleted]**: [removed]
        \\- **u/carol**: 三つ目
        \\  - **u/dave** (-2): その返信
        \\
    , result.markdown);
    try testing.expectEqual(Coverage{ .shown = 6, .reported = 6, .incomplete = null }, job.coverage.?);
}

test "Reddit: 途中で止めたら、取れた分と理由を返す" {
    const low = "HTTP/2 200\r\nx-ratelimit-used: 9900\r\nX-Ratelimit-Remaining: 100.0\r\n";
    const plenty = "HTTP/2 200\r\nx-ratelimit-used: 1001\r\nx-ratelimit-remaining: 7999.0\r\n";
    const Case = struct { limits: Limits = .{}, headers: []const u8 = plenty, then: ?Reply = null, why: Incomplete };
    for ([_]Case{
        .{ .limits = .{ .reddit_requests = 0 }, .why = .request_limit },
        .{ .headers = low, .why = .rate_limited },
        .{ .then = .{ 429, "" }, .why = .rate_limited },
        .{ .then = .{ 403, cloudflare }, .why = .refused },
        .{ .then = .{ 0, "" }, .why = .refused },
    }) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var job = try redditJob(arena.allocator(), reddit_url, case.limits);
        var response: types.HttpResponse = .{ .status = 200, .final_url = "", .content_type = "", .headers_raw = case.headers, .body = reddit_json, .elapsed_ms = 0 };
        var result = try job.feed(testing.allocator, response);
        if (case.then) |then| {
            try testing.expectEqual(null, result);
            response.status, response.body = then;
            result = try job.feed(testing.allocator, if (then[0] == 0) null else response);
        }
        defer extract.deinit(testing.allocator, result.?);
        try testing.expectEqual(.none, result.?.defect);
        try testing.expectEqual(Coverage{ .shown = 2, .reported = 6, .incomplete = case.why }, job.coverage.?);
        try testing.expect(std.mem.find(u8, result.?.markdown, "(コメント 6 件のうち 2 件を載せています。") != null);
    }
}

test "Reddit: 1 回に頼む番号は 100 件まで、要求は上限まで" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var job = try redditJob(arena, reddit_url, .{ .reddit_requests = 6 });
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena, "[" ++ reddit_post_json ++ ",{\"data\":{\"children\":[{\"kind\":\"more\",\"data\":{\"count\":9000,\"parent_id\":\"t3_1abc2d\",\"children\":[\"k0\"");
    for (1..9000) |i| try body.print(arena, ",\"k{d}\"", .{i});
    try body.appendSlice(arena, "]}}]}}]");
    var requests: usize = 0;
    const result = fetching: while (true) for (try job.requests()) |endpoint| {
        if (endpoint.format == .reddit_more) {
            requests += 1;
            const ids = std.mem.cut(u8, endpoint.url, "&children=").?[1];
            try testing.expectEqual(99, std.mem.countScalar(u8, ids, ','));
            // 頼んだうちの、先頭の 1 件だけが返る。
            body.clearRetainingCapacity();
            try body.print(arena, "{{\"json\":{{\"data\":{{\"things\":[{{\"kind\":\"t1\",\"data\":{{\"id\":\"{s}\",\"parent_id\":\"t3_1abc2d\",\"author\":\"a\",\"body\":\"b\"}}}}]}}}}}}", .{std.mem.cutScalar(u8, ids, ',').?[0]});
        }
        if (try job.feed(testing.allocator, .{ .status = 200, .final_url = "", .content_type = "", .headers_raw = "", .body = body.items, .elapsed_ms = 0 })) |found| break :fetching found;
    };
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(6, requests);
    try testing.expectEqual(Incomplete.request_limit, job.coverage.?.incomplete.?);
}

fn redditReply(body: []const u8, elapsed_ms: u64) types.HttpResponse {
    return .{ .status = 200, .final_url = "", .content_type = "", .headers_raw = "", .body = body, .elapsed_ms = elapsed_ms };
}

/// 省かれたコメント `count` 件だけのスレッド。
fn redditThread(arena: Allocator, count: usize) ![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena, "[" ++ reddit_post_json ++ ",{\"data\":{\"children\":[{\"kind\":\"more\",\"data\":{\"parent_id\":\"t3_1abc2d\",\"children\":[\"k0\"");
    for (1..count) |i| try body.print(arena, ",\"k{d}\"", .{i});
    try body.appendSlice(arena, "]}}]}}]");
    return body.items;
}

/// `url` が頼む番号を全部返す。
fn redditThings(arena: Allocator, url: []const u8) ![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    var ids = std.mem.splitScalar(u8, RedditMore.idsIn(url), ',');
    while (ids.next()) |id| {
        try body.appendSlice(arena, if (body.items.len == 0) "{\"json\":{\"data\":{\"things\":[" else ",");
        try body.print(arena, "{{\"kind\":\"t1\",\"data\":{{\"id\":\"{s}\",\"parent_id\":\"t3_1abc2d\",\"author\":\"a\",\"body\":\"b\"}}}}", .{id});
    }
    try body.appendSlice(arena, "]}}}");
    return body.items;
}

test "Reddit: 読み切れないスレッドは続きを 1 度頼んでやめ、読み切れるスレッドは最後まで読む" {
    // 応答が速くても遅くても、載る件数と理由は変わらない。
    for ([_]struct { usize, u64, usize, ?Incomplete }{
        .{ 9000, 0, 600, .request_limit },
        .{ 9000, 5_000, 600, .request_limit },
        .{ 1200, 0, 1200, null },
        .{ 1200, 5_000, 1200, null },
    }) |case| {
        const count, const elapsed_ms, const shown, const why = case;
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var job = try redditJob(arena, reddit_url, .{});
        const first = try redditThread(arena, count);
        const result = fetching: while (true) for (try job.requests()) |endpoint| {
            const body = if (endpoint.format == .reddit_more) try redditThings(arena, endpoint.url) else first;
            if (try job.feed(testing.allocator, redditReply(body, elapsed_ms))) |found| break :fetching found;
        };
        defer extract.deinit(testing.allocator, result);
        try testing.expectEqual(shown, job.coverage.?.shown);
        try testing.expectEqual(why, job.coverage.?.incomplete);
        const note = "\n(コメント 6 件のうち 600 件を載せています。続きは、1 回の取得で読む上限を超えるため省きました)\n";
        try testing.expectEqual(why != null, std.mem.endsWith(u8, result.markdown, note));
    }
}

test "Reddit: 続きを同時に頼み、全部の応答がそろってから結果を返す" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var job = try redditJob(arena, reddit_url, .{});
    // 最初は候補を 1 件ずつ試す。
    try testing.expectEqual(1, (try job.requests()).len);
    try testing.expectEqual(null, try job.feed(testing.allocator, redditReply(try redditThread(arena, 9000), 1_000)));

    const batch = try job.requests();
    try testing.expectEqual(6, batch.len);
    for (batch, 0..) |endpoint, i| try testing.expect(std.mem.find(u8, endpoint.url, try std.fmt.allocPrint(arena, "&children=k{d},", .{i * 100})) != null);
    // 応答を待つ間に聞き直しても、同じ要求を返す。
    try testing.expectEqualStrings(batch[5].url, (try job.requests())[5].url);
    const result = for (batch, 1..) |endpoint, i| {
        if (try job.feed(testing.allocator, redditReply(try redditThings(arena, endpoint.url), 0))) |found| {
            try testing.expectEqual(6, i);
            break found;
        }
    } else return error.UnfinishedJob;
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(Coverage{ .shown = 600, .reported = 6, .incomplete = .request_limit }, job.coverage.?);
}

test "Reddit: 同時に頼んだうちの 1 件が断られても、ほかの応答は使う" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]usize{ 0, 1, 2 }) |refused| {
        var job = try redditJob(arena, reddit_url, .{});
        try testing.expectEqual(null, try job.feed(testing.allocator, redditReply(try redditThread(arena, 300), 1_000)));
        const batch = try job.requests();
        try testing.expectEqual(3, batch.len);
        const result = for (batch, 0..) |endpoint, i| {
            const reply = if (i == refused) null else redditReply(try redditThings(arena, endpoint.url), 100);
            if (try job.feed(testing.allocator, reply)) |found| break found;
        } else return error.UnfinishedJob;
        defer extract.deinit(testing.allocator, result);
        try testing.expectEqual(200, job.coverage.?.shown);
        try testing.expectEqual(Incomplete.refused, job.coverage.?.incomplete.?);
    }
}

test "Reddit: あふれた番号は、増えなくなるまで頼み直す" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var job = try redditJob(arena, reddit_url, .{});
    var body = try redditThread(arena, 6);
    const result = while (job.request()) |endpoint| {
        // 頼んだうちの、先頭の 1 件だけが返る。
        if (endpoint.format == .reddit_more) body = try redditThings(arena, if (std.mem.cutScalar(u8, endpoint.url, ',')) |parts| parts[0] else endpoint.url);
        if (try job.feed(testing.allocator, redditReply(body, 100))) |found| break found;
    } else unreachable;
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(Coverage{ .shown = 6, .reported = 6, .incomplete = null }, job.coverage.?);
}

test "Reddit: コメントを指す URL は、そのコメントが応答にあるときだけ成功にする" {
    const only = "[" ++ reddit_post_json ++ ",{\"data\":{\"children\":[{\"kind\":\"t1\",\"data\":{\"id\":\"c9\",\"parent_id\":\"t1_up\",\"author\":\"bob\",\"score\":1,\"body\":\"指したコメント\",\"replies\":\"\"}}]}}]";
    const result = try play(testing.allocator, reddit_url ++ "c9/", &.{.{ 200, only }});
    defer extract.deinit(testing.allocator, result);
    try testing.expect(std.mem.endsWith(u8, result.markdown, "\n- **u/bob** (+1): 指したコメント\n"));
    try expectFailure(reddit_url ++ "c8/", &.{.{ 200, only }}, .http_error);
}

const reddit_listing_json =
    \\{"kind":"Listing","data":{"after":"t3_9z","children":[
    \\{"kind":"t3","data":{"title":"外部 &amp; 記事","author":"a","subreddit_name_prefixed":"r/zig","score":10,"num_comments":2,"created_utc":1796016455.0,"is_self":false,"url":"https://example.com/?a=1&amp;b=2","permalink":"/r/zig/comments/1a/x/","selftext":""}},
    \\{"kind":"t1","data":{"link_title":"元の題名","author":"bob","subreddit_name_prefixed":"r/zig","score":-1,"created_utc":1796016455.0,"body":"コメント本文","permalink":"/r/zig/comments/1b/y/c1/"}}]}}
;
const reddit_listing_markdown =
    \\
    \\## 外部 & 記事
    \\
    \\- サブレディット: r/zig
    \\- 投稿者: u/a
    \\- 日時: 2026-11-30T05:27:35Z
    \\- 反応: スコア 10 / コメント 2
    \\- リンク: https://example.com/?a=1&b=2
    \\- URL: https://www.reddit.com/r/zig/comments/1a/x/
    \\
    \\## コメント: 元の題名
    \\
    \\- サブレディット: r/zig
    \\- 投稿者: u/bob
    \\- 日時: 2026-11-30T05:27:35Z
    \\- 反応: スコア -1
    \\- URL: https://www.reddit.com/r/zig/comments/1b/y/c1/
    \\
    \\コメント本文
    \\
;
const reddit_about_json =
    \\{"kind":"t2","data":{"name":"bob","total_karma":941544,"created_utc":1118030400.0,"subreddit":{"public_description":"A &amp; B"}}}
;

test "Reddit: サブレディットの一覧を読む" {
    try expectPlay("https://www.reddit.com/r/zig/top/?t=week", &.{.{ 200, reddit_listing_json }}, "r/zig top", "# r/zig top\n" ++ "\n" ++ reddit_listing_markdown ++
        "\n(次のページ: https://old.reddit.com/r/zig/top/?after=t3_9z&t=week)\n");
    // 1 つ目の UA が断られても、次の UA で取れる。
    const result = try play(testing.allocator, "https://www.reddit.com/r/zig/", &.{ .{ 200, "<html>login" }, .{ 200, reddit_listing_json } });
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(.none, result.defect);
    const none: Reply = .{ 200, "{\"kind\":\"Listing\",\"data\":{\"after\":null,\"children\":[]}}" };
    try expectFailure("https://www.reddit.com/r/zig/", &.{ none, none, none }, .empty);
}

test "Reddit: 無いサブレディットは、検索へ送られても無いと答える" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var job = (try Job.init(arena.allocator(), "https://www.reddit.com/r/nothing_here/")).?;
    const result = (try job.feed(testing.allocator, .{ .status = 403, .final_url = "https://old.reddit.com/subreddits/search.json?q=nothing_here", .content_type = "application/json", .headers_raw = "", .body = "{\"message\":\"Forbidden\",\"error\":403}", .elapsed_ms = 0 })).?;
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(.http_error, result.defect);
}

test "Reddit: 利用者の情報と投稿の一覧を読む" {
    const url = "https://www.reddit.com/user/bob/";
    const head =
        \\# u/bob の Reddit プロフィール
        \\
        \\- カルマ: 941,544
        \\- 登録日: 2005-06-06T04:00:00Z
        \\- URL: https://www.reddit.com/user/bob/
        \\
        \\A & B
        \\
    ;
    try expectPlay(url, &.{ .{ 200, reddit_about_json }, .{ 200, reddit_listing_json } }, "u/bob", head ++ reddit_listing_markdown ++ "\n(次のページ: https://old.reddit.com/user/bob/?after=t3_9z)\n");
    try expectPlay(url, &.{ .{ 200, reddit_about_json }, .{ 200, "{\"data\":{\"children\":[]}}" } }, "u/bob", head);
    try expectFailure(url, &.{ .{ 200, reddit_about_json }, .{ 403, "" } }, .blocked);
    try expectPlay(url, &.{ .{ 200, "{\"data\":{\"name\":\"bob\",\"is_suspended\":true}}" }, .{ 404, "{\"error\":404}" } }, "u/bob", "# u/bob の Reddit プロフィール\n\n- URL: https://www.reddit.com/user/bob/\n\n(このアカウントは停止されています)\n");
}

test "Reddit: Wiki を読む" {
    const url = "https://www.reddit.com/r/zig/wiki/faq/setup";
    try expectPlay(url, &.{.{ 200, "{\"kind\":\"wikipage\",\"data\":{\"content_md\":\"### 見出し\\r\\n\\r\\nA &amp; B\",\"revision_date\":1788049134}}" }}, "r/zig wiki: faq/setup",
        \\# r/zig wiki: faq/setup
        \\
        \\- 更新: 2026-08-30T00:18:54Z
        \\
        \\### 見出し
        \\
        \\A & B
        \\
    );
    const empty: Reply = .{ 200, "{\"kind\":\"wikipage\",\"data\":{\"content_md\":\" \"}}" };
    try expectFailure(url, &.{ empty, empty, empty }, .empty);
}

const fx_parent =
    \\{"code":200,"tweet":{"url":"https://x.com/a/status/2","id":"2","text":"二つ目","author":{"screen_name":"a","name":"A"},"replies":4,"replying_to":"a","replying_to_status":"1"}}
;
const conversation_1 =
    \\{"code":200,"thread":[{"id":"1","text":"始まり","author":{"screen_name":"a","name":"A"},"likes":7},{"id":"2","text":"二つ目","author":{"screen_name":"a"}}],
    \\"replies":[{"id":"3","text":"返信","author":{"screen_name":"b","name":"B"},"likes":2,"replying_to":{"screen_name":"a","status":"2"},"media":{"all":[{"type":"photo","url":"https://pbs.twimg.com/1.jpg","altText":"代替"}]}},
    \\{"id":"5","text":"別の返信","author":{"screen_name":"c"},"replying_to":{"screen_name":"a","status":"2"}}],"cursor":{"bottom":"a+b/c="}}
;
const conversation_2 =
    \\{"code":200,"thread":[],"replies":[{"id":"4","text":"返信への返信","author":{"screen_name":"a","name":"A"},"replying_to":{"screen_name":"b","status":"3"}},
    \\{"id":"5","text":"別の返信","author":{"screen_name":"c"}},{"id":"6","text":"最後","author":{"screen_name":"d"},"replying_to":{"status":"2"}}],"cursor":{"bottom":null}}
;

test "X: 会話をさかのぼり、返信を最後のページまで読んで木にする" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var job = (try Job.init(arena.allocator(), "https://x.com/a/status/2")).?;
    const result = for ([_][2][]const u8{
        .{ "https://api.fxtwitter.com/a/status/2", fx_parent },
        .{ "https://api.fxtwitter.com/2/conversation/2", conversation_1 },
        .{ "https://api.fxtwitter.com/2/conversation/2?cursor=a%2Bb%2Fc%3D", conversation_2 },
    }) |page| {
        try testing.expectEqualStrings(page[0], job.request().?.url);
        if (try job.feed(testing.allocator, .{ .status = 200, .final_url = "", .content_type = "application/json", .headers_raw = "", .body = page[1], .elapsed_ms = 0 })) |found| break found;
    } else return error.UnfinishedJob;
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqualStrings(
        \\# A (@a) の X ポスト
        \\
        \\- 反応: 返信 4
        \\- 返信先: @a https://x.com/a/status/1
        \\- URL: https://x.com/a/status/2
        \\
        \\二つ目
        \\
        \\## これより前の投稿
        \\
        \\- **A (@a)** (+7): 始まり
        \\
        \\## 返信
        \\
        \\- **B (@b)** (+2): 返信
        \\  画像: https://pbs.twimg.com/1.jpg — 代替
        \\  - **A (@a)**: 返信への返信
        \\- **@c**: 別の返信
        \\- **@d**: 最後
        \\
    , result.markdown);
    try testing.expectEqual(Coverage{ .shown = 4, .reported = 4, .incomplete = null }, job.coverage.?);
}

test "X: 返信が途中までしか取れなければ、そう書く" {
    const url = "https://x.com/a/status/2";
    for ([_]?Reply{ null, .{ 500, "" }, .{ 200, cloudflare }, .{ 200, "{\"code\":404}" } }) |reply| {
        const result = try play(testing.allocator, url, &.{ .{ 200, fx_parent }, reply });
        defer extract.deinit(testing.allocator, result);
        try testing.expectEqual(.none, result.defect);
        try testing.expect(std.mem.endsWith(u8, result.markdown, "\n二つ目\n\n(返信 4 件のうち 0 件を載せています。続きは取得できませんでした)\n"));
    }
    for ([_]struct { u8, usize, []const ?Reply }{ .{ 0, 0, &.{.{ 200, fx_parent }} }, .{ 1, 2, &.{ .{ 200, fx_parent }, .{ 200, conversation_1 } } } }) |case| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var job = (try Job.initWithin(arena.allocator(), url, .{ .x_conversation_pages = case[0] })).?;
        const result = try playJob(testing.allocator, &job, case[2]);
        defer extract.deinit(testing.allocator, result);
        try testing.expectEqual(Coverage{ .shown = case[1], .reported = 4, .incomplete = .request_limit }, job.coverage.?);
    }
}

test "X: 記事の本文を、見出し・箇条書き・リンク・画像とともに最後まで戻す" {
    const long = comptime long: {
        var text: []const u8 = "";
        for (0..500) |_| text = text ++ "長い段落です。";
        break :long text;
    };
    const result = try play(testing.allocator, x_url, &.{.{
        200,
        "{\"tweet\":{\"url\":\"https://x.com/a/status/1\",\"text\":\"\",\"author\":{\"screen_name\":\"a\"},\"article\":{\"title\":\"題名\",\"preview_text\":\"書き出し\",\"media_entities\":[{\"media_id\":\"77\",\"media_info\":{\"original_img_url\":\"https://pbs.twimg.com/a.jpg\"}}]," ++
            "\"content\":{\"blocks\":[{\"type\":\"header-one\",\"text\":\"章\"},{\"type\":\"unstyled\",\"text\":\"😀 ここを見る\",\"entityRanges\":[{\"key\":0,\"offset\":3,\"length\":2}]},{\"type\":\"unstyled\",\"text\":\"" ++ long ++ "\"}," ++
            "{\"type\":\"unordered-list-item\",\"text\":\"一\"},{\"type\":\"unordered-list-item\",\"text\":\"二\"},{\"type\":\"atomic\",\"text\":\" \",\"entityRanges\":[{\"key\":1,\"offset\":0,\"length\":1}]}," ++
            "{\"type\":\"atomic\",\"text\":\" \",\"entityRanges\":[{\"key\":2,\"offset\":0,\"length\":1}]},{\"type\":\"unstyled\",\"text\":\"終わり\"}]," ++
            "\"entityMap\":[{\"key\":\"0\",\"value\":{\"type\":\"LINK\",\"data\":{\"url\":\"https://example.com/\"}}},{\"key\":\"1\",\"value\":{\"type\":\"MEDIA\",\"data\":{\"mediaItems\":[{\"mediaId\":\"77\"}]}}}," ++
            "{\"key\":\"2\",\"value\":{\"type\":\"MARKDOWN\",\"data\":{\"markdown\":\"```zig\\nconst a = 1;\\n```\"}}}]}}}}",
    }});
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqualStrings("# @a の X ポスト\n\n- URL: https://x.com/a/status/1\n\n## 題名\n\n### 章\n\n😀 [ここ](https://example.com/)を見る\n\n" ++ long ++
        "\n\n- 一\n- 二\n\n![](https://pbs.twimg.com/a.jpg)\n\n```zig\nconst a = 1;\n```\n\n終わり\n", result.markdown);
}

const x_profile_json =
    \\{"code":200,"results":[
    \\{"id":"9","url":"https://x.com/b/status/9","text":"元の話","author":{"screen_name":"b","name":"B"}},
    \\{"id":"10","url":"https://x.com/A/status/10","text":"答え","author":{"screen_name":"A","name":"A さん","followers":12000,"following":3,"statuses":50,"description":"自己紹介","website":{"url":"https://example.com/"},"joined":"Tue Mar 21 20:50:14 +0000 2006"},"likes":5,"replies":1,"replying_to":{"screen_name":"b","status":"9"}},
    \\{"id":"8","url":"https://x.com/c/status/8","text":"広めたい話","author":{"screen_name":"c","name":"C"},"likes":70,"reposted_by":{"screen_name":"A"}}],"cursor":{"bottom":"next"}}
;

test "X: プロフィールと最近の投稿を読む" {
    try expectPlay("https://x.com/a", &.{.{ 200, x_profile_json }}, "A さん (@A)",
        \\# A さん (@A) の X プロフィール
        \\
        \\- フォロワー: 12,000
        \\- フォロー中: 3
        \\- 投稿: 50
        \\- 登録日: Tue Mar 21 20:50:14 +0000 2006
        \\- サイト: https://example.com/
        \\- URL: https://x.com/A
        \\
        \\自己紹介
        \\
        \\## 最近の投稿
        \\
        \\
        \\### 
        \\
        \\答え
        \\
        \\- 返信先: B (@b): 元の話 https://x.com/b/status/9
        \\- 反応: いいね 5 / 返信 1
        \\- URL: https://x.com/A/status/10
        \\
        \\### リポスト: C (@c)
        \\
        \\広めたい話
        \\
        \\- 反応: いいね 70
        \\- URL: https://x.com/c/status/8
        \\
    );
}

test "X: 一覧が取れないプロフィールは、本人がいるか確かめてから 1 回だけ頼み直す" {
    const url = "https://x.com/a";
    const none: Reply = .{ 404, "{\"code\":404,\"results\":[],\"cursor\":{\"bottom\":null}}" };
    const user: Reply = .{ 200, "{\"code\":200,\"user\":{\"screen_name\":\"a\",\"tweets\":50}}" };
    const result = try play(testing.allocator, url, &.{ none, user, .{ 200, x_profile_json } });
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(.none, result.defect);
    try testing.expect(std.mem.find(u8, result.markdown, "広めたい話") != null);
    // 本人の情報だけでは成功にしない。
    try expectFailure(url, &.{ none, user, none }, .empty);
    try expectFailure(url, &.{ none, .{ 404, "{\"code\":404,\"message\":\"User not found\"}" } }, .http_error);
    try expectFailure(url, &.{ .{ 500, "" }, .{ 200, cloudflare } }, .blocked);
    try expectPlay(url, &.{ none, .{ 200, "{\"user\":{\"screen_name\":\"a\",\"tweets\":50,\"protected\":true}}" } }, "@a", "# @a の X プロフィール\n\n- 投稿: 50\n- URL: https://x.com/a\n\n(投稿は非公開です)\n");
}

const question_url = "https://stackoverflow.com/questions/11/title";
const question_json =
    \\{"items":[{"tags":["c++","performance"],"owner":{"display_name":"A &amp; B"},"view_count":2094300,"answer_count":2,"score":27551,"creation_date":1340805096,"question_id":11,
    \\"link":"https://stackoverflow.com/questions/11/title","title":"Why &quot;sorted&quot;?","body":"<p>In <strong>C++</strong>:</p>\n<pre><code>a &lt; b\n</code></pre>"}],"has_more":false}
;
const answers_json =
    \\{"items":[{"owner":{"display_name":"M"},"is_accepted":true,"score":35299,"creation_date":1340805402,"answer_id":12,"body":"<p>Branch prediction.</p>\n<ul>\n<li>one</li>\n</ul>"},
    \\{"is_accepted":false,"score":-1,"answer_id":13,"body":"<p>No.</p>"}],"has_more":false}
;

test "Stack Exchange: 質問と回答を読む" {
    try expectPlay(question_url, &.{ .{ 200, question_json }, .{ 200, answers_json } }, "Why \"sorted\"?",
        \\# Why "sorted"?
        \\
        \\- 反応: スコア 27,551 / 回答 2 / 表示 2,094,300
        \\- タグ: c++, performance
        \\- 投稿者: A & B
        \\- 日時: 2012-06-27T13:51:36Z
        \\- URL: https://stackoverflow.com/questions/11/title
        \\
        \\In **C++**:
        \\
        \\```
        \\a < b
        \\```
        \\
        \\## 回答
        \\
        \\
        \\### スコア 35,299 (採用された回答)
        \\
        \\- 投稿者: M
        \\- 日時: 2012-06-27T13:56:42Z
        \\- URL: https://stackoverflow.com/a/12
        \\
        \\Branch prediction.
        \\
        \\- one
        \\
        \\### スコア -1
        \\
        \\- URL: https://stackoverflow.com/a/13
        \\
        \\No.
        \\
    );
}

test "Stack Exchange: 無い質問・利用枠切れを成功にせず、回答だけの失敗は本文に書く" {
    try expectFailure(question_url, &.{.{ 200, "{\"items\":[],\"has_more\":false}" }}, .http_error);
    try expectFailure(question_url, &.{.{ 400, "{\"error_id\":502,\"error_name\":\"throttle_violation\"}" }}, .blocked);
    try expectFailure(question_url, &.{.{ 200, "{\"error_id\":502}" }}, .empty);
    const result = try play(testing.allocator, question_url, &.{ .{ 200, question_json }, .{ 400, "{}" } });
    defer extract.deinit(testing.allocator, result);
    try testing.expect(std.mem.endsWith(u8, result.markdown, "\n(回答 2 件のうち 0 件を載せています。続きは取得できませんでした)\n"));
}

const youtube_url = "https://youtu.be/dQw4w9WgXcQ";
const player_json =
    \\{"playabilityStatus":{"status":"OK"},"captions":{"playerCaptionsTracklistRenderer":{"captionTracks":[
    \\{"baseUrl":"https://www.youtube.com/api/timedtext?v=dQw4w9WgXcQ\u0026lang=ja","name":{"simpleText":"日本語"},"languageCode":"ja"},
    \\{"baseUrl":"https://www.youtube.com/api/timedtext?v=dQw4w9WgXcQ\u0026kind=asr","name":{"runs":[{"text":"英語"},{"text":" (自動生成)"}]},"languageCode":"en","kind":"asr"}]}},
    \\"videoDetails":{"videoId":"dQw4w9WgXcQ","title":"Never Gonna {Give} \"You\" Up","lengthSeconds":"3813","viewCount":"1849734838","author":"Rick Astley","shortDescription":"The official video.\n\nLyrics: }; {"},
    \\"microformat":{"playerMicroformatRenderer":{"ownerProfileUrl":"http://www.youtube.com/@RickAstleyYT","publishDate":"2009-10-24T23:57:33-07:00","likeCount":"19599826","category":"Music"}}}
;
const video_markdown =
    \\# Never Gonna {Give} "You" Up
    \\
    \\- チャンネル: Rick Astley (http://www.youtube.com/@RickAstleyYT)
    \\- 公開日: 2009-10-24T23:57:33-07:00
    \\- 長さ: 1:03:33
    \\- 再生数: 1,849,734,838
    \\- 高評価: 19,599,826
    \\- カテゴリ: Music
    \\- URL: https://www.youtube.com/watch?v=dQw4w9WgXcQ
    \\
    \\## 概要欄
    \\
    \\The official video.
    \\
    \\Lyrics: }; {
    \\
    \\## 字幕(本文は含みません)
    \\
    \\- 日本語 (ja)
    \\- 英語 (自動生成) (en、自動生成)
    \\
;

test "YouTube: ページに埋め込まれた JSON と player API のどちらからも読む" {
    const html = "<title>YouTube</title><script>if(window['ytInitialPlayerResponse']){}var ytInitialPlayerResponse = null;</script>" ++
        "<script nonce=\"x\">var ytInitialPlayerResponse = " ++ player_json ++ ";var meta = {};</script>";
    // 字幕の本文がどうしても取れないときは、動画の情報だけで成功にする。
    const title = "Never Gonna {Give} \"You\" Up";
    try expectPlay(youtube_url, &.{ .{ 200, html }, null, null }, title, video_markdown);
    try expectPlay(youtube_url, &.{ .{ 200, html }, .{ 200, "{\"playabilityStatus\":{\"status\":\"ERROR\"}}" }, .{ 400, "{}" } }, title, video_markdown);
    try expectPlay(youtube_url, &.{ .{ 429, "" }, .{ 200, player_json }, .{ 200, "" }, .{ 200, player_json }, .{ 429, cloudflare } }, title, video_markdown);
}

test "YouTube: アプリ向けの応答にある URL から字幕の本文を取る" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var job = (try Job.init(arena.allocator(), youtube_url)).?;
    const page = "<script>var ytInitialPlayerResponse = " ++ player_json ++ ";</script>";
    const app =
        \\{"playabilityStatus":{"status":"OK"},"captions":{"playerCaptionsTracklistRenderer":{"captionTracks":[
        \\{"baseUrl":"https://www.youtube.com/api/timedtext?v=x&fmt=srv3&lang=de","name":{"simpleText":"Deutsch"},"languageCode":"de"},
        \\{"baseUrl":"https://www.youtube.com/api/timedtext?v=x&kind=asr&lang=en","name":{"simpleText":"English (auto-generated)"},"languageCode":"en","kind":"asr"},
        \\{"baseUrl":"https://www.youtube.com/api/timedtext?v=x&fmt=srv3&tlang=fr&lang=en-GB","name":{"runs":[{"text":"English"}]},"languageCode":"en-GB"}]}}}
    ;
    const captions =
        \\{"events":[{"tStartMs":0,"id":1},{"tStartMs":1360,"segs":[{"utf8":"We're no"},{"utf8":" strangers\nto love"}]},{"tStartMs":5000,"segs":[{"utf8":"\n"}]},
        \\{"tStartMs":31359,"segs":[{"utf8":"R&amp;D"}]},{"tStartMs":31360,"segs":[{"utf8":"二行の\n字幕"}]},{"tStartMs":32000,"segs":[{"utf8":"です"}]},{"tStartMs":3723000,"segs":[{"utf8":"The end"}]}]}
    ;
    // main と同じように、応答は読んだらすぐに放す。
    const bodies = [_][]const u8{ page, app, captions };
    const result = for (bodies, 0..) |body, i| {
        const endpoint = job.request().?;
        if (i == 1) try testing.expectEqualStrings(
            \\{"videoId":"dQw4w9WgXcQ","context":{"client":{"clientName":"IOS","clientVersion":"21.50.0"}}}
        , endpoint.post_json.?);
        // 話している言語(自動生成と同じ言語)の、人が付けた字幕を選ぶ。
        if (i == 2) try testing.expectEqualStrings("https://www.youtube.com/api/timedtext?v=x&lang=en-GB&fmt=json3", endpoint.url);
        const copy = try testing.allocator.dupe(u8, body);
        defer testing.allocator.free(copy);
        if (try job.feed(testing.allocator, .{ .status = 200, .final_url = "", .content_type = "", .headers_raw = "", .body = copy, .elapsed_ms = 0 })) |r| break r;
    } else return error.UnfinishedJob;
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqualStrings("Never Gonna {Give} \"You\" Up", result.title);
    const from = std.mem.find(u8, result.markdown, "## 字幕").?;
    try testing.expectEqualStrings(
        \\## 字幕
        \\
        \\- 言語: English (en-GB)
        \\- ほかの言語: de
        \\
        \\[0:01] We're no strangers to love R&amp;D
        \\
        \\[0:31] 二行の字幕です
        \\
        \\[1:02:03] The end
        \\
    , result.markdown[from..]);
}

test "YouTube: 字幕が XML で返っても読む" {
    const srv1 =
        \\<?xml version="1.0" encoding="utf-8" ?><transcript><text start="1.36" dur="1.68">We&amp;#39;re &amp;lt;here&amp;gt;</text><text start="4"/><text start="64.5" dur="3">you &amp;amp; I</text></transcript>
    ;
    const srv3 =
        \\<?xml version="1.0" encoding="utf-8" ?><timedtext format="3"><body><w t="0" id="1"/><p t="1360" d="1680"><s ac="0">We&#39;re</s><s t="200"> &lt;here&gt;</s></p><p t="4000" d="9" a="1">
        \\</p><p t="64500" d="3000">you &amp; I</p></body></timedtext>
    ;
    for ([_][]const u8{ srv1, srv3 }) |captions| {
        const result = try play(testing.allocator, youtube_url, &.{ .{ 429, "" }, .{ 200, player_json }, .{ 200, captions } });
        defer extract.deinit(testing.allocator, result);
        try testing.expect(std.mem.endsWith(u8, result.markdown, "\n\n[0:01] We're <here>\n\n[1:04] you & I\n"));
    }
}

test "YouTube: 字幕のない動画は 1 回で終わる" {
    const result = try play(testing.allocator, youtube_url, &.{.{ 200, "<script>var ytInitialPlayerResponse = {\"playabilityStatus\":{\"status\":\"OK\"},\"videoDetails\":{\"title\":\"Silent\"}};</script>" }});
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqualStrings("# Silent\n", result.markdown);
}

test "YouTube: 再生用の JSON に情報がなければ ytInitialData から補う" {
    const html =
        \\<script>var ytInitialPlayerResponse = {"playabilityStatus":{"status":"LOGIN_REQUIRED"}};</script>
        \\<script>var ytInitialData = {"contents":[{"videoPrimaryInfoRenderer":{"title":{"runs":[{"text":"A "},{"text":"title"}]},"viewCount":{"videoViewCountRenderer":{"viewCount":{"simpleText":"1,234 回視聴"}}},"dateText":{"simpleText":"2009/10/24"}}},
        \\{"videoSecondaryInfoRenderer":{"owner":{"videoOwnerRenderer":{"title":{"runs":[{"text":"Someone"}]}}},"attributedDescription":{"content":"What it is about"}}}]};</script>
    ;
    try expectPlay(youtube_url, &.{ .{ 200, html }, null, null }, "A title",
        \\# A title
        \\
        \\- チャンネル: Someone
        \\- 公開日: 2009/10/24
        \\- 再生数: 1,234 回視聴
        \\
        \\## 概要欄
        \\
        \\What it is about
        \\
    );
}

test "YouTube: 無い動画・ログイン要求・同意画面を成功にしない" {
    const page = "<script>var ytInitialPlayerResponse = {\"playabilityStatus\":{\"status\":\"";
    try expectFailure(youtube_url, &.{.{ 200, page ++ "ERROR\"}};</script>" }}, .invalid_url);
    try expectFailure(youtube_url, &.{ .{ 200, page ++ "LOGIN_REQUIRED\"}};</script>" }, .{ 200, "{\"playabilityStatus\":{\"status\":\"LOGIN_REQUIRED\"}}" }, null }, .blocked);
    try expectFailure(youtube_url, &.{ .{ 200, "<h1>Before you continue to YouTube</h1>" }, null, null }, .blocked);
    // 途中で切れた JSON。
    try testing.expectEqual(null, try extractYouTubeFromHtml(testing.allocator, page));
    try testing.expectEqual(null, try extractYouTubeFromHtml(testing.allocator, "var ytInitialPlayerResponse = {\"a\":\"\\"));
}

const jma_url = "https://www.jma.go.jp/bosai/amedas/";

test "気象庁: 最新時刻の観測値を主要地点の表にする" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var job = (try Job.init(arena.allocator(), jma_url)).?;
    const response: types.HttpResponse = .{ .status = 200, .final_url = "", .content_type = "", .headers_raw = "", .body = "2026-12-25T21:40:00+09:00\n", .elapsed_ms = 0 };
    try testing.expectEqual(null, try job.feed(testing.allocator, response));
    try testing.expectEqualStrings("https://www.jma.go.jp/bosai/amedas/data/map/20261225214000.json", job.request().?.url);

    // 品質が 2 以上の値と欠測は `-` にする。
    try expectPlay(jma_url, &.{
        .{ 200, "2026-12-25T21:40:00+09:00" },
        .{
            200,
            \\{"44132":{"temp":[6.4,0],"humidity":[98,0],"sun1h":[0.0,0],"precipitation1h":[0.0,0],"precipitation24h":[13.5,0],"windDirection":[1,0],"wind":[1.1,0]},
            \\"14163":{"temp":[-3.5,1],"humidity":[92,6],"snow":[12,0],"precipitation1h":[null,5],"windDirection":[0,0],"wind":[0,0]},"99999":{"temp":[1,0]}}
        },
    }, "気象庁 アメダス",
        \\# 気象庁 アメダス 全国の主要地点の観測値
        \\
        \\- 観測時刻: 2026-12-25 21:40 (日本時間)
        \\- 地点: 全 3 地点のうち 2 地点
        \\
        \\| 地点 | 気温 ℃ | 降水量 1時間 mm | 降水量 24時間 mm | 風向 | 風速 m/s | 湿度 % | 日照 1時間 h | 積雪 cm |
        \\| --- | --- | --- | --- | --- | --- | --- | --- | --- |
        \\| 札幌 | -3.5 | - | - | 静穏 | 0.0 | - | - | 12 |
        \\| 東京 | 6.4 | 0.0 | 13.5 | 北北東 | 1.1 | 98 | 0.0 | - |
        \\
    );
}

test "気象庁: 時刻や観測値が読めなければ失敗する" {
    try expectFailure(jma_url, &.{.{ 200, "2026-12-25 21:40" }}, .empty);
    try expectFailure(jma_url, &.{.{ 200, "<html>" }}, .blocked);
    try expectFailure(jma_url, &.{ .{ 200, "2026-12-25T21:40:00+09:00" }, .{ 200, "{\"99999\":{}}" } }, .empty);
    try expectFailure(jma_url, &.{ .{ 200, "2026-12-25T21:40:00+09:00" }, .{ 404, "" } }, .http_error);
    // 地点はあるのに、値がどれも欠測。
    try expectFailure(jma_url, &.{ .{ 200, "\u{FEFF}2026-12-25T21:40:00+09:00" }, .{ 200, "{\"44132\":{\"temp\":[null,0],\"wind\":[1.0,5],\"snow\":[],\"sun1h\":null},\"14163\":{}}" } }, .empty);
}

const nationwide_url = "https://www.jma.go.jp/bosai/forecast/";
const nationwide_json =
    \\[{"officeCode":"014100","name":"釧路","srf":{"reportDatetime":"2026-12-26T05:00:00+09:00","timeSeries":[
    \\{"timeDefines":["2026-12-26T05:00:00+09:00","2026-12-27T00:00:00+09:00"],"areas":{"area":{"name":"釧路地方"},"weatherCodes":["411","101"]}},{},
    \\{"timeDefines":["2026-12-26T09:00:00+09:00","2026-12-26T00:00:00+09:00","2026-12-27T00:00:00+09:00","2026-12-27T09:00:00+09:00"],"areas":{"area":{"name":"釧路"},"temps":["1","5","-11","-3"]}}]},
    \\"week":{"timeSeries":[{"timeDefines":["2026-12-26T00:00:00+09:00","2026-12-27T00:00:00+09:00"],"areas":{"weatherCodes":["411","101"],"pops":["","10"]}},
    \\{"timeDefines":["2026-12-26T00:00:00+09:00","2026-12-27T00:00:00+09:00"],"areas":{"tempsMin":["","-13"],"tempsMax":["","-3"]}}]}},
    \\{"name":"那覇","srf":{"timeSeries":[{"timeDefines":["2026-12-27T00:00:00+09:00"],"areas":{"weatherCodes":["999"]}}]}}]
;

test "気象庁: 全国の予報を、日付の違いも見て表にする" {
    try expectPlay(nationwide_url, &.{.{ 200, nationwide_json }}, "気象庁 全国の天気予報",
        \\# 全国の天気予報
        \\
        \\- 発表: 2026-12-26 05:00 (日本時間)
        \\- 出典: https://www.jma.go.jp/bosai/forecast/
        \\
        \\| 地点 | 12/26 の天気 | 最高 ℃ | 12/27 の天気 | 最低 ℃ | 最高 ℃ |
        \\| --- | --- | --- | --- | --- | --- |
        \\| 釧路 | 雪後晴 | 1 | 晴時々曇 | -11 | -3 |
        \\| 那覇 | - | - | 999 | - | - |
        \\
        \\## 週間天気予報
        \\
        \\天気、降水確率、最低/最高気温。
        \\
        \\| 地点 | 12/26 | 12/27 |
        \\| --- | --- | --- |
        \\| 釧路 | 雪後晴 | 晴時々曇 10% -13/-3℃ |
        \\
    );
}

const office_url = "https://www.jma.go.jp/bosai/forecast/#area_type=offices&area_code=130000";
const office_json =
    \\[{"publishingOffice":"気象庁","reportDatetime":"2026-12-26T17:00:00+09:00","timeSeries":[
    \\{"timeDefines":["2026-12-26T17:00:00+09:00","2026-12-27T00:00:00+09:00"],"areas":[{"area":{"name":"東京地方","code":"130010"},"weatherCodes":["111","100"],"weathers":["晴れ　後　くもり"],"winds":["北の風"],"waves":["１メートル"]}]},
    \\{"timeDefines":["2026-12-26T18:00:00+09:00","2026-12-27T00:00:00+09:00"],"areas":[{"area":{"code":"130010"},"pops":["20","10"]}]},
    \\{"timeDefines":["2026-12-27T00:00:00+09:00","2026-12-27T09:00:00+09:00"],"areas":[{"area":{"name":"東京"},"temps":["1","8"]}]}]},
    \\{"timeSeries":[{"timeDefines":["2026-12-27T00:00:00+09:00"],"areas":[{"area":{"name":"東京地方"},"weatherCodes":["100"],"pops":["20"],"reliabilities":["A"]}]},
    \\{"timeDefines":["2026-12-27T00:00:00+09:00"],"areas":[{"area":{"name":"東京"},"tempsMin":["1"],"tempsMax":["8"]}]}]}]
;

test "気象庁: 府県予報区の予報と概況を読む" {
    try expectPlay(office_url, &.{ .{ 200, office_json }, .{ 200, "{\"targetArea\":\"東京都\",\"headlineText\":\"\",\"text\":\"　冬型です。\\n\\n　晴れるでしょう。\"}" } }, "気象庁 東京都の天気予報",
        \\# 東京都の天気予報
        \\
        \\- 発表: 気象庁 2026-12-26 17:00 (日本時間)
        \\- 出典: https://www.jma.go.jp/bosai/forecast/
        \\
        \\## 天気概況
        \\
        \\冬型です。
        \\
        \\晴れるでしょう。
        \\
        \\## 東京地方
        \\
        \\- 12/26: 晴れ 後 くもり / 風: 北の風 / 波: １メートル
        \\- 12/27: 晴
        \\- 降水確率: 12/26 18時から 20%、12/27 00時から 10%
        \\
        \\## 予想気温
        \\
        \\- 東京: 12/27 最低 1℃ 最高 8℃
        \\
        \\## 週間天気予報 東京地方
        \\
        \\| 日付 | 天気 | 降水確率 % | 信頼度 |
        \\| --- | --- | --- | --- |
        \\| 12/27 | 晴 | 20 | A |
        \\
        \\## 週間の気温 東京
        \\
        \\| 日付 | 最低 ℃ | 最高 ℃ |
        \\| --- | --- | --- |
        \\| 12/27 | 1 | 8 |
        \\
    );
    // 概況だけが欠けたら、そう書く。
    const result = try play(testing.allocator, office_url, &.{ .{ 200, office_json }, .{ 404, "" } });
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(.none, result.defect);
    try testing.expect(std.mem.find(u8, result.markdown, "## 天気概況\n\n取得できませんでした。\n") != null);
}

test "気象庁: 予報がなければ、概況があっても失敗する" {
    const overview: ?Reply = .{ 200, "{\"text\":\"晴れ\"}" };
    try expectFailure(office_url, &.{ .{ 404, "" }, overview }, .http_error);
    try expectFailure(office_url, &.{ .{ 200, "[{}]" }, overview }, .empty);
    try expectFailure(office_url, &.{ .{ 200, "{}" }, overview }, .empty);
    try expectFailure(nationwide_url, &.{.{ 200, "<html>" }}, .blocked);
    try expectFailure(nationwide_url, &.{.{ 200, "[{\"name\":\"釧路\"}]" }}, .empty);
}

const nhk_url = "https://www.nhk.or.jp/";
const nhk_settings =
    \\{"topv2_info":{"contents":[{"text":"NHKを名乗る偽のメールにご注意ください","url":"https://www.nhk.or.jp/mail.html"}]},"topv2_important_info":{"contents":[]},
    \\"topv2_left_special":{"contents":[{"heading":"第77回NHK紅白歌合戦","title":"曲順決定！","text":"<p>今年のテーマは「こえていこう、歌とともに。」</p>","url":"https://www.nhk.or.jp/kouhaku/"}]},
    \\"topv2_playlist":{"contents":[{"set_name":"26年12月18日公開分","list":[{"playlist_name":"ドラマ見逃し配信！"},{"playlist_name":"必見！アニメ配信中"}]}]}}
;

test "NHK: 2 つの JSON からトップページを組み立てる" {
    try expectPlay(nhk_url, &.{
        .{ 200, nhk_settings },
        .{
            200,
            \\{"result":[{"name":"大雪に警戒を","canonical":"https://news.web.nhk/newsweb/na/1","dateModified":"2026-12-25T19:53:27+09:00","abstract":"日本海側で大雪が予想されています。"}]}
        },
    }, "NHK | 日本放送協会",
        \\# NHK | 日本放送協会
        \\
        \\放送中の番組と地域の情報は含みません。
        \\
        \\## お知らせ
        \\
        \\[NHKを名乗る偽のメールにご注意ください](https://www.nhk.or.jp/mail.html)
        \\
        \\## 第77回NHK紅白歌合戦
        \\
        \\### [曲順決定！](https://www.nhk.or.jp/kouhaku/)
        \\
        \\今年のテーマは「こえていこう、歌とともに。」
        \\
        \\## NHK ONE ニュース
        \\
        \\### [大雪に警戒を](https://news.web.nhk/newsweb/na/1)
        \\
        \\2026-12-25T19:53:27+09:00
        \\
        \\日本海側で大雪が予想されています。
        \\
        \\## NHK ONE プレイリスト
        \\
        \\- ドラマ見逃し配信！
        \\- 必見！アニメ配信中
        \\
    );
}

test "NHK: 片方が取れなければ本文に書き、両方なければ失敗する" {
    const result = try play(testing.allocator, nhk_url, &.{ .{ 200, nhk_settings }, .{ 403, "" } });
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(.none, result.defect);
    try testing.expect(std.mem.find(u8, result.markdown, "ニュースの一覧は取得できませんでした。") != null);
    try expectFailure(nhk_url, &.{ .{ 403, "" }, .{ 200, "{\"result\":[]}" } }, .blocked);
}

test "NHK: 記事の一覧の記号を HTML として読まず、欠けた項目を飛ばす" {
    const result = try play(testing.allocator, nhk_url, &.{
        .{ 403, "" },
        .{
            200,
            \\{"result":[{"name":"R&D <速報>","abstract":"A&B は x<y と &lt; を含む"},{"name":null,"abstract":"見出しなし"},{"name":"見出しだけ","abstract":null},{}]}
        },
    });
    defer extract.deinit(testing.allocator, result);
    try testing.expectEqual(.none, result.defect);
    const from = std.mem.find(u8, result.markdown, "## NHK ONE").?;
    try testing.expectEqualStrings(
        \\## NHK ONE ニュース
        \\
        \\### R&D <速報>
        \\
        \\A&B は x<y と &lt; を含む
        \\
        \\- 見出しだけ
        \\
    , result.markdown[from..]);
}

test "メモリが足りなくても漏らさない" {
    const Run = struct {
        fn run(gpa: Allocator, url: []const u8, replies: []const ?Reply) !void {
            extract.deinit(gpa, try play(gpa, url, replies));
        }
    };
    const page = "<script>var ytInitialPlayerResponse = " ++ player_json ++ ";</script>";
    for ([_]struct { []const u8, []const ?Reply }{
        .{ x_url, &.{ .{ 403, "" }, .{ 200, "{}" } } },
        .{ x_url, &.{.{ 200, fx_tweet }} },
        .{ bluesky_url, &.{.{ 200, bluesky_json }} },
        .{ profile_url, &.{ .{ 200, profile_json }, .{ 200, feed_json } } },
        .{ office_url, &.{ .{ 200, office_json }, .{ 404, "" } } },
        .{ nationwide_url, &.{.{ 200, nationwide_json }} },
        .{ youtube_url, &.{ .{ 200, page }, .{ 200, player_json }, .{ 200, "{\"events\":[{\"segs\":[{\"utf8\":\"a\"}]}]}" } } },
        .{ nhk_url, &.{ .{ 200, nhk_settings }, .{ 403, "" } } },
        .{ "https://x.com/a/status/2", &.{ .{ 200, fx_parent }, .{ 200, conversation_1 }, .{ 200, conversation_2 } } },
        .{ "https://x.com/a", &.{.{ 200, x_profile_json }} },
        .{ reddit_url, &.{ .{ 200, reddit_json }, .{ 200, reddit_more_json }, .{ 200, reddit_branch_json } } },
        .{ "https://www.reddit.com/user/bob/", &.{ .{ 200, reddit_about_json }, .{ 200, reddit_listing_json } } },
        .{ question_url, &.{ .{ 200, question_json }, .{ 200, answers_json } } },
    }) |case| try testing.checkAllAllocationFailures(testing.allocator, Run.run, case);
}
