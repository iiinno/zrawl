//! Derived from zpdf (https://github.com/Lulzx/zpdf, commit 7ea3458), CC0-1.0.
//!
//! Objects, pages and streams of one PDF. When the cross-reference data turns
//! out to be wrong it is rebuilt once from the file itself.

const std = @import("std");
const crypt = @import("crypt.zig");
const decompress = @import("decompress.zig");
const parser = @import("parser.zig");
const xref = @import("xref.zig");

const Allocator = std.mem.Allocator;
const Object = parser.Object;
const Dict = Object.Dict;

pub const Error = error{ OutOfMemory, TooLarge, EncryptedPdf };
pub const StreamError = Error || error{BadStream};
pub const PageError = Error || error{InvalidPdf};

const max_reference_depth = 32;
const max_page_tree_depth = 64;
const max_filters = 8;

pub const Page = struct {
    dict: Dict,
    resources: Dict,
    /// Of its /MediaBox.
    area: f64,
};

/// What pages take over from the nodes above them.
const Inherited = struct {
    resources: Dict = .{ .entries = &.{} },
    /// US Letter, for files that leave the box out.
    area: f64 = 612 * 792,
};

const ObjectStream = struct {
    data: []const u8 = "",
    entries: []const struct { number: u32, offset: usize } = &.{},
};

pub const Document = struct {
    /// Holds every object; freed by the owner when the document is done.
    arena: Allocator,
    budget: *decompress.Budget,
    data: []const u8,
    table: xref.Table = .{},
    cache: std.AutoHashMapUnmanaged(u32, Object) = .empty,
    object_streams: std.AutoHashMapUnmanaged(u32, ObjectStream) = .empty,
    /// Null when nothing is encrypted, and while /Encrypt itself is read.
    security: ?crypt.Security = null,
    /// The object each encrypted stream belongs to, by where its data starts.
    /// Streams get decrypted when they are used, so images never are.
    sealed: std.AutoHashMapUnmanaged([*]const u8, parser.ObjRef) = .empty,
    depth: usize = 0,
    repaired: bool = false,
    /// Something asked for an object that is nowhere in the file.
    missing: bool = false,

    pub fn open(arena: Allocator, gpa: Allocator, budget: *decompress.Budget, data: []const u8) Error!Document {
        var self: Document = .{ .arena = arena, .budget = budget, .data = data };
        {
            // An arena keeps every size the table had while it grew, which for
            // a hundred thousand objects is several times the table itself.
            var scratch: std.heap.ArenaAllocator = .init(gpa);
            defer scratch.deinit();
            const table = xref.read(scratch.allocator(), budget, data) catch |err| switch (err) {
                error.InvalidXref => {
                    _ = try self.repair();
                    return self;
                },
                else => |e| return e,
            };
            self.table = .{
                .entries = try table.entries.clone(arena),
                .trailer = (try copy(arena, .{ .dict = table.trailer })).dict,
            };
        }
        try self.unlock();
        return self;
    }

    /// Finds the key when the file opens without a password.
    fn unlock(self: *Document) Error!void {
        const entry = self.table.trailer.get("Encrypt") orelse return;
        if (entry == .null) return;
        const object = try self.resolve(entry);
        if (object != .dict) return error.EncryptedPdf;
        const dict = object.dict;
        const filter = try self.get(dict, "Filter");
        if (filter != .name or !std.mem.eql(u8, filter.name, "Standard")) return error.EncryptedPdf;

        const ids = try self.getArray(self.table.trailer, "ID") orelse &.{};
        const version = try self.getInteger(dict, "V") orelse 0;
        const metadata = try self.get(dict, "EncryptMetadata");
        self.security = try .init(.{
            .version = version,
            .revision = try self.getInteger(dict, "R") orelse return error.EncryptedPdf,
            .key_bits = try self.getInteger(dict, "Length") orelse 40,
            .owner = stringBytes(try self.get(dict, "O")),
            .user = stringBytes(try self.get(dict, "U")),
            .owner_key = stringBytes(try self.get(dict, "OE")),
            .user_key = stringBytes(try self.get(dict, "UE")),
            .permissions = try self.getInteger(dict, "P") orelse return error.EncryptedPdf,
            .encrypt_metadata = metadata != .boolean or metadata.boolean,
            .id = if (ids.len > 0) stringBytes(try self.resolve(ids[0])) else "",
            .stream = if (version < 4) .rc4 else try self.cryptFilter(dict, "StmF"),
            .string = if (version < 4) .rc4 else try self.cryptFilter(dict, "StrF"),
        });
    }

    fn cryptFilter(self: *Document, encrypt: Dict, key: []const u8) Error!crypt.Method {
        const name = try self.get(encrypt, key);
        if (name != .name or std.mem.eql(u8, name.name, "Identity")) return .identity;
        const filters = try self.getDict(encrypt, "CF") orelse return error.EncryptedPdf;
        const filter = try self.getDict(filters, name.name) orelse return error.EncryptedPdf;
        const method = try self.get(filter, "CFM");
        if (method != .name) return error.EncryptedPdf;
        return crypt_methods.get(method.name) orelse error.EncryptedPdf;
    }

    fn getInteger(self: *Document, dict: Dict, key: []const u8) Error!?i64 {
        const object = try self.get(dict, key);
        return if (object == .integer) object.integer else null;
    }

    /// Follows references. A missing or broken object is null, as the format says.
    pub fn resolve(self: *Document, object: Object) Error!Object {
        var current = object;
        for (0..max_reference_depth) |_| {
            if (current != .reference) return current;
            current = try self.load(current.reference.num);
        }
        return .null;
    }

    pub fn get(self: *Document, dict: Dict, key: []const u8) Error!Object {
        return self.resolve(dict.get(key) orelse return .null);
    }

    pub fn getDict(self: *Document, dict: Dict, key: []const u8) Error!?Dict {
        const object = try self.get(dict, key);
        return if (object == .dict) object.dict else null;
    }

    pub fn getArray(self: *Document, dict: Dict, key: []const u8) Error!?[]Object {
        const object = try self.get(dict, key);
        return if (object == .array) object.array else null;
    }

    pub fn getNumber(self: *Document, dict: Dict, key: []const u8) Error!?f64 {
        return asNumber(try self.get(dict, key));
    }

    fn load(self: *Document, number: u32) Error!Object {
        if (self.cache.get(number)) |object| return object;
        if (self.depth >= max_reference_depth) return .null;
        self.depth += 1;
        defer self.depth -= 1;

        const object: Object = switch (self.table.entries.get(number) orelse {
            self.missing = true;
            return .null;
        }) {
            .free => return .null,
            .offset => |offset| try self.parseAt(number, offset) orelse {
                return if (try self.repair()) self.load(number) else .null;
            },
            .compressed => |place| blk: {
                const stream = try self.objectStream(place.stream);
                // The index is a hint; some writers get it wrong.
                const entry = if (place.index < stream.entries.len and stream.entries[place.index].number == number)
                    stream.entries[place.index]
                else for (stream.entries) |entry| {
                    if (entry.number == number) break entry;
                } else break :blk .null;
                var p = parser.Parser.initAt(self.arena, stream.data, entry.offset);
                break :blk p.parseObject() catch |err| try nullUnlessMemory(err);
            },
        };
        try self.cache.put(self.arena, number, object);
        return object;
    }

    fn parseAt(self: *Document, number: u32, offset: usize) Error!?Object {
        if (offset >= self.data.len) return null;
        var p = parser.Parser.initAt(self.arena, self.data, offset);
        const parsed = p.parseIndirectObject();
        try self.budget.charge(p.pos - offset);
        const indirect = parsed catch |err| {
            _ = try nullUnlessMemory(err);
            return null;
        };
        if (indirect.num != number) return null;
        var object = indirect.obj;
        if (self.security) |*security| {
            const ref: parser.ObjRef = .{ .num = number, .gen = indirect.gen };
            if (object == .stream) try self.sealed.put(self.arena, object.stream.data.ptr, ref);
            try decryptStrings(self.arena, security, ref, &object);
        }
        return object;
    }

    fn objectStream(self: *Document, number: u32) Error!ObjectStream {
        const slot = try self.object_streams.getOrPut(self.arena, number);
        if (slot.found_existing) return slot.value_ptr.*;
        // Stays empty while it loads, so a stream that needs itself ends here.
        slot.value_ptr.* = .{};

        const entry = self.table.entries.get(number) orelse return .{};
        if (entry != .offset) return .{};
        const object = try self.parseAt(number, entry.offset) orelse return .{};
        if (object != .stream) return .{};
        const first = std.math.cast(usize, object.stream.dict.getInt("First") orelse return .{}) orelse return .{};
        const count = object.stream.dict.getInt("N") orelse return .{};
        const data = self.streamData(self.arena, object.stream) catch |err| switch (err) {
            error.BadStream => return .{},
            else => |e| return e,
        };

        var entries: std.ArrayList(@typeInfo(@FieldType(ObjectStream, "entries")).pointer.child) = .empty;
        var p = parser.Parser.init(self.arena, data);
        p.references = false;
        var i: i64 = 0;
        while (i < count) : (i += 1) {
            const object_number = integer(&p) orelse break;
            const offset = integer(&p) orelse break;
            try entries.append(self.arena, .{
                .number = std.math.cast(u32, object_number) orelse continue,
                .offset = first +| offset,
            });
        }
        const loaded: ObjectStream = .{ .data = data, .entries = entries.items };
        try self.object_streams.put(self.arena, number, loaded);
        return loaded;
    }

    fn integer(p: *parser.Parser) ?usize {
        const object = p.parseObject() catch return null;
        return if (object == .integer) std.math.cast(usize, object.integer) else null;
    }

    /// Rebuilds the table by scanning the file. True the first time.
    fn repair(self: *Document) Error!bool {
        if (self.repaired) return false;
        self.repaired = true;
        var streams: std.ArrayList(u32) = .empty;
        self.table = xref.scan(self.arena, self.budget, self.data, &streams) catch |err| switch (err) {
            error.InvalidXref => unreachable,
            else => |e| return e,
        };
        self.cache.clearRetainingCapacity();
        self.object_streams.clearRetainingCapacity();
        self.security = null;
        try self.unlock();

        while (streams.pop()) |number| {
            for ((try self.objectStream(number)).entries, 0..) |entry, index| {
                const slot = try self.table.entries.getOrPut(self.arena, entry.number);
                if (!slot.found_existing) slot.value_ptr.* = .{ .compressed = .{ .stream = number, .index = index } };
            }
        }
        if (self.table.trailer.get("Root").? == .null) {
            var it = self.table.entries.iterator();
            while (it.next()) |entry| {
                if (entry.value_ptr.* != .compressed) continue;
                const object = try self.load(entry.key_ptr.*);
                if (object != .dict or !std.mem.eql(u8, object.dict.getName("Type") orelse "", "Catalog")) continue;
                const root = try self.arena.alloc(Dict.Entry, 1);
                root[0] = .{ .key = "Root", .value = object };
                self.table.trailer = .{ .entries = root };
                break;
            }
        }
        return true;
    }

    pub fn streamData(self: *Document, allocator: Allocator, stream: Object.Stream) StreamError![]u8 {
        const filter = try self.get(stream.dict, "Filter");
        const params = try self.get(stream.dict, "DecodeParms");
        const names: []const Object = switch (filter) {
            .null => &.{},
            .name => &.{filter},
            .array => |items| items,
            else => return error.BadStream,
        };
        var filters: [max_filters]decompress.Filter = undefined;
        if (names.len > filters.len) return error.BadStream;
        for (names, 0..) |item, i| {
            const name = try self.resolve(item);
            if (name != .name) return error.BadStream;
            const own = switch (params) {
                .array => |items| if (i < items.len) try self.resolve(items[i]) else Object.null,
                else => params,
            };
            filters[i] = .{ .name = name.name, .params = if (own == .dict) own.dict else null };
        }
        const security = if (self.security) |*security| security else return decompress.decode(allocator, self.budget, stream.data, filters[0..names.len]);
        const ref = self.sealed.get(stream.data.ptr) orelse
            return decompress.decode(allocator, self.budget, stream.data, filters[0..names.len]);
        const sealed = try self.sealedData(stream);
        // Decrypting is work even when the filters make little of the result.
        try self.budget.charge(sealed.len);
        const plain = try security.decrypt(allocator, security.stream, ref.num, ref.gen, sealed);
        defer allocator.free(plain);
        return decompress.decode(allocator, self.budget, plain, filters[0..names.len]);
    }

    /// The parser cannot follow an indirect /Length and trims white space
    /// instead, which in encrypted data may be the last bytes.
    fn sealedData(self: *Document, stream: Object.Stream) Error![]const u8 {
        const rest = self.data[@intFromPtr(stream.data.ptr) - @intFromPtr(self.data.ptr) ..];
        if (try self.getInteger(stream.dict, "Length")) |value| {
            const length = std.math.cast(usize, value) orelse rest.len;
            if (length < rest.len and
                std.mem.startsWith(u8, std.mem.trimStart(u8, rest[length..], " \t\r\n\x00\x0c"), "endstream")) return rest[0..length];
        }
        const end = std.mem.indexOfPos(u8, rest, stream.data.len, "endstream") orelse return stream.data;
        if (std.mem.endsWith(u8, rest[0..end], "\r\n")) return rest[0 .. end - 2];
        return if (end > 0 and parser.isWhitespace(rest[end - 1])) rest[0 .. end - 1] else rest[0..end];
    }

    /// The end of the file is not there, and neither is an object that was
    /// needed. In a whole file such a reference means null.
    pub fn incomplete(self: *const Document) bool {
        return self.missing and !xref.hasEnd(self.data);
    }

    pub fn pages(self: *Document) PageError![]const Page {
        return self.collectPages() catch |err| {
            // The table may point at the wrong objects without looking broken.
            if (err != error.InvalidPdf or !try self.repair()) return err;
            return self.collectPages();
        };
    }

    fn collectPages(self: *Document) PageError![]const Page {
        const catalog = try self.getDict(self.table.trailer, "Root") orelse return error.InvalidPdf;
        const root = catalog.get("Pages") orelse return error.InvalidPdf;
        var list: std.ArrayList(Page) = .empty;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        try self.walk(root, .{}, 0, &seen, &list);
        if (list.items.len == 0) return error.InvalidPdf;
        return list.items;
    }

    fn walk(
        self: *Document,
        node: Object,
        inherited: Inherited,
        depth: usize,
        seen: *std.AutoHashMapUnmanaged(u32, void),
        list: *std.ArrayList(Page),
    ) PageError!void {
        if (depth > max_page_tree_depth) return error.InvalidPdf;
        // A node belongs to one parent. Without this a small file can list
        // the same pages exponentially often.
        if (node == .reference and (try seen.getOrPut(self.arena, node.reference.num)).found_existing) return;
        const object = try self.resolve(node);
        // Skipping a page that cannot be read would hide the loss.
        if (object != .dict) return error.InvalidPdf;
        var own = inherited;
        if (try self.getDict(object.dict, "Resources")) |resources| own.resources = resources;
        if (try self.getArray(object.dict, "MediaBox")) |box| if (box.len == 4) {
            var corners: [4]f64 = undefined;
            for (&corners, box) |*corner, item| corner.* = asNumber(try self.resolve(item)) orelse 0;
            own.area = @abs((corners[2] - corners[0]) * (corners[3] - corners[1]));
        };
        if (object.dict.get("Kids") == null)
            return list.append(self.arena, .{ .dict = object.dict, .resources = own.resources, .area = own.area });
        for (try self.getArray(object.dict, "Kids") orelse return error.InvalidPdf) |kid|
            try self.walk(kid, own, depth + 1, seen, list);
    }

    /// The page's content streams as one. The caller owns the result.
    pub fn contents(self: *Document, allocator: Allocator, page: Page) PageError![]u8 {
        var joined: std.ArrayList(u8) = .empty;
        errdefer joined.deinit(allocator);
        const object = try self.get(page.dict, "Contents");
        const parts: []const Object = switch (object) {
            .null => &.{},
            .array => |items| items,
            else => &.{object},
        };
        for (parts) |part| {
            const stream = try self.resolve(part);
            if (stream == .null) continue;
            if (stream != .stream) return error.InvalidPdf;
            const data = self.streamData(allocator, stream.stream) catch |err| switch (err) {
                error.BadStream => return error.InvalidPdf,
                else => |e| return e,
            };
            defer allocator.free(data);
            try joined.appendSlice(allocator, data);
            try joined.append(allocator, '\n');
        }
        return joined.toOwnedSlice(allocator);
    }
};

const crypt_methods = std.StaticStringMap(crypt.Method).initComptime(.{
    .{ "None", .identity },
    .{ "V2", .rc4 },
    .{ "AESV2", .aes_128 },
    .{ "AESV3", .aes_256 },
});

/// Nesting is bounded by the parser.
fn decryptStrings(arena: Allocator, security: *const crypt.Security, ref: parser.ObjRef, object: *Object) Error!void {
    switch (object.*) {
        .string, .hex_string => |*bytes| bytes.* = try security.decrypt(arena, security.string, ref.num, ref.gen, bytes.*),
        .array => |items| for (items) |*item| try decryptStrings(arena, security, ref, item),
        .dict => |dict| for (dict.entries) |*entry| try decryptStrings(arena, security, ref, &entry.value),
        .stream => |stream| for (stream.dict.entries) |*entry| try decryptStrings(arena, security, ref, &entry.value),
        else => {},
    }
}

/// Nesting is bounded by the parser.
fn copy(arena: Allocator, object: Object) error{OutOfMemory}!Object {
    return switch (object) {
        .string => |bytes| .{ .string = try arena.dupe(u8, bytes) },
        .hex_string => |bytes| .{ .hex_string = try arena.dupe(u8, bytes) },
        .name => |bytes| .{ .name = try arena.dupe(u8, bytes) },
        .array => |items| {
            const own = try arena.alloc(Object, items.len);
            for (own, items) |*to, from| to.* = try copy(arena, from);
            return .{ .array = own };
        },
        .dict => |dict| {
            const own = try arena.alloc(Dict.Entry, dict.entries.len);
            for (own, dict.entries) |*to, from| to.* = .{ .key = try arena.dupe(u8, from.key), .value = try copy(arena, from.value) };
            return .{ .dict = .{ .entries = own } };
        },
        // A trailer has no stream inside; its own data is part of the file.
        .null, .boolean, .integer, .real, .reference, .stream => object,
    };
}

fn stringBytes(object: Object) []const u8 {
    return switch (object) {
        .string, .hex_string => |bytes| bytes,
        else => "",
    };
}

fn nullUnlessMemory(err: parser.ParseError) error{OutOfMemory}!Object {
    return if (err == error.OutOfMemory) error.OutOfMemory else .null;
}

pub fn asNumber(object: Object) ?f64 {
    return switch (object) {
        .integer => |i| @floatFromInt(i),
        .real => |r| r,
        else => null,
    };
}
