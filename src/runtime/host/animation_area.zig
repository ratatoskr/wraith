//! The `Animation` area: the posing holder's engine listing clips, and sampling the Studio's pick each frame.

const std = @import("std");

const api = @import("wraith_api");
const sal = @import("salamander_runtime");
const core = @import("wraith_core");

const Loaded = @import("../PluginLoader.zig").Loaded;
const leases = @import("leases.zig");
const scene_area = @import("scene_area.zig");
const host_wraith = @import("wraith.zig");
const scratch = @import("scratch.zig");
const AnimationSystem = @import("../posing/Animation.zig");
const Scene = @import("../scene/Scene.zig");
const Entity = Scene.Entity;
const OnGone = @import("Owned.zig").OnGone;
const Owner = @import("tuft_event").Owner;

const W = api.wraith;
pub const Area = W.Animation;

/// The one animation system, on the scene. Null till `start`.
pub var animation: ?*AnimationSystem = null;

/// After the scene starts.
pub fn start(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    const s = scene_area.scene orelse return;
    const a = try allocator.create(AnimationSystem);
    errdefer allocator.destroy(a);
    try a.init(allocator, s);
    animation = a;
}

/// Before the scene stops.
pub fn stop(allocator: std.mem.Allocator) void {
    const a = animation orelse return;
    animation = null;
    a.deinit();
    allocator.destroy(a);
}

const gpa = core.heap.main;

var cleanup: OnGone(.closing, ownerGone) = .{};

fn ownerGone(owner: *Owner) void {
    const a = animation orelse return;
    a.removeOwner(@intFromPtr(owner));
}

/// The plugin's handler, called under the system's lock, so one call at a time.
const PluginClips = struct {
    clips: W.Animation.Clips,

    fn list(ctx: *anyopaque, e: Entity, a: std.mem.Allocator) ?[]const AnimationSystem.Clip {
        const self: *PluginClips = @ptrCast(@alignCast(ctx));
        const got = self.clips.invoke(.{idOf(e)});
        if (got.len == 0) return null;
        const out = a.alloc(AnimationSystem.Clip, got.len) catch return null;
        for (got, out) |c, *o| o.* = .{
            .id = a.dupe(u8, c.id.get()) catch return null,
            .title = a.dupe(u8, c.title.get()) catch return null,
            .length = c.length,
            .loops = c.loops,
        };
        return out;
    }

    fn release(ctx: *anyopaque) void {
        const self: *PluginClips = @ptrCast(@alignCast(ctx));
        self.clips.release();
        gpa.destroy(self);
    }
};

/// Null for a kind from a newer API this Wraith doesn't know.
fn entityOf(loaded: *Loaded, id: W.Scene.Id) ?Entity {
    const kind: Scene.Kind = switch (id.kind) {
        _ => return null,
        inline else => |k| @field(Scene.Kind, @tagName(k)),
    };
    return .{ .owner = @intFromPtr(&loaded.owner), .kind = kind, .id = id.key };
}

fn idOf(e: Entity) W.Scene.Id {
    return .{ .kind = switch (e.kind) {
        inline else => |k| @field(W.Scene.Kind, @tagName(k)),
    }, .key = e.id };
}

pub const Impl = struct {
    pub fn setClips(loaded: *Loaded, clips: W.Animation.Clips) sal.Plain(Area, "setClips") {
        const a = animation orelse {
            clips.release();
            return error.Unavailable;
        };
        if (!leases.holds(loaded, .posing)) {
            clips.release();
            return error.NotHolder;
        }
        const lease = cleanup.lease(&loaded.owner) orelse {
            clips.release();
            return error.Failed;
        };
        defer lease.end();
        const pc = gpa.create(PluginClips) catch {
            clips.release();
            return error.Failed;
        };
        pc.* = .{ .clips = clips };
        a.setSource(.{ .ctx = pc, .list = PluginClips.list, .release = PluginClips.release, .owner = @intFromPtr(&loaded.owner) });
    }

    pub fn drive(loaded: *Loaded, entity: W.Scene.Id) ?W.Animation.Sample {
        if (!leases.holds(loaded, .posing)) return null;
        const a = animation orelse return null;
        const got = a.drive(entityOf(loaded, entity) orelse return null, scratch.begin()) orelse return null;
        return .{ .clip = got.clip, .time = got.time };
    }

    pub fn time(_: *Loaded) f64 {
        const a = animation orelse return 0;
        return a.time();
    }

    pub fn playing(_: *Loaded) bool {
        const a = animation orelse return false;
        return a.playing();
    }
};

/// Some character's driven, so the engine keeps handing them over.
pub fn any() bool {
    const a = animation orelse return false;
    return a.any();
}

/// Has clips placed, so the game animates it in full.
pub fn driven(e: Entity) bool {
    const a = animation orelse return false;
    return a.hasClips(e);
}

test "the posing holder's clips are listed, and its characters driven by the Studio's pick" {
    const testing = std.testing;
    try scene_area.start(testing.allocator);
    defer scene_area.stop(testing.allocator);
    try start(testing.allocator);
    defer stop(testing.allocator);
    var game: Loaded = undefined;
    game.initForTest(testing.allocator, "kai");
    var gone = false;
    defer if (!gone) {
        game.deinitForTest();
        host_wraith.forget(&game);
    };
    const Engine = struct {
        asked: ?W.Scene.Id = null,
        fn clips(self: *@This(), id: W.Scene.Id) []const W.Animation.Clip {
            self.asked = id;
            return &.{ .{ .id = "idle", .title = "Idle", .length = 2, .loops = true }, .{ .id = "wave", .title = "", .length = 1, .loops = false } };
        }
    };
    var engine: Engine = .{};
    const id: W.Scene.Id = .{ .kind = .character, .key = 9 };
    try testing.expectError(error.NotHolder, Impl.setClips(&game, W.Animation.Clips.init(&engine, Engine.clips)));
    _ = try leases.claim(&game, .posing, null, null);
    try Impl.setClips(&game, W.Animation.Clips.init(&engine, Engine.clips));
    const a = animation.?;
    const e = entityOf(&game, id).?;
    const list = a.clips(e, testing.allocator).?;
    defer {
        for (list) |c| {
            testing.allocator.free(c.id);
            testing.allocator.free(c.title);
        }
        testing.allocator.free(list);
    }
    try testing.expectEqual(9, engine.asked.?.key);
    try testing.expectEqualStrings("wave", list[1].id);
    try testing.expect(Impl.drive(&game, id) == null);
    a.seek(0.75);
    _ = a.place(e, list[1], 0.25).?;
    try testing.expect(driven(e) and any());
    const d = Impl.drive(&game, id).?;
    try testing.expectEqualStrings("wave", d.clip);
    try testing.expectApproxEqAbs(0.5, d.time, 1e-9);
    game.deinitForTest();
    host_wraith.forget(&game);
    gone = true;
    try testing.expect(!a.hasSource());
}
