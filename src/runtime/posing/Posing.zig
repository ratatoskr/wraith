//! Posing: the player's edits, then IK chains, put on each character as the game hands it over.
//! Any thread, but editing's on the render thread.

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
const ik = @import("ik.zig");
pub const Solvers = @import("Solvers.zig");

const Mat4 = math.Mat4;
const Quat = math.Quat;
pub const Local = own.Local;
const kinds = Scene.edit_kinds;
const keys = Scene.keys;
/// Each bone's change from its animation, keyed by bone name
pub const BoneEdits = kinds.Edits(kinds.Transform);
pub const BoneEdit = BoneEdits.One;
/// Each shape's weight, by its mesh, or for every mesh's of that `shapeKey`, which a mesh's own wins over
pub const ShapeEdits = kinds.Edits(kinds.Weight);
pub const ShapeEdit = ShapeEdits.One;
/// Bones' changes from their animation, and shapes' weights, at times on the Studio's clock
pub const BoneKeys = keys.Keyed(kinds.Transform);
pub const ShapeKeys = keys.Keyed(kinds.Weight);
/// IK chains' targets, poles and weights, a channel per chain's tip
pub const IkKeys = keys.Keyed(own.IkKey);
pub const Interp = keys.Interp;
/// Where the player's moved it from where the game has it, unkeyed
pub const Placements = Scene.Placements;
pub const IkChain = own.IkChain;
pub const IkChains = own.IkChains;
pub const max_chain = ik.max_bones;
pub const shapeKey = pose_.shapeKey;

allocator: std.mem.Allocator,
scene: *Scene,
edits: Scene.Table(BoneEdits),
shape_edits: Scene.Table(ShapeEdits),
bone_keys: Scene.Table(BoneKeys),
shape_keys: Scene.Table(ShapeKeys),
ik_keys: Scene.Table(IkKeys),
/// The Studio's clock, which keys are sampled at. Null is 0
clock: ?*const fn () f64 = null,
frozen: Scene.Table(own.Frozen),
chains: Scene.Table(own.IkChains),
/// As posed this frame, in the bones' space
posed: Scene.Live(Mat4),
weights: Scene.Live(f32),
/// What a frozen character's held at, from before its edits
frozen_bones: Scene.Live(Mat4),
frozen_weights: Scene.Live(f32),
/// Before the edits, for characters with IK chains, so baking builds on what they're animated to
animated: Scene.Live(Mat4),
/// Where the game has each entity its plugin can move, this frame, before the player's move
solvers: Solvers,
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
moves: std.ArrayList(Mat4) = .empty,
parents: std.ArrayList(i32) = .empty,
scratch: std.ArrayList(Mat4) = .empty,
/// This frame's keys, sampled
keyed: std.ArrayList(BoneEdit) = .empty,
keyed_shapes: std.ArrayList(ShapeEdit) = .empty,
keyed_chains: std.ArrayList(own.IkChain) = .empty,
chain_world: std.ArrayList(Mat4) = .empty,
chain_names: std.ArrayList([]const u8) = .empty,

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
        .bone_keys = .init(allocator),
        .shape_keys = .init(allocator),
        .ik_keys = .init(allocator),
        .frozen = .init(allocator),
        .chains = .init(allocator),
        .posed = .init(allocator),
        .weights = .init(allocator),
        .frozen_bones = .init(allocator),
        .frozen_weights = .init(allocator),
        .animated = .init(allocator),
        .solvers = .init(allocator),
    };
    self.edits.undoable = true;
    self.shape_edits.undoable = true;
    self.bone_keys.undoable = true;
    self.shape_keys.undoable = true;
    self.ik_keys.undoable = true;
    self.frozen.undoable = true;
    self.chains.undoable = true;
    errdefer self.leave();
    try scene.addEdits(kinds.Transform, "bones", &self.edits);
    try scene.addEdits(kinds.Weight, "shapes", &self.shape_edits);
    try scene.add(BoneKeys, &self.bone_keys);
    try scene.add(ShapeKeys, &self.shape_keys);
    try scene.add(IkKeys, &self.ik_keys);
    try scene.add(own.Frozen, &self.frozen);
    try scene.add(own.IkChains, &self.chains);
    try scene.addLive(Mat4, &self.posed, "Posed bones");
    try scene.addLive(f32, &self.weights, "Posed weights");
    try scene.addLive(Mat4, &self.frozen_bones, "Frozen bones");
    try scene.addLive(f32, &self.frozen_weights, "Frozen weights");
    try scene.addLive(Mat4, &self.animated, "Animated bones");
}

/// Once nothing poses through it any more.
pub fn deinit(self: *Posing) void {
    self.leave();
    self.edits.deinit();
    self.shape_edits.deinit();
    self.bone_keys.deinit();
    self.shape_keys.deinit();
    self.ik_keys.deinit();
    self.frozen.deinit();
    self.posed.deinit();
    self.weights.deinit();
    self.frozen_bones.deinit();
    self.frozen_weights.deinit();
    self.chains.deinit();
    self.animated.deinit();
    self.solvers.deinit();
    self.chain_world.deinit(self.allocator);
    self.chain_names.deinit(self.allocator);
    for (self.pending.items) |p| p.free(self.allocator);
    self.pending.deinit(self.allocator);
    self.picked.deinit(self.allocator);
    self.placed.deinit(self.allocator);
    self.inside.deinit(self.allocator);
    self.moves.deinit(self.allocator);
    self.parents.deinit(self.allocator);
    self.scratch.deinit(self.allocator);
    self.keyed.deinit(self.allocator);
    self.keyed_shapes.deinit(self.allocator);
    self.keyed_chains.deinit(self.allocator);
}

fn leave(self: *Posing) void {
    const s = self.scene;
    inline for (.{ "edits", "shape_edits", "bone_keys", "shape_keys", "ik_keys", "frozen", "chains", "posed", "weights", "frozen_bones", "frozen_weights", "animated" }) |f| s.drop(&@field(self, f));
}

// From the game's threads, through the API

/// Worth the game handing characters over: the editor's showing them, or someone's posed.
pub fn active(self: *Posing) bool {
    if (self.watched()) return true;
    return self.edits.count() > 0 or self.shape_edits.count() > 0 or self.bone_keys.count() > 0 or self.shape_keys.count() > 0 or
        self.ik_keys.count() > 0 or self.scene.placements.count() > 0 or self.frozen.count() > 0 or self.chains.count() > 0;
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
    const chains = v.get(own.IkChains, &self.chains, e);
    if (chains != null) self.animated.write(e, world) catch {};
    // After settling, which may have changed them
    const keyed = self.sampleBones(v, e);
    const edits: []const BoneEdit = if (v.get(BoneEdits, &self.edits, e)) |got| got.value.edits else &.{};
    if (keyed.len > 0 or edits.len > 0) self.applyEdits(bones, world, keyed, edits);
    if (chains) |got| self.solveChains(bones, world, self.chainsKeyed(v, e, got.value.chains), toWorld(v, s, e), null);
    self.posed.write(e, world) catch {};
}

/// `Posing.place`, from before `Scene.place`.
pub fn place(self: *Posing, e: Entity, to_world: *Mat4) bool {
    return self.scene.place(e, to_world);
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
    const keyed: ShapeEdits = .{ .edits = self.sampleShapes(v, e) };
    const edits = v.get(ShapeEdits, &self.shape_edits, e);
    if (keyed.edits.len > 0 or edits != null) for (list, w) |sh, *weight| {
        var want = weight.*;
        var changed = false;
        if (shapeEditOf(&keyed, sh.mesh, sh.name)) |k| {
            want = k.on(want);
            changed = true;
        }
        if (edits) |got| if (shapeEditOf(got.value, sh.mesh, sh.name)) |ed| {
            want = ed.on(want);
            changed = true;
        };
        // An on or off one is either, whatever was asked
        if (changed) weight.* = if (sh.toggle) (if (want >= 0.5) 1 else 0) else want;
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
    return self.hasEdits(e) or self.isFrozen(e) or self.hasKeys(e);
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

/// What goes on a shape: its mesh's own edit, else one for every mesh's of its `shapeKey`.
fn shapeEditOf(v: *const ShapeEdits, mesh: []const u8, shape: []const u8) ?ShapeEdit {
    return v.find(mesh, shape) orelse v.find("", pose_.shapeKey(shape));
}

/// The keys first, then the edits on top: a relative one after its bone's key, an absolute one instead. Under the lock.
fn applyEdits(self: *Posing, bones: []const C.Bone, world: []Mat4, keyed: []const BoneEdit, edits: []const BoneEdit) void {
    const a = self.allocator;
    self.placed.clearRetainingCapacity();
    const parents = self.parentsOf(bones) orelse return;
    var hint: u32 = 0;
    var keyed_placed: usize = 0;
    for ([2][]const BoneEdit{ keyed, edits }, 0..) |list, layer| for (list) |ed| {
        const b = boneIndexFrom(bones, ed.key, hint) orelse continue;
        hint = b + 1;
        const matrix = switch (ed.mode) {
            .relative => ed.value.matrix(),
            // Its own place on its parent outright, as a change from what it's animated to
            .absolute => blk: {
                const p = parents[b];
                const local = if (p >= 0 and p < b) world[b].mul(world[@intCast(p)].inverse() orelse continue) else world[b];
                break :blk ed.value.matrix().mul(local.inverse() orelse continue);
            },
        };
        if (layer == 0) keyed_placed += 1;
        // Only the keys' can be there already, as a bone has one edit
        if (layer == 1) if (placedAt(self.placed.items[0..keyed_placed], b)) |p| {
            p.matrix = if (ed.mode == .relative) matrix.mul(p.matrix) else matrix;
            continue;
        };
        self.placed.append(a, .{ .bone = b, .matrix = matrix }) catch return;
    };
    if (self.placed.items.len == 0) return;
    self.inside.resize(a, bones.len) catch return;
    self.moves.resize(a, bones.len) catch return;
    pose_.apply(parents, world, self.placed.items, self.inside.items, self.moves.items);
}

fn placedAt(list: []pose_.Placed, bone: u32) ?*pose_.Placed {
    for (list) |*p| if (p.bone == bone) return p;
    return null;
}

/// `e`'s bone keys at the clock, into `keyed`. Under the lock, with `v` held.
fn sampleBones(self: *Posing, v: Scene.View, e: Entity) []const BoneEdit {
    self.keyed.clearRetainingCapacity();
    const got = v.get(BoneKeys, &self.bone_keys, e) orelse return &.{};
    got.value.sample(self.keyTime(), self.allocator, &self.keyed) catch {};
    return self.keyed.items;
}

/// `e`'s chains as keyed at the clock, but those changed since, into `keyed_chains`. Strings are
/// `chains`'. Under the lock, with `v` held.
fn chainsKeyed(self: *Posing, v: Scene.View, e: Entity, chains: []const own.IkChain) []const own.IkChain {
    const got = v.get(IkKeys, &self.ik_keys, e) orelse return chains;
    self.keyed_chains.resize(self.allocator, chains.len) catch return chains;
    const t = self.keyTime();
    for (chains, self.keyed_chains.items) |c, *out| out.* = chainAt(c, got.value, t);
    return self.keyed_chains.items;
}

/// `c` as keyed at `t`, unless it's changed since.
fn chainAt(c: own.IkChain, k: *const IkKeys, t: f64) own.IkChain {
    if (c.over_keys) return c;
    const ch = k.find("", c.tip) orelse return c;
    return c.withKeyed(ch.sample(t) orelse return c);
}

fn sampleShapes(self: *Posing, v: Scene.View, e: Entity) []const ShapeEdit {
    self.keyed_shapes.clearRetainingCapacity();
    const got = v.get(ShapeKeys, &self.shape_keys, e) orelse return &.{};
    got.value.sample(self.keyTime(), self.allocator, &self.keyed_shapes) catch {};
    return self.keyed_shapes.items;
}

fn toWorld(v: Scene.View, s: *Scene, e: Entity) Mat4 {
    return if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else Mat4.identity;
}

/// Solving one chain to bake it: its changes, each in its bone's own axes.
const Baking = struct { tip: []const u8, out: *std.ArrayList(pose_.Placed), a: std.mem.Allocator };

/// The live ones in order on `world`, after the edits. Baking, up to and including its chain. Under the lock.
fn solveChains(self: *Posing, bones: []const C.Bone, world: []Mat4, chains: []const own.IkChain, to_world: Mat4, baking: ?Baking) void {
    const parents = self.parentsOf(bones) orelse return;
    self.inside.resize(self.allocator, bones.len) catch return;
    self.moves.resize(self.allocator, bones.len) catch return;
    const from_world = to_world.inverse() orelse Mat4.identity;
    for (chains) |*c| {
        const this = if (baking) |b| std.mem.eql(u8, b.tip, c.tip) else false;
        if (!this and !c.live()) continue;
        self.solveChain(bones, parents, world, c, from_world, if (this) baking else null);
        if (this) return;
    }
}

/// The chain's bones by index, root first: the tip and up to `count - 1` above it.
pub fn chainOf(bones: []const C.Bone, tip: u32, count: u32, out: *[max_chain]u32) []u32 {
    var n: usize = 0;
    var b: i32 = @intCast(tip);
    while (b >= 0 and b < bones.len and n < @min(count, max_chain)) {
        out[n] = @intCast(b);
        n += 1;
        const p = bones[@intCast(b)].parent;
        // Parents come first, so this ends
        if (p >= b) break;
        b = p;
    }
    std.mem.reverse(u32, out[0..n]);
    return out[0..n];
}

/// Turns `c`'s bones as its solver says, weighted, carrying what hangs off them. Under the lock.
fn solveChain(self: *Posing, bones: []const C.Bone, parents: []const i32, world: []Mat4, c: *const own.IkChain, from_world: Mat4, baking: ?Baking) void {
    const a = self.allocator;
    const tip = boneIndex(bones, c.tip) orelse return;
    var buf: [max_chain]u32 = undefined;
    const idx = chainOf(bones, tip, c.bones, &buf);
    if (idx.len == 0) return;
    self.chain_world.resize(a, idx.len) catch return;
    self.chain_names.resize(a, idx.len) catch return;
    const solved = self.chain_world.items;
    for (idx, solved, self.chain_names.items) |b, *m, *name| {
        m.* = world[b];
        name.* = bones[b].name;
    }
    const space = if (c.space == .world) from_world else Mat4.identity;
    const target = Mat4.transform(c.target.position, c.target.rotation, .one).mul(space);
    const req: ik.Request = .{
        .target = target.getTranslation(),
        .pole = if (c.pole) |p| space.transformPoint(p) else null,
        .iterations = c.iterations,
        .tolerance = c.tolerance,
        .options = c.options,
    };
    if (!self.solvers.solve(c.solver, &req, self.chain_names.items, solved)) return;
    if (c.match_rotation) {
        const last = &solved[solved.len - 1];
        last.* = .transform(last.getTranslation(), target.rotation(), Local.of(last.*).scale);
    }
    const w = std.math.clamp(c.weight, 0, 1);
    for (idx, solved) |b, want| {
        const undo = world[b].inverse() orelse continue;
        var change: Local = .of(want.mul(undo));
        if (!finite(change)) continue;
        if (w < 1) change = weighted(change, w);
        const m = change.matrix();
        if (baking) |bk| bk.out.append(bk.a, .{ .bone = b, .matrix = m }) catch {};
        var one = [_]pose_.Placed{.{ .bone = b, .matrix = m }};
        pose_.apply(parents, world, &one, self.inside.items, self.moves.items);
    }
}

/// `w` of the way from no change to `l`.
fn weighted(l: Local, w: f32) Local {
    return .{
        .rotation = Quat.identity.slerp(l.rotation, w).normalize(),
        .position = l.position.scale(w),
        .scale = math.Vec3.one.lerp(l.scale, w),
    };
}

/// A solver that went wrong can hand back NaNs.
fn finite(l: Local) bool {
    const r = l.rotation;
    for ([_]f32{ r.x, r.y, r.z, r.w, l.position.x, l.position.y, l.position.z, l.scale.x, l.scale.y, l.scale.z }) |x| {
        if (!std.math.isFinite(x)) return false;
    }
    return true;
}

fn parentsOf(self: *Posing, bones: []const C.Bone) ?[]const i32 {
    self.parents.resize(self.allocator, bones.len) catch return null;
    for (bones, self.parents.items) |b, *p| p.* = b.parent;
    return self.parents.items;
}

/// Looking from `hint` on, then round, for edits that come in the skeleton's order.
fn boneIndexFrom(bones: []const C.Bone, name: []const u8, hint: u32) ?u32 {
    const start = @min(hint, bones.len);
    for (bones[start..], start..) |b, i| if (std.mem.eql(u8, b.name, name)) return @intCast(i);
    for (bones[0..start], 0..) |b, i| if (std.mem.eql(u8, b.name, name)) return @intCast(i);
    return null;
}

pub fn boneIndex(bones: []const C.Bone, name: []const u8) ?u32 {
    for (bones, 0..) |b, i| if (std.mem.eql(u8, b.name, name)) return @intCast(i);
    return null;
}

// Pose files

/// Poses `e` like `bones`, each on its parent, and `shapes`, from its next frame, as edits for what
/// differs. Replaces its edits.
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

/// `e`'s pending pose as edits against `world`, parents first, so applying them gives the saved
/// pose. Under the lock.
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
    self.moves.resize(a, n) catch return;
    const parents = self.parentsOf(bones) orelse return;
    const now = self.scratch.items;
    @memcpy(now, world);
    var made: std.ArrayList(BoneEdit) = .empty;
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
        made.append(a, .{ .key = bones[b].name, .value = change }) catch return;
        // What's stored, which may lose a shear, so the bones after build on what's applied
        var one = [_]pose_.Placed{.{ .bone = @intCast(b), .matrix = change.matrix() }};
        pose_.apply(parents, now, &one, self.inside.items, self.moves.items);
    }
    if (made.items.len == 0) return;
    self.scene.set(BoneEdits, &self.edits, e, .{ .edits = made.items }) catch {};
    self.scene.undo.snapshot(self.scene);
}

/// Edits for the pending shapes whose weight isn't what they have now. Under the lock.
fn settleShapes(self: *Posing, e: Entity, list: []const C.Shape, weights: []const f32) void {
    const p = self.pendingFor(e) orelse return;
    if (p.shapes_done) return;
    p.shapes_done = true;
    defer self.finish(p);
    var made: std.ArrayList(ShapeEdit) = .empty;
    defer made.deinit(self.allocator);
    for (list, weights) |sh, live| {
        const want = for (p.shapes) |ps| {
            if (std.mem.eql(u8, ps.mesh, sh.mesh) and std.mem.eql(u8, ps.name, sh.name)) break ps.weight;
        } else continue;
        if (@abs(want - live) <= pose_.same_weight) continue;
        made.append(self.allocator, .{ .scope = sh.mesh, .key = sh.name, .value = want }) catch return;
    }
    if (made.items.len == 0) return;
    self.scene.set(ShapeEdits, &self.shape_edits, e, .{ .edits = made.items }) catch {};
    self.scene.undo.snapshot(self.scene);
}

// Editing, render thread. The caller snapshots once the action's done.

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
    return (kinds.get(kinds.Transform, self.scene, &self.edits, e, "", bone) orelse return null).value;
}

/// Gives `bone` the change, or takes it off for null or one that does nothing.
pub fn setBone(self: *Posing, e: Entity, bone: []const u8, local: ?Local) void {
    kinds.put(kinds.Transform, self.scene, &self.edits, e, "", bone, if (local) |l| .{ .value = l } else null);
}

/// `bone` at rest, relative to its parent, if its plugin sent its rest pose.
pub fn restOf(self: *Posing, e: Entity, bone: []const u8) ?Local {
    const s = self.scene;
    const v = s.view();
    defer v.end();
    const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse return null).value.bones;
    const rest = (v.get(C.Rest, &s.rest, e) orelse return null).value.locals;
    if (rest.len != bones.len) return null;
    for (bones, rest) |b, r| if (std.mem.eql(u8, b.name, bone)) return r.local();
    return null;
}

/// Its plugin sent a rest pose for every bone.
pub fn hasRest(self: *Posing, e: Entity) bool {
    const s = self.scene;
    const v = s.view();
    defer v.end();
    const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse return false).value.bones;
    const rest = (v.get(C.Rest, &s.rest, e) orelse return false).value;
    return rest.locals.len == bones.len and bones.len > 0;
}

/// `bones` at rest, or all of them for none, each its place on its parent outright. Nothing without a rest pose.
pub fn toRest(self: *Posing, e: Entity, bones: []const []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: std.ArrayList(BoneEdit) = .empty;
    {
        const s = self.scene;
        const v = s.view();
        defer v.end();
        const skeleton = (v.get(C.Skeleton, &s.skeleton, e) orelse return).value.bones;
        const rest = (v.get(C.Rest, &s.rest, e) orelse return).value.locals;
        if (rest.len != skeleton.len) return;
        for (skeleton, rest) |b, r| {
            const named = bones.len == 0 or for (bones) |n| {
                if (std.mem.eql(u8, n, b.name)) break true;
            } else false;
            if (!named) continue;
            out.append(a, .{ .key = a.dupe(u8, b.name) catch return, .mode = .absolute, .value = r.local() }) catch return;
        }
    }
    if (bones.len == 0) return self.putEdits(e, out.items);
    for (out.items) |ed| kinds.put(kinds.Transform, self.scene, &self.edits, e, "", ed.key, .{ .value = ed.value, .mode = .absolute });
}

/// `bone`'s edit puts it on its parent outright, like at rest, rather than changing its animation.
pub fn boneAbsolute(self: *Posing, e: Entity, bone: []const u8) bool {
    const ed = kinds.get(kinds.Transform, self.scene, &self.edits, e, "", bone) orelse return false;
    return ed.mode == .absolute;
}

/// `bone`'s change from its animation as it's posed: its key at the clock, then its edit.
pub fn boneChange(self: *Posing, e: Entity, bone: []const u8) ?Local {
    const keyed = self.boneKeyAt(e, bone, self.keyTime());
    const edit = kinds.get(kinds.Transform, self.scene, &self.edits, e, "", bone);
    if (edit) |ed| if (ed.mode == .absolute) return ed.value;
    const k = keyed orelse return if (edit) |ed| ed.value else null;
    const ed = edit orelse return k;
    return .of(ed.value.matrix().mul(k.matrix()));
}

/// Gives `bone` the edit that brings it to `local` over its key at the clock, or drops its edit for null.
pub fn setBoneChange(self: *Posing, e: Entity, bone: []const u8, local: ?Local) void {
    const want = local orelse return self.setBone(e, bone, null);
    // One that's outright stays so, as keys don't go under it
    if (self.boneAbsolute(e, bone)) return kinds.put(kinds.Transform, self.scene, &self.edits, e, "", bone, .{ .value = want, .mode = .absolute });
    const k = self.boneKeyAt(e, bone, self.keyTime()) orelse return self.setBone(e, bone, want);
    const back = k.matrix().inverse() orelse return self.setBone(e, bone, want);
    const edit: Local = .of(want.matrix().mul(back));
    self.setBone(e, bone, if (pose_.nearlyNothing(edit)) null else edit);
}

/// `bone`'s keyed change at `time`, if it has keys, relative ones only.
fn boneKeyAt(self: *Posing, e: Entity, bone: []const u8, time: f64) ?Local {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(BoneKeys, &self.bone_keys, e) orelse return null;
    const c = got.value.find("", bone) orelse return null;
    if (c.mode != .relative) return null;
    return c.sample(time);
}

fn putEdits(self: *Posing, e: Entity, edits: []const BoneEdit) void {
    kinds.replace(kinds.Transform, self.scene, &self.edits, e, edits);
}

/// Every edit of any kind and IK chain off, and any pose file waiting for it dropped.
pub fn reset(self: *Posing, e: Entity) void {
    {
        self.lock.lock();
        defer self.lock.unlock();
        self.dropPending(e);
    }
    self.scene.clearEdits(e);
    self.scene.clear(own.IkChains, &self.chains, e);
}

/// What goes on a shape: its mesh's own edit, else one for every mesh.
pub fn shapeEditFor(self: *Posing, e: Entity, mesh: []const u8, shape: []const u8) ?f32 {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(ShapeEdits, &self.shape_edits, e) orelse return null;
    return (shapeEditOf(got.value, mesh, shape) orelse return null).value;
}

/// Sets a shape by mesh, empty for all, or takes it off for null. All meshes' replaces each one's.
pub fn setShape(self: *Posing, e: Entity, mesh: []const u8, shape: []const u8, weight: ?f32) void {
    const Set = struct {
        mesh: []const u8,
        shape: []const u8,
        weight: ?f32,
        fn f(c: @This(), a: std.mem.Allocator, list: *std.ArrayList(ShapeEdit)) error{OutOfMemory}!void {
            var i: usize = 0;
            while (i < list.items.len) {
                const ed = list.items[i];
                const covered = ed.is(c.mesh, c.shape) or (c.mesh.len == 0 and ed.scope.len > 0 and std.mem.eql(u8, shapeKey(ed.key), c.shape));
                if (covered) _ = list.orderedRemove(i) else i += 1;
            }
            if (c.weight) |w| try list.append(a, .{ .scope = c.mesh, .key = c.shape, .value = w });
        }
    };
    kinds.update(kinds.Weight, self.scene, &self.shape_edits, e, Set{ .mesh = mesh, .shape = shape, .weight = weight }, Set.f);
}

pub fn resetShapes(self: *Posing, e: Entity) void {
    self.scene.clear(ShapeEdits, &self.shape_edits, e);
}

pub fn hasShapeEdits(self: *Posing, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return v.get(ShapeEdits, &self.shape_edits, e) != null;
}

// Keys, render thread. The caller snapshots once the action's done.

/// Where the Studio's clock is, which keys go at.
pub fn keyTime(self: *const Posing) f64 {
    const c = self.clock orelse return 0;
    return c();
}

pub fn hasKeys(self: *Posing, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return v.get(BoneKeys, &self.bone_keys, e) != null or v.get(ShapeKeys, &self.shape_keys, e) != null or v.get(IkKeys, &self.ik_keys, e) != null;
}

/// Whether the chain ending at `tip` has keys, and one at `time`.
pub fn chainKeyed(self: *Posing, e: Entity, tip: []const u8, time: f64) Keyed {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(IkKeys, &self.ik_keys, e) orelse return .none;
    const c = got.value.find("", tip) orelse return .none;
    return if (c.at(time) != null) .here else .elsewhere;
}

/// Keys the chain ending at `tip` at `time` as it's solved now, then follows its keys again.
pub fn keyChain(self: *Posing, e: Entity, tip: []const u8, time: f64) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var c = self.chainFor(e, tip, a) orelse return;
    keys.set(own.IkKey, self.scene, &self.ik_keys, e, "", tip, time, c.keyed(), .absolute);
    c.over_keys = false;
    self.putChain(e, c, false);
}

/// Every chain changed since it was keyed, keyed at `time`, for auto-keying.
fn keyChangedChains(self: *Posing, e: Entity, time: f64, all: bool) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tips: std.ArrayList([]const u8) = .empty;
    {
        const v = self.scene.view();
        defer v.end();
        const got = v.get(own.IkChains, &self.chains, e) orelse return;
        const k = if (v.get(IkKeys, &self.ik_keys, e)) |kk| kk.value else null;
        for (got.value.chains) |c| {
            const keyed = if (k) |kk| kk.find("", c.tip) != null else false;
            if (c.over_keys or (all and keyed)) addName(a, &tips, c.tip);
        }
    }
    for (tips.items) |tip| self.keyChain(e, tip, time);
}

pub const Keyed = enum { none, elsewhere, here };

/// Whether `bone` has keys, and one at `time`.
pub fn boneKeyed(self: *Posing, e: Entity, bone: []const u8, time: f64) Keyed {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(BoneKeys, &self.bone_keys, e) orelse return .none;
    const c = got.value.find("", bone) orelse return .none;
    return if (c.at(time) != null) .here else .elsewhere;
}

/// Keys `bone` at `time` as it's posed now, its key there and its edit together, then drops the edit.
pub fn keyBone(self: *Posing, e: Entity, bone: []const u8, time: f64) void {
    const v = self.scene.view();
    const now: ?Local = if (v.get(BoneKeys, &self.bone_keys, e)) |got| (if (got.value.find("", bone)) |c| c.sample(time) else null) else null;
    const edit = if (v.get(BoneEdits, &self.edits, e)) |got| got.value.find("", bone) else null;
    var value: Local = now orelse .{};
    var mode: kinds.Mode = .relative;
    if (edit) |ed| switch (ed.mode) {
        .relative => value = .of(ed.value.matrix().mul(value.matrix())),
        .absolute => {
            value = ed.value;
            mode = .absolute;
        },
    };
    v.end();
    keys.set(kinds.Transform, self.scene, &self.bone_keys, e, "", bone, time, value, mode);
    if (edit != null) self.setBone(e, bone, null);
}

/// Every character's bone and shape edits keyed at `time`, for auto-keying.
pub fn keyEdits(self: *Posing, time: f64) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var each: std.ArrayList(Entity) = .empty;
    {
        const v = self.scene.view();
        defer v.end();
        v.with(BoneEdits, &self.edits, a, &each) catch return;
        v.with(ShapeEdits, &self.shape_edits, a, &each) catch return;
        var chained: std.ArrayList(Entity) = .empty;
        v.with(own.IkChains, &self.chains, a, &chained) catch return;
        for (chained.items) |e| {
            const known = for (each.items) |o| {
                if (std.meta.eql(o, e)) break true;
            } else false;
            if (!known) each.append(a, e) catch return;
        }
    }
    for (each.items) |e| {
        self.keyChangedChains(e, time, false);
        var bones: std.ArrayList([]const u8) = .empty;
        var shape_names: std.ArrayList([2][]const u8) = .empty;
        {
            const v = self.scene.view();
            defer v.end();
            if (v.get(BoneEdits, &self.edits, e)) |got| for (got.value.edits) |ed| addName(a, &bones, ed.key);
            if (v.get(ShapeEdits, &self.shape_edits, e)) |got| for (got.value.edits) |ed| addPair(a, &shape_names, ed.scope, ed.key);
        }
        for (bones.items) |b| self.keyBone(e, b, time);
        for (shape_names.items) |p| self.keyShape(e, p[0], p[1], time, 0);
    }
}

/// Keys a shape at `time` as it's set now, then drops its edit.
pub fn keyShape(self: *Posing, e: Entity, mesh: []const u8, shape: []const u8, time: f64, game: f32) void {
    const v = self.scene.view();
    var value = game;
    if (v.get(ShapeKeys, &self.shape_keys, e)) |got| if (got.value.find(mesh, shape)) |c| {
        value = c.sample(time) orelse game;
    };
    const edit = if (v.get(ShapeEdits, &self.shape_edits, e)) |got| got.value.find(mesh, shape) else null;
    if (edit) |ed| value = ed.on(value);
    v.end();
    keys.set(kinds.Weight, self.scene, &self.shape_keys, e, mesh, shape, time, value, .absolute);
    if (edit != null) self.setShape(e, mesh, shape, null);
}

/// Keys every bone and shape that's edited or keyed already, at `time`. Shapes it can't see the game's weight of go in as edited.
pub fn keyPose(self: *Posing, e: Entity, time: f64) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bones: std.ArrayList([]const u8) = .empty;
    var shape_names: std.ArrayList([2][]const u8) = .empty;
    {
        const v = self.scene.view();
        defer v.end();
        if (v.get(BoneEdits, &self.edits, e)) |got| for (got.value.edits) |ed| addName(a, &bones, ed.key);
        if (v.get(BoneKeys, &self.bone_keys, e)) |got| for (got.value.channels) |c| addName(a, &bones, c.key);
        if (v.get(ShapeEdits, &self.shape_edits, e)) |got| for (got.value.edits) |ed| addPair(a, &shape_names, ed.scope, ed.key);
        if (v.get(ShapeKeys, &self.shape_keys, e)) |got| for (got.value.channels) |c| addPair(a, &shape_names, c.scope, c.key);
    }
    for (bones.items) |b| self.keyBone(e, b, time);
    for (shape_names.items) |p| self.keyShape(e, p[0], p[1], time, 0);
    self.keyChangedChains(e, time, true);
}

fn addName(a: std.mem.Allocator, list: *std.ArrayList([]const u8), name: []const u8) void {
    for (list.items) |n| if (std.mem.eql(u8, n, name)) return;
    list.append(a, a.dupe(u8, name) catch return) catch {};
}

fn addPair(a: std.mem.Allocator, list: *std.ArrayList([2][]const u8), scope: []const u8, key: []const u8) void {
    for (list.items) |p| if (std.mem.eql(u8, p[0], scope) and std.mem.eql(u8, p[1], key)) return;
    list.append(a, .{ a.dupe(u8, scope) catch return, a.dupe(u8, key) catch return }) catch {};
}

pub fn removeChainKey(self: *Posing, e: Entity, tip: []const u8, time: f64) void {
    keys.remove(own.IkKey, self.scene, &self.ik_keys, e, "", tip, time);
}

pub fn removeBoneKey(self: *Posing, e: Entity, bone: []const u8, time: f64) void {
    keys.remove(kinds.Transform, self.scene, &self.bone_keys, e, "", bone, time);
}

/// Every bone's and shape's key at `time` off.
pub fn removeKeysAt(self: *Posing, e: Entity, time: f64) void {
    keys.remove(kinds.Transform, self.scene, &self.bone_keys, e, "", null, time);
    keys.remove(kinds.Weight, self.scene, &self.shape_keys, e, "", null, time);
    keys.remove(own.IkKey, self.scene, &self.ik_keys, e, "", null, time);
}

/// Every key at `from` moved to `to`.
pub fn moveKeys(self: *Posing, e: Entity, from: f64, to: f64) void {
    keys.move(kinds.Transform, self.scene, &self.bone_keys, e, from, to);
    keys.move(kinds.Weight, self.scene, &self.shape_keys, e, from, to);
    keys.move(own.IkKey, self.scene, &self.ik_keys, e, from, to);
}

pub fn setKeyInterp(self: *Posing, e: Entity, time: f64, interp: Interp) void {
    keys.setInterp(kinds.Transform, self.scene, &self.bone_keys, e, time, interp);
    keys.setInterp(kinds.Weight, self.scene, &self.shape_keys, e, time, interp);
    keys.setInterp(own.IkKey, self.scene, &self.ik_keys, e, time, interp);
}

pub fn clearKeys(self: *Posing, e: Entity) void {
    self.scene.clear(BoneKeys, &self.bone_keys, e);
    self.scene.clear(ShapeKeys, &self.shape_keys, e);
    self.scene.clear(IkKeys, &self.ik_keys, e);
}

/// The times `e` has keys at, sorted, into `out`.
pub fn keyTimes(self: *Posing, e: Entity, a: std.mem.Allocator, out: *std.ArrayList(f64)) void {
    keys.times(kinds.Transform, self.scene, &self.bone_keys, e, a, out) catch {};
    keys.times(kinds.Weight, self.scene, &self.shape_keys, e, a, out) catch {};
    keys.times(own.IkKey, self.scene, &self.ik_keys, e, a, out) catch {};
}

/// Every character with keys, into `out`.
pub fn keyedCharacters(self: *Posing, a: std.mem.Allocator, out: *std.ArrayList(Entity)) void {
    const v = self.scene.view();
    defer v.end();
    v.with(BoneKeys, &self.bone_keys, a, out) catch {};
    var shaped: std.ArrayList(Entity) = .empty;
    v.with(ShapeKeys, &self.shape_keys, a, &shaped) catch {};
    v.with(IkKeys, &self.ik_keys, a, &shaped) catch {};
    for (shaped.items) |e| {
        const known = for (out.items) |o| {
            if (std.meta.eql(o, e)) break true;
        } else false;
        if (!known) out.append(a, e) catch {};
    }
}

/// Anything to reset: an edit of any kind, or an IK chain.
pub fn hasEdits(self: *Posing, e: Entity) bool {
    return self.scene.hasEdits(e) or self.hasChains(e);
}

// Moving, render thread. The caller snapshots once the action's done.

pub fn hasChains(self: *Posing, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return v.get(own.IkChains, &self.chains, e) != null;
}

// IK chains, render thread. The caller snapshots once the action's done.

/// Puts `chain` on `e`, in place of the one with its tip. A changed target, pole or weight is kept
/// over its keys till it's keyed.
pub fn setChain(self: *Posing, e: Entity, chain: own.IkChain) void {
    self.putChain(e, chain, true);
}

fn putChain(self: *Posing, e: Entity, given: own.IkChain, track: bool) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var next: std.ArrayList(own.IkChain) = .empty;
    var replaced = false;
    var chain = given;
    {
        const v = self.scene.view();
        defer v.end();
        const k = if (v.get(IkKeys, &self.ik_keys, e)) |got| got.value else null;
        if (v.get(own.IkChains, &self.chains, e)) |got| for (got.value.chains) |c| {
            if (std.mem.eql(u8, c.tip, chain.tip)) {
                if (track) {
                    const was = if (k) |kk| chainAt(c, kk, self.keyTime()) else c;
                    chain.over_keys = c.over_keys or !std.meta.eql(was.keyed(), chain.keyed()) or (was.pole == null) != (chain.pole == null);
                }
                next.append(a, chain) catch return;
                replaced = true;
            } else next.append(a, keptChain(a, c) catch return) catch return;
        };
    }
    if (!replaced) next.append(a, chain) catch return;
    self.scene.set(own.IkChains, &self.chains, e, .{ .chains = next.items }) catch {};
}

/// How many bones a chain ending at `tip` can have.
pub fn depthOf(bones: []const C.Bone, tip: []const u8) u32 {
    const b = boneIndex(bones, tip) orelse return 0;
    var buf: [max_chain]u32 = undefined;
    return @intCast(chainOf(bones, b, max_chain, &buf).len);
}

/// A chain from `tip` with the target where the tip is now, so nothing moves. `count` bones, or the
/// solver's own, within what it takes. Strings are the caller's.
pub fn newChain(self: *Posing, e: Entity, bones: []const C.Bone, tip: []const u8, info: Solvers.Info, count: ?u32, metre: f32) own.IkChain {
    const depth = depthOf(bones, tip);
    const hi = if (info.max_bones == 0) depth else @min(info.max_bones, depth);
    const n = std.math.clamp(count orelse info.default_bones, info.min_bones, @max(hi, info.min_bones));
    // Close enough is a millimetre, in the game's units
    var c: own.IkChain = .{ .tip = tip, .bones = n, .solver = info.id, .tolerance = 1e-3 * metre };
    const b = boneIndex(bones, tip) orelse return c;
    const m = self.posed.at(e, b) orelse return c;
    c.target = .{ .position = m.getTranslation(), .rotation = m.rotation() };
    if (info.pole) c.pole = self.poleFromBend(e, bones, tip, n);
    // Look at aims down the bone, toward its first child
    if (std.mem.eql(u8, info.id, "wraith.look_at")) for (bones, 0..) |bone, i| {
        if (bone.parent != b) continue;
        const child = self.posed.at(e, @intCast(i)) orelse break;
        const undo = m.inverse() orelse break;
        c.options = ik.nearestAxis(undo.transformDir(child.getTranslation().sub(m.getTranslation())));
        break;
    };
    return c;
}

/// Out from the chain's middle, the way it bends now, in the character's space. Null when it's straight.
pub fn poleFromBend(self: *Posing, e: Entity, bones: []const C.Bone, tip: []const u8, count: u32) ?math.Vec3 {
    const b = boneIndex(bones, tip) orelse return null;
    var buf: [max_chain]u32 = undefined;
    const idx = chainOf(bones, b, count, &buf);
    if (idx.len < 3) return null;
    const root = (self.posed.at(e, idx[0]) orelse return null).getTranslation();
    const mid = (self.posed.at(e, idx[idx.len / 2]) orelse return null).getTranslation();
    const end = (self.posed.at(e, idx[idx.len - 1]) orelse return null).getTranslation();
    const line = end.sub(root);
    const len = line.length();
    if (len < 1e-5) return null;
    const dir = line.scale(1 / len);
    const rel = mid.sub(root);
    const off = rel.sub(dir.scale(rel.dot(dir)));
    if (off.length() < len * 1e-3) return null;
    return mid.add(off.normalize().scale(len * 0.5));
}

/// The chain ending at `tip`, with its strings in `a`.
pub fn chainFor(self: *Posing, e: Entity, tip: []const u8, a: std.mem.Allocator) ?own.IkChain {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(own.IkChains, &self.chains, e) orelse return null;
    const c = (got.value.find(tip) orelse return null).*;
    const keyed = if (v.get(IkKeys, &self.ik_keys, e)) |k| chainAt(c, k.value, self.keyTime()) else c;
    return keptChain(a, keyed) catch null;
}

/// `e`'s chains as they're solved now, keys and all, strings in `a`.
pub fn chainsNow(self: *Posing, e: Entity, a: std.mem.Allocator) []const own.IkChain {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(own.IkChains, &self.chains, e) orelse return &.{};
    const k = if (v.get(IkKeys, &self.ik_keys, e)) |kk| kk.value else null;
    const out = a.alloc(own.IkChain, got.value.chains.len) catch return &.{};
    for (got.value.chains, out) |c, *o| o.* = keptChain(a, if (k) |kk| chainAt(c, kk, self.keyTime()) else c) catch return &.{};
    return out;
}

/// Takes off the chain ending at `tip`.
pub fn removeChain(self: *Posing, e: Entity, tip: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var next: std.ArrayList(own.IkChain) = .empty;
    {
        const v = self.scene.view();
        defer v.end();
        const got = v.get(own.IkChains, &self.chains, e) orelse return;
        for (got.value.chains) |c| if (!std.mem.eql(u8, c.tip, tip)) next.append(a, keptChain(a, c) catch return) catch return;
    }
    self.putChains(e, next.items);
    keys.removeChannel(own.IkKey, self.scene, &self.ik_keys, e, "", tip);
}

fn putChains(self: *Posing, e: Entity, chains: []const own.IkChain) void {
    if (chains.len == 0) return self.scene.clear(own.IkChains, &self.chains, e);
    self.scene.set(own.IkChains, &self.chains, e, .{ .chains = chains }) catch {};
}

/// Its strings in `a`, so it outlasts the view it came from.
fn keptChain(a: std.mem.Allocator, c: own.IkChain) error{OutOfMemory}!own.IkChain {
    var out = c;
    out.tip = try a.dupe(u8, c.tip);
    out.solver = try a.dupe(u8, c.solver);
    out.options = try a.dupe(u8, c.options);
    return out;
}

/// The chain ending at `tip` put into the edits as it looks now, and taken off unless it's auto-baked.
/// False before the character's been posed with it.
pub fn bake(self: *Posing, e: Entity, tip: []const u8) bool {
    return self.bakeIn(e, tip) catch false;
}

fn bakeIn(self: *Posing, e: Entity, tip: []const u8) error{OutOfMemory}!bool {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var world: std.ArrayList(Mat4) = .empty;
    if (!try self.animated.copy(e, a, &world)) return false;
    var next: std.ArrayList(BoneEdit) = .empty;
    var rest: std.ArrayList(own.IkChain) = .empty;
    var keep = false;
    {
        const s = self.scene;
        const v = s.view();
        defer v.end();
        const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse return false).value.bones;
        if (world.items.len != bones.len) return false;
        const chains = (v.get(own.IkChains, &self.chains, e) orelse return false).value;
        keep = (chains.find(tip) orelse return false).auto_bake;
        const edits: []const BoneEdit = if (v.get(BoneEdits, &self.edits, e)) |got| got.value.edits else &.{};
        var changes: std.ArrayList(pose_.Placed) = .empty;
        {
            self.lock.lock();
            defer self.lock.unlock();
            self.applyEdits(bones, world.items, self.sampleBones(v, e), edits);
            self.solveChains(bones, world.items, self.chainsKeyed(v, e, chains.chains), toWorld(v, s, e), .{ .tip = tip, .out = &changes, .a = a });
        }
        // IK's change on top of an edit is the two multiplied, in the same mode
        for (edits) |ed| {
            const b = boneIndex(bones, ed.key);
            const change = for (changes.items) |ch| {
                if (b != null and ch.bone == b.?) break ch.matrix;
            } else null;
            const local: Local = if (change) |m| .of(m.mul(ed.value.matrix())) else ed.value;
            if (ed.mode == .relative and pose_.isNothing(local)) continue;
            try next.append(a, .{ .key = try a.dupe(u8, ed.key), .mode = ed.mode, .value = local });
        }
        for (changes.items) |ch| {
            const name = bones[ch.bone].name;
            const had = for (edits) |ed| {
                if (std.mem.eql(u8, ed.key, name)) break true;
            } else false;
            const local: Local = .of(ch.matrix);
            if (had or pose_.nearlyNothing(local)) continue;
            try next.append(a, .{ .key = try a.dupe(u8, name), .value = local });
        }
        if (!keep) for (chains.chains) |c| {
            if (!std.mem.eql(u8, c.tip, tip)) try rest.append(a, try keptChain(a, c));
        };
    }
    self.putEdits(e, next.items);
    if (!keep) {
        self.putChains(e, rest.items);
        keys.removeChannel(own.IkKey, self.scene, &self.ik_keys, e, "", tip);
    }
    return true;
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

var test_time: f64 = 0;
fn testClock() f64 {
    return test_time;
}

test "keys are sampled at the clock under the edits, and keying takes the edit in" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const rean: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(rean, &arm);
    const p = &r.posing;
    p.clock = testClock;
    defer test_time = 0;

    p.setBone(rean, "head", .{ .position = .init(0, 2, 0) });
    p.keyBone(rean, "head", 0);
    try testing.expect(p.boneEdit(rean, "head") == null);
    try testing.expectEqual(.here, p.boneKeyed(rean, "head", 0));
    // On top of what's keyed at 2, which is still the key at 0
    p.setBone(rean, "head", .{ .position = .init(0, 4, 0) });
    p.keyBone(rean, "head", 2);
    test_time = 1;
    var frame = [_]Mat4{ at(0, 0, 0), at(0, 1, 0) };
    p.pose(rean, &frame);
    try testing.expect(frame[1].getTranslation().approxEql(.init(0, 5, 0), 1e-4));
    // A live edit goes on top of the key
    p.setBone(rean, "head", .{ .position = .init(0, 1, 0) });
    frame = .{ at(0, 0, 0), at(0, 1, 0) };
    p.pose(rean, &frame);
    try testing.expect(frame[1].getTranslation().approxEql(.init(0, 6, 0), 1e-4));
    p.setBone(rean, "head", null);

    var times: std.ArrayList(f64) = .empty;
    defer times.deinit(testing.allocator);
    p.keyTimes(rean, testing.allocator, &times);
    try testing.expectEqualSlices(f64, &.{ 0, 2 }, times.items);
    p.moveKeys(rean, 2, 3);
    p.removeKeysAt(rean, 0);
    test_time = 0;
    frame = .{ at(0, 0, 0), at(0, 1, 0) };
    p.pose(rean, &frame);
    // The one left, at 3, holds before it
    try testing.expect(frame[1].getTranslation().approxEql(.init(0, 7, 0), 1e-4));
    p.clearKeys(rean);
    try testing.expect(!p.hasKeys(rean));
}

test "rest puts bones on their parents outright, and dragging keeps them so" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const rean: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(rean, &arm);
    const p = &r.posing;
    try testing.expect(!p.hasRest(rean));
    const rest = [_]C.RestBone{ .{ .position = .zero, .rotation = .identity, .scale = .one }, .{ .position = .init(0, 5, 0), .rotation = .identity, .scale = .one } };
    try r.scene.set(C.Rest, &r.scene.rest, rean, .{ .locals = &rest });
    try testing.expect(p.hasRest(rean));

    p.setBone(rean, "root", .{ .position = .init(1, 0, 0) });
    p.toRest(rean, &.{"head"});
    try testing.expect(p.boneAbsolute(rean, "head") and !p.boneAbsolute(rean, "root"));
    // Animated anywhere, it sits at rest on its parent
    var frame = [_]Mat4{ at(0, 0, 0), at(3, 1, 0) };
    p.pose(rean, &frame);
    try testing.expect(frame[1].getTranslation().approxEql(.init(1, 5, 0), 1e-5));

    p.setBoneChange(rean, "head", .{ .position = .init(0, 6, 0) });
    try testing.expect(p.boneAbsolute(rean, "head"));
    // Every bone, and nothing else
    p.toRest(rean, &.{});
    try testing.expect(p.boneAbsolute(rean, "root"));
    try testing.expectEqual(Local{ .position = .init(0, 5, 0) }, p.boneChange(rean, "head").?);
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
    try testing.expectEqual(2, v.get(BoneEdits, &p.edits, kai).?.value.edits.len);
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

const transform = @import("../scene/transform.zig");

/// Shoulder, elbow and hand along x, bent a little up at the elbow, and a finger off the hand.
const limb = [_]C.Bone{ .{ .name = "shoulder", .parent = -1 }, .{ .name = "elbow", .parent = 0 }, .{ .name = "hand", .parent = 1 }, .{ .name = "finger", .parent = 2 } };

fn limbFrame() [4]Mat4 {
    return .{ at(0, 0, 0), at(1, 0, 0), at(1.99, 0.1, 0), at(2.49, 0.1, 0) };
}

fn handChain(target: math.Vec3) own.IkChain {
    return .{ .tip = "hand", .bones = 3, .solver = "wraith.two_bone", .target = .{ .position = target }, .pole = .init(0, 1, 0) };
}

test "an IK chain reaches its target after the edits, carrying what hangs off it, weighted" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(kai, &limb);
    const p = &r.posing;
    const target: math.Vec3 = .init(1, 1, 0.5);
    p.setChain(kai, handChain(target));
    try testing.expect(p.active() and p.wanted(kai));
    var frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].getTranslation().approxEql(target, 1e-3));
    // The finger keeps its place on the hand
    try testing.expectApproxEqAbs(0.5, frame[3].getTranslation().distance(frame[2].getTranslation()), 1e-4);
    try testing.expect(frame[0].getTranslation().approxEql(.zero, 1e-5));

    // An edit on the shoulder first, and it still gets there
    p.setBone(kai, "shoulder", .{ .rotation = transform.euler(.init(0, 30, 0)) });
    frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].getTranslation().approxEql(target, 1e-3));

    // Halfway's somewhere between
    var half = handChain(target);
    half.weight = 0.5;
    p.setChain(kai, half);
    p.setBone(kai, "shoulder", null);
    frame = limbFrame();
    p.pose(kai, &frame);
    const got = frame[2].getTranslation();
    try testing.expect(got.distance(target) > 0.05 and got.distance(.init(1.99, 0.1, 0)) > 0.05);

    // Off, it's left to its animation
    var off = handChain(target);
    off.enabled = false;
    p.setChain(kai, off);
    frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].getTranslation().approxEql(.init(1.99, 0.1, 0), 1e-5));
    p.removeChain(kai, "hand");
    try testing.expect(!p.hasChains(kai));
}

test "a keyed chain reaches for its target at the clock, a change holds till it's keyed, and its keys go with it" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(kai, &limb);
    const p = &r.posing;
    p.clock = testClock;
    defer test_time = 0;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const from: math.Vec3 = .init(1, 1, 0.5);
    const to: math.Vec3 = .init(1, 1, -0.5);
    p.setChain(kai, handChain(from));
    p.keyChain(kai, "hand", 0);
    try testing.expect(!p.chainFor(kai, "hand", arena.allocator()).?.over_keys);
    test_time = 2;
    var moved = handChain(to);
    p.setChain(kai, moved);
    try testing.expect(p.chainFor(kai, "hand", arena.allocator()).?.over_keys);
    p.keyChain(kai, "hand", 2);
    try testing.expectEqual(.here, p.chainKeyed(kai, "hand", 2));

    // Between its keys, its target's between them, and the hand's on it
    test_time = 1;
    var frame = limbFrame();
    p.pose(kai, &frame);
    const mid = from.lerp(to, 0.5);
    try testing.expect(frame[2].getTranslation().approxEql(mid, 1e-3));

    // Changed, it's solved as changed whatever the clock, till it's keyed
    moved.target.position = .init(1.2, 0.8, 0);
    p.setChain(kai, moved);
    test_time = 0;
    frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].getTranslation().approxEql(moved.target.position, 1e-3));

    // Weight keyed to nothing leaves it to its animation
    p.keyChain(kai, "hand", 0);
    var off = handChain(from);
    off.weight = 0;
    p.setChain(kai, off);
    p.keyChain(kai, "hand", 4);
    test_time = 4;
    frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].getTranslation().approxEql(.init(1.99, 0.1, 0), 1e-5));

    var times: std.ArrayList(f64) = .empty;
    defer times.deinit(testing.allocator);
    p.keyTimes(kai, testing.allocator, &times);
    try testing.expectEqualSlices(f64, &.{ 0, 2, 4 }, times.items);
    p.removeChain(kai, "hand");
    try testing.expect(!p.hasKeys(kai));
}

test "a world target stays put as the character moves, and an unknown solver does nothing" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(kai, &limb);
    try r.scene.set(C.Transform, &r.scene.transform, kai, .{ .world = at(5, 0, 0) });
    const p = &r.posing;
    var chain = handChain(.init(6, 1, 0.5));
    chain.space = .world;
    chain.pole = .init(5, 1, 0);
    p.setChain(kai, chain);
    var frame = limbFrame();
    p.pose(kai, &frame);
    // In the character's space, which is 5 along from the world's
    try testing.expect(frame[2].getTranslation().approxEql(.init(1, 1, 0.5), 1e-3));

    chain.solver = "nobody.nothing";
    p.setChain(kai, chain);
    frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].getTranslation().approxEql(.init(1.99, 0.1, 0), 1e-5));
}

test "baking a chain puts what it does into the edits, on top of theirs, and auto-baking keeps the chain" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(kai, &limb);
    const p = &r.posing;
    const target: math.Vec3 = .init(1, 1, 0.5);
    p.setBone(kai, "elbow", .{ .rotation = transform.euler(.init(0, 0, 20)) });
    p.setChain(kai, handChain(target));
    r.scene.undo.snapshot(&r.scene);
    // Not posed with it yet
    try testing.expect(!p.bake(kai, "hand"));
    var live = limbFrame();
    p.pose(kai, &live);
    try testing.expect(p.bake(kai, "hand"));
    r.scene.undo.snapshot(&r.scene);
    try testing.expect(!p.hasChains(kai));
    var baked = limbFrame();
    p.pose(kai, &baked);
    for (live, baked) |l, b| try testing.expect(l.approxEql(b, 1e-3));

    // Auto-baked, it isn't solved live, but baking moves the edits and keeps it
    var auto = handChain(.init(1.2, -0.8, 0));
    auto.auto_bake = true;
    p.setChain(kai, auto);
    var frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].approxEql(baked[2], 1e-4));
    try testing.expect(p.bake(kai, "hand"));
    try testing.expect(p.hasChains(kai));
    frame = limbFrame();
    p.pose(kai, &frame);
    try testing.expect(frame[2].getTranslation().approxEql(.init(1.2, -0.8, 0), 1e-3));

    // Undone back to before the auto-bake's chain, then before the bake
    r.scene.undo.snapshot(&r.scene);
    r.scene.undo.undo(&r.scene);
    try testing.expect(!p.hasChains(kai));
    r.scene.undo.undo(&r.scene);
    try testing.expect(p.hasChains(kai));
    // Reset takes chains off too
    p.reset(kai);
    try testing.expect(!p.hasChains(kai) and !p.hasEdits(kai));
}

test "a move goes on where the game has it, in its own axes, and resets" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try r.character(kai, &limb);
    const p = &r.posing;
    // Not movable till its plugin's placed it
    try testing.expectEqual(null, r.scene.gamePlacement(kai));
    var to_world = Mat4.transform(.init(5, 0, 0), transform.euler(.init(0, 0, 90)), .one);
    try testing.expect(!p.place(kai, &to_world));
    try testing.expect(r.scene.gamePlacement(kai) != null and !p.hasEdits(kai));
    // A step along its own x, which it faces along the world's y
    r.scene.setPlacement(kai, .{ .position = .init(1, 0, 0) });
    try testing.expect(p.active() and p.wanted(kai));
    try testing.expect(p.place(kai, &to_world));
    try testing.expect(to_world.getTranslation().approxEql(.init(5, 1, 0), 1e-5));
    p.reset(kai);
    try testing.expectEqual(null, r.scene.placement(kai));
}

test "a chain is the tip and those above it, root first, as many as there are" {
    var buf: [max_chain]u32 = undefined;
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, chainOf(&limb, 3, 3, &buf));
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, chainOf(&limb, 2, 10, &buf));
}
