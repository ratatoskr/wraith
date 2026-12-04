//! The `Studio` area: scripts reading characters' bones and posing them, the free camera, keys and the
//! clock. Reading's any thread; changing is the render thread's.

const std = @import("std");

const api = @import("wraith_api");
const sal = @import("salamander_runtime");
const math = @import("tuft_math");

const Loaded = @import("../PluginLoader.zig").Loaded;
const scratch = @import("scratch.zig");
const frame = @import("frame.zig");
const scene_area = @import("scene_area.zig");
const posing_area = @import("posing_area.zig");
const animation_area = @import("animation_area.zig");
const camera_area = @import("camera_area.zig");
const game_area = @import("game_area.zig");
const Camera = @import("../camera/Camera.zig");
const PosingSystem = @import("../posing/Posing.zig");
const Scene = @import("../scene/Scene.zig");
const C = Scene.components;
const Entity = Scene.Entity;
const Keys = Scene.keys;

const W = api.wraith;
pub const Area = W.Studio;
const Mat4 = math.Mat4;

fn Ret(comptime name: []const u8) type {
    return sal.Plain(Area, name);
}

fn entityOf(r: W.Studio.Ref) ?Entity {
    const kind: Scene.Kind = switch (r.kind) {
        _ => return null,
        inline else => |k| @field(Scene.Kind, @tagName(k)),
    };
    return .{ .owner = @intCast(r.owner), .kind = kind, .id = r.key };
}

fn refOf(e: Entity) W.Studio.Ref {
    return .{ .owner = e.owner, .kind = switch (e.kind) {
        inline else => |k| @field(W.Scene.Kind, @tagName(k)),
    }, .key = e.id };
}

fn interpOf(i: W.Studio.Interp) Keys.Interp {
    return switch (i) {
        .linear => .linear,
        .step => .step,
        else => .smooth,
    };
}

/// Posing, on the render thread, for a change.
fn changing() error{ Unavailable, WrongThread }!*PosingSystem {
    if (!frame.onRenderThread()) return error.WrongThread;
    return posing_area.posing orelse error.Unavailable;
}

/// A character that's still around.
fn character(p: *PosingSystem, r: W.Studio.Ref) error{NotFound}!Entity {
    const e = entityOf(r) orelse return error.NotFound;
    return if (p.scene.has(e)) e else error.NotFound;
}

fn toWorld(s: *Scene, e: Entity) Mat4 {
    const v = s.view();
    defer v.end();
    return if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else .identity;
}

fn bonesOf(s: *Scene, e: Entity, a: std.mem.Allocator) ?[]const C.Bone {
    const v = s.view();
    defer v.end();
    const sk = v.get(C.Skeleton, &s.skeleton, e) orelse return null;
    return (sk.value.copy(a) catch return null).bones;
}

/// The free camera, on the render thread.
fn withCamera(comptime f: anytype, args: anytype) Ret("setCamera") {
    if (!frame.onRenderThread()) return error.WrongThread;
    const c = camera_area.acquire() orelse return error.Unavailable;
    defer camera_area.release();
    return @call(.auto, f, .{c} ++ args);
}

pub const Impl = struct {
    pub fn characters(_: *Loaded) Ret("characters") {
        const s = scene_area.scene orelse return &.{};
        const a = scratch.begin();
        var each: std.ArrayList(Entity) = .empty;
        const v = s.view();
        defer v.end();
        v.with(C.Name, &s.name, a, &each) catch return &.{};
        var out: std.ArrayList(W.Studio.Character) = .empty;
        for (each.items) |e| {
            if (e.kind != .character) continue;
            const n = v.get(C.Name, &s.name, e) orelse continue;
            if (n.value.text.len == 0) continue;
            out.append(a, .{ .ref = refOf(e), .name = a.dupe(u8, n.value.text) catch break }) catch break;
        }
        return out.items;
    }

    pub fn bones(_: *Loaded, r: W.Studio.Ref) Ret("bones") {
        const p = posing_area.posing orelse return error.Unavailable;
        const e = try character(p, r);
        const a = scratch.begin();
        const list = bonesOf(p.scene, e, a) orelse return error.NotPosed;
        var posed: std.ArrayList(Mat4) = .empty;
        if (!(p.posed.copy(e, a, &posed) catch return error.Failed) or posed.items.len != list.len) return error.NotPosed;
        const world = toWorld(p.scene, e);
        const out = a.alloc(W.Studio.Bone, list.len) catch return error.Failed;
        for (list, posed.items, out) |b, m, *o| {
            const w = m.mul(world);
            o.* = .{ .name = b.name, .parent = b.parent, .position = w.getTranslation(), .rotation = w.rotation() };
        }
        return out;
    }

    pub fn shapes(_: *Loaded, r: W.Studio.Ref) Ret("shapes") {
        const p = posing_area.posing orelse return error.Unavailable;
        const e = try character(p, r);
        const a = scratch.begin();
        var weights: std.ArrayList(f32) = .empty;
        _ = p.weights.copy(e, a, &weights) catch return error.Failed;
        const s = p.scene;
        const v = s.view();
        defer v.end();
        const list = (v.get(C.Shapes, &s.shapes, e) orelse return &.{}).value.shapes;
        const out = a.alloc(W.Studio.Shape, list.len) catch return error.Failed;
        for (list, out, 0..) |sh, *o, i| o.* = .{
            .mesh = a.dupe(u8, sh.mesh) catch return error.Failed,
            .name = a.dupe(u8, sh.name) catch return error.Failed,
            .weight = if (i < weights.items.len) weights.items[i] else 0,
        };
        return out;
    }

    pub fn setBone(_: *Loaded, r: W.Studio.Ref, bone: []const u8, change: W.Posing.Transform) Ret("setBone") {
        const p = try changing();
        p.setBone(try character(p, r), bone, .{ .position = change.position, .rotation = change.rotation, .scale = change.scale });
    }

    pub fn clearBone(_: *Loaded, r: W.Studio.Ref, bone: []const u8) Ret("clearBone") {
        const p = try changing();
        p.setBone(try character(p, r), bone, null);
    }

    pub fn setShape(_: *Loaded, r: W.Studio.Ref, mesh: []const u8, shape: []const u8, weight: f32) Ret("setShape") {
        const p = try changing();
        p.setShape(try character(p, r), mesh, shape, std.math.clamp(weight, 0, 1));
    }

    pub fn clearShape(_: *Loaded, r: W.Studio.Ref, mesh: []const u8, shape: []const u8) Ret("clearShape") {
        const p = try changing();
        p.setShape(try character(p, r), mesh, shape, null);
    }

    pub fn restPose(_: *Loaded, r: W.Studio.Ref) Ret("restPose") {
        const p = try changing();
        const e = try character(p, r);
        if (!p.hasRest(e)) return error.NotFound;
        p.toRest(e, &.{});
    }

    pub fn reset(_: *Loaded, r: W.Studio.Ref) Ret("reset") {
        const p = try changing();
        p.reset(try character(p, r));
    }

    pub fn addChain(_: *Loaded, r: W.Studio.Ref, tip: []const u8, count: u32, solver: []const u8) Ret("addChain") {
        const p = try changing();
        const e = try character(p, r);
        const a = scratch.begin();
        const list = bonesOf(p.scene, e, a) orelse return error.NotPosed;
        if (PosingSystem.boneIndex(list, tip) == null) return error.NotFound;
        const id = if (solver.len > 0) solver else "wraith.ccd";
        const info = (p.solvers.info(id, a) catch return error.Failed) orelse return error.NotFound;
        if (p.posed.at(e, 0) == null) return error.NotPosed;
        p.setChain(e, p.newChain(e, list, tip, info, if (count > 0) count else null, game_area.metre()));
    }

    pub fn setIkTarget(_: *Loaded, r: W.Studio.Ref, tip: []const u8, position: math.Vec3) Ret("setIkTarget") {
        const p = try changing();
        const e = try character(p, r);
        const a = scratch.begin();
        var c = p.chainFor(e, tip, a) orelse return error.NotFound;
        const from_world = toWorld(p.scene, e).inverse() orelse Mat4.identity;
        c.target.position = if (c.space == .character) from_world.transformPoint(position) else position;
        p.setChain(e, c);
    }

    pub fn setIkWeight(_: *Loaded, r: W.Studio.Ref, tip: []const u8, weight: f32) Ret("setIkWeight") {
        const p = try changing();
        const e = try character(p, r);
        var c = p.chainFor(e, tip, scratch.begin()) orelse return error.NotFound;
        c.weight = std.math.clamp(weight, 0, 1);
        p.setChain(e, c);
    }

    pub fn removeChain(_: *Loaded, r: W.Studio.Ref, tip: []const u8) Ret("removeChain") {
        const p = try changing();
        const e = try character(p, r);
        if (!p.hasChains(e)) return error.NotFound;
        p.removeChain(e, tip);
    }

    pub fn camera(_: *Loaded) ?W.Studio.Shot {
        const c = camera_area.acquire() orelse return null;
        defer camera_area.release();
        const m = c.transform() orelse return null;
        return .{ .position = m.getTranslation(), .rotation = m.rotation(), .fov = c.fovDegrees() orelse 0 };
    }

    pub fn setCamera(_: *Loaded, shot: W.Studio.Shot) Ret("setCamera") {
        return withCamera(struct {
            fn f(c: *Camera, sh: W.Studio.Shot) Ret("setCamera") {
                c.setTransform(.transform(sh.position, sh.rotation.normalize(), .one));
                if (sh.fov > 0) c.setFov(sh.fov);
            }
        }.f, .{shot});
    }

    pub fn aimCamera(_: *Loaded, position: math.Vec3, target: math.Vec3, fov: f32) Ret("aimCamera") {
        return withCamera(struct {
            fn f(c: *Camera, from: math.Vec3, to: math.Vec3, degrees: f32) Ret("setCamera") {
                if (c.worldBasis() == null) return error.NoCamera;
                c.aim(from, to);
                if (degrees > 0) c.setFov(degrees);
            }
        }.f, .{ position, target, fov });
    }

    pub fn worldAxes(_: *Loaded) ?W.Studio.Axes {
        const c = camera_area.acquire() orelse return null;
        defer camera_area.release();
        const b = c.worldBasis() orelse return null;
        return .{ .up = .from(b.up), .look = .from(b.look), .right = .from(b.right) };
    }

    pub fn keyPose(_: *Loaded, r: W.Studio.Ref, at: f64) Ret("keyPose") {
        const p = try changing();
        p.keyPose(try character(p, r), @max(at, 0));
    }

    pub fn keyCamera(_: *Loaded, at: f64) Ret("keyCamera") {
        return withCamera(struct {
            fn f(c: *Camera, t: f64) Ret("setCamera") {
                if (c.keyable() == null) return error.NoCamera;
                c.keyCamera(@max(t, 0));
            }
        }.f, .{at});
    }

    pub fn setKeyInterp(_: *Loaded, r: W.Studio.Ref, at: f64, interp: W.Studio.Interp) Ret("setKeyInterp") {
        const p = try changing();
        p.setKeyInterp(try character(p, r), at, interpOf(interp));
    }

    pub fn setCameraKeyInterp(_: *Loaded, at: f64, interp: W.Studio.Interp) Ret("setCameraKeyInterp") {
        return withCamera(struct {
            fn f(c: *Camera, t: f64, i: W.Studio.Interp) Ret("setCamera") {
                c.setKeyInterp(c.keyable() orelse return error.NoCamera, t, interpOf(i));
            }
        }.f, .{ at, interp });
    }

    pub fn clearKeys(_: *Loaded, r: W.Studio.Ref) Ret("clearKeys") {
        const p = try changing();
        p.clearKeys(try character(p, r));
    }

    pub fn clearCameraKeys(_: *Loaded) Ret("clearCameraKeys") {
        return withCamera(struct {
            fn f(c: *Camera) Ret("setCamera") {
                c.clearKeys(c.keyable() orelse return error.NoCamera);
            }
        }.f, .{});
    }

    pub fn time(_: *Loaded) f64 {
        const a = animation_area.animation orelse return 0;
        return a.time();
    }

    pub fn playing(_: *Loaded) bool {
        const a = animation_area.animation orelse return false;
        return a.playing();
    }

    pub fn seek(_: *Loaded, t: f64) Ret("seek") {
        if (!frame.onRenderThread()) return error.WrongThread;
        const a = animation_area.animation orelse return error.Unavailable;
        a.seek(@max(t, 0));
    }

    pub fn play(_: *Loaded, on: bool) Ret("play") {
        if (!frame.onRenderThread()) return error.WrongThread;
        const a = animation_area.animation orelse return error.Unavailable;
        a.setPlaying(on);
    }

    pub fn setRate(_: *Loaded, rate: f64) Ret("setRate") {
        if (!frame.onRenderThread()) return error.WrongThread;
        const a = animation_area.animation orelse return error.Unavailable;
        a.setRate(std.math.clamp(rate, 0.01, 100));
    }

    pub fn snapshot(_: *Loaded) Ret("snapshot") {
        if (!frame.onRenderThread()) return error.WrongThread;
        const s = scene_area.scene orelse return error.Unavailable;
        s.undo.snapshot(s);
    }
};
