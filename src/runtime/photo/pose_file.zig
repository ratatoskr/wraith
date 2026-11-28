//! `.pose` files: an actor as posed and the edits that made it, as JSON. Saved on a thread of its own, since the game's is small.

const std = @import("std");
const Files = @import("../Files.zig");
const Jobs = @import("../Jobs.zig");
const core = @import("wraith_core");
const sal = @import("salamander_runtime");
const api = @import("wraith_api");
const tuft_window = @import("tuft_window");
const Toasts = @import("wraith_ui").Toasts;

const poses = @import("pose.zig");
const transform = @import("transform.zig");
const Mat4 = @import("tuft_math").Mat4;

const Posing = api.wraith.Posing;
pub const PoseFile = Posing.PoseFile;

/// Goes up when what's in a file changes.
pub const version = 1;
pub const extension = ".pose";

const log = core.log.scoped(.wraith_runtime);
const gpa = core.heap.named("pose files", std.heap.smp_allocator);

/// `a` as posed, with what it points at in `arena`. Under the store's lock.
pub fn capture(arena: std.mem.Allocator, store: *const poses.Store, a: *const poses.Actor) error{OutOfMemory}!PoseFile {
    const count = a.count;
    const bones = try arena.alloc(Posing.BonePose, count);
    for (bones, 0..) |*b, i| {
        const p = a.parents[i];
        // Its parent's change undone, so it's relative to its parent
        const local = if (p >= 0 and p < i) (if (a.world[@intCast(p)].inverse()) |up| a.world[i].mul(up) else a.world[i]) else a.world[i];
        b.* = .{ .name = try arena.dupe(u8, a.names[i].get()), .transform = transformOf(.of(local)) };
    }
    var edits: std.ArrayList(Posing.BonePose) = .empty;
    for (store.edits.items) |*e| if (e.actor == a.id) {
        try edits.append(arena, .{ .name = try arena.dupe(u8, e.bone.get()), .transform = transformOf(e.local()) });
    };
    const shapes = try arena.alloc(Posing.ShapePose, a.shape_count);
    for (shapes, 0..) |*sh, i| sh.* = .{
        .mesh = try arena.dupe(u8, a.shape_meshes[i].get()),
        .name = try arena.dupe(u8, a.shape_names[i].get()),
        .weight = a.weights[i],
    };
    var shape_edits: std.ArrayList(Posing.ShapePose) = .empty;
    for (store.shape_edits.items) |*e| if (e.actor == a.id) {
        try shape_edits.append(arena, .{ .mesh = try arena.dupe(u8, e.mesh.get()), .name = try arena.dupe(u8, e.shape.get()), .weight = e.weight });
    };
    return .{
        .version = version,
        .actor = try arena.dupe(u8, a.name.get()),
        .bones = bones,
        .edits = edits.items,
        .shapes = shapes,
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

/// Puts `file` on `actor`, in place of its edits. Under the store's lock.
pub fn apply(store: *poses.Store, actor: u64, file: PoseFile, as: LoadAs, scratch: std.mem.Allocator) error{OutOfMemory}!Applied {
    const shapes_from = if (as == .diff) file.shapes else file.shape_edits;
    const shapes = try scratch.alloc(poses.PoseShape, shapes_from.len);
    for (shapes, shapes_from) |*d, sh| d.* = .{ .mesh = sh.mesh, .name = sh.name, .weight = sh.weight };
    const bones_from = if (as == .diff) file.bones else file.edits;
    switch (as) {
        .diff => {
            const bones = try scratch.alloc(poses.PoseBone, bones_from.len);
            for (bones, bones_from) |*d, b| d.* = .{ .name = b.name, .local = localOf(b.transform).matrix() };
            try store.loadPose(actor, bones, shapes);
        },
        .on_top => {
            const edits = try scratch.alloc(poses.PoseEdit, bones_from.len);
            for (edits, bones_from) |*d, b| d.* = .{ .name = b.name, .local = localOf(b.transform) };
            try store.setEdits(actor, edits, shapes);
        },
    }
    var matched: usize = 0;
    if (store.byId(actor)) |a| for (bones_from) |b| {
        matched += @intFromBool(a.find(b.name) != null);
    };
    return .{ .matched = matched, .total = bones_from.len };
}

/// A dialog's open, or a file's being written.
var busy: std.atomic.Value(bool) = .init(false);
/// Where the last one went, for the next. The saving thread's, while busy.
var last_folder: [std.fs.max_path_bytes]u8 = undefined;
var last_folder_len: usize = 0;

const Job = struct {
    text: []u8,
    name: []u8,
    toasts: *Toasts,
};

/// A file read and parsed, for the render thread to put on its actor.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    file: PoseFile = undefined,
    actor: u64,
    as: LoadAs,
    name: []const u8 = "",

    pub fn destroy(l: *Loaded) void {
        l.arena.deinit();
        gpa.destroy(l);
    }
};

/// The last one read, till it's taken.
var ready: std.atomic.Value(?*Loaded) = .init(null);

/// What's been read since last time. The render thread's.
pub fn take() ?*Loaded {
    return ready.swap(null, .acq_rel);
}

/// One read but never taken, as posing goes.
pub fn deinit() void {
    if (take()) |l| l.destroy();
}

/// Asks which file, then reads it for `take`. False when a dialog's already up.
pub fn load(actor: u64, as: LoadAs, toasts: *Toasts) bool {
    if (busy.swap(true, .acquire)) return false;
    Jobs.global.run(.{ .name = "load pose" }, runLoad, .{ actor, as, toasts }) catch {
        busy.store(false, .release);
        _ = toasts.push(.{ .kind = .@"error", .title = "Pose", .text = "Couldn't load a pose." });
    };
    return true;
}

fn runLoad(actor: u64, as: LoadAs, toasts: *Toasts) void {
    defer busy.store(false, .release);
    const path = ask(.open, "Load pose", "") orelse return;
    defer gpa.free(path);
    const io = @import("../host/wraith.zig").ioOf() orelse return;
    const l = gpa.create(Loaded) catch return;
    l.* = .{ .arena = .init(gpa), .actor = actor, .as = as };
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
    const window = @import("../host/ui.zig").gameWindow();
    // Over the game, not owned by it, which would tie the dialog to the game's message loop
    const over: ?tuft_window.Handle = if (window != 0) @ptrFromInt(window) else null;
    const picked = tuft_window.pickFile(gpa, .{
        .mode = mode,
        .over = over,
        .title = title,
        .folder = last_folder[0..last_folder_len],
        .file_name = file_name,
        .kind = "Wraith pose",
        .extension = extension,
    }) catch |err| {
        log.warn("Couldn't show the dialog: {t}", .{err});
        return null;
    };
    const path = picked orelse return null;
    if (std.fs.path.dirname(path)) |dir| if (dir.len <= last_folder.len) {
        @memcpy(last_folder[0..dir.len], dir);
        last_folder_len = dir.len;
    };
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

test "an actor as posed, and its edits" {
    var store: poses.Store = .init(testing.allocator);
    defer store.deinit();
    const Bone = struct { name: []const u8, parent: i32 };
    const bones = [_]Bone{ .{ .name = "root", .parent = -1 }, .{ .name = "arm", .parent = 0 } };
    var matrices = [_]Mat4{ Mat4.translation(.{ .x = 1 }), Mat4.translation(.{ .x = 3 }) };
    const e = store.edit(7, "arm").?;
    e.position = .{ .y = 2 };
    store.pose(7, "Kai", &bones, &matrices, .identity);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file = try capture(arena.allocator(), &store, store.byId(7).?);
    try testing.expectEqualStrings("Kai", file.actor);
    try testing.expectEqual(2, file.bones.len);
    // Relative to its parent, with the edit in it
    try testing.expectApproxEqAbs(2, file.bones[1].transform.position.x, 1e-5);
    try testing.expectApproxEqAbs(2, file.bones[1].transform.position.y, 1e-5);
    try testing.expectEqual(1, file.edits.len);
    try testing.expectEqualStrings("arm", file.edits[0].name);

    // As JSON and back
    const text = try sal.json.stringifyAlloc(arena.allocator(), file, .{});
    const back = try sal.json.parseLeaky(PoseFile, arena.allocator(), text);
    try testing.expectEqualStrings("arm", back.bones[1].name);
    try testing.expectApproxEqAbs(2, back.edits[0].transform.position.y, 1e-5);
}

test "loaded onto another actor, as a diff or on top" {
    const Bone = struct { name: []const u8, parent: i32 };
    const bones = [_]Bone{ .{ .name = "root", .parent = -1 }, .{ .name = "arm", .parent = 0 } };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var from: poses.Store = .init(testing.allocator);
    defer from.deinit();
    var matrices = [_]Mat4{ Mat4.translation(.{ .x = 1 }), Mat4.translation(.{ .x = 3 }) };
    from.edit(7, "arm").?.position = .{ .y = 2 };
    from.pose(7, "Kai", &bones, &matrices, .identity);
    const file = try capture(a, &from, from.byId(7).?);

    var to: poses.Store = .init(testing.allocator);
    defer to.deinit();
    // Another actor, animated somewhere else
    var live = [_]Mat4{ Mat4.translation(.{ .z = 4 }), Mat4.translation(.{ .x = 2, .z = 4 }) };
    to.pose(9, "Mira", &bones, &live, .identity);
    const got = try apply(&to, 9, file, .diff, a);
    try testing.expectEqual(Applied{ .matched = 2, .total = 2 }, got);
    var next = live;
    to.pose(9, "Mira", &bones, &next, .identity);
    // Where Kai's were
    try testing.expect(next[0].getTranslation().approxEql(.{ .x = 1 }, 1e-4));
    try testing.expect(next[1].getTranslation().approxEql(.{ .x = 3, .y = 2 }, 1e-4));

    // On top: the edit as it was made, on its own animation
    _ = try apply(&to, 9, file, .on_top, a);
    next = live;
    to.pose(9, "Mira", &bones, &next, .identity);
    try testing.expect(next[0].getTranslation().approxEql(.{ .z = 4 }, 1e-4));
    try testing.expect(next[1].getTranslation().approxEql(.{ .x = 2, .y = 2, .z = 4 }, 1e-4));
}

test "file names leave out what paths can't have" {
    const name = try fileName(testing.allocator, "Kai: \"Lead\"");
    defer testing.allocator.free(name);
    try testing.expectEqualStrings("Kai Lead.pose", name);
}
