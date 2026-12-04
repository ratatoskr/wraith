//! The `Scene` area: plugins putting the game's things in `scene`, theirs till they go. Any thread.

const std = @import("std");

const api = @import("wraith_api");
const core = @import("wraith_core");
const math = @import("tuft_math");

const Scene = @import("../scene/Scene.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;
const OnGone = @import("Owned.zig").OnGone;
const Owner = @import("tuft_event").Owner;
const sync = @import("tuft_sys").sync;

const W = api.wraith;
const C = Scene.components;
pub const Area = W.Scene;

const log = core.log.scoped(.wraith_runtime);

/// The one scene, for systems to read and plugins to fill. Null till `start`.
pub var scene: ?*Scene = null;

/// With the runtime. Systems' tables can be added once it's started.
pub fn start(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    const s = try allocator.create(Scene);
    errdefer allocator.destroy(s);
    try s.init(allocator);
    scene = s;
}

/// Once nothing reads or writes it.
pub fn stop(allocator: std.mem.Allocator) void {
    const s = scene orelse return;
    scene = null;
    s.deinit();
    allocator.destroy(s);
    actions_lock.lock();
    defer actions_lock.unlock();
    for (actions.items) |*a| a.release();
    actions.deinit(core.heap.main);
    actions = .empty;
    names_lock.lock();
    defer names_lock.unlock();
    var it = names.valueIterator();
    while (it.next()) |n| core.heap.main.free(n.*);
    names.deinit(core.heap.main);
    names = .empty;
}

/// Each render frame.
pub fn advance() void {
    if (scene) |s| s.advance();
}

var cleanup: OnGone(.closing, ownerGone) = .{};

fn ownerGone(owner: *Owner) void {
    if (scene) |s| s.forget(@intFromPtr(owner));
    {
        names_lock.lock();
        defer names_lock.unlock();
        if (names.fetchRemove(@intFromPtr(owner))) |kv| core.heap.main.free(kv.value);
    }
    actions_lock.lock();
    defer actions_lock.unlock();
    var i: usize = 0;
    while (i < actions.items.len) {
        if (actions.items[i].owner != @intFromPtr(owner)) {
            i += 1;
            continue;
        }
        actions.items[i].release();
        _ = actions.swapRemove(i);
    }
}

/// What a plugin does when the player asks, for its entities with a kind of component.
const Actions = struct {
    owner: usize,
    kind: W.Scene.ComponentKind,
    add: ?W.Scene.Add = null,
    rename: ?W.Scene.Rename = null,
    show: ?W.Scene.Show = null,

    fn release(a: *Actions) void {
        if (a.add) |f| f.release();
        if (a.rename) |f| f.release();
        if (a.show) |f| f.release();
        a.add = null;
        a.rename = null;
        a.show = null;
    }
};

/// Called under it, so a plugin's gone only once none are running. They mustn't call `handle`.
var actions_lock: sync.Mutex = .{};
var actions: std.ArrayList(Actions) = .empty;

fn actionsOf(owner: usize, kind: W.Scene.ComponentKind) ?*Actions {
    for (actions.items) |*a| if (a.owner == owner and a.kind == kind) return a;
    return null;
}

/// Which of the player's asks `owner` handles for its entities with a `kind` component.
pub const Has = struct { add: bool = false, rename: bool = false, show: bool = false };

pub fn has(owner: usize, kind: W.Scene.ComponentKind) Has {
    actions_lock.lock();
    defer actions_lock.unlock();
    const a = actionsOf(owner, kind) orelse return .{};
    return .{ .add = a.add != null, .rename = a.rename != null, .show = a.show != null };
}

/// Asks `owner` for a new entity with a `kind` component. Render thread.
pub fn add(owner: usize, kind: W.Scene.ComponentKind) void {
    actions_lock.lock();
    defer actions_lock.unlock();
    const a = actionsOf(owner, kind) orelse return;
    if (a.add) |f| f.invoke(.{});
}

/// Asks `e`'s plugin to rename it, as one with a `kind` component. Render thread.
pub fn rename(e: Scene.Entity, kind: W.Scene.ComponentKind, name: []const u8) void {
    actions_lock.lock();
    defer actions_lock.unlock();
    const a = actionsOf(e.owner, kind) orelse return;
    if (a.rename) |f| f.invoke(.{ idOf(e), name });
}

/// Asks `e`'s plugin to put it in use, or for key 0, the game's own. Render thread.
pub fn show(e: Scene.Entity, kind: W.Scene.ComponentKind) void {
    actions_lock.lock();
    defer actions_lock.unlock();
    const a = actionsOf(e.owner, kind) orelse return;
    if (a.show) |f| f.invoke(.{idOf(e)});
}

/// As the plugin knows it.
fn idOf(e: Scene.Entity) W.Scene.Id {
    return .{ .kind = switch (e.kind) {
        inline else => |k| @field(W.Scene.Kind, @tagName(k)),
    }, .key = e.id };
}

/// Null for one from a newer API this Wraith doesn't know.
fn kindOf(k: W.Scene.Kind) ?Scene.Kind {
    return switch (k) {
        _ => null,
        inline else => |known| @field(Scene.Kind, @tagName(known)),
    };
}

/// Plugins' names by owner, copied for diagnostics. Under `names_lock`.
var names_lock: sync.RwLock = .{};
var names: std.AutoHashMapUnmanaged(usize, []u8) = .empty;

fn keepName(loaded: *Loaded) void {
    const owner = @intFromPtr(&loaded.owner);
    {
        names_lock.lockShared();
        defer names_lock.unlockShared();
        if (names.contains(owner)) return;
    }
    const copy = core.heap.main.dupe(u8, loaded.displayName()) catch return;
    names_lock.lock();
    defer names_lock.unlock();
    const got = names.getOrPut(core.heap.main, owner) catch return core.heap.main.free(copy);
    if (got.found_existing) return core.heap.main.free(copy);
    got.value_ptr.* = copy;
}

/// The name of the plugin with entities at `owner`, copied into `buf`. Any thread.
pub fn pluginName(owner: usize, buf: []u8) []const u8 {
    names_lock.lockShared();
    defer names_lock.unlockShared();
    const name = names.get(owner) orelse return std.fmt.bufPrint(buf, "{x}", .{owner}) catch "?";
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    return buf[0..n];
}

/// The scene, its entity `id`, and a lease so it's cleaned up once the plugin goes. Null if either's going.
fn entityOf(loaded: *Loaded, id: W.Scene.Id) ?struct { *Scene, Scene.Entity, Owner.Lease } {
    const s = scene orelse return null;
    const kind = kindOf(id.kind) orelse return null;
    const lease = cleanup.lease(&loaded.owner) orelse return null;
    keepName(loaded);
    return .{ s, .{ .owner = @intFromPtr(&loaded.owner), .kind = kind, .id = id.key }, lease };
}

comptime {
    // `set` takes a plugin's bones as Wraith's own
    const P = W.Scene.Bone;
    const B = C.Bone;
    if (@sizeOf(P) != @sizeOf(B) or @offsetOf(P, "name") != @offsetOf(B, "name") or @offsetOf(P, "friendly") != @offsetOf(B, "friendly") or @offsetOf(P, "parent") != @offsetOf(B, "parent"))
        @compileError("Scene.Bone and the scene's Bone differ");
    // And their rest poses as its own
    const T = W.Posing.Transform;
    const R = C.RestBone;
    if (@sizeOf(T) != @sizeOf(R) or @offsetOf(T, "position") != @offsetOf(R, "position") or @offsetOf(T, "rotation") != @offsetOf(R, "rotation") or @offsetOf(T, "scale") != @offsetOf(R, "scale"))
        @compileError("Posing.Transform and the scene's RestBone differ");
}

pub const Impl = struct {
    pub fn set(loaded: *Loaded, entity: W.Scene.Id, component: W.Scene.Component) void {
        const s, const e, const lease = entityOf(loaded, entity) orelse return;
        defer lease.end();
        const result = switch (component) {
            .name => |text| s.set(C.Name, &s.name, e, .{ .text = text }),
            .parent => |id| s.set(C.Parent, &s.parent, e, .{ .kind = kindOf(id.kind) orelse return, .id = id.key }),
            .transform => |m| s.set(C.Transform, &s.transform, e, .{ .world = m }),
            .friendly => |text| s.set(C.Friendly, &s.friendly, e, .{ .text = text }),
            // The same fields: a name, a friendly name, then a parent
            .skeleton => |bones| s.set(C.Skeleton, &s.skeleton, e, .{ .bones = @ptrCast(bones) }),
            .attachment => |bone| s.set(C.Attachment, &s.attachment, e, .{ .bone = bone }),
            .camera => |cam| s.set(C.Camera, &s.camera, e, .{ .projection = cam.projection, .fov = cam.fov, .near = cam.near, .far = cam.far }),
            // The same fields, a name, a mesh then a toggle
            .shapes => |list| s.set(C.Shapes, &s.shapes, e, .{ .shapes = @ptrCast(list) }),
            // The same fields: a position, a rotation, then a scale
            .rest => |list| s.set(C.Rest, &s.rest, e, .{ .locals = @ptrCast(list) }),
        };
        result catch log.warn("Out of memory for a plugin's scene", .{});
    }

    pub fn clear(loaded: *Loaded, entity: W.Scene.Id, kind: W.Scene.ComponentKind) void {
        const s, const e, const lease = entityOf(loaded, entity) orelse return;
        defer lease.end();
        switch (kind) {
            .name => s.clear(C.Name, &s.name, e),
            .parent => s.clear(C.Parent, &s.parent, e),
            .transform => s.clear(C.Transform, &s.transform, e),
            .skeleton => s.clear(C.Skeleton, &s.skeleton, e),
            .attachment => s.clear(C.Attachment, &s.attachment, e),
            .camera => s.clear(C.Camera, &s.camera, e),
            .shapes => s.clear(C.Shapes, &s.shapes, e),
            .friendly => s.clear(C.Friendly, &s.friendly, e),
            .rest => s.clear(C.Rest, &s.rest, e),
            // One from a newer API this Wraith doesn't know
            _ => {},
        }
    }

    pub fn place(loaded: *Loaded, entity: W.Scene.Id, to_world: *W.Mat4) bool {
        const s, const e, const lease = entityOf(loaded, entity) orelse return false;
        defer lease.end();
        return s.place(e, to_world);
    }

    pub fn remove(loaded: *Loaded, entity: W.Scene.Id) void {
        const s, const e, const lease = entityOf(loaded, entity) orelse return;
        defer lease.end();
        s.remove(e);
    }

    pub fn handle(loaded: *Loaded, kind: W.Scene.ComponentKind, add_: ?W.Scene.Add, rename_: ?W.Scene.Rename, show_: ?W.Scene.Show) void {
        var a: Actions = .{ .owner = @intFromPtr(&loaded.owner), .kind = kind, .add = add_, .rename = rename_, .show = show_ };
        const lease = cleanup.lease(&loaded.owner) orelse return a.release();
        defer lease.end();
        actions_lock.lock();
        defer actions_lock.unlock();
        if (actionsOf(a.owner, kind)) |old| {
            old.release();
            old.* = a;
            return;
        }
        actions.append(core.heap.main, a) catch {
            a.release();
            log.warn("Out of memory for a plugin's scene actions", .{});
        };
    }
};

comptime {
    // `set` hands the API's bones on as the scene's
    std.debug.assert(@sizeOf(W.Scene.Bone) == @sizeOf(C.Bone));
    std.debug.assert(@offsetOf(W.Scene.Bone, "name") == @offsetOf(C.Bone, "name"));
    std.debug.assert(@offsetOf(W.Scene.Bone, "parent") == @offsetOf(C.Bone, "parent"));
    std.debug.assert(@sizeOf(W.Scene.Shape) == @sizeOf(C.Shape));
    for (.{ "name", "mesh", "toggle" }) |f| std.debug.assert(@offsetOf(W.Scene.Shape, f) == @offsetOf(C.Shape, f));
}

test "a plugin's entities go as it does" {
    const testing = std.testing;
    try start(testing.allocator);
    defer stop(testing.allocator);
    var game: Loaded = undefined;
    game.initForTest(testing.allocator, "kai");
    const van_id: W.Scene.Id = .{ .kind = .character, .key = 1 };
    const sword: W.Scene.Id = .{ .kind = .object, .key = 1 };
    Impl.set(&game, van_id, .{ .name = "Van" });
    Impl.set(&game, sword, .{ .parent = van_id });
    Impl.set(&game, sword, .{ .attachment = "hand_R" });
    const s = scene.?;
    const van: Scene.Entity = .{ .owner = @intFromPtr(&game.owner), .kind = .character, .id = 1 };
    // The same key, but a different kind, so a different entity
    try testing.expectEqual(2, s.name.count() + s.parent.count());
    {
        const v = s.view();
        defer v.end();
        try testing.expectEqualStrings("Van", v.get(C.Name, &s.name, van).?.value.text);
    }
    game.deinitForTest();
    try testing.expectEqual(0, s.name.count());
    try testing.expectEqual(0, s.attachment.count());
}

test "rest poses are taken as plugins send them" {
    const testing = std.testing;
    try start(testing.allocator);
    defer stop(testing.allocator);
    var game: Loaded = undefined;
    game.initForTest(testing.allocator, "kai");
    defer game.deinitForTest();
    const id: W.Scene.Id = .{ .kind = .character, .key = 1 };
    const rest = [_]W.Posing.Transform{.{ .position = .init(1, 2, 3), .rotation = .init(0, 0, 0.6, 0.8), .scale = .init(2, 2, 2) }};
    Impl.set(&game, id, .{ .rest = &rest });
    const s = scene.?;
    const v = s.view();
    defer v.end();
    const got = v.get(C.Rest, &s.rest, .{ .owner = @intFromPtr(&game.owner), .kind = .character, .id = 1 }).?.value.locals;
    try testing.expectEqual(1, got.len);
    try testing.expectEqual(math.Vec3.init(1, 2, 3), got[0].position);
    try testing.expectEqual(math.Quat.init(0, 0, 0.6, 0.8), got[0].rotation);
    try testing.expectEqual(math.Vec3.init(2, 2, 2), got[0].scale);
}

test "the player's asks go to the plugin that handles them, till it's gone" {
    const testing = std.testing;
    try start(testing.allocator);
    defer stop(testing.allocator);
    var game: Loaded = undefined;
    game.initForTest(testing.allocator, "kai");
    const owner = @intFromPtr(&game.owner);
    const Asked = struct {
        shown: u64 = 0,
        fn onShow(self: *@This(), id: W.Scene.Id) void {
            self.shown = id.key;
        }
    };
    var asked: Asked = .{};
    Impl.handle(&game, .camera, null, null, W.Scene.Show.init(&asked, Asked.onShow));
    try testing.expectEqual(Has{ .show = true }, has(owner, .camera));
    try testing.expectEqual(Has{}, has(owner, .skeleton));
    show(.{ .owner = owner, .kind = .camera, .id = 7 }, .camera);
    try testing.expectEqual(7, asked.shown);
    game.deinitForTest();
    try testing.expectEqual(Has{}, has(owner, .camera));
}

test "any entity can be moved, and named friendly, without posing" {
    const testing = std.testing;
    try start(testing.allocator);
    defer stop(testing.allocator);
    var game: Loaded = undefined;
    game.initForTest(testing.allocator, "kai");
    defer game.deinitForTest();
    const barrel: W.Scene.Id = .{ .kind = .object, .key = 3 };
    Impl.set(&game, barrel, .{ .name = "prop_barrel_03" });
    Impl.set(&game, barrel, .{ .friendly = "Barrel" });
    const s = scene.?;
    const e: Scene.Entity = .{ .owner = @intFromPtr(&game.owner), .kind = .object, .id = 3 };
    {
        const v = s.view();
        defer v.end();
        try testing.expectEqualStrings("Barrel", v.get(C.Friendly, &s.friendly, e).?.value.text);
    }
    // Where the game has it, then a step up
    var to_world = math.Mat4.translation(.init(2, 0, 0));
    try testing.expect(!Impl.place(&game, barrel, &to_world));
    try testing.expect(s.gamePlacement(e) != null);
    s.setPlacement(e, .{ .position = .init(0, 1, 0) });
    try testing.expect(Impl.place(&game, barrel, &to_world));
    try testing.expect(to_world.getTranslation().approxEql(.init(2, 1, 0), 1e-5));
    Impl.clear(&game, barrel, .friendly);
    try testing.expectEqual(0, s.friendly.count());
}
