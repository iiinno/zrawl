//! 出版社に断られた論文の、公開されている全文を探すための部品。通信はしない。
//!
//! 論文の番号(DOI)を URL から読み、OpenAlex が知っている公開版の PDF の URL を取り出す。
//! ScienceDirect の URL には DOI がないので、先に Crossref で引く。

const std = @import("std");
const url_mod = @import("url.zig");

const Allocator = std.mem.Allocator;

pub const Id = union(enum) {
    doi: []const u8,
    /// Elsevier の記事番号。
    pii: []const u8,

    /// 論文のページの URL でなければ null。返す文字列は `url` を指すか、`arena` のもの。
    pub fn of(arena: Allocator, url: []const u8) Allocator.Error!?Id {
        const host = url_mod.hostOf(url) orelse return null;
        const rest = url[@intFromPtr(host.ptr) - @intFromPtr(url.ptr) + host.len ..];
        const path = rest[0 .. std.mem.findAny(u8, rest, "?#") orelse rest.len];
        if (isHost(host, "nature.com")) if (after(path, "/articles/")) |name| {
            return if (isPlain(name)) .{ .doi = try arena.print("10.1038/{s}", .{name}) } else null;
        };
        if (isHost(host, "sciencedirect.com")) if (after(path, "/pii/")) |pii| return if (isPlain(pii)) .{ .pii = pii } else null;
        const start = std.mem.find(u8, path, "/10.") orelse return null;
        var doi = path[start + 1 ..];
        for ([_][]const u8{ "/", ".pdf", ".html", "/full", "/abstract", "/pdf", "/epdf", "/meta" }) |tail| doi = std.mem.cutSuffix(u8, doi, tail) orelse doi;
        // `10.` の後に 4 桁以上の番号、`/`、名前が続く。
        const prefix, const name = std.mem.cutScalar(u8, doi["10.".len..], '/') orelse return null;
        if (prefix.len < 4 or name.len == 0 or std.mem.findNone(u8, prefix, "0123456789.") != null) return null;
        return .{ .doi = doi };
    }

    fn isHost(host: []const u8, site: []const u8) bool {
        return url_mod.isWithin(host, site);
    }

    fn after(path: []const u8, mark: []const u8) ?[]const u8 {
        const at = std.mem.find(u8, path, mark) orelse return null;
        return std.mem.sliceTo(path[at + mark.len ..], '/');
    }

    fn isPlain(name: []const u8) bool {
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return false;
        return name.len > 0;
    }
};

/// Crossref の検索の返事から DOI を読む。
pub fn parseDoi(arena: Allocator, json: []const u8) Allocator.Error!?[]const u8 {
    const Reply = struct { message: struct { items: []const struct { DOI: []const u8 } } };
    const reply = try parse(Reply, arena, json) orelse return null;
    return if (reply.message.items.len == 1) reply.message.items[0].DOI else null;
}

/// OpenAlex の返事から、だれでも読める PDF の URL を読む。頼まれたページと同じホストのものは、同じように断られるので除く。
pub fn parseCopies(arena: Allocator, json: []const u8, refused_host: []const u8) Allocator.Error![]const []const u8 {
    const Reply = struct { locations: []const struct { is_oa: bool = false, pdf_url: ?[]const u8 = null } };
    const reply = try parse(Reply, arena, json) orelse return &.{};
    var urls: std.ArrayList([]const u8) = .empty;
    for (reply.locations) |place| {
        const url = place.pdf_url orelse continue;
        if (!place.is_oa) continue;
        const host = url_mod.hostOf(url) orelse continue;
        if (!std.ascii.eqlIgnoreCase(host, refused_host)) try urls.append(arena, url);
    }
    return urls.items;
}

fn parse(comptime T: type, arena: Allocator, json: []const u8) Allocator.Error!?T {
    return std.json.parseFromSliceLeaky(T, arena, json, .{ .ignore_unknown_fields = true }) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
}

const testing = std.testing;

test "論文の URL から番号を読む" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "https://www.nature.com/articles/nature14539", "10.1038/nature14539" },
        .{ "https://link.springer.com/article/10.1007/BF00994018?x=1#y", "10.1007/BF00994018" },
        .{ "https://journals.sagepub.com/doi/10.1177/0956797611417632", "10.1177/0956797611417632" },
        .{ "https://onlinelibrary.wiley.com/doi/full/10.1002/anie.201001273", "10.1002/anie.201001273" },
        .{ "https://www.frontiersin.org/articles/10.3389/fpsyg.2020.00001/full", "10.3389/fpsyg.2020.00001" },
    }) |case| try testing.expectEqualStrings(case[1], (try Id.of(arena.allocator(), case[0])).?.doi);
    try testing.expectEqualStrings("S0893608014002135", (try Id.of(arena.allocator(), "https://www.sciencedirect.com/science/article/pii/S0893608014002135")).?.pii);
    for ([_][]const u8{ "https://example.com/v/10.2/notes", "https://example.com/a", "https://www.nature.com/articles/", "https://example.com/10.12345", "x" }) |other|
        try testing.expectEqual(null, try Id.of(arena.allocator(), other));
}

test "公開されている PDF だけを、断られたホストを除いて返す" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const urls = try parseCopies(arena.allocator(),
        \\{"title":"t","locations":[{"is_oa":true,"pdf_url":"https://pub.test/a.pdf"},{"is_oa":true,"pdf_url":null},
        \\{"is_oa":false,"pdf_url":"https://closed.test/a.pdf"},{"is_oa":true,"pdf_url":"https://open.test/a.pdf"}]}
    , "pub.test");
    try testing.expectEqual(1, urls.len);
    try testing.expectEqualStrings("https://open.test/a.pdf", urls[0]);
    try testing.expectEqual(0, (try parseCopies(arena.allocator(), "<html>", "pub.test")).len);
    try testing.expectEqualStrings("10.1/x", (try parseDoi(arena.allocator(), "{\"message\":{\"items\":[{\"DOI\":\"10.1/x\"}]}}")).?);
    try testing.expectEqual(null, try parseDoi(arena.allocator(), "{\"message\":{\"items\":[]}}"));
}
