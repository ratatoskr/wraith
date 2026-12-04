//! The `Studio` area: scripts reading characters' bones and posing them, playing the game's clips on
//! them, and the free camera. Reading's any thread; changing is the render thread's.

const std = @import("std");

const api = @import("wraith_api");
const sal = @import("salamander_runtime");
const math = @import("tuft_math");
const core = @import("wraith_core");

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

/// The clip `r`'s playing, changed by `f`, on the render thread.
fn changeClip(r: W.Studio.Ref, comptime f: anytype, arg: anytype) Ret("seekClip") {
    const p = try changing();
    const e = try character(p, r);
    var x = p.clipOf(e, scratch.begin()) orelse return error.NotFound;
    f(&x, core.timing.now(), arg);
    p.setClip(e, x);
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

    pub fn clips(_: *Loaded, r: W.Studio.Ref) Ret("clips") {
        const p = try changing();
        const e = try character(p, r);
        const anim = animation_area.animation orelse return &.{};
        const a = scratch.begin();
        const list = anim.clips(e, a) orelse return &.{};
        const out = a.alloc(W.Studio.Clip, list.len) catch return error.Failed;
        for (list, out) |c, *o| o.* = .{ .id = c.id, .title = c.title, .length = c.length, .loops = c.loops };
        return out;
    }

    pub fn playClip(_: *Loaded, r: W.Studio.Ref, id: []const u8) Ret("playClip") {
        const p = try changing();
        const e = try character(p, r);
        const anim = animation_area.animation orelse return error.Unavailable;
        const list = anim.clips(e, scratch.begin()) orelse return error.NotFound;
        for (list) |c| if (std.mem.eql(u8, c.id, id)) return p.playClip(e, c);
        return error.NotFound;
    }

    pub fn playingOf(_: *Loaded, r: W.Studio.Ref) ?W.Studio.Playing {
        const p = posing_area.posing orelse return null;
        const e = character(p, r) catch return null;
        const x = p.clipOf(e, scratch.begin()) orelse return null;
        return .{ .clip = x.clip, .time = x.at(core.timing.now()), .length = x.clip_length, .rate = x.clock.rate, .paused = !x.clock.playing(), .loops = x.loops };
    }

    pub fn seekClip(_: *Loaded, r: W.Studio.Ref, t: f64) Ret("seekClip") {
        return changeClip(r, struct {
            fn f(x: *PosingSystem.Playing, now: u64, to: f64) void {
                x.clock = x.clock.seeked(@max(to, 0), now);
            }
        }.f, t);
    }

    pub fn pauseClip(_: *Loaded, r: W.Studio.Ref, paused: bool) Ret("pauseClip") {
        return changeClip(r, struct {
            fn f(x: *PosingSystem.Playing, now: u64, on: bool) void {
                // Held at its end, so it plays from the start again
                if (!on and !x.loops and x.at(now) >= x.clip_length) x.clock = x.clock.seeked(0, now);
                x.clock = x.clock.played(!on, now);
            }
        }.f, paused);
    }

    pub fn setClipRate(_: *Loaded, r: W.Studio.Ref, rate: f64) Ret("setClipRate") {
        return changeClip(r, struct {
            fn f(x: *PosingSystem.Playing, now: u64, to: f64) void {
                x.clock = x.clock.rated(std.math.clamp(to, 0.01, 100), now);
            }
        }.f, rate);
    }

    pub fn setClipLoops(_: *Loaded, r: W.Studio.Ref, loops: bool) Ret("setClipLoops") {
        return changeClip(r, struct {
            fn f(x: *PosingSystem.Playing, now: u64, on: bool) void {
                // From where it is, so it doesn't jump
                x.clock = x.clock.seeked(x.at(now), now);
                x.loops = on;
            }
        }.f, loops);
    }

    pub fn stopClip(_: *Loaded, r: W.Studio.Ref) Ret("stopClip") {
        const p = try changing();
        p.stopClip(try character(p, r));
    }

    pub fn snapshot(_: *Loaded) Ret("snapshot") {
        if (!frame.onRenderThread()) return error.WrongThread;
        const s = scene_area.scene orelse return error.Unavailable;
        s.undo.snapshot(s);
    }
};
