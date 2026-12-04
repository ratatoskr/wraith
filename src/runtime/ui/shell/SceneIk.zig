//! The IK tab: the character's chains, and the picked bone's to add or change. Render thread.

const SceneIk = @This();

const std = @import("std");
const ui = @import("wraith_ui");
const math = @import("tuft_math");

const host = @import("../../host/root.zig");
const Scene = @import("../../scene/Scene.zig");
const Posing = @import("../../posing/Posing.zig");
const ik = @import("../../posing/ik.zig");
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
    const chains = p.chainsOf(e, a);
    const solvers = p.solvers.list(a) catch return;
    if (chains.len == 0) ui.textDisabled("No chains yet. Pick a bone, in the view or the Pose tab, to add one.", .{});
    for (chains, 0..) |c, i| {
        const shown = if (Posing.boneIndex(bones, c.key)) |b| C.boneShown(bones[b]) else C.shown(c.key, "");
        const on = active != null and std.mem.eql(u8, c.key, active.?);
        if (ui.selectable(ui.format("{f}  ({d} bones{s})##ik_chain{d}", .{ shown, c.value.bones, if (c.value.enabled) "" else ", off", i }), on)) sel.set(e, c.key);
    }
    const tip = active orelse {
        if (chains.len > 0) ui.textDisabled("Pick a chain or a bone.", .{});
        return;
    };
    ui.separatorText(ui.format("{s}##ik_picked", .{tip}));
    if (find(chains, tip)) |c| self.drawChain(a, s, v, p, e, bones, c.key, c.value, solvers) else drawAdd(s, p, e, bones, tip, solvers);
}

fn find(chains: []const Posing.Chain, tip: []const u8) ?*const Posing.Chain {
    for (chains) |*c| if (std.mem.eql(u8, c.key, tip)) return c;
    return null;
}

fn infoOf(solvers: []const Info, id: []const u8) ?Info {
    for (solvers) |i| if (std.mem.eql(u8, i.ik.id, id)) return i;
    return null;
}

fn drawAdd(s: *Scene, p: *Posing, e: Entity, bones: []const C.Bone, tip: []const u8, solvers: []const Info) void {
    const depth = Posing.depthOf(bones, tip);
    if (ui.smallButton("Add IK")) ui.openPopup("##ik_add");
    ui.tooltip("Turn the bones above it so it reaches a target you move", .{});
    const menu = ui.popup("##ik_add") orelse return;
    defer menu.end();
    for (solvers) |info| {
        if (ui.menuItem(ui.format("{s}##{s}", .{ info.ik.title, info.ik.id }), .{ .enabled = info.ik.min_bones <= depth })) {
            p.setChain(e, tip, p.newChain(e, bones, tip, info, null, host.game.metre()));
            s.undo.snapshot(s);
        }
        if (info.ik.help.len > 0) ui.tooltip("{s}", .{info.ik.help});
    }
}

/// A point in the character's space, in a chain's.
fn inSpace(s: *Scene, v: Scene.View, e: Entity, space: Posing.Space, point: ?Vec3) ?Vec3 {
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
        _ => .init(0, 1, 0),
    };
    return v.scale(m);
}

fn toWorld(s: *Scene, v: Scene.View, e: Entity) Mat4 {
    return if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else Mat4.identity;
}

/// The chain ending at the picked bone, each change put on it.
fn drawChain(_: *SceneIk, a: std.mem.Allocator, s: *Scene, v: Scene.View, p: *Posing, e: Entity, bones: []const C.Bone, tip: []const u8, c: Posing.IkChain, solvers: []const Info) void {
    var next = c;
    // A drag ends its own action; anything else is one on its own
    var dragged = false;
    var clicked = false;
    const info = infoOf(solvers, c.solver);
    const depth = Posing.depthOf(bones, tip);
    const preview = if (info) |i| i.ik.title else c.solver;
    if (ui.comboBegin("Solver##ik", ui.format("{s}", .{preview}), .{})) |combo| {
        defer combo.end();
        for (solvers) |i| {
            const fits = i.ik.min_bones <= depth;
            const off = ui.disabled(!fits);
            defer off.end();
            if (ui.selectable(ui.format("{s}##{s}", .{ i.ik.title, i.ik.id }), std.mem.eql(u8, i.ik.id, c.solver)) and !std.mem.eql(u8, i.ik.id, c.solver)) {
                next.solver = i.ik.id;
                if (!i.takes(next.bones)) next.bones = std.math.clamp(i.default_bones, i.ik.min_bones, if (i.ik.max_bones == 0) depth else @min(i.ik.max_bones, depth));
                if (i.ik.pole and !next.has_pole) if (inSpace(s, v, e, next.space, p.poleFromBend(e, bones, tip, next.bones))) |got| {
                    next.has_pole = true;
                    next.pole = got;
                };
                if (!std.mem.eql(u8, i.ik.id, "wraith.look_at")) next.options = "";
                clicked = true;
            }
            if (i.ik.help.len > 0) ui.tooltip("{s}", .{i.ik.help});
        }
    }
    if (info == null) ui.textColored(warning, "Its solver isn't loaded, so it's left as it is.", .{});
    const lo: u32 = if (info) |i| i.ik.min_bones else 1;
    const hi: u32 = if (info) |i| (if (i.ik.max_bones == 0) depth else @min(i.ik.max_bones, depth)) else depth;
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
        if (next.has_pole) next.pole = change.transformPoint(next.pole);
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

    if (info != null and info.?.ik.pole) {
        if (ui.checkbox("Pole##ik", &next.has_pole)) {
            if (next.has_pole) next.pole = inSpace(s, v, e, next.space, p.poleFromBend(e, bones, tip, next.bones)) orelse next.target.position.add(upMetre());
            clicked = true;
        }
        ui.tooltip("Where the bend points, like a knee or an elbow", .{});
        if (next.has_pole) {
            var at = next.pole;
            ui.sameLine();
            if (ui.drag("##ik_pole", &at, 0.002 * host.game.metre())) {
                next.pole = at;
                dragged = true;
            }
            if (actionDone()) clicked = true;
            ui.sameLine();
            if (ui.smallButton("From bend##ik")) {
                if (inSpace(s, v, e, next.space, p.poleFromBend(e, bones, tip, next.bones))) |got| {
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
        p.setChain(e, tip, next);
        if (next.auto_bake) _ = p.bake(e, tip);
    }
    if (clicked) s.undo.snapshot(s);

    // Auto-baked, it's in the edits already, so it's only finished with
    if (!c.auto_bake) {
        if (ui.smallButton("Bake##ik")) {
            if (p.bake(e, tip)) s.undo.snapshot(s);
        }
        ui.tooltip("Put what it does now into the bones' edits, and take the chain off", .{});
        ui.sameLine();
    }
    if (ui.smallButton(if (c.auto_bake) "Done##ik" else "Remove##ik")) {
        p.removeChain(e, tip);
        s.undo.snapshot(s);
    }
}

/// A widget just let go of, which ends its action.
fn actionDone() bool {
    return ui.isItemDeactivatedAfterEdit();
}
