//! The free camera for plugins, which they hand the game's camera to. Any thread.

const std = @import("std");

const api = @import("wraith_api");
const math = @import("tuft_math");
const sync = @import("tuft_sys").sync;

const Camera = @import("../camera/Camera.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;
const OnGone = @import("Owned.zig").OnGone;
const leases = @import("leases.zig");
const wraith = @import("wraith.zig");
const Owner = @import("tuft_event").Owner;
const frame = @import("frame.zig");
const scene_area = @import("scene_area.zig");
const game_area = @import("game_area.zig");
const Scene = @import("../scene/Scene.zig");
const Entity = Scene.Entity;

const W = api.wraith;
pub const FreeCamera = W.FreeCamera;
pub const Posing = W.Posing;

var camera: ?*Camera = null;
/// Held shared while calling in, so `set(null)` waits for calls in flight.
var lock: sync.RwLock = .{};

/// The free camera, from the shell. Set null before it goes.
pub fn set(c: ?*Camera) void {
    lock.lock();
    defer lock.unlock();
    camera = c;
}

/// The free camera, held so it can't go till `release`. Null without one, which needs no release.
pub fn acquire() ?*Camera {
    lock.lockShared();
    if (camera) |c| return c;
    lock.unlockShared();
    return null;
}

pub fn release() void {
    lock.unlockShared();
}

/// A lease on `part` as the plugin's `Lease`, for `claim`s.
pub fn claimFor(loaded: *Loaded, comptime part: leases.Part, changed: ?W.Lease.Changed) api.salamander.Plain(if (part == .camera) W.FreeCamera else W.Posing, "claim") {
    const t = wraith.tablesOf(loaded) orelse {
        if (changed) |c| c.release();
        return error.Failed;
    };
    const l = leases.claim(loaded, part, changed, null) catch return error.Failed;
    return .init(l, t.lease);
}

pub const CameraImpl = struct {
    pub fn claim(loaded: *Loaded, changed: ?W.Lease.Changed) api.salamander.Plain(W.FreeCamera, "claim") {
        return claimFor(loaded, .camera, changed);
    }

    /// The game's camera, viewed through from now.
    pub fn steer(loaded: *Loaded, entity: u64, state: *W.FreeCamera.State) void {
        if (!leases.holds(loaded, .camera)) return;
        const e: Entity = .{ .owner = @intFromPtr(&loaded.owner), .kind = .camera, .id = entity };
        frame.viewThrough(e);
        lock.lockShared();
        defer lock.unlockShared();
        const c = camera orelse return;
        if (game_area.world()) |w| c.world(w);
        c.camera(entity, state);
    }

    pub fn focus(_: *Loaded, point: math.Vec3) void {
        lock.lockShared();
        defer lock.unlockShared();
        if (camera) |c| c.focus(point);
    }

    pub fn active(_: *Loaded) bool {
        lock.lockShared();
        defer lock.unlockShared();
        const c = camera orelse return false;
        return c.active();
    }
};
