//! The `Resources` area: plugins report what the game asks for through feeds, kept in
//! `Resources.global` and heard by watches, any plugin's.

const std = @import("std");
const core = @import("wraith_core");
const Atomic = @import("tuft_arch").atomic.Value;
const sync = @import("tuft_sys").sync;

const api = @import("wraith_api");

const host = @import("root.zig");
const scratch = @import("scratch.zig");
const wraith = @import("wraith.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;
const Resources = @import("../Resources.zig");

const sal = api.salamander;
const W = api.wraith;
pub const Area = W.Resources;
pub const FeedHandle = W.Resources.Feed;
pub const WatchHandle = W.Resources.Watch;
pub const ListingHandle = W.Resources.Listing;
pub const Handler = W.Resources.Handler;

const allocator = core.heap.main;

/// Most `recent` gives.
const max_recent = Resources.capacity;

// Converting

fn kindOf(k: W.Resources.Kind) Resources.Kind {
    return switch (k) {
        inline .file, .bundle, .asset, .package, .scene, .other => |t| @field(Resources.Kind, @tagName(t)),
        _ => .other,
    };
}

fn formOf(f: W.Resources.IdForm) Resources.Form {
    return switch (f) {
        inline .path, .name, .key, .hash, .guid, .number => |t| @field(Resources.Form, @tagName(t)),
        _ => .name,
    };
}

fn outcomeOf(o: W.Resources.Outcome) Resources.Outcome {
    return switch (o) {
        inline .asked, .loaded, .missing => |t| @field(Resources.Outcome, @tagName(t)),
        _ => .asked,
    };
}

fn kindsOf(k: W.Resources.Kinds) Resources.Kinds {
    var set: Resources.Kinds = .empty;
    inline for (@typeInfo(Resources.Kind).@"enum".field_names) |name| {
        if (@field(k, name)) set.insert(@field(Resources.Kind, name));
    }
    return set;
}

/// The plugin's request as kept, with what Wraith fills in.
fn entryOf(request: W.Resources.Request, source: []const u8) Resources.Entry {
    var e: Resources.Entry = .{
        .kind = kindOf(request.kind),
        .outcome = outcomeOf(request.outcome),
        .thread = @truncate(std.Thread.getCurrentId()),
        .previews = request.previews,
    };
    const n = @min(request.ids.len, Resources.max_ids);
    for (request.ids[0..n], e.ids[0..n]) |id, *out| out.* = .init(formOf(id.form), id.scope, id.text, id.value);
    e.id_count = @intCast(n);
    e.type.set(request.type);
    e.source.set(source);
    return e;
}

const IdBuf = [Resources.max_ids]W.Resources.Id;

/// A kept entry as the API gives it, pointing into `e` and `ids`.
fn requestOf(e: *const Resources.Entry, ids: *IdBuf) W.Resources.Request {
    for (e.idList(), ids[0..e.id_count]) |*id, *out| out.* = idOf(id);
    return .{
        .kind = switch (e.kind) {
            inline else => |t| @field(W.Resources.Kind, @tagName(t)),
        },
        .ids = ids[0..e.id_count],
        .type = e.type.message(),
        .outcome = switch (e.outcome) {
            inline else => |t| @field(W.Resources.Outcome, @tagName(t)),
        },
        .previews = e.previews,
        .source = e.source.message(),
        .thread = e.thread,
        .time_ms = e.time_ns / std.time.ns_per_ms,
        .count = e.count,
    };
}

/// A kept id as the API gives it, pointing into `id`.
fn idOf(id: *const Resources.Id) W.Resources.Id {
    return .{
        .form = switch (id.form) {
            inline else => |t| @field(W.Resources.IdForm, @tagName(t)),
        },
        .scope = id.scope.message(),
        .text = id.text.message(),
        .value = id.value,
    };
}

// Watches

const Bus = core.Event(fn (entry: *const Resources.Entry) void);
var bus: Bus = .init(allocator);

pub const Watch = struct {
    loaded: *Loaded,
    kinds: Resources.Kinds,
    handler: Handler,
    subscription: Bus.Subscription = undefined,
    stopped: Atomic(bool) = .init(false),

    fn fire(self: *Watch, entry: *const Resources.Entry) void {
        if (!self.kinds.contains(entry.kind)) return;
        var ids: IdBuf = undefined;
        const r = requestOf(entry, &ids);
        var raw_ids: [Resources.max_ids]W.Resources.Id.salamander_raw = undefined;
        for (r.ids, raw_ids[0..r.ids.len]) |id, *o| o.* = .{ .form = id.form, .scope = .init(id.scope), .text = .init(id.text), .value = id.value };
        self.handler.invoke(.{.{
            .kind = r.kind,
            .ids = .init(raw_ids[0..r.ids.len]),
            .type = .init(r.type),
            .outcome = r.outcome,
            .source = .init(r.source),
            .thread = r.thread,
            .time_ms = r.time_ms,
            .count = r.count,
        }});
    }

    pub fn going(self: *Watch) bool {
        return !self.stopped.load(.acquire);
    }

    /// Waits for a call in flight, unless it's this one.
    pub fn stop(self: *Watch) void {
        if (self.stopped.swap(true, .acq_rel)) return;
        self.subscription.unsubscribe();
        self.handler.release();
    }

    pub fn free(self: *Watch) void {
        self.stop();
        allocator.destroy(self);
    }
};

var watches: host.Owned(Watch) = .{};

/// Released if it fails.
fn startWatch(loaded: *Loaded, kinds: Resources.Kinds, handler: Handler) error{Failed}!*Watch {
    const w = allocator.create(Watch) catch {
        handler.release();
        return error.Failed;
    };
    w.* = .{ .loaded = loaded, .kinds = kinds, .handler = handler };
    w.subscription = bus.subscribeUnscoped(w, Watch.fire) catch {
        allocator.destroy(w);
        handler.release();
        return error.Failed;
    };
    watches.add(w) catch {
        w.free();
        return error.Failed;
    };
    return w;
}

// Feeds

/// A plugin's feed. Kept till its owner's released, since its object can outlive `remove`.
pub const Feed = struct {
    loaded: *Loaded,
    removed: Atomic(bool) = .init(false),

    pub fn stop(self: *Feed) void {
        self.removed.store(true, .release);
    }

    pub fn free(self: *Feed) void {
        allocator.destroy(self);
    }

    fn report(self: *Feed, request: W.Resources.Request) void {
        if (self.removed.load(.acquire)) return;
        const e = entryOf(request, self.loaded.name);
        Resources.global.record(&e);
        bus.fire(.{&e});
    }
};

var feeds: host.Owned(Feed) = .{};

// Libraries

/// A plugin's library, for the Workbench's explorer. Kept till its owner's released.
pub const Library = struct {
    loaded: *Loaded,
    id: u64,
    library: W.Resources.Library,
    title: []u8,
    help: []u8,
    /// Bumped by `changed`, so the explorer lists it again
    generation: Atomic(u32) = .init(0),
    /// Set by `busy` while the plugin finds more behind
    finding: Atomic(bool) = .init(false),
    removed: Atomic(bool) = .init(false),
    /// One call at a time, and none once it's released
    calling: sync.Mutex = .{},

    pub fn going(self: *Library) bool {
        return !self.removed.load(.acquire);
    }

    /// Waits for a call under way.
    pub fn stop(self: *Library) void {
        if (self.removed.swap(true, .acq_rel)) return;
        self.calling.lock();
        defer self.calling.unlock();
        self.library.release();
    }

    pub fn free(self: *Library) void {
        self.stop();
        allocator.free(self.title);
        allocator.free(self.help);
        allocator.destroy(self);
    }

    fn hasId(self: *Library, id: u64) bool {
        return self.id == id;
    }
};

var libraries: host.Owned(Library) = .{};
var next_library: Atomic(u64) = .init(1);

/// A plugin reports what the game asks for, so Requests is worth showing.
pub fn anyFeed() bool {
    var found = false;
    feeds.visitAll(&found, struct {
        fn f(got: *bool, feed: *Feed) void {
            if (!feed.removed.load(.acquire)) got.* = true;
        }
    }.f);
    return found;
}

/// A plugin's added a library, so Explorer is worth showing.
pub fn anyLibrary() bool {
    var found = false;
    libraries.visitAll(&found, struct {
        fn f(got: *bool, l: *Library) void {
            if (l.going()) got.* = true;
        }
    }.f);
    return found;
}

/// A library as the explorer sees it.
pub const Shelf = struct {
    id: u64,
    title: []const u8,
    help: []const u8,
    /// The plugin's
    plugin: []const u8,
    generation: u32,
    /// The plugin's still finding more
    finding: bool,
};

/// An item, copied out of its library.
pub const Item = struct {
    path: []const u8,
    name: []const u8,
    kind: Resources.Kind,
    type: []const u8,
    size: u64,
    container: bool,
    previews: Resources.Previews = .{},
};

/// Every library going now, copied into `a`.
pub fn shelves(a: std.mem.Allocator) ![]Shelf {
    var out: std.ArrayList(Shelf) = .empty;
    const Ctx = struct { a: std.mem.Allocator, out: *std.ArrayList(Shelf), failed: bool = false };
    var ctx: Ctx = .{ .a = a, .out = &out };
    libraries.visitAll(&ctx, struct {
        fn f(c: *Ctx, l: *Library) void {
            if (!l.going()) return;
            const s: Shelf = .{
                .id = l.id,
                .title = c.a.dupe(u8, l.title) catch return fail(c),
                .help = c.a.dupe(u8, l.help) catch return fail(c),
                .plugin = c.a.dupe(u8, l.loaded.name) catch return fail(c),
                .generation = l.generation.load(.acquire),
                .finding = l.finding.load(.acquire),
            };
            c.out.append(c.a, s) catch fail(c);
        }

        fn fail(c: *Ctx) void {
            c.failed = true;
        }
    }.f);
    if (ctx.failed) return error.OutOfMemory;
    return out.toOwnedSlice(a);
}

/// Its files, or what's inside `inside`, copied into `a`. Blocks while the library looks.
pub fn listItems(a: std.mem.Allocator, id: u64, inside: ?[]const u8) ![]Item {
    const l, const held = libraries.leaseWhere(id, Library.hasId) orelse return error.Gone;
    defer held.end();
    l.calling.lock();
    defer l.calling.unlock();
    if (!l.going()) return error.Gone;
    const got = if (inside) |path| l.library.listInside(path) else l.library.listFiles();
    const items = got catch |err| return err;
    const out = try a.alloc(Item, items.len);
    for (items, out) |it, *o| o.* = .{
        .path = try a.dupe(u8, it.path),
        .name = try a.dupe(u8, it.name),
        .kind = kindOf(it.kind),
        .type = try a.dupe(u8, it.type),
        .size = it.size,
        .container = it.container,
        .previews = it.previews,
    };
    return out;
}

/// An item's bytes, at most `max`, copied into `a`. Blocks while the library reads.
pub fn readItem(a: std.mem.Allocator, id: u64, path: []const u8, max: u64) ![]u8 {
    const l, const held = libraries.leaseWhere(id, Library.hasId) orelse return error.Gone;
    defer held.end();
    l.calling.lock();
    defer l.calling.unlock();
    if (!l.going()) return error.Gone;
    const blob = l.library.read(path, max) catch |err| return err;
    if (blob.table == null) return &.{};
    defer blob.release();
    const bytes = blob.bytes();
    return a.dupe(u8, bytes[0..@intCast(@min(bytes.len, max))]);
}

/// An item's GPU texture, as its library hands it over. Blocks while the library looks.
pub fn textureOf(id: u64, path: []const u8) !W.Resources.Texture {
    const l, const held = libraries.leaseWhere(id, Library.hasId) orelse return error.Gone;
    defer held.end();
    l.calling.lock();
    defer l.calling.unlock();
    if (!l.going()) return error.Gone;
    return l.library.texture(path) catch |err| err;
}

pub const Found = struct { library: u64, path: []const u8 };

/// The item an id names, like a request's, from the first of `plugin`'s libraries that knows it, copied into
/// `a`. Blocks while they look.
pub fn itemOf(a: std.mem.Allocator, plugin: []const u8, id: *const Resources.Id) !Found {
    for (try shelves(a)) |shelf| {
        if (!std.mem.eql(u8, shelf.plugin, plugin)) continue;
        const l, const held = libraries.leaseWhere(shelf.id, Library.hasId) orelse continue;
        defer held.end();
        l.calling.lock();
        defer l.calling.unlock();
        if (!l.going()) continue;
        const path = l.library.pathOf(idOf(id)) catch continue;
        return .{ .library = shelf.id, .path = try a.dupe(u8, path) };
    }
    return error.NotFound;
}

// The area

pub const Impl = struct {
    pub fn addFeed(loaded: *Loaded) sal.Plain(Area, "addFeed") {
        const t = wraith.tablesOf(loaded) orelse return error.Failed;
        const f = allocator.create(Feed) catch return error.Failed;
        f.* = .{ .loaded = loaded };
        feeds.add(f) catch {
            allocator.destroy(f);
            return error.Failed;
        };
        return .init(f, t.resource_feed);
    }

    pub fn recent(_: *Loaded, kinds: W.Resources.Kinds, max: u32) []const W.Resources.Request {
        const a = scratch.begin();
        const n: usize = @min(max, max_recent);
        const entries = a.alloc(Resources.Entry, n) catch return &.{};
        const got = Resources.global.newest(kindsOf(kinds), entries);
        const ids = a.alloc(IdBuf, got.len) catch return &.{};
        const out = a.alloc(W.Resources.Request, got.len) catch return &.{};
        for (got, ids, out) |*e, *i, *o| o.* = requestOf(e, i);
        return out;
    }

    pub fn addWatch(loaded: *Loaded, kinds: W.Resources.Kinds, handler: Handler) sal.Plain(Area, "addWatch") {
        const t = wraith.tablesOf(loaded) orelse {
            handler.release();
            return error.Failed;
        };
        const w = try startWatch(loaded, kindsOf(kinds), handler);
        return .init(w, t.resource_watch);
    }

    pub fn addLibrary(loaded: *Loaded, library: W.Resources.Library) sal.Plain(Area, "addLibrary") {
        const t = wraith.tablesOf(loaded) orelse {
            library.release();
            return error.Failed;
        };
        // Laid out for this build's trait, if the plugin's was made for another
        const adapted = sal.host().adapt(W.Resources.Library, library);
        const info = adapted.describe();
        const l = allocator.create(Library) catch {
            adapted.release();
            return error.Failed;
        };
        const title = if (info.title.len > 0) info.title else loaded.name;
        l.* = .{
            .loaded = loaded,
            .id = next_library.fetchAdd(1, .monotonic),
            .library = adapted,
            .title = allocator.dupe(u8, title) catch &.{},
            .help = allocator.dupe(u8, info.help) catch &.{},
        };
        libraries.add(l) catch {
            l.free();
            return error.Failed;
        };
        return .init(l, t.resource_listing);
    }
};

pub const ListingImpl = struct {
    pub fn changed(l: *Library) void {
        _ = l.generation.fetchAdd(1, .release);
    }

    pub fn remove(l: *Library) void {
        l.stop();
    }

    pub fn busy(l: *Library, finding: bool) void {
        l.finding.store(finding, .release);
    }
};

pub const FeedImpl = struct {
    pub fn report(f: *Feed, request: W.Resources.Request) void {
        f.report(request);
    }

    pub fn remove(f: *Feed) void {
        f.stop();
    }
};

pub const WatchImpl = struct {
    pub fn cancel(w: *Watch) void {
        w.stop();
    }
};

const tests = struct {
    const testing = std.testing;
    const sdk = @import("wraith_sdk");

    const Heard = struct {
        count: u32 = 0,
        name: [64]u8 = undefined,
        name_len: usize = 0,
        source: [16]u8 = undefined,
        source_len: usize = 0,

        fn heard(self: *Heard, r: W.Resources.Request.salamander_raw) void {
            self.count += 1;
            const text = r.ids.get()[0].text.get();
            @memcpy(self.name[0..text.len], text);
            self.name_len = text.len;
            const source = r.source.get();
            @memcpy(self.source[0..source.len], source);
            self.source_len = source.len;
        }
    };

    test "a plugin's feed is kept and heard by other plugins' watches, by kind" {
        Resources.global.reset();
        defer Resources.global.reset();
        var game: Loaded = undefined;
        game.initForTest(testing.allocator, "unity");
        var game_gone = false;
        defer if (!game_gone) {
            game.deinitForTest();
            wraith.forget(&game);
        };
        var user: Loaded = undefined;
        user.initForTest(testing.allocator, "user");
        defer {
            user.deinitForTest();
            wraith.forget(&user);
        }

        sdk.Owner.attach(user.root());
        const theirs = sdk.wraith.root().?.resources();
        var assets: Heard = .{};
        var bundles: Heard = .{};
        const w = try theirs.addWatch(.{ .asset = true }, .init(&assets, Heard.heard));
        _ = try theirs.addWatch(.{ .bundle = true }, .init(&bundles, Heard.heard));
        sdk.Owner.detach();

        sdk.Owner.attach(game.root());
        const feed = try sdk.wraith.root().?.resources().addFeed();
        const asked: []const W.Resources.Id = &.{
            .{ .form = .key, .scope = "catalog", .text = "ui/hero_icon" },
            .{ .form = .name, .scope = "chars.bundle", .text = "Hero" },
        };
        feed.report(.{ .kind = .asset, .ids = asked, .type = "Sprite", .outcome = .loaded });
        feed.report(.{ .kind = .asset, .ids = asked, .type = "Sprite", .outcome = .loaded });
        feed.report(.{ .kind = .bundle, .ids = &.{.{ .form = .path, .text = "aa/chars.bundle" }} });
        sdk.Owner.detach();

        try testing.expectEqual(2, assets.count);
        try testing.expectEqualStrings("ui/hero_icon", assets.name[0..assets.name_len]);
        try testing.expectEqualStrings("unity", assets.source[0..assets.source_len]);
        try testing.expectEqual(1, bundles.count);

        sdk.Owner.attach(user.root());
        defer sdk.Owner.detach();
        // Repeats add up into one
        const got = theirs.recent(.{ .asset = true, .bundle = true }, 10);
        try testing.expectEqual(2, got.len);
        try testing.expectEqual(2, got[0].count);
        try testing.expectEqual(2, got[0].ids.len);
        try testing.expectEqualStrings("Hero", got[0].ids[1].text);
        try testing.expectEqualStrings("chars.bundle", got[0].ids[1].scope);
        try testing.expectEqualStrings("Sprite", got[0].type);
        try testing.expectEqual(.bundle, got[1].kind);
        try testing.expectEqual(1, theirs.recent(.{ .bundle = true }, 10).len);

        // A cancelled watch hears nothing more, and a gone plugin's feed reports nothing
        w.cancel();
        game.deinitForTest();
        wraith.forget(&game);
        game_gone = true;
        feed.report(.{ .kind = .asset, .ids = asked });
        try testing.expectEqual(2, assets.count);
        try testing.expectEqual(2, theirs.recent(.{ .asset = true, .bundle = true }, 10).len);
    }
};

const library_tests = struct {
    const testing = std.testing;
    const sdk = @import("wraith_sdk");
    const L = W.Resources.Library;

    const Bundles = struct {
        lists: u32 = 0,

        pub fn describe(_: *Bundles) W.Resources.LibraryInfo {
            return .{ .title = "Bundles", .help = "" };
        }

        pub fn listFiles(self: *Bundles) sal.Plain(L, "listFiles") {
            self.lists += 1;
            return &.{
                .{ .path = "StreamingAssets/aa/chars.bundle", .kind = .bundle, .size = 1024, .container = true },
                .{ .path = "resources.assets", .kind = .file, .container = true },
            };
        }

        pub fn listInside(_: *Bundles, path: []const u8) sal.Plain(L, "listInside") {
            if (!std.mem.eql(u8, path, "StreamingAssets/aa/chars.bundle")) return error.NotFound;
            return &.{.{ .path = "StreamingAssets/aa/chars.bundle/7", .name = "Hero", .kind = .asset, .type = "Texture2D", .size = 64, .previews = .{ .texture = true } }};
        }

        pub fn read(_: *Bundles, _: []const u8, _: u64) sal.Plain(L, "read") {
            return sal.blobs.copy("UnityFS\x00") catch error.Failed;
        }

        pub fn texture(_: *Bundles, path: []const u8) sal.Plain(L, "texture") {
            if (!std.mem.endsWith(u8, path, "/7")) return error.NotFound;
            return .{ .api = .opengl, .handle = 3, .state = 0, .format = 0, .width = 64, .height = 32, .mips = 7, .crop_x = 0, .crop_y = 0, .crop_width = 0, .crop_height = 0 };
        }

        pub fn pathOf(_: *Bundles, id: W.Resources.Id) sal.Plain(L, "pathOf") {
            if (!std.mem.eql(u8, id.text, "Hero")) return error.NotFound;
            return "StreamingAssets/aa/chars.bundle/7";
        }
    };

    test "a plugin's library is listed, looked inside and read, till it's removed" {
        var game: Loaded = undefined;
        game.initForTest(testing.allocator, "unity");
        defer {
            game.deinitForTest();
            wraith.forget(&game);
        }
        var bundles: Bundles = .{};
        sdk.Owner.attach(game.root());
        const listing = try sdk.wraith.root().?.resources().addLibrary(.init(&bundles, sal.implement(L, Bundles)));
        sdk.Owner.detach();

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const all = try shelves(a);
        try testing.expectEqual(1, all.len);
        try testing.expectEqualStrings("Bundles", all[0].title);
        try testing.expectEqualStrings("unity", all[0].plugin);
        const id = all[0].id;

        const files = try listItems(a, id, null);
        try testing.expectEqual(2, files.len);
        try testing.expectEqual(.bundle, files[0].kind);
        try testing.expectEqual(1024, files[0].size);
        const inside = try listItems(a, id, files[0].path);
        try testing.expectEqualStrings("Hero", inside[0].name);
        try testing.expectEqualStrings("Texture2D", inside[0].type);
        try testing.expect(inside[0].previews.texture and !files[0].previews.texture);
        try testing.expectError(error.NotFound, listItems(a, id, "nowhere"));
        try testing.expectEqualStrings("Unity", try readItem(a, id, files[0].path, 5));
        try testing.expectEqual(32, (try textureOf(id, inside[0].path)).height);
        try testing.expectError(error.NotFound, textureOf(id, files[0].path));
        // A request's id, by the plugin that reported it
        const found = try itemOf(a, "unity", &.init(.name, "chars", "Hero", 0));
        try testing.expectEqual(id, found.library);
        try testing.expectEqualStrings(inside[0].path, found.path);
        try testing.expectError(error.NotFound, itemOf(a, "unity", &.init(.name, "", "Villain", 0)));
        try testing.expectError(error.NotFound, itemOf(a, "unreal", &.init(.name, "chars", "Hero", 0)));

        // Changed, it's listed again; removed, it's gone
        sdk.Owner.attach(game.root());
        listing.changed();
        sdk.Owner.detach();
        try testing.expectEqual(all[0].generation + 1, (try shelves(a))[0].generation);
        // Busy finding more, then done
        try testing.expect(!all[0].finding);
        sdk.Owner.attach(game.root());
        listing.busy(true);
        sdk.Owner.detach();
        try testing.expect((try shelves(a))[0].finding);
        sdk.Owner.attach(game.root());
        listing.busy(false);
        sdk.Owner.detach();
        try testing.expect(!(try shelves(a))[0].finding);
        sdk.Owner.attach(game.root());
        listing.remove();
        sdk.Owner.detach();
        try testing.expectEqual(0, (try shelves(a)).len);
        try testing.expectError(error.Gone, listItems(a, id, null));
        try testing.expectEqual(1, bundles.lists);
    }
};

test {
    _ = tests;
    _ = library_tests;
}
