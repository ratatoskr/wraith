//! `.pose` files: a character as posed and the edits that made it, as JSON. Saved on a thread of its own, since the game's is small.

const std = @import("std");
const Files = @import("../Files.zig");
const Jobs = @import("../Jobs.zig");
const core = @import("wraith_core");
const sal = @import("salamander_runtime");
const api = @import("wraith_api");
const tuft_window = @import("tuft_window");
const Toasts = @import("wraith_ui").Toasts;
const Atomic = @import("tuft_arch").atomic.Value;

const PosingSystem = @import("Posing.zig");
const transform = @import("../scene/transform.zig");
const Scene = @import("../scene/Scene.zig");
const C = Scene.components;
const Entity = Scene.Entity;
const own = @import("components.zig");
const Mat4 = @import("tuft_math").Mat4;

const Posing = api.wraith.Posing;
pub const PoseFile = Posing.PoseFile;

/// Goes up when what's in a file changes.
pub const version = 1;
pub const extension = ".pose";

const log = core.log.scoped(.wraith_runtime);
const gpa = core.heap.named("pose files", std.heap.smp_allocator);

/// `e` as posed, with what it points at in `arena`. Null if it isn't posed.
pub fn capture(arena: std.mem.Allocator, posing: *PosingSystem, e: Entity) error{OutOfMemory}!?PoseFile {
    const s = posing.scene;
    var world: std.ArrayList(Mat4) = .empty;
    if (!try posing.posed.copy(e, arena, &world)) return null;
    var weights: std.ArrayList(f32) = .empty;
    _ = try posing.weights.copy(e, arena, &weights);
    const v = s.view();
    defer v.end();
    const skeleton = (v.get(C.Skeleton, &s.skeleton, e) orelse return null).value.bones;
    const count = @min(skeleton.len, world.items.len);
    const bones = try arena.alloc(Posing.BonePose, count);
    for (bones, 0..) |*b, i| {
        const p = skeleton[i].parent;
        const w = world.items;
        // Its parent's change undone, so it's relative to its parent
        const local = if (p >= 0 and p < i) (if (w[@intCast(p)].inverse()) |up| w[i].mul(up) else w[i]) else w[i];
        b.* = .{ .name = try arena.dupe(u8, skeleton[i].name), .transform = transformOf(.of(local)) };
    }
    var edits: std.ArrayList(Posing.BonePose) = .empty;
    if (v.get(own.BoneEdits, &posing.edits, e)) |got| for (got.value.edits) |ed| {
        try edits.append(arena, .{ .name = try arena.dupe(u8, ed.bone), .transform = transformOf(ed.local) });
    };
    var shapes: std.ArrayList(Posing.ShapePose) = .empty;
    if (v.get(C.Shapes, &s.shapes, e)) |got| for (got.value.shapes, 0..) |sh, i| {
        if (i >= weights.items.len) break;
        try shapes.append(arena, .{ .mesh = try arena.dupe(u8, sh.mesh), .name = try arena.dupe(u8, sh.name), .weight = weights.items[i] });
    };
    var shape_edits: std.ArrayList(Posing.ShapePose) = .empty;
    if (v.get(own.ShapeEdits, &posing.shape_edits, e)) |got| for (got.value.edits) |ed| {
        try shape_edits.append(arena, .{ .mesh = try arena.dupe(u8, ed.mesh), .name = try arena.dupe(u8, ed.shape), .weight = ed.weight });
    };
    const name = if (v.get(C.Name, &s.name, e)) |n| n.value.text else "pose";
    return .{
        .version = version,
        .actor = try arena.dupe(u8, name),
        .bones = bones,
        .edits = edits.items,
        .shapes = shapes.items,
        .shape_edits = shape_edits.items,
    };
}

fn transformOf(l: transform.Local) Posing.Transform {
    return .{ .position = l.position, .rotation = l.rotation, .scale = l.scale };
}

fn localOf(t: Posing.Transform) transform.Local {
    return .{ .position = t.position, .rotation = t.rotation, .scale = t.scale };
}

pub const LoadAs = enum {
    /// Each bone's difference from where it is now to where the file has it, as edits
    diff,
    /// The file's edits as they are
    on_top,
};

/// How many of the file's bones the actor has.
pub const Applied = struct { matched: usize, total: usize };

/// Puts `file` on `e`, in place of its edits, as an edit to undo. Render thread.
pub fn apply(posing: *PosingSystem, e: Entity, file: PoseFile, as: LoadAs, scratch: std.mem.Allocator) error{OutOfMemory}!Applied {
    const shapes_from = if (as == .diff) file.shapes else file.shape_edits;
    const bones_from = if (as == .diff) file.bones else file.edits;
    switch (as) {
        .diff => {
            const bones = try scratch.alloc(PosingSystem.PoseBone, bones_from.len);
            for (bones, bones_from) |*d, b| d.* = .{ .name = b.name, .local = localOf(b.transform).matrix() };
            const shapes = try scratch.alloc(PosingSystem.PoseShape, shapes_from.len);
            for (shapes, shapes_from) |*d, sh| d.* = .{ .mesh = sh.mesh, .name = sh.name, .weight = sh.weight };
            try posing.loadPose(e, bones, shapes);
        },
        .on_top => {
            const s = posing.scene;
            posing.reset(e);
            const edits = try scratch.alloc(own.BoneEdit, bones_from.len);
            for (edits, bones_from) |*d, b| d.* = .{ .bone = b.name, .local = localOf(b.transform) };
            if (edits.len > 0) try s.set(own.BoneEdits, &posing.edits, e, .{ .edits = edits });
            const shapes = try scratch.alloc(own.ShapeEdit, shapes_from.len);
            for (shapes, shapes_from) |*d, sh| d.* = .{ .mesh = sh.mesh, .shape = sh.name, .weight = sh.weight };
            if (shapes.len > 0) try s.set(own.ShapeEdits, &posing.shape_edits, e, .{ .edits = shapes });
            s.undo.snapshot(s);
        },
    }
    var matched: usize = 0;
    const s = posing.scene;
    const v = s.view();
    defer v.end();
    if (v.get(C.Skeleton, &s.skeleton, e)) |sk| for (bones_from) |b| {
        matched += @intFromBool(PosingSystem.boneIndex(sk.value.bones, b.name) != null);
    };
    return .{ .matched = matched, .total = bones_from.len };
}

/// A dialog's open, or a file's being written.
var busy: Atomic(bool) = .init(false);
/// Where the last one went, for the next. The dialog's thread's, while busy.
var last_folder: []u8 = &.{};

const Job = struct {
    text: []u8,
    name: []u8,
    toasts: *Toasts,
};

/// A file read and parsed, for the render thread to put on its character.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    file: PoseFile = undefined,
    entity: Entity,
    as: LoadAs,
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

/// One read but never taken, and the folder kept, as posing goes.
pub fn deinit() void {
    if (take()) |l| l.destroy();
    if (!busy.load(.acquire)) {
        gpa.free(last_folder);
        last_folder = &.{};
    }
}

/// Asks which file, then reads it for `take`. False when a dialog's already up.
pub fn load(e: Entity, as: LoadAs, toasts: *Toasts) bool {
    if (busy.swap(true, .acquire)) return false;
    Jobs.global.run(.{ .name = "load pose" }, runLoad, .{ e, as, toasts }) catch {
        busy.store(false, .release);
        _ = toasts.push(.{ .kind = .@"error", .title = "Pose", .text = "Couldn't load a pose." });
    };
    return true;
}

fn runLoad(e: Entity, as: LoadAs, toasts: *Toasts) void {
    defer busy.store(false, .release);
    const path = ask(.open, "Load pose", "") orelse return;
    defer gpa.free(path);
    const io = @import("../host/wraith.zig").ioOf() orelse return;
    const l = gpa.create(Loaded) catch return;
    l.* = .{ .arena = .init(gpa), .entity = e, .as = as };
    const a = l.arena.allocator();
    const problem: []const u8 = read: {
        const text = Files.read(io, a, path, Files.default_max) catch |err| {
            log.err("Couldn't read the pose {s}: {t}", .{ path, err });
            break :read "Couldn't read the file.";
        };
        l.file = sal.json.parseLeaky(PoseFile, a, text) catch |err| {
            log.err("{s} isn't a pose: {t}", .{ path, err });
            break :read "That isn't a pose file.";
        };
        if (l.file.version > version) break :read "It's from a newer Wraith.";
        l.name = a.dupe(u8, std.fs.path.basename(path)) catch break :read "Not enough memory to load it.";
        if (ready.swap(l, .acq_rel)) |old| old.destroy();
        return;
    };
    l.destroy();
    _ = toasts.push(.{ .kind = .@"error", .title = "Pose", .text = problem });
}

/// The player's pick, or null if they didn't. Remembers its folder for next time.
fn ask(mode: @FieldType(tuft_window.FileDialog, "mode"), title: []const u8, file_name: []const u8) ?[]u8 {
    const picked = tuft_window.pickFile(gpa, .{
        .mode = mode,
        .over = @import("../host/ui.zig").dialogOver(),
        .title = title,
        .folder = last_folder,
        .file_name = file_name,
        .kind = "Wraith pose",
        .extension = extension,
    }) catch |err| {
        log.warn("Couldn't show the dialog: {t}", .{err});
        return null;
    };
    const path = picked orelse return null;
    if (std.fs.path.dirname(path)) |dir| if (gpa.dupe(u8, dir)) |kept| {
        gpa.free(last_folder);
        last_folder = kept;
    } else |_| {};
    return path;
}

/// Asks where, then writes `file` there. False when one's already being saved.
pub fn save(file: PoseFile, toasts: *Toasts) bool {
    if (busy.swap(true, .acquire)) return false;
    started: {
        const text = sal.json.stringifyAlloc(gpa, file, .{ .whitespace = .indent_2 }) catch break :started;
        const job = gpa.create(Job) catch {
            gpa.free(text);
            break :started;
        };
        job.* = .{ .text = text, .name = fileName(gpa, file.actor) catch "", .toasts = toasts };
        Jobs.global.run(.{ .name = "save pose" }, run, .{job}) catch {
            free(job);
            break :started;
        };
        return true;
    }
    busy.store(false, .release);
    _ = toasts.push(.{ .kind = .@"error", .title = "Pose", .text = "Couldn't save the pose." });
    return true;
}

fn free(job: *Job) void {
    gpa.free(job.text);
    if (job.name.len > 0) gpa.free(job.name);
    gpa.destroy(job);
}

/// The actor's name with what paths can't have taken out, and the extension.
fn fileName(a: std.mem.Allocator, actor: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    for (actor) |c| if (std.mem.indexOfScalar(u8, "<>:\"/\\|?*", c) == null and c >= ' ') try out.append(a, c);
    if (out.items.len == 0) try out.appendSlice(a, "pose");
    try out.appendSlice(a, extension);
    return out.toOwnedSlice(a);
}

fn run(job: *Job) void {
    defer busy.store(false, .release);
    defer free(job);
    const path = ask(.save, "Save pose", job.name) orelse return;
    defer gpa.free(path);
    const io = @import("../host/wraith.zig").ioOf() orelse return;
    Files.write(io, path, job.text) catch |err| {
        log.err("Couldn't save the pose to {s}: {t}", .{ path, err });
        _ = job.toasts.push(.{ .kind = .@"error", .title = "Pose", .text = "Couldn't save the pose." });
        return;
    };
    _ = job.toasts.push(.{ .kind = .success, .title = "Pose saved", .text = std.fs.path.basename(path), .seconds = 2 });
}

const testing = std.testing;

test "a character as posed, its edits, and loaded onto another as a diff or on top" {
    var scene: Scene = undefined;
    try scene.init(testing.allocator);
    defer scene.deinit();
    var posing: PosingSystem = undefined;
    try posing.init(testing.allocator, &scene);
    defer posing.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bones = [_]C.Bone{ .{ .name = "root", .parent = -1 }, .{ .name = "arm", .parent = 0 } };
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    const mira: Entity = .{ .owner = 1, .kind = .character, .id = 9 };
    try scene.set(C.Skeleton, &scene.skeleton, kai, .{ .bones = &bones });
    try scene.set(C.Name, &scene.name, kai, .{ .text = "Kai" });
    try scene.set(C.Skeleton, &scene.skeleton, mira, .{ .bones = &bones });
    posing.setBone(kai, "arm", .{ .position = .{ .y = 2 } });
    var matrices = [_]Mat4{ Mat4.translation(.{ .x = 1 }), Mat4.translation(.{ .x = 3 }) };
    posing.pose(kai, &matrices);

    const file = (try capture(a, &posing, kai)).?;
    try testing.expectEqualStrings("Kai", file.actor);
    try testing.expectEqual(2, file.bones.len);
    // Relative to its parent, with the edit in it
    try testing.expectApproxEqAbs(2, file.bones[1].transform.position.x, 1e-5);
    try testing.expectApproxEqAbs(2, file.bones[1].transform.position.y, 1e-5);
    try testing.expectEqual(1, file.edits.len);
    try testing.expectEqualStrings("arm", file.edits[0].name);
    // As JSON and back
    const text = try sal.json.stringifyAlloc(a, file, .{});
    const back = try sal.json.parseLeaky(PoseFile, a, text);
    try testing.expectEqualStrings("arm", back.bones[1].name);

    // Another character, animated somewhere else
    const live = [_]Mat4{ Mat4.translation(.{ .z = 4 }), Mat4.translation(.{ .x = 2, .z = 4 }) };
    const got = try apply(&posing, mira, file, .diff, a);
    try testing.expectEqual(Applied{ .matched = 2, .total = 2 }, got);
    var next = live;
    posing.pose(mira, &next);
    // Where Kai's were
    try testing.expect(next[0].getTranslation().approxEql(.{ .x = 1 }, 1e-4));
    try testing.expect(next[1].getTranslation().approxEql(.{ .x = 3, .y = 2 }, 1e-4));

    // On top: the edit as it was made, on its own animation
    _ = try apply(&posing, mira, file, .on_top, a);
    next = live;
    posing.pose(mira, &next);
    try testing.expect(next[0].getTranslation().approxEql(.{ .z = 4 }, 1e-4));
    try testing.expect(next[1].getTranslation().approxEql(.{ .x = 2, .y = 2, .z = 4 }, 1e-4));
}

test "file names leave out what paths can't have" {
    const name = try fileName(testing.allocator, "Kai: \"Lead\"");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("Kai Lead.pose", name);
}
