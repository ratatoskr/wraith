//! The IK tab: the character's chains, and the picked bone's to add or change. Render thread.

const SceneIk = @This();

const std = @import("std");
const ui = @import("wraith_ui");
const math = @import("tuft_math");

const host = @import("../../host/root.zig");
const Scene = @import("../../scene/Scene.zig");
const Posing = @import("../../posing/Posing.zig");
const ik = @import("../../posing/ik.zig");
const own = @import("../../posing/components.zig");
const Selection = @import("Selection.zig");
const buttons = @import("buttons.zig");
const icons = ui.icons;

const C = Scene.components;
const Entity = Scene.Entity;
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;
const Info = Posing.Solvers.Info;

const warning: ui.Color = .{ 1, 0.75, 0.3, 1 };

/// Its chains as a list to pick from, then the picked bone's.
pub fn draw(self: *SceneIk, a: std.mem.Allocator, s: *Scene, v: Scene.View, p: *Posing, e: Entity, bones: []const C.Bone, active: ?[]const u8, sel: *Selection) void {
    // As keyed at the clock, so what's shown and changed is what's solved
    const chains = p.chainsNow(e, a);
    const solvers = p.solvers.list(a) catch return;
    if (chains.len == 0) ui.textDisabled("No chains yet. Pick a bone, in the view or the Pose tab, to add one.", .{});
    for (chains, 0..) |c, i| {
        const shown = if (Posing.boneIndex(bones, c.tip)) |b| bones[b].shown() else C.shown(c.tip, "");
        const on = active != null and std.mem.eql(u8, c.tip, active.?);
        if (ui.selectable(ui.format("{f}  ({d} bones{s})##ik_chain{d}", .{ shown, c.bones, if (c.enabled) "" else ", off", i }), on)) sel.set(e, c.tip);
    }
    const tip = active orelse {
        if (chains.len > 0) ui.textDisabled("Pick a chain or a bone.", .{});
        return;
    };
    ui.separatorText(ui.format("{s}##ik_picked", .{tip}));
    if (find(chains, tip)) |c| self.drawChain(a, s, v, p, e, bones, c.*, solvers) else drawAdd(s, p, e, bones, tip, solvers);
}

fn find(chains: []const own.IkChain, tip: []const u8) ?*const own.IkChain {
    for (chains) |*c| if (std.mem.eql(u8, c.tip, tip)) return c;
    return null;
}

fn infoOf(solvers: []const Info, id: []const u8) ?Info {
    for (solvers) |i| if (std.mem.eql(u8, i.id, id)) return i;
    return null;
}

/// How many bones a chain ending at `tip` can have.
fn depthOf(bones: []const C.Bone, tip: []const u8) u32 {
    const b = Posing.boneIndex(bones, tip) orelse return 0;
    var buf: [Posing.max_chain]u32 = undefined;
    return @intCast(Posing.chainOf(bones, b, Posing.max_chain, &buf).len);
}

fn drawAdd(s: *Scene, p: *Posing, e: Entity, bones: []const C.Bone, tip: []const u8, solvers: []const Info) void {
    const depth = depthOf(bones, tip);
    if (ui.smallButton("Add IK")) ui.openPopup("##ik_add");
    ui.tooltip("Turn the bones above it so it reaches a target you move", .{});
    const menu = ui.popup("##ik_add") orelse return;
    defer menu.end();
    for (solvers) |info| {
        if (ui.menuItem(ui.format("{s}##{s}", .{ info.title, info.id }), .{ .enabled = info.min_bones <= depth })) {
            p.setChain(e, newChain(p, e, bones, tip, info, depth));
            s.undo.snapshot(s);
        }
        if (info.help.len > 0) ui.tooltip("{s}", .{info.help});
    }
}

/// Its bones as posed this frame, in the character's space.
fn posedAt(p: *Posing, e: Entity, b: u32) ?Mat4 {
    return p.posed.at(e, b);
}

/// A chain from `tip` with the target where the tip is now, so nothing moves.
fn newChain(p: *Posing, e: Entity, bones: []const C.Bone, tip: []const u8, info: Info, depth: u32) own.IkChain {
    const count = std.math.clamp(info.default_bones, info.min_bones, if (info.max_bones == 0) depth else @min(info.max_bones, depth));
    // Close enough is a millimetre, in the game's units
    var c: own.IkChain = .{ .tip = tip, .bones = count, .solver = info.id, .tolerance = 1e-3 * host.game.metre() };
    const b = Posing.boneIndex(bones, tip) orelse return c;
    const m = posedAt(p, e, b) orelse return c;
    c.target = .{ .position = m.getTranslation(), .rotation = m.rotation() };
    if (info.pole) c.pole = poleFromBend(p, e, bones, tip, count);
    // Look at aims down the bone, toward its first child
    if (std.mem.eql(u8, info.id, "wraith.look_at")) for (bones, 0..) |bone, i| {
        if (bone.parent != b) continue;
        const child = posedAt(p, e, @intCast(i)) orelse break;
        const undo = m.inverse() orelse break;
        c.options = ik.nearestAxis(undo.transformDir(child.getTranslation().sub(m.getTranslation())));
        break;
    };
    return c;
}

/// Out from the chain's middle, the way it bends now, in the character's space. Null when it's straight.
fn poleFromBend(p: *Posing, e: Entity, bones: []const C.Bone, tip: []const u8, count: u32) ?Vec3 {
    const b = Posing.boneIndex(bones, tip) orelse return null;
    var buf: [Posing.max_chain]u32 = undefined;
    const idx = Posing.chainOf(bones, b, count, &buf);
    if (idx.len < 3) return null;
    const root = (posedAt(p, e, idx[0]) orelse return null).getTranslation();
    const mid = (posedAt(p, e, idx[idx.len / 2]) orelse return null).getTranslation();
    const end = (posedAt(p, e, idx[idx.len - 1]) orelse return null).getTranslation();
    const line = end.sub(root);
    const len = line.length();
    if (len < 1e-5) return null;
    const dir = line.scale(1 / len);
    const rel = mid.sub(root);
    const off = rel.sub(dir.scale(rel.dot(dir)));
    if (off.length() < len * 1e-3) return null;
    return mid.add(off.normalize().scale(len * 0.5));
}

/// A point in the character's space, in a chain's.
fn inSpace(s: *Scene, v: Scene.View, e: Entity, space: own.Space, point: ?Vec3) ?Vec3 {
    const at = point orelse return null;
    return if (space == .world) toWorld(s, v, e).transformPoint(at) else at;
}

/// A metre up, as the game has up, for a pole where there's no bend to go by.
fn upMetre() Vec3 {
    const m = host.game.metre();
    const w = host.game.world() orelse return .init(0, m, 0);
    const v: Vec3 = switch (w.up) {
        .pos_x => .init(1, 0, 0),
        .neg_x => .init(-1, 0, 0),
        .pos_y => .init(0, 1, 0),
        .neg_y => .init(0, -1, 0),
        .pos_z => .init(0, 0, 1),
        .neg_z => .init(0, 0, -1),
    };
    return v.scale(m);
}

fn toWorld(s: *Scene, v: Scene.View, e: Entity) Mat4 {
    return if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else Mat4.identity;
}

/// Keys the chain's target, pole and weight at the clock, lit when it has a key there. Right-click takes it off.
fn drawKeyButton(s: *Scene, p: *Posing, e: Entity, c: own.IkChain) void {
    const t = p.keyTime();
    const state = p.chainKeyed(e, c.tip, t);
    const icon = if (state == .none) icons.diamond_plus else icons.diamond;
    if (buttons.toolButton(ui.format("{s}##ik_key", .{icon}), state == .here, "Key its target, pole and weight at {d:.2} s.{s}", .{ t, if (state == .here) " Right-click to take the key off" else "" })) {
        p.keyChain(e, c.tip, t);
        s.undo.snapshot(s);
    }
    if (ui.isItemClicked(.right) and state == .here) {
        p.removeChainKey(e, c.tip, t);
        s.undo.snapshot(s);
    }
}

/// The chain ending at the picked bone, each change put on it.
fn drawChain(_: *SceneIk, a: std.mem.Allocator, s: *Scene, v: Scene.View, p: *Posing, e: Entity, bones: []const C.Bone, c: own.IkChain, solvers: []const Info) void {
    var next = c;
    // A drag ends its own action; anything else is one on its own
    var dragged = false;
    var clicked = false;
    const info = infoOf(solvers, c.solver);
    const depth = depthOf(bones, c.tip);
    drawKeyButton(s, p, e, c);
    ui.sameLine();
    ui.alignTextToFramePadding();
    ui.textDisabled("{s}", .{if (c.over_keys and p.chainKeyed(e, c.tip, p.keyTime()) != .none) "Changed since it was keyed" else "Its target, pole and weight key together"});

    const preview = if (info) |i| i.title else c.solver;
    if (ui.comboBegin("Solver##ik", ui.format("{s}", .{preview}), .{})) |combo| {
        defer combo.end();
        for (solvers) |i| {
            const fits = i.min_bones <= depth;
            const off = ui.disabled(!fits);
            defer off.end();
            if (ui.selectable(ui.format("{s}##{s}", .{ i.title, i.id }), std.mem.eql(u8, i.id, c.solver)) and !std.mem.eql(u8, i.id, c.solver)) {
                next.solver = i.id;
                if (!i.takes(next.bones)) next.bones = std.math.clamp(i.default_bones, i.min_bones, if (i.max_bones == 0) depth else @min(i.max_bones, depth));
                if (i.pole and next.pole == null) next.pole = inSpace(s, v, e, next.space, poleFromBend(p, e, bones, c.tip, next.bones));
                if (!std.mem.eql(u8, i.id, "wraith.look_at")) next.options = "";
                clicked = true;
            }
            if (i.help.len > 0) ui.tooltip("{s}", .{i.help});
        }
    }
    if (info == null) ui.textColored(warning, "Its solver isn't loaded, so it's left as it is.", .{});
    const lo: u32 = if (info) |i| i.min_bones else 1;
    const hi: u32 = if (info) |i| (if (i.max_bones == 0) depth else @min(i.max_bones, depth)) else depth;
    if (lo < hi) {
        if (ui.sliderWith("Bones##ik", &next.bones, lo, hi, .{ .clamp = true })) dragged = true;
        ui.tooltip("The tip and how many above it turn", .{});
        if (actionDone()) clicked = true;
    }

    var space: usize = @backingInt(next.space);
    if (ui.combo("Space##ik", &space, &.{ "Character", "World" })) {
        const to_world = toWorld(s, v, e);
        const change = if (space == 1) to_world else to_world.inverse() orelse Mat4.identity;
        const t = Mat4.transform(next.target.position, next.target.rotation, .one).mul(change);
        next.target = .{ .position = t.getTranslation(), .rotation = t.rotation() };
        if (next.pole) |pole| next.pole = change.transformPoint(pole);
        next.space = @fromBackingInt(@intCast(space));
        clicked = true;
    }
    ui.tooltip("Character: the target moves with them. World: it stays put as they move.", .{});

    // The bone's top box is the target's while it's on, so it's only here while it's off
    if (!c.enabled) {
        if (ui.drag("Target##ik", &next.target.position, 0.002 * host.game.metre())) dragged = true;
        if (actionDone()) clicked = true;
    }
    if (ui.checkbox("Match rotation##ik", &next.match_rotation)) clicked = true;
    ui.tooltip("Turn the tip to the target's rotation too. The bone's Rotation box turns the target then.", .{});

    if (info != null and info.?.pole) {
        var has = next.pole != null;
        if (ui.checkbox("Pole##ik", &has)) {
            next.pole = if (has) inSpace(s, v, e, next.space, poleFromBend(p, e, bones, c.tip, next.bones)) orelse next.target.position.add(upMetre()) else null;
            clicked = true;
        }
        ui.tooltip("Where the bend points, like a knee or an elbow", .{});
        if (next.pole) |pole| {
            var at = pole;
            ui.sameLine();
            if (ui.drag("##ik_pole", &at, 0.002 * host.game.metre())) {
                next.pole = at;
                dragged = true;
            }
            if (actionDone()) clicked = true;
            ui.sameLine();
            if (ui.smallButton("From bend##ik")) {
                if (inSpace(s, v, e, next.space, poleFromBend(p, e, bones, c.tip, next.bones))) |got| {
                    next.pole = got;
                    clicked = true;
                }
            }
            ui.tooltip("Where it bends now, in its animation and edits", .{});
        }
    }

    if (ui.sliderWith("Weight##ik", &next.weight, 0, 1, .{ .format = "%.2f", .clamp = true })) dragged = true;
    if (actionDone()) clicked = true;
    const iterative = !(std.mem.eql(u8, next.solver, "wraith.two_bone") or std.mem.eql(u8, next.solver, "wraith.look_at"));
    if (iterative) {
        if (ui.sliderWith("Iterations##ik", &next.iterations, 1, 100, .{ .clamp = true })) dragged = true;
        if (actionDone()) clicked = true;
        const m = host.game.metre();
        if (ui.sliderWith("Tolerance##ik", &next.tolerance, 0.0001 * m, 0.05 * m, .{ .format = "%.4f", .logarithmic = true, .clamp = true })) dragged = true;
        ui.tooltip("Close enough to stop, in the game's units", .{});
        if (actionDone()) clicked = true;
    }

    if (std.mem.eql(u8, next.solver, "wraith.look_at")) {
        var axis: usize = 0;
        for (ik.axes, 0..) |x, i| if (std.mem.eql(u8, x, next.options)) {
            axis = i;
        };
        if (ui.combo("Aim##ik", &axis, &.{ "+x", "-x", "+y", "-y", "+z", "-z" })) {
            next.options = ik.axes[axis];
            clicked = true;
        }
        ui.tooltip("Which of the bone's own axes points at the target", .{});
    } else if (info != null and info.?.options) {
        if (p.solvers.drawOptions(next.solver, next.options, a) catch null) |got| if (!std.mem.eql(u8, got, next.options)) {
            next.options = got;
            dragged = true;
        };
        if (actionDone()) clicked = true;
    }

    if (ui.checkbox("On##ik", &next.enabled)) clicked = true;
    ui.sameLine();
    if (ui.checkbox("Auto-bake##ik", &next.auto_bake)) clicked = true;
    ui.tooltip("Not solved each frame: moving the target puts the bones in the edits instead, as if dragged by hand", .{});

    if (dragged or clicked) {
        p.setChain(e, next);
        if (next.auto_bake) _ = p.bake(e, next.tip);
    }
    if (clicked) s.undo.snapshot(s);

    // Auto-baked, it's in the edits already, so it's only finished with
    if (!c.auto_bake) {
        if (ui.smallButton("Bake##ik")) {
            if (p.bake(e, c.tip)) s.undo.snapshot(s);
        }
        ui.tooltip("Put what it does now into the bones' edits, and take the chain off", .{});
        ui.sameLine();
    }
    if (ui.smallButton(if (c.auto_bake) "Done##ik" else "Remove##ik")) {
        p.removeChain(e, c.tip);
        s.undo.snapshot(s);
    }
}

/// A widget just let go of, which ends its action.
fn actionDone() bool {
    return ui.isItemDeactivatedAfterEdit();
}
