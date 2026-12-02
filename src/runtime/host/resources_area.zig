//! The `Resources` area: plugins report what the game asks for through feeds, kept in
//! `Resources.global` and heard by watches, any plugin's.

const std = @import("std");
const core = @import("wraith_core");
const Atomic = @import("tuft_arch").atomic.Value;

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
    for (e.idList(), ids[0..e.id_count]) |*id, *out| out.* = .{
        .form = switch (id.form) {
            inline else => |t| @field(W.Resources.IdForm, @tagName(t)),
        },
        .scope = id.scope.message(),
        .text = id.text.message(),
        .value = id.value,
    };
    return .{
        .kind = switch (e.kind) {
            inline else => |t| @field(W.Resources.Kind, @tagName(t)),
        },
        .ids = ids[0..e.id_count],
        .type = e.type.message(),
        .outcome = switch (e.outcome) {
            inline else => |t| @field(W.Resources.Outcome, @tagName(t)),
        },
        .source = e.source.message(),
        .thread = e.thread,
        .time_ms = e.time_ns / std.time.ns_per_ms,
        .count = e.count,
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

test {
    _ = tests;
}
