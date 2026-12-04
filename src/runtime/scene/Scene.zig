//! What's in the game, as an ECS: entities, and a `Table` per component type, shared ones here and
//! systems' own from `add`. Values are immutable, so readers never wait; a `View` pins its epoch. An
//! entity goes when removed, with its plugin, or after `stale_frames` of the plugin's without being
//! set, cameras and the rest counted apart. Any thread, `advance` on the render thread.

const Scene = @This();

const std = @import("std");
const sync = @import("tuft_sys").sync;
const Atomic = @import("tuft_arch").atomic.Value;
const Mat4 = @import("tuft_math").Mat4;

pub const components = @import("components.zig");
pub const Entity = @import("Table.zig").Entity;
pub const Kind = @import("Table.zig").Kind;
pub const Table = @import("Table.zig").Table;
pub const Stats = @import("Table.zig").Stats;
pub const Undo = @import("Undo.zig");
pub const Live = @import("Live.zig").Live;
pub const kept = @import("kept.zig");
pub const Kept = kept.Kept;
const transforms = @import("transform.zig");
const api = @import("wraith_api");
pub const Local = transforms.Local;

/// Frames its plugin sets something in, before an entity it's stopped setting goes.
pub const stale_frames = 120;
/// Frames between looks for stale entities.
const expire_every = 30;

allocator: std.mem.Allocator,
/// Edits to undoable tables, a step per `snapshot`.
undo: Undo,
/// Goes up each frame. Changes retire values into the epoch they're made in.
epoch: Atomic(u64) = .init(1),

name: Table(components.Name),
friendly: Table(components.Friendly),
/// The player's moves of what plugins let them move, any kind, from where the game has them.
placements: kept.Typed(api.wraith.Scene.Placement),
/// Where the game has each movable entity this frame, before the player's move.
game_placed: Live(Mat4),
parent: Table(components.Parent),
transform: Table(components.Transform),
skeleton: Table(components.Skeleton),
attachment: Table(components.Attachment),
camera: Table(components.Camera),
shapes: Table(components.Shapes),
rest: Table(components.Rest),

/// Every table, so removing an entity reaches them all. Under `tables_lock`.
tables_lock: sync.RwLock = .{},
tables: std.ArrayList(AnyTable) = .empty,
/// The player's components, every type. Under `tables_lock`.
kepts: std.ArrayList(*Kept) = .empty,

/// The epochs views are open in, and how many in each. Under `views_lock`.
views_lock: sync.Mutex = .{},
views: std.AutoArrayHashMapUnmanaged(u64, u32) = .empty,

/// When each entity was last set, in its plugin's own frames, and each plugin's. Under `life_lock`.
life_lock: sync.Mutex = .{},
seen: std.AutoHashMapUnmanaged(Entity, u64) = .empty,
plugins: std.AutoHashMapUnmanaged(usize, Plugin) = .empty,

const Plugin = struct {
    /// Frames it's set something in, by `group`
    frames: [2]u64 = @splat(0),
    /// Whether it has this frame
    busy: [2]bool = @splat(false),

    fn group(e: Entity) usize {
        return if (e.kind == .camera) 0 else 1;
    }
};

/// A table of any type, for what every table does.
pub const AnyTable = struct {
    ctx: *anyopaque,
    /// Its component type's, like "Transform"
    name: []const u8,
    remove: *const fn (ctx: *anyopaque, e: Entity, epoch: u64) void,
    forget: *const fn (ctx: *anyopaque, owner: usize, epoch: u64) void,
    reclaim: *const fn (ctx: *anyopaque, oldest: u64) void,
    stats: *const fn (ctx: *anyopaque) Stats,
    entities: *const fn (ctx: *anyopaque, a: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void,
    /// `e`'s generation and value in a few words. Through an open view
    describe: *const fn (ctx: *anyopaque, e: Entity, buf: []u8) ?Described,

    pub fn of(comptime T: type, t: *Table(T)) AnyTable {
        const Fns = struct {
            fn remove(ctx: *anyopaque, e: Entity, epoch: u64) void {
                as(ctx).remove(e, epoch);
            }
            fn forget(ctx: *anyopaque, owner: usize, epoch: u64) void {
                as(ctx).forget(owner, epoch);
            }
            fn reclaim(ctx: *anyopaque, oldest: u64) void {
                as(ctx).reclaim(oldest);
            }
            fn stats(ctx: *anyopaque) Stats {
                return as(ctx).stats();
            }
            fn entities(ctx: *anyopaque, a: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
                return as(ctx).entities(a, out);
            }
            fn describe(ctx: *anyopaque, e: Entity, buf: []u8) ?Described {
                const got = as(ctx).get(e) orelse return null;
                return .{ .generation = got.generation, .text = components.summarize(T, got.value, buf) };
            }
            fn as(ctx: *anyopaque) *Table(T) {
                return @ptrCast(@alignCast(ctx));
            }
        };
        return .{ .ctx = t, .name = typeName(T), .remove = Fns.remove, .forget = Fns.forget, .reclaim = Fns.reclaim, .stats = Fns.stats, .entities = Fns.entities, .describe = Fns.describe };
    }
};

pub const Described = struct { generation: u64, text: []const u8 };

/// A live table as any table, so its values go with their entities too.
pub fn anyLive(comptime T: type, t: *Live(T), name: []const u8) AnyTable {
    const Fns = struct {
        fn remove(ctx: *anyopaque, e: Entity, _: u64) void {
            as(ctx).remove(e);
        }
        fn forget(ctx: *anyopaque, owner: usize, _: u64) void {
            as(ctx).forget(owner);
        }
        fn reclaim(_: *anyopaque, _: u64) void {}
        fn stats(ctx: *anyopaque) Stats {
            return as(ctx).stats();
        }
        fn entities(ctx: *anyopaque, a: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
            return as(ctx).entities(a, out);
        }
        fn describe(ctx: *anyopaque, e: Entity, buf: []u8) ?Described {
            const got = as(ctx).describe(e, buf) orelse return null;
            return .{ .generation = got.generation, .text = got.text };
        }
        fn as(ctx: *anyopaque) *Live(T) {
            return @ptrCast(@alignCast(ctx));
        }
    };
    return .{ .ctx = t, .name = name, .remove = Fns.remove, .forget = Fns.forget, .reclaim = Fns.reclaim, .stats = Fns.stats, .entities = Fns.entities, .describe = Fns.describe };
}

/// The last part of `T`'s name, like "Transform".
pub fn typeName(comptime T: type) []const u8 {
    const full = @typeName(T);
    return full[if (std.mem.lastIndexOfScalar(u8, full, '.')) |i| i + 1 else 0..];
}

/// Where it'll stay, since its tables are registered by address.
pub fn init(self: *Scene, allocator: std.mem.Allocator) error{OutOfMemory}!void {
    self.* = .{
        .allocator = allocator,
        .undo = .init(allocator),
        .name = .init(allocator),
        .parent = .init(allocator),
        .transform = .init(allocator),
        .skeleton = .init(allocator),
        .attachment = .init(allocator),
        .camera = .init(allocator),
        .shapes = .init(allocator),
        .rest = .init(allocator),
        .friendly = .init(allocator),
        .placements = .init(allocator, "Wraith.Scene.Placement"),
        .game_placed = .init(allocator),
    };
    errdefer self.tables.deinit(allocator);
    try self.add(components.Name, &self.name);
    try self.add(components.Parent, &self.parent);
    try self.add(components.Transform, &self.transform);
    try self.add(components.Skeleton, &self.skeleton);
    try self.add(components.Attachment, &self.attachment);
    try self.add(components.Camera, &self.camera);
    try self.add(components.Shapes, &self.shapes);
    try self.add(components.Rest, &self.rest);
    try self.add(components.Friendly, &self.friendly);
    try self.keep(&self.placements.kept);
    try self.addLive(Mat4, &self.game_placed, "Game placements");
}

/// Once nothing reads or writes it. Systems' own tables are theirs to deinit.
pub fn deinit(self: *Scene) void {
    self.name.deinit();
    self.parent.deinit();
    self.transform.deinit();
    self.skeleton.deinit();
    self.attachment.deinit();
    self.camera.deinit();
    self.shapes.deinit();
    self.rest.deinit();
    self.friendly.deinit();
    self.placements.deinit();
    self.game_placed.deinit();
    self.undo.deinit();
    self.tables.deinit(self.allocator);
    self.kepts.deinit(self.allocator);
    self.views.deinit(self.allocator);
    self.seen.deinit(self.allocator);
    self.plugins.deinit(self.allocator);
}

/// A system's own component type. `drop` it before the table goes.
pub fn add(self: *Scene, comptime T: type, t: *Table(T)) error{OutOfMemory}!void {
    self.tables_lock.lock();
    defer self.tables_lock.unlock();
    try self.tables.append(self.allocator, .of(T, t));
}

/// A system's live component, like posed bones. `drop` it before it goes.
pub fn addLive(self: *Scene, comptime T: type, t: *Live(T), name: []const u8) error{OutOfMemory}!void {
    self.tables_lock.lock();
    defer self.tables_lock.unlock();
    try self.tables.append(self.allocator, anyLive(T, t, name));
}

pub fn drop(self: *Scene, t: *anyopaque) void {
    self.undo.forgetTable(t);
    self.tables_lock.lock();
    defer self.tables_lock.unlock();
    for (self.kepts.items, 0..) |k, i| if (@as(*anyopaque, &k.table) == t) {
        _ = self.kepts.orderedRemove(i);
        break;
    };
    for (self.tables.items, 0..) |a, i| if (a.ctx == t) {
        _ = self.tables.orderedRemove(i);
        return;
    };
}

/// A type of the player's components. `drop` its table before it goes.
pub fn keep(self: *Scene, k: *Kept) error{OutOfMemory}!void {
    self.tables_lock.lock();
    defer self.tables_lock.unlock();
    try self.kepts.ensureUnusedCapacity(self.allocator, 1);
    var any: AnyTable = .of(kept.Bag, &k.table);
    any.name = k.type.shortName();
    try self.tables.append(self.allocator, any);
    self.kepts.appendAssumeCapacity(k);
}

/// The kept type with the hash of `name`'s, if one's been kept.
pub fn keptType(self: *Scene, hash: u64) ?*Kept {
    self.tables_lock.lockShared();
    defer self.tables_lock.unlockShared();
    for (self.kepts.items) |k| if (k.type.hash == hash) return k;
    return null;
}

/// The kept types, copied so they can be used without the lock.
fn keptTypes(self: *Scene, buf: []*Kept) []*Kept {
    self.tables_lock.lockShared();
    defer self.tables_lock.unlockShared();
    const n = @min(buf.len, self.kepts.items.len);
    @memcpy(buf[0..n], self.kepts.items[0..n]);
    return buf[0..n];
}

const max_kept = 32;

/// Whether the player's edited `e`, in what a reset takes off.
pub fn hasEdits(self: *Scene, e: Entity) bool {
    var buf: [max_kept]*Kept = undefined;
    for (self.keptTypes(&buf)) |k| if (k.type.saved and k.has(self, e)) return true;
    return false;
}

/// Every edit of `e`'s a reset takes off, undoably.
pub fn clearEdits(self: *Scene, e: Entity) void {
    var buf: [max_kept]*Kept = undefined;
    for (self.keptTypes(&buf)) |k| if (k.type.saved) k.clear(self, e);
}

/// `e`'s edits as JSON in `a`, an object by type name then key. Null for none.
pub fn saveEdits(self: *Scene, e: Entity, a: std.mem.Allocator) error{OutOfMemory}!?std.json.Value {
    var buf: [max_kept]*Kept = undefined;
    var out: std.json.ObjectMap = .empty;
    for (self.keptTypes(&buf)) |k| if (k.type.saved) {
        if (try k.save(self, e, a)) |v| try out.put(a, k.type.name, v);
    };
    return if (out.count() == 0) null else .{ .object = out };
}

/// `saved`, like `saveEdits` gives, in place of `e`'s edits, undoably. Types not kept are left out.
pub fn loadEdits(self: *Scene, e: Entity, saved: std.json.Value) error{OutOfMemory}!void {
    var buf: [max_kept]*Kept = undefined;
    const object = switch (saved) {
        .object => |o| o,
        else => return self.clearEdits(e),
    };
    for (self.keptTypes(&buf)) |k| if (k.type.saved) {
        if (object.get(k.type.name)) |v| try k.load(self, e, v) else k.clear(self, e);
    };
}

/// Gives `e` a value in `table`. Undoable tables journal it.
pub fn set(self: *Scene, comptime T: type, table: *Table(T), e: Entity, value: T) error{OutOfMemory}!void {
    if (table.undoable) self.undo.record(self, T, table, e);
    return self.setQuiet(T, table, e, value);
}

/// Like `set`, but never kept for undo, for a system keeping its own component current.
pub fn setQuiet(self: *Scene, comptime T: type, table: *Table(T), e: Entity, value: T) error{OutOfMemory}!void {
    // Pinned like a reader, since it reads what's there to see if it's changed
    const v = self.view();
    defer v.end();
    try table.set(e, value, v.epoch orelse self.epoch.load(.acquire));
    self.saw(e);
}

pub fn clear(self: *Scene, comptime T: type, table: *Table(T), e: Entity) void {
    if (table.undoable) self.undo.record(self, T, table, e);
    self.clearQuiet(T, table, e);
}

pub fn clearQuiet(self: *Scene, comptime T: type, table: *Table(T), e: Entity) void {
    table.remove(e, self.epoch.load(.acquire));
}

/// It, and every component it has.
pub fn remove(self: *Scene, e: Entity) void {
    const epoch = self.epoch.load(.acquire);
    {
        self.tables_lock.lockShared();
        defer self.tables_lock.unlockShared();
        for (self.tables.items) |t| t.remove(t.ctx, e, epoch);
    }
    self.life_lock.lock();
    defer self.life_lock.unlock();
    _ = self.seen.remove(e);
}

/// Every entity of the plugin with `owner`'s address, as it goes.
pub fn forget(self: *Scene, owner: usize) void {
    const epoch = self.epoch.load(.acquire);
    {
        self.tables_lock.lockShared();
        defer self.tables_lock.unlockShared();
        for (self.tables.items) |t| t.forget(t.ctx, owner, epoch);
    }
    self.life_lock.lock();
    defer self.life_lock.unlock();
    var it = self.seen.iterator();
    while (it.next()) |kv| if (kv.key_ptr.owner == owner) self.seen.removeByPtr(kv.key_ptr);
    _ = self.plugins.remove(owner);
}

/// Whether it's still in the scene.
pub fn has(self: *Scene, e: Entity) bool {
    self.life_lock.lock();
    defer self.life_lock.unlock();
    return self.seen.contains(e);
}

/// That it's still around, like when it's posed, without changing anything.
/// `to_world`, where the game has `e`, changed in place to where the player's moved it. True if moved.
/// From the game's threads, each frame per entity its plugin lets the player move.
pub fn place(self: *Scene, e: Entity, to_world: *Mat4) bool {
    self.saw(e);
    self.game_placed.write(e, &.{to_world.*}) catch {};
    const v = self.view();
    defer v.end();
    const moved = self.placements.get(v, e, "") orelse return false;
    to_world.* = transforms.matrix(moved.move).mul(to_world.*);
    return true;
}

/// Where the game has `e` this frame, if its plugin lets the player move it.
pub fn gamePlacement(self: *Scene, e: Entity) ?Mat4 {
    return self.game_placed.at(e, 0);
}

/// Its move from where the game has it, in its own axes.
pub fn placement(self: *Scene, e: Entity) ?Local {
    return (self.placements.value(self, e, "") orelse return null).move;
}

/// Moves it, or puts it back where the game has it for null or no move.
pub fn setPlacement(self: *Scene, e: Entity, local: ?Local) void {
    const l = local orelse return self.placements.put(self, e, "", null);
    self.placements.put(self, e, "", if (transforms.isNothing(l)) null else .{ .move = l });
}

pub fn saw(self: *Scene, e: Entity) void {
    self.life_lock.lock();
    defer self.life_lock.unlock();
    const p = self.plugins.getOrPut(self.allocator, e.owner) catch return;
    if (!p.found_existing) p.value_ptr.* = .{};
    const g = Plugin.group(e);
    p.value_ptr.busy[g] = true;
    self.seen.put(self.allocator, e, p.value_ptr.frames[g]) catch {};
}

/// Once a render frame: moves the epoch on, reuses what no view holds, and takes out what's stale.
pub fn advance(self: *Scene) void {
    const epoch = self.epoch.fetchAdd(1, .acq_rel) + 1;
    const oldest = self.oldestView() orelse epoch;
    {
        self.tables_lock.lockShared();
        defer self.tables_lock.unlockShared();
        for (self.tables.items) |t| t.reclaim(t.ctx, oldest);
    }
    self.age(epoch);
}

/// Counts plugins' frames, and every `expire_every`th takes out entities gone stale.
fn age(self: *Scene, epoch: u64) void {
    var stale: std.ArrayList(Entity) = .empty;
    defer stale.deinit(self.allocator);
    {
        self.life_lock.lock();
        defer self.life_lock.unlock();
        var plugins = self.plugins.valueIterator();
        while (plugins.next()) |p| for (&p.frames, &p.busy) |*frames, *busy| if (busy.*) {
            frames.* += 1;
            busy.* = false;
        };
        if (epoch % expire_every != 0) return;
        var it = self.seen.iterator();
        while (it.next()) |kv| {
            const p = self.plugins.get(kv.key_ptr.owner) orelse continue;
            if (p.frames[Plugin.group(kv.key_ptr.*)] -% kv.value_ptr.* >= stale_frames) stale.append(self.allocator, kv.key_ptr.*) catch break;
        }
    }
    for (stale.items) |e| self.remove(e);
}

/// Calls `f` with every table, the shared ones and systems', holding them so none goes meanwhile.
pub fn withTables(self: *Scene, ctx: anytype, comptime f: fn (@TypeOf(ctx), []const AnyTable) void) void {
    self.tables_lock.lockShared();
    defer self.tables_lock.unlockShared();
    f(ctx, self.tables.items);
}

/// An epoch views are open in, and how many.
pub const OpenViews = struct { epoch: u64, count: u32 };

/// The views open now, into `out`.
pub fn openViews(self: *Scene, a: std.mem.Allocator, out: *std.ArrayList(OpenViews)) error{OutOfMemory}!void {
    self.views_lock.lock();
    defer self.views_lock.unlock();
    try out.ensureUnusedCapacity(a, self.views.count());
    for (self.views.keys(), self.views.values()) |epoch, n| out.appendAssumeCapacity(.{ .epoch = epoch, .count = n });
}

/// Reads the scene: values got through it stay as they were till `end`. Short, like a frame.
pub fn view(self: *Scene) View {
    const epoch = self.epoch.load(.acquire);
    self.views_lock.lock();
    defer self.views_lock.unlock();
    const got = self.views.getOrPut(self.allocator, epoch) catch return .{ .scene = self, .epoch = null };
    got.value_ptr.* = if (got.found_existing) got.value_ptr.* + 1 else 1;
    return .{ .scene = self, .epoch = epoch };
}

pub const View = struct {
    scene: *Scene,
    /// Null if it couldn't be kept, out of memory, when it reads nothing.
    epoch: ?u64,

    pub fn end(v: View) void {
        const epoch = v.epoch orelse return;
        const s = v.scene;
        s.views_lock.lock();
        defer s.views_lock.unlock();
        const n = s.views.getPtr(epoch) orelse return;
        n.* -= 1;
        if (n.* == 0) _ = s.views.swapRemove(epoch);
    }

    /// `e`'s value in `table`, and its generation, good till `end`.
    pub fn get(v: View, comptime T: type, table: *Table(T), e: Entity) ?struct { value: *const T, generation: u64 } {
        if (v.epoch == null) return null;
        const got = table.get(e) orelse return null;
        return .{ .value = got.value, .generation = got.generation };
    }

    /// The entities with a value in `table`, into `out`.
    pub fn with(v: View, comptime T: type, table: *Table(T), a: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
        if (v.epoch == null) return;
        try table.entities(a, out);
    }
};

fn oldestView(self: *Scene) ?u64 {
    self.views_lock.lock();
    defer self.views_lock.unlock();
    var oldest: ?u64 = null;
    for (self.views.keys()) |epoch| {
        if (oldest == null or epoch < oldest.?) oldest = epoch;
    }
    return oldest;
}

const testing = std.testing;

fn testScene() !*Scene {
    const s = try testing.allocator.create(Scene);
    try s.init(testing.allocator);
    return s;
}

fn freeScene(s: *Scene) void {
    s.deinit();
    testing.allocator.destroy(s);
}

test "a view keeps what it read, however it changes meanwhile" {
    const s = try testScene();
    defer freeScene(s);
    const van: Entity = .{ .owner = 1, .kind = .object, .id = 0x100 };
    try s.set(components.Name, &s.name, van, .{ .text = "Van" });
    const v = s.view();
    const before = v.get(components.Name, &s.name, van).?;
    try s.set(components.Name, &s.name, van, .{ .text = "Van Arkride" });
    for (0..5) |_| s.advance();
    try testing.expectEqualStrings("Van", before.value.text);
    v.end();
    s.advance();
    const later = s.view();
    defer later.end();
    try testing.expectEqualStrings("Van Arkride", later.get(components.Name, &s.name, van).?.value.text);
}

test "removing an entity takes every component, a system's own too" {
    const s = try testScene();
    defer freeScene(s);
    const Edits = struct { count: u32 };
    var edits: Table(Edits) = .init(testing.allocator);
    defer edits.deinit();
    try s.add(Edits, &edits);
    defer s.drop(&edits);
    const e: Entity = .{ .owner = 1, .kind = .object, .id = 1 };
    try s.set(components.Name, &s.name, e, .{ .text = "Agnes" });
    try s.set(Edits, &edits, e, .{ .count = 3 });
    s.remove(e);
    const v = s.view();
    defer v.end();
    try testing.expectEqual(null, v.get(components.Name, &s.name, e));
    try testing.expectEqual(null, v.get(Edits, &edits, e));
}

test "an entity goes stale only in frames its plugin's setting things" {
    const s = try testScene();
    defer freeScene(s);
    const still: Entity = .{ .owner = 1, .kind = .object, .id = 1 };
    const left: Entity = .{ .owner = 1, .kind = .object, .id = 2 };
    try s.set(components.Name, &s.name, still, .{ .text = "posed" });
    try s.set(components.Name, &s.name, left, .{ .text = "left" });
    // A pause: the plugin sets nothing, however long, and nothing goes
    for (0..stale_frames * 3) |_| s.advance();
    {
        const v = s.view();
        defer v.end();
        try testing.expect(v.get(components.Name, &s.name, left) != null);
    }
    // Running again, it keeps setting one and not the other
    for (0..stale_frames + expire_every) |_| {
        s.saw(still);
        s.advance();
    }
    const v = s.view();
    defer v.end();
    try testing.expect(v.get(components.Name, &s.name, still) != null);
    try testing.expectEqual(null, v.get(components.Name, &s.name, left));
}

test "a plugin's cameras going on don't age its still world" {
    const s = try testScene();
    defer freeScene(s);
    const posed: Entity = .{ .owner = 1, .kind = .character, .id = 1 };
    const camera: Entity = .{ .owner = 1, .kind = .camera, .id = 0 };
    try s.set(components.Name, &s.name, posed, .{ .text = "posed" });
    // Tabbed out: only the camera's set
    for (0..stale_frames * 3) |_| {
        s.saw(camera);
        s.advance();
    }
    const v = s.view();
    defer v.end();
    try testing.expect(v.get(components.Name, &s.name, posed) != null);
}

test "a plugin's entities go with it" {
    const s = try testScene();
    defer freeScene(s);
    try s.set(components.Name, &s.name, .{ .owner = 1, .kind = .object, .id = 1 }, .{ .text = "one" });
    try s.set(components.Attachment, &s.attachment, .{ .owner = 1, .kind = .object, .id = 2 }, .{ .bone = "hand_R" });
    try s.set(components.Name, &s.name, .{ .owner = 2, .kind = .object, .id = 1 }, .{ .text = "two" });
    s.forget(1);
    const v = s.view();
    defer v.end();
    try testing.expectEqual(null, v.get(components.Name, &s.name, .{ .owner = 1, .kind = .object, .id = 1 }));
    try testing.expectEqual(null, v.get(components.Attachment, &s.attachment, .{ .owner = 1, .kind = .object, .id = 2 }));
    try testing.expectEqualStrings("two", v.get(components.Name, &s.name, .{ .owner = 2, .kind = .object, .id = 1 }).?.value.text);
}
