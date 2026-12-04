//! `.scene` files: the Studio's timeline as JSON. Each character's clips, keys, edits and IK chains,
//! found again by name, and the camera's keys. Read and written on a thread of its own.

const std = @import("std");
const Files = @import("../Files.zig");
const Jobs = @import("../Jobs.zig");
const core = @import("wraith_core");
const sal = @import("salamander_runtime");
const math = @import("tuft_math");
const Toasts = @import("wraith_ui").Toasts;
const Atomic = @import("tuft_arch").atomic.Value;

const PosingSystem = @import("Posing.zig");
const Animation = @import("Animation.zig");
const pose_file = @import("pose_file.zig");
const own = @import("components.zig");
const Scene = @import("../scene/Scene.zig");
const transform = @import("../scene/transform.zig");
const C = Scene.components;
const Entity = Scene.Entity;
const kinds = Scene.edit_kinds;
const keys = Scene.keys;

/// Goes up when what's in a file changes.
pub const version = 1;
pub const extension = ".scene";
const kind = "Wraith scene";

const log = core.log.scoped(.wraith_runtime);
const gpa = core.heap.named("scene files", std.heap.smp_allocator);

/// The camera's keys, as the free camera keeps them.
pub const ShotKeys = keys.Keyed(kinds.View);

pub const File = struct {
    version: u32 = version,
    /// Where the clock was
    time: f64 = 0,
    actors: []const Actor = &.{},
    /// The camera on screen's
    camera: []const Shot = &.{},
};

pub const Actor = struct {
    /// What it's found by
    name: []const u8 = "",
    clips: []const Animation.Block = &.{},
    edits: []const kinds.Saved = &.{},
    ik: []const own.IkChain = &.{},
    bone_keys: []const keys.Channel(kinds.Transform) = &.{},
    shape_keys: []const keys.Channel(kinds.Weight) = &.{},
    ik_keys: []const keys.Channel(own.IkKey) = &.{},
};

/// A camera key: where it is, its turn, and its field of view in radians, 0 for the game's.
pub const Shot = struct {
    time: f64 = 0,
    position: math.Vec3 = .zero,
    rotation: math.Quat = .identity,
    fov: f32 = 0,
    interp: keys.Interp = .smooth,
};

/// The free camera's keys, and the camera they're on.
pub const Camera = struct { table: *Scene.Table(ShotKeys), entity: Entity };

/// The Studio as it is, with what it points at in `arena`. Render thread.
pub fn capture(arena: std.mem.Allocator, posing: *PosingSystem, anim: *Animation, camera: ?Camera) error{OutOfMemory}!File {
    const s = posing.scene;
    var each: std.ArrayList(Entity) = .empty;
    anim.tracked(arena, &each);
    posing.keyedCharacters(arena, &each);
    {
        const v = s.view();
        defer v.end();
        try v.with(own.IkChains, &posing.chains, arena, &each);
        try v.with(PosingSystem.BoneEdits, &posing.edits, arena, &each);
        try v.with(PosingSystem.ShapeEdits, &posing.shape_edits, arena, &each);
        try v.with(PosingSystem.Placements, &s.placements, arena, &each);
    }
    var actors: std.ArrayList(Actor) = .empty;
    for (each.items, 0..) |e, i| {
        if (e.kind != .character) continue;
        const seen = for (each.items[0..i]) |o| {
            if (std.meta.eql(o, e)) break true;
        } else false;
        if (seen) continue;
        var edits: std.ArrayList(kinds.Saved) = .empty;
        try s.saveEdits(e, arena, &edits);
        const v = s.view();
        defer v.end();
        // Without a name it can't be found again
        const name = (v.get(C.Name, &s.name, e) orelse continue).value.text;
        if (name.len == 0) continue;
        try actors.append(arena, .{
            .name = try arena.dupe(u8, name),
            .clips = if (v.get(Animation.Track, &anim.tracks, e)) |t| (try t.value.copy(arena)).blocks else &.{},
            .edits = edits.items,
            .ik = if (v.get(own.IkChains, &posing.chains, e)) |c| (try c.value.copy(arena)).chains else &.{},
            .bone_keys = try channels(kinds.Transform, v, &posing.bone_keys, e, arena),
            .shape_keys = try channels(kinds.Weight, v, &posing.shape_keys, e, arena),
            .ik_keys = try channels(own.IkKey, v, &posing.ik_keys, e, arena),
        });
    }
    return .{ .time = anim.time(), .actors = actors.items, .camera = if (camera) |c| try shots(arena, s, c) else &.{} };
}

fn channels(comptime K: type, v: Scene.View, t: *Scene.Table(keys.Keyed(K)), e: Entity, a: std.mem.Allocator) error{OutOfMemory}![]const keys.Channel(K) {
    const got = v.get(keys.Keyed(K), t, e) orelse return &.{};
    return (try got.value.copy(a)).channels;
}

fn shots(a: std.mem.Allocator, s: *Scene, c: Camera) error{OutOfMemory}![]const Shot {
    const v = s.view();
    defer v.end();
    const got = v.get(ShotKeys, c.table, c.entity) orelse return &.{};
    const ch = got.value.find("", "") orelse return &.{};
    const out = try a.alloc(Shot, ch.keys.len);
    for (ch.keys, out) |k, *o| {
        const l: transform.Local = .of(k.value.world);
        o.* = .{ .time = k.time, .position = l.position, .rotation = l.rotation, .fov = k.value.fov, .interp = k.interp };
    }
    return out;
}

/// What was found of a file's characters.
pub const Applied = struct {
    found: usize = 0,
    /// The names of those that weren't, in `scratch`
    missing: []const []const u8 = &.{},
};

/// The Studio's timeline replaced by `file`'s, as one undo step. Characters are found by name, each
/// once; those found have their edits and chains replaced too. Render thread.
pub fn apply(posing: *PosingSystem, anim: *Animation, camera: ?Camera, file: File, scratch: std.mem.Allocator) error{OutOfMemory}!Applied {
    const s = posing.scene;
    // Everything timed goes first, so it's the file's alone
    var timed: std.ArrayList(Entity) = .empty;
    anim.tracked(scratch, &timed);
    posing.keyedCharacters(scratch, &timed);
    for (timed.items) |e| {
        anim.removeTrack(e);
        posing.clearKeys(e);
    }
    if (camera) |c| s.clear(ShotKeys, c.table, c.entity);

    const named = try characters(scratch, s);
    const used = try scratch.alloc(bool, named.len);
    @memset(used, false);
    var out: Applied = .{};
    var missing: std.ArrayList([]const u8) = .empty;
    for (file.actors) |actor| {
        const e = for (named, used) |n, *u| {
            if (!u.* and std.mem.eql(u8, n.name, actor.name)) {
                u.* = true;
                break n.entity;
            }
        } else {
            try missing.append(scratch, try scratch.dupe(u8, actor.name));
            continue;
        };
        out.found += 1;
        posing.reset(e);
        try s.loadEdits(e, actor.edits);
        if (actor.ik.len > 0) try s.set(own.IkChains, &posing.chains, e, .{ .chains = actor.ik });
        if (actor.clips.len > 0) try s.set(Animation.Track, &anim.tracks, e, .{ .blocks = try sorted(scratch, actor.clips) });
        if (actor.bone_keys.len > 0) try s.set(PosingSystem.BoneKeys, &posing.bone_keys, e, .{ .channels = actor.bone_keys });
        if (actor.shape_keys.len > 0) try s.set(PosingSystem.ShapeKeys, &posing.shape_keys, e, .{ .channels = actor.shape_keys });
        if (actor.ik_keys.len > 0) try s.set(PosingSystem.IkKeys, &posing.ik_keys, e, .{ .channels = actor.ik_keys });
    }
    if (camera) |c| if (file.camera.len > 0) {
        const ks = try scratch.alloc(keys.Key(kinds.View.Value), file.camera.len);
        for (file.camera, ks) |sh, *k| k.* = .{
            .time = sh.time,
            .value = .{ .world = .transform(sh.position, sh.rotation, .one), .fov = sh.fov },
            .interp = sh.interp,
        };
        std.mem.sort(keys.Key(kinds.View.Value), ks, {}, earlier(kinds.View.Value));
        const one = [_]ShotKeys.Chan{.{ .mode = .absolute, .keys = ks }};
        try s.set(ShotKeys, c.table, c.entity, .{ .channels = &one });
    };
    anim.seek(@max(file.time, 0));
    s.undo.snapshot(s);
    out.missing = missing.items;
    return out;
}

const Named = struct { entity: Entity, name: []const u8 };

/// The characters there are, by name, in `a`.
fn characters(a: std.mem.Allocator, s: *Scene) error{OutOfMemory}![]const Named {
    var each: std.ArrayList(Entity) = .empty;
    const v = s.view();
    defer v.end();
    try v.with(C.Name, &s.name, a, &each);
    var out: std.ArrayList(Named) = .empty;
    for (each.items) |e| {
        if (e.kind != .character) continue;
        const n = v.get(C.Name, &s.name, e) orelse continue;
        try out.append(a, .{ .entity = e, .name = try a.dupe(u8, n.value.text) });
    }
    return out.items;
}

/// Blocks by start, as a track keeps them, whatever a hand-edited file has.
fn sorted(a: std.mem.Allocator, blocks: []const Animation.Block) error{OutOfMemory}![]const Animation.Block {
    const out = try a.dupe(Animation.Block, blocks);
    std.mem.sort(Animation.Block, out, {}, struct {
        fn less(_: void, x: Animation.Block, y: Animation.Block) bool {
            return x.start < y.start;
        }
    }.less);
    return out;
}

fn earlier(comptime V: type) fn (void, keys.Key(V), keys.Key(V)) bool {
    return struct {
        fn less(_: void, x: keys.Key(V), y: keys.Key(V)) bool {
            return x.time < y.time;
        }
    }.less;
}

// Files, on a thread of their own

/// A dialog's open, or a file's being written.
var busy: Atomic(bool) = .init(false);

/// A file read and parsed, for the render thread to put on.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    file: File = .{},
    name: []const u8 = "",

    pub fn destroy(l: *Loaded) void {
        l.arena.deinit();
        gpa.destroy(l);
    }
};

/// The last one read, till it's taken.
var ready: Atomic(?*Loaded) = .init(null);

/// What's been read since last time. The render thread's.
pub fn take() ?*Loaded {
    return ready.swap(null, .acq_rel);
}

/// One read but never taken.
pub fn deinit() void {
    if (take()) |l| l.destroy();
}

/// Asks which file, then reads it for `take`. False when a dialog's already up.
pub fn load(toasts: *Toasts) bool {
    if (busy.swap(true, .acquire)) return false;
    Jobs.global.run(.{ .name = "load scene" }, runLoad, .{toasts}) catch {
        busy.store(false, .release);
        _ = toasts.push(.{ .kind = .@"error", .title = "Scene", .text = "Couldn't load a scene." });
    };
    return true;
}

fn runLoad(toasts: *Toasts) void {
    defer busy.store(false, .release);
    const path = pose_file.ask(.open, "Open scene", "", kind, extension) orelse return;
    defer gpa.free(path);
    const io = @import("../host/wraith.zig").ioOf() orelse return;
    const l = gpa.create(Loaded) catch return;
    l.* = .{ .arena = .init(gpa) };
    const a = l.arena.allocator();
    const problem: []const u8 = read: {
        const text = Files.read(io, a, path, Files.default_max) catch |err| {
            log.err("Couldn't read the scene {s}: {t}", .{ path, err });
            break :read "Couldn't read the file.";
        };
        l.file = sal.json.parseLeaky(File, a, text) catch |err| {
            log.err("{s} isn't a scene: {t}", .{ path, err });
            break :read "That isn't a scene file.";
        };
        if (l.file.version > version) break :read "It's from a newer Wraith.";
        l.name = a.dupe(u8, std.fs.path.basename(path)) catch break :read "Not enough memory to load it.";
        if (ready.swap(l, .acq_rel)) |old| old.destroy();
        return;
    };
    l.destroy();
    _ = toasts.push(.{ .kind = .@"error", .title = "Scene", .text = problem });
}

const Job = struct { text: []u8, toasts: *Toasts };

/// Asks where, then writes `file` there. False when one's already being saved.
pub fn save(file: File, toasts: *Toasts) bool {
    if (busy.swap(true, .acquire)) return false;
    started: {
        const text = sal.json.stringifyAlloc(gpa, file, .{ .whitespace = .indent_2 }) catch break :started;
        const job = gpa.create(Job) catch {
            gpa.free(text);
            break :started;
        };
        job.* = .{ .text = text, .toasts = toasts };
        Jobs.global.run(.{ .name = "save scene" }, run, .{job}) catch {
            gpa.free(job.text);
            gpa.destroy(job);
            break :started;
        };
        return true;
    }
    busy.store(false, .release);
    _ = toasts.push(.{ .kind = .@"error", .title = "Scene", .text = "Couldn't save the scene." });
    return true;
}

fn run(job: *Job) void {
    defer busy.store(false, .release);
    defer {
        gpa.free(job.text);
        gpa.destroy(job);
    }
    const path = pose_file.ask(.save, "Save scene", "scene" ++ extension, kind, extension) orelse return;
    defer gpa.free(path);
    const io = @import("../host/wraith.zig").ioOf() orelse return;
    Files.write(io, path, job.text) catch |err| {
        log.err("Couldn't save the scene to {s}: {t}", .{ path, err });
        _ = job.toasts.push(.{ .kind = .@"error", .title = "Scene", .text = "Couldn't save the scene." });
        return;
    };
    _ = job.toasts.push(.{ .kind = .success, .title = "Scene saved", .text = std.fs.path.basename(path), .seconds = 2 });
}

const testing = std.testing;

test "the timeline saves as JSON and comes back onto characters by name, the camera's keys too" {
    var scene: Scene = undefined;
    try scene.init(testing.allocator);
    defer scene.deinit();
    var posing: PosingSystem = undefined;
    try posing.init(testing.allocator, &scene);
    defer posing.deinit();
    var anim: Animation = undefined;
    try anim.init(testing.allocator, &scene);
    defer anim.deinit();
    var shot_keys: Scene.Table(ShotKeys) = .init(testing.allocator);
    shot_keys.undoable = true;
    try scene.add(ShotKeys, &shot_keys);
    defer {
        scene.drop(&shot_keys);
        shot_keys.deinit();
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bones = [_]C.Bone{ .{ .name = "root", .parent = -1 }, .{ .name = "arm", .parent = 0 } };
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    const cam: Entity = .{ .owner = 1, .kind = .camera, .id = 0 };
    try scene.set(C.Skeleton, &scene.skeleton, kai, .{ .bones = &bones });
    try scene.set(C.Name, &scene.name, kai, .{ .text = "Kai" });
    posing.setBone(kai, "arm", .{ .position = .{ .y = 2 } });
    posing.keyBone(kai, "arm", 1);
    posing.keyShape(kai, "Face", "blink", 2, 0.5);
    posing.setChain(kai, .{ .tip = "arm", .solver = "wraith.look_at", .options = "+y" });
    posing.keyChain(kai, "arm", 3);
    _ = anim.place(kai, .{ .id = "walk", .length = 2, .loops = true }, 0.5);
    keys.set(kinds.View, &scene, &shot_keys, cam, "", "", 4, .{ .world = .transform(.init(1, 2, 3), .identity, .one), .fov = 0.8 }, .absolute);
    const camera: Camera = .{ .table = &shot_keys, .entity = cam };

    const file = try capture(a, &posing, &anim, camera);
    try testing.expectEqual(1, file.actors.len);
    const text = try sal.json.stringifyAlloc(a, file, .{});
    const back = try sal.json.parseLeaky(File, a, text);
    try testing.expectEqualStrings("Kai", back.actors[0].name);
    try testing.expectEqual(1, back.camera.len);

    // Gone, then back from the file onto another with the same name
    posing.clearKeys(kai);
    posing.reset(kai);
    anim.removeTrack(kai);
    scene.clear(ShotKeys, &shot_keys, cam);
    scene.remove(kai);
    const mira: Entity = .{ .owner = 1, .kind = .character, .id = 9 };
    try scene.set(C.Skeleton, &scene.skeleton, mira, .{ .bones = &bones });
    try scene.set(C.Name, &scene.name, mira, .{ .text = "Kai" });
    const got = try apply(&posing, &anim, camera, back, a);
    try testing.expectEqual(1, got.found);
    try testing.expectEqual(0, got.missing.len);
    var times: std.ArrayList(f64) = .empty;
    posing.keyTimes(mira, a, &times);
    try testing.expectEqualSlices(f64, &.{ 1, 2, 3 }, times.items);
    try testing.expectEqual(1, (anim.trackOf(mira, a).?).blocks.len);
    try testing.expect(posing.chainFor(mira, "arm", a) != null);
    const k = keys.get(kinds.View, &scene, &shot_keys, cam, a).?;
    const at4 = k.find("", "").?.sample(4).?;
    try testing.expect(at4.world.getTranslation().approxEql(.init(1, 2, 3), 1e-5));
    try testing.expectApproxEqAbs(0.8, at4.fov, 1e-6);

    // One that isn't here is said
    var lost = back;
    lost.actors = &.{.{ .name = "Rean" }};
    const none = try apply(&posing, &anim, camera, lost, a);
    try testing.expectEqual(0, none.found);
    try testing.expectEqualStrings("Rean", none.missing[0]);
}
