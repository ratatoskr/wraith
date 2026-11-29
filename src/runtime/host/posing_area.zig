//! The `Posing` area: game and engine plugins handing posing their characters' bones and weights
//! each frame, posed by the scene's posing system. Only the plugin holding the posing lease counts.
//! Any thread.

const std = @import("std");

const api = @import("wraith_api");
const math = @import("tuft_math");

const Loaded = @import("../PluginLoader.zig").Loaded;
const leases = @import("leases.zig");
const camera_area = @import("camera_area.zig");
const scene_area = @import("scene_area.zig");
const PosingSystem = @import("../posing/Posing.zig");
const Scene = @import("../scene/Scene.zig");
const Entity = Scene.Entity;

const W = api.wraith;
pub const Area = W.Posing;

/// The one posing system, on the scene. Null till `start`.
pub var posing: ?*PosingSystem = null;

/// After the scene starts.
pub fn start(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    const s = scene_area.scene orelse return;
    const p = try allocator.create(PosingSystem);
    errdefer allocator.destroy(p);
    try p.init(allocator, s);
    posing = p;
}

/// Before the scene stops, once nothing poses through it.
pub fn stop(allocator: std.mem.Allocator) void {
    const p = posing orelse return;
    posing = null;
    p.deinit();
    allocator.destroy(p);
}

/// Null for a kind from a newer API this Wraith doesn't know.
fn entityOf(loaded: *Loaded, id: W.Scene.Id) ?Entity {
    const kind: Scene.Kind = switch (id.kind) {
        _ => return null,
        inline else => |k| @field(Scene.Kind, @tagName(k)),
    };
    return .{ .owner = @intFromPtr(&loaded.owner), .kind = kind, .id = id.key };
}

pub const Impl = struct {
    pub fn claim(loaded: *Loaded, changed: ?W.Lease.Changed) api.salamander.Plain(W.Posing, "claim") {
        return camera_area.claimFor(loaded, .posing, changed);
    }

    /// False for a plugin that doesn't hold posing, so it can skip handing bones over.
    pub fn active(loaded: *Loaded) bool {
        if (!leases.holds(loaded, .posing)) return false;
        const p = posing orelse return false;
        return p.active();
    }

    pub fn pose(loaded: *Loaded, entity: W.Scene.Id, matrices: *math.Mat4) void {
        if (!leases.holds(loaded, .posing)) return;
        const p = posing orelse return;
        p.pose(entityOf(loaded, entity) orelse return, @ptrCast(matrices));
    }

    pub fn shapes(loaded: *Loaded, entity: W.Scene.Id, weights: *f32) void {
        if (!leases.holds(loaded, .posing)) return;
        const p = posing orelse return;
        p.shapes(entityOf(loaded, entity) orelse return, @ptrCast(weights));
    }

    pub fn wanted(loaded: *Loaded, entity: W.Scene.Id) bool {
        if (!leases.holds(loaded, .posing)) return false;
        const p = posing orelse return false;
        return p.wanted(entityOf(loaded, entity) orelse return false);
    }
};
