//! Posing, a scene system: the player's edits to characters' bones and blend shapes, put on them as
//! the game hands them over each frame, and characters frozen in place. Edits are components, so
//! they're undone like any edit and go with their character. This frame's bones and weights as
//! posed are live components, for the editor and later what's drawn over the game. Any thread, but
//! the editing, which is the render thread's. See docs/scene.md.

const Posing = @This();

const std = @import("std");
const math = @import("tuft_math");
const core = @import("wraith_core");
const sync = @import("tuft_sys").sync;
const Atomic = @import("tuft_arch").atomic.Value;

const Scene = @import("../scene/Scene.zig");
const C = Scene.components;
const Entity = Scene.Entity;
const own = @import("components.zig");
const pose_ = @import("pose.zig");

const Mat4 = math.Mat4;
pub const Local = own.Local;
pub const BoneEdit = own.BoneEdit;
pub const ShapeEdit = own.ShapeEdit;
pub const shapeKey = pose_.shapeKey;

allocator: std.mem.Allocator,
scene: *Scene,
edits: Scene.Table(own.BoneEdits),
shape_edits: Scene.Table(own.ShapeEdits),
frozen: Scene.Table(own.Frozen),
/// As posed this frame, in the bones' space
posed: Scene.Live(Mat4),
weights: Scene.Live(f32),
/// What a frozen character's held at, from before its edits
frozen_bones: Scene.Live(Mat4),
frozen_weights: Scene.Live(f32),
/// When the editor last showed characters, by `core.timing.now`, so the game hands them over.
watched_at: Atomic(u64) = .init(0),
/// For what follows, since characters are posed on any of the game's threads.
lock: sync.Mutex = .{},
/// What the editor's picked, for `wanted`.
picked: std.ArrayList(Entity) = .empty,
/// Pose files waiting for their character's next frame, to be turned into edits against it.
pending: std.ArrayList(Pending) = .empty,
/// `pose`'s, kept so it doesn't allocate every frame
placed: std.ArrayList(pose_.Placed) = .empty,
inside: std.ArrayList(bool) = .empty,
parents: std.ArrayList(i32) = .empty,
scratch: std.ArrayList(Mat4) = .empty,

/// A bone of a loaded pose, relative to its parent.
pub const PoseBone = struct { name: []const u8, local: Mat4 };
pub const PoseShape = struct { mesh: []const u8, name: []const u8, weight: f32 };

const Pending = struct {
    entity: Entity,
    arena: *std.heap.ArenaAllocator,
    bones: []PoseBone,
    shapes: []PoseShape,
    /// Each's been settled
    bones_done: bool = false,
    shapes_done: bool = false,

    fn free(p: Pending, a: std.mem.Allocator) void {
        p.arena.deinit();
        a.destroy(p.arena);
    }
};

/// Where it'll stay, since the scene holds its tables by address.
pub fn init(self: *Posing, allocator: std.mem.Allocator, scene: *Scene) error{OutOfMemory}!void {
    self.* = .{
        .allocator = allocator,
        .scene = scene,
        .edits = .init(allocator),
        .shape_edits = .init(allocator),
        .frozen = .init(allocator),
        .posed = .init(allocator),
        .weights = .init(allocator),
        .frozen_bones = .init(allocator),
        .frozen_weights = .init(allocator),
    };
    self.edits.undoable = true;
    self.shape_edits.undoable = true;
    self.frozen.undoable = true;
    errdefer self.leave();
    try scene.add(own.BoneEdits, &self.edits);
    try scene.add(own.ShapeEdits, &self.shape_edits);
    try scene.add(own.Frozen, &self.frozen);
    try scene.addLive(Mat4, &self.posed, "Posed bones");
    try scene.addLive(f32, &self.weights, "Posed weights");
    try scene.addLive(Mat4, &self.frozen_bones, "Frozen bones");
    try scene.addLive(f32, &self.frozen_weights, "Frozen weights");
}

/// Once nothing poses through it any more.
pub fn deinit(self: *Posing) void {
    self.leave();
    self.edits.deinit();
    self.shape_edits.deinit();
    self.frozen.deinit();
    self.posed.deinit();
    self.weights.deinit();
    self.frozen_bones.deinit();
    self.frozen_weights.deinit();
    for (self.pending.items) |p| p.free(self.allocator);
    self.pending.deinit(self.allocator);
    self.picked.deinit(self.allocator);
    self.placed.deinit(self.allocator);
    self.inside.deinit(self.allocator);
    self.parents.deinit(self.allocator);
    self.scratch.deinit(self.allocator);
}

fn leave(self: *Posing) void {
    const s = self.scene;
    inline for (.{ "edits", "shape_edits", "frozen", "posed", "weights", "frozen_bones", "frozen_weights" }) |f| s.drop(&@field(self, f));
}

// From the game's threads, through the API

/// Worth the game handing characters over: the editor's showing them, or someone's posed.
pub fn active(self: *Posing) bool {
    if (self.watched()) return true;
    return self.edits.count() > 0 or self.shape_edits.count() > 0 or self.frozen.count() > 0;
}

/// `matrices` has one per bone of `e`'s skeleton, changed in place to its pose.
pub fn pose(self: *Posing, e: Entity, matrices: [*]Mat4) void {
    const timed = core.timing.scope("posing a skeleton");
    defer timed.end();
    const s = self.scene;
    s.saw(e);
    const v = s.view();
    defer v.end();
    const skeleton = v.get(C.Skeleton, &s.skeleton, e) orelse return;
    const bones = skeleton.value.bones;
    const world = matrices[0..bones.len];
    self.lock.lock();
    defer self.lock.unlock();
    if (v.get(own.Frozen, &self.frozen, e) != null) hold(Mat4, &self.frozen_bones, e, world);
    self.settle(e, bones, world);
    // After settling, which may have changed them
    if (v.get(own.BoneEdits, &self.edits, e)) |got| self.applyEdits(bones, world, got.value.edits);
    self.posed.write(e, world) catch {};
}

/// `weights` has one per shape in `e`'s shapes, changed in place.
pub fn shapes(self: *Posing, e: Entity, weights: [*]f32) void {
    const s = self.scene;
    s.saw(e);
    const v = s.view();
    defer v.end();
    const list = (v.get(C.Shapes, &s.shapes, e) orelse return).value.shapes;
    const w = weights[0..list.len];
    self.lock.lock();
    defer self.lock.unlock();
    if (v.get(own.Frozen, &self.frozen, e) != null) hold(f32, &self.frozen_weights, e, w);
    self.settleShapes(e, list, w);
    if (v.get(own.ShapeEdits, &self.shape_edits, e)) |got| for (list, w) |sh, *weight| {
        const edit = got.value.weightFor(sh.mesh, sh.name) orelse continue;
        // An on or off one is either, whatever was asked
        weight.* = if (sh.toggle) (if (edit >= 0.5) 1 else 0) else edit;
    };
    self.weights.write(e, w) catch {};
}

/// Picked in the editor, or posed, so the game can animate it in full.
pub fn wanted(self: *Posing, e: Entity) bool {
    if (self.watched()) {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.picked.items) |p| if (std.meta.eql(p, e)) return true;
    }
    return self.hasEdits(e) or self.isFrozen(e);
}

/// Held at what it had when frozen, or this, the first time since or once it's a different size.
fn hold(comptime T: type, live: *Scene.Live(T), e: Entity, values: []T) void {
    const Held = struct {
        out: []T,
        ok: bool = false,
        fn f(h: *@This(), held: []const T, _: u64) void {
            if (held.len != h.out.len) return;
            @memcpy(h.out, held);
            h.ok = true;
        }
    };
    var h: Held = .{ .out = values };
    _ = live.read(e, &h, Held.f);
    if (!h.ok) live.write(e, values) catch {};
}

/// Under the lock.
fn applyEdits(self: *Posing, bones: []const C.Bone, world: []Mat4, edits: []const own.BoneEdit) void {
    const a = self.allocator;
    self.placed.clearRetainingCapacity();
    for (edits) |ed| {
        const b = boneIndex(bones, ed.bone) orelse continue;
        self.placed.append(a, .{ .bone = b, .matrix = ed.local.matrix() }) catch return;
    }
    if (self.placed.items.len == 0) return;
    const parents = self.parentsOf(bones) orelse return;
    self.inside.resize(a, bones.len) catch return;
    pose_.apply(parents, world, self.placed.items, self.inside.items);
}

fn parentsOf(self: *Posing, bones: []const C.Bone) ?[]const i32 {
    self.parents.resize(self.allocator, bones.len) catch return null;
    for (bones, self.parents.items) |b, *p| p.* = b.parent;
    return self.parents.items;
}

pub fn boneIndex(bones: []const C.Bone, name: []const u8) ?u32 {
    for (bones, 0..) |b, i| if (std.mem.eql(u8, b.name, name)) return @intCast(i);
    return null;
}

// Pose files

/// Poses `e` like `bones`, each relative to its parent, and `shapes`, from its next frame on: edits
/// for just what differs from it then, so the rest stays animated. Replaces its edits. Copied.
pub fn loadPose(self: *Posing, e: Entity, bones: []const PoseBone, shapes_: []const PoseShape) error{OutOfMemory}!void {
    const arena = try self.allocator.create(std.heap.ArenaAllocator);
    arena.* = .init(self.allocator);
    errdefer {
        arena.deinit();
        self.allocator.destroy(arena);
    }
    const a = arena.allocator();
    const kept_bones = try a.alloc(PoseBone, bones.len);
    for (bones, kept_bones) |b, *k| k.* = .{ .name = try a.dupe(u8, b.name), .local = b.local };
    const kept_shapes = try a.alloc(PoseShape, shapes_.len);
    for (shapes_, kept_shapes) |sh, *k| k.* = .{ .mesh = try a.dupe(u8, sh.mesh), .name = try a.dupe(u8, sh.name), .weight = sh.weight };
    self.reset(e);
    self.lock.lock();
    defer self.lock.unlock();
    self.dropPending(e);
    try self.pending.append(self.allocator, .{ .entity = e, .arena = arena, .bones = kept_bones, .shapes = kept_shapes });
}

/// Under the lock.
fn pendingFor(self: *Posing, e: Entity) ?*Pending {
    for (self.pending.items) |*p| if (std.meta.eql(p.entity, e)) return p;
    return null;
}

/// Under the lock.
fn dropPending(self: *Posing, e: Entity) void {
    var i: usize = 0;
    while (i < self.pending.items.len) {
        if (std.meta.eql(self.pending.items[i].entity, e)) {
            self.pending.items[i].free(self.allocator);
            _ = self.pending.swapRemove(i);
        } else i += 1;
    }
}

fn finish(self: *Posing, p: *Pending) void {
    if (!p.bones_done or !p.shapes_done) return;
    self.dropPending(p.entity);
}

/// `e`'s pending pose as edits against `world`, its skeleton before any. Parent first, each bone's
/// edit takes it from where its parent's left it to where it was saved, so applying them gives the
/// saved pose, and bones not in it keep their place on their parent. Under the lock.
fn settle(self: *Posing, e: Entity, bones: []const C.Bone, world: []const Mat4) void {
    const p = self.pendingFor(e) orelse return;
    if (p.bones_done) return;
    p.bones_done = true;
    // No shapes waiting, so they're done too
    if (p.shapes.len == 0) p.shapes_done = true;
    defer self.finish(p);
    const a = self.allocator;
    const n = world.len;
    self.scratch.resize(a, n) catch return;
    self.inside.resize(a, n) catch return;
    const parents = self.parentsOf(bones) orelse return;
    const now = self.scratch.items;
    @memcpy(now, world);
    var made: std.ArrayList(own.BoneEdit) = .empty;
    defer made.deinit(a);
    for (0..n) |b| {
        const local = for (p.bones) |pb| {
            if (std.mem.eql(u8, pb.name, bones[b].name)) break pb.local;
        } else continue;
        const parent = parents[b];
        const target = if (parent >= 0 and parent < b) local.mul(now[@intCast(parent)]) else local;
        const undo = now[b].inverse() orelse continue;
        const change: Local = .of(target.mul(undo));
        // Already where the file has it, so it's left to its animation
        if (pose_.nearlyNothing(change)) continue;
        made.append(a, .{ .bone = bones[b].name, .local = change }) catch return;
        // What's stored, which may lose a shear, so the bones after build on what's applied
        var one = [_]pose_.Placed{.{ .bone = @intCast(b), .matrix = change.matrix() }};
        pose_.apply(parents, now, &one, self.inside.items);
    }
    if (made.items.len == 0) return;
    self.scene.set(own.BoneEdits, &self.edits, e, .{ .edits = made.items }) catch {};
    self.scene.undo.snapshot(self.scene);
}

/// Edits for the pending shapes whose weight isn't what they have now. Under the lock.
fn settleShapes(self: *Posing, e: Entity, list: []const C.Shape, weights: []const f32) void {
    const p = self.pendingFor(e) orelse return;
    if (p.shapes_done) return;
    p.shapes_done = true;
    defer self.finish(p);
    var made: std.ArrayList(own.ShapeEdit) = .empty;
    defer made.deinit(self.allocator);
    for (list, weights) |sh, live| {
        const want = for (p.shapes) |ps| {
            if (std.mem.eql(u8, ps.mesh, sh.mesh) and std.mem.eql(u8, ps.name, sh.name)) break ps.weight;
        } else continue;
        if (@abs(want - live) <= pose_.same_weight) continue;
        made.append(self.allocator, .{ .mesh = sh.mesh, .shape = sh.name, .weight = want }) catch return;
    }
    if (made.items.len == 0) return;
    self.scene.set(own.ShapeEdits, &self.shape_edits, e, .{ .edits = made.items }) catch {};
    self.scene.undo.snapshot(self.scene);
}

// Editing, from the render thread. Each change is an edit in the scene, kept for undo; whatever
// made it calls the scene's `snapshot` once the action's done.

/// Each frame the editor shows characters. Stopping for long enough, like it being closed, stops it.
pub fn watch(self: *Posing) void {
    self.watched_at.store(core.timing.now(), .monotonic);
}

/// Shown long enough ago that it's closed.
const watch_ns = std.time.ns_per_s / 2;

fn watched(self: *Posing) bool {
    const when = self.watched_at.load(.monotonic);
    return when != 0 and core.timing.now() -| when < watch_ns;
}

/// The characters the editor's picked, or has a bone of picked.
pub fn setPicked(self: *Posing, picked: []const Entity) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.picked.clearRetainingCapacity();
    self.picked.appendSlice(self.allocator, picked) catch {};
}

/// `bone`'s change from its animation, in its own axes, if it has one.
pub fn boneEdit(self: *Posing, e: Entity, bone: []const u8) ?Local {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(own.BoneEdits, &self.edits, e) orelse return null;
    return got.value.find(bone);
}

/// Gives `bone` the change, or takes it off for null or one that does nothing.
pub fn setBone(self: *Posing, e: Entity, bone: []const u8, local: ?Local) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var next: std.ArrayList(own.BoneEdit) = .empty;
    {
        const v = self.scene.view();
        defer v.end();
        if (v.get(own.BoneEdits, &self.edits, e)) |got| for (got.value.edits) |ed| {
            if (std.mem.eql(u8, ed.bone, bone)) continue;
            next.append(a, .{ .bone = a.dupe(u8, ed.bone) catch return, .local = ed.local }) catch return;
        };
    }
    if (local) |l| if (!pose_.isNothing(l)) next.append(a, .{ .bone = bone, .local = l }) catch return;
    self.putEdits(e, next.items);
}

fn putEdits(self: *Posing, e: Entity, edits: []const own.BoneEdit) void {
    if (edits.len == 0) return self.scene.clear(own.BoneEdits, &self.edits, e);
    self.scene.set(own.BoneEdits, &self.edits, e, .{ .edits = edits }) catch {};
}

/// Every bone and shape back to its animation, and any pose file waiting for it dropped.
pub fn reset(self: *Posing, e: Entity) void {
    {
        self.lock.lock();
        defer self.lock.unlock();
        self.dropPending(e);
    }
    self.scene.clear(own.BoneEdits, &self.edits, e);
    self.scene.clear(own.ShapeEdits, &self.shape_edits, e);
}

/// What goes on a shape: its mesh's own edit, else one for every mesh.
pub fn shapeEditFor(self: *Posing, e: Entity, mesh: []const u8, shape: []const u8) ?f32 {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(own.ShapeEdits, &self.shape_edits, e) orelse return null;
    return got.value.weightFor(mesh, shape);
}

/// Sets a shape, by mesh, empty for every mesh, and shape, or takes it off for null. Every mesh's
/// one takes each mesh's own off too, so it isn't hidden by them.
pub fn setShape(self: *Posing, e: Entity, mesh: []const u8, shape: []const u8, weight: ?f32) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var next: std.ArrayList(own.ShapeEdit) = .empty;
    {
        const v = self.scene.view();
        defer v.end();
        if (v.get(own.ShapeEdits, &self.shape_edits, e)) |got| for (got.value.edits) |ed| {
            if (std.mem.eql(u8, ed.mesh, mesh) and std.mem.eql(u8, ed.shape, shape)) continue;
            if (mesh.len == 0 and ed.mesh.len > 0 and std.mem.eql(u8, shapeKey(ed.shape), shape)) continue;
            next.append(a, .{ .mesh = a.dupe(u8, ed.mesh) catch return, .shape = a.dupe(u8, ed.shape) catch return, .weight = ed.weight }) catch return;
        };
    }
    if (weight) |w| next.append(a, .{ .mesh = mesh, .shape = shape, .weight = w }) catch return;
    if (next.items.len == 0) return self.scene.clear(own.ShapeEdits, &self.shape_edits, e);
    self.scene.set(own.ShapeEdits, &self.shape_edits, e, .{ .edits = next.items }) catch {};
}

pub fn resetShapes(self: *Posing, e: Entity) void {
    self.scene.clear(own.ShapeEdits, &self.shape_edits, e);
}

pub fn hasBoneEdits(self: *Posing, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return v.get(own.BoneEdits, &self.edits, e) != null;
}

pub fn hasShapeEdits(self: *Posing, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return v.get(own.ShapeEdits, &self.shape_edits, e) != null;
}

pub fn hasEdits(self: *Posing, e: Entity) bool {
    return self.hasBoneEdits(e) or self.hasShapeEdits(e);
}

pub fn isFrozen(self: *Posing, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return v.get(own.Frozen, &self.frozen, e) != null;
}

/// Held where it is from the next frame, or let go.
pub fn setFrozen(self: *Posing, e: Entity, on: bool) void {
    // Taken afresh, so it's held at where it is now
    self.frozen_bones.remove(e);
    self.frozen_weights.remove(e);
    if (on) self.scene.set(own.Frozen, &self.frozen, e, .{}) catch {} else self.scene.clear(own.Frozen, &self.frozen, e);
}

const testing = std.testing;

fn at(x: f32, y: f32, z: f32) Mat4 {
    return .translation(.init(x, y, z));
}

const Rig = struct {
    scene: Scene = undefined,
    posing: Posing = undefined,

    fn init(r: *Rig) !void {
        try r.scene.init(testing.allocator);
        try r.posing.init(testing.allocator, &r.scene);
    }

    fn deinit(r: *Rig) void {
        r.posing.deinit();
        r.scene.deinit();
    }

    fn character(r: *Rig, e: Entity, bones: []const C.Bone) !void {
        try r.scene.set(C.Skeleton, &r.scene.skeleton, e, .{ .bones = bones });
    }
};

const arm = [_]C.Bone{ .{ .name = "root", .parent = -1 }, .{ .name = "head", .parent = 0 } };

test "edits stick by name every frame, freezing holds the pose from before them, and undo takes them off" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const rean: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    const agnes: Entity = .{ .owner = 1, .kind = .character, .id = 8 };
    try r.character(rean, &arm);
    try r.character(agnes, &arm);
    const p = &r.posing;

    p.setBone(rean, "head", .{ .position = .init(0, 2, 0) });
    r.scene.undo.snapshot(&r.scene);
    var frame = [_]Mat4{ at(0, 0, 0), at(0, 1, 0) };
    p.pose(rean, &frame);
    try testing.expect(frame[1].getTranslation().approxEql(.init(0, 3, 0), 1e-5));
    try testing.expect(p.posed.at(rean, 1).?.getTranslation().approxEql(.init(0, 3, 0), 1e-5));
    // Another character isn't touched
    var other = [_]Mat4{ at(0, 0, 0), at(0, 1, 0) };
    p.pose(agnes, &other);
    try testing.expect(other[1].getTranslation().approxEql(.init(0, 1, 0), 1e-5));

    p.setFrozen(rean, true);
    frame = .{ at(0, 0, 0), at(0, 1, 0) };
    p.pose(rean, &frame);
    // The game animates it on, but it's held where it was, edit and all
    frame = .{ at(4, 0, 0), at(4, 1, 0) };
    p.pose(rean, &frame);
    try testing.expect(frame[1].getTranslation().approxEql(.init(0, 3, 0), 1e-5));
    p.setFrozen(rean, false);

    // Undone, it's back to its animation
    r.scene.undo.snapshot(&r.scene);
    r.scene.undo.undo(&r.scene);
    r.scene.undo.undo(&r.scene);
    frame = .{ at(4, 0, 0), at(4, 1, 0) };
    p.pose(rean, &frame);
    try testing.expect(frame[1].getTranslation().approxEql(.init(4, 1, 0), 1e-5));
    try testing.expect(!p.hasEdits(rean));
}

test "a loaded pose is its difference from the skeleton, as edits" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    // Shoulder, elbow, hand along x, and a head the file doesn't have
    const bones = [_]C.Bone{ .{ .name = "shoulder", .parent = -1 }, .{ .name = "elbow", .parent = 0 }, .{ .name = "hand", .parent = 1 }, .{ .name = "head", .parent = 0 } };
    try r.character(kai, &bones);
    const p = &r.posing;
    const euler = @import("../scene/transform.zig").euler;
    // Saved with the shoulder raised and the elbow bent up
    try p.loadPose(kai, &.{
        .{ .name = "shoulder", .local = at(0, 2, 0) },
        .{ .name = "elbow", .local = Mat4.transform(.init(1, 0, 0), euler(.init(0, 0, 90)), .one) },
        .{ .name = "hand", .local = at(1, 0, 0) },
        .{ .name = "missing", .local = at(9, 9, 9) },
    }, &.{});
    // The animation's moved on by the next frame, and the difference is taken from there
    for (0..2) |_| {
        var next = [_]Mat4{ at(0, 0, 3), at(1, 0, 3), at(2, 0, 3), at(0, 5, 3) };
        p.pose(kai, &next);
        try testing.expect(next[0].getTranslation().approxEql(.init(0, 2, 0), 1e-4));
        try testing.expect(next[1].getTranslation().approxEql(.init(1, 2, 0), 1e-4));
        // Turned with the elbow, so its x is up
        try testing.expect(next[2].getTranslation().approxEql(.init(1, 3, 0), 1e-4));
        // Not in the file, so it keeps its place on the shoulder
        try testing.expect(next[3].getTranslation().approxEql(.init(0, 7, 0), 1e-4));
    }
    try testing.expectEqual(0, p.pending.items.len);
    // The hand's where the file has it once the elbow's bent, so only the shoulder and elbow are edited
    const v = r.scene.view();
    defer v.end();
    try testing.expectEqual(2, v.get(own.BoneEdits, &p.edits, kai).?.value.edits.len);
}

test "shapes: every mesh's edit, a mesh's own winning, toggles and freezing" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const rean: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(rean, &arm);
    const list = [_]C.Shape{
        .{ .name = "Face.blink", .mesh = "Face", .toggle = false },
        .{ .name = "Lashes.blink", .mesh = "Lashes", .toggle = false },
        .{ .name = "brow", .mesh = "Face", .toggle = true },
    };
    try r.scene.set(C.Shapes, &r.scene.shapes, rean, .{ .shapes = &list });
    const p = &r.posing;
    p.setShape(rean, "", "blink", 1);
    p.setShape(rean, "Face", "brow", 0.3);
    var weights = [_]f32{ 0.2, 0.3, 1 };
    p.shapes(rean, &weights);
    try testing.expectEqualSlices(f32, &.{ 1, 1, 0 }, &weights);

    p.setShape(rean, "Lashes", "Lashes.blink", 0.5);
    weights = .{ 0.2, 0.3, 1 };
    p.shapes(rean, &weights);
    try testing.expectEqualSlices(f32, &.{ 1, 0.5, 0 }, &weights);
    // Every mesh's takes the meshes' own off
    p.setShape(rean, "", "blink", 0.8);
    weights = .{ 0.2, 0.3, 1 };
    p.shapes(rean, &weights);
    try testing.expectEqualSlices(f32, &.{ 0.8, 0.8, 0 }, &weights);

    p.resetShapes(rean);
    p.setFrozen(rean, true);
    weights = .{ 0.1, 0.1, 1 };
    p.shapes(rean, &weights);
    weights = .{ 1, 0, 0 };
    p.shapes(rean, &weights);
    try testing.expectEqualSlices(f32, &.{ 0.1, 0.1, 1 }, &weights);
}

test "posed characters are wanted, and go with their entity" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const rean: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(rean, &arm);
    const p = &r.posing;
    try testing.expect(!p.active() and !p.wanted(rean));
    p.setPicked(&.{rean});
    // Only while the editor's showing it
    try testing.expect(!p.wanted(rean));
    p.watch();
    try testing.expect(p.wanted(rean) and p.active());
    p.watched_at.store(0, .monotonic);
    p.setPicked(&.{});
    p.setBone(rean, "head", .{ .scale = .init(2, 2, 2) });
    try testing.expect(p.active() and p.wanted(rean));
    r.scene.remove(rean);
    try testing.expect(!p.hasEdits(rean));
}
