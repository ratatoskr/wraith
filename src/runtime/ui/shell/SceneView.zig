//! Over the game while the scene window's open: skeletons to pick, IK targets, and a gizmo on the active
//! one, one undo step a drag. Render thread.

const SceneView = @This();

const std = @import("std");
const ui = @import("wraith_ui");
const math = @import("tuft_math");

const host = @import("../../host/root.zig");
const Scene = @import("../../scene/Scene.zig");
const Posing = @import("../../posing/Posing.zig");
const posing_parts = @import("../../posing/components.zig");
const Gizmos = @import("../Gizmos.zig");

const Registry = @import("../../settings/Registry.zig");
const Settings = @import("../../Settings.zig");
const icons = @import("wraith_ui").icons;
const toolButton = @import("buttons.zig").toolButton;
const Selection = @import("Selection.zig");
const ScenePosing = @import("ScenePosing.zig");

const C = Scene.components;
const Entity = Scene.Entity;
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;

pub const Tool = Gizmos.Tool;

const bone_colour = ui.rgba(90, 220, 120, 200);
const dim_colour = ui.rgba(160, 160, 160, 120);
const joint_colour = ui.rgba(90, 220, 120, 255);
const picked_colour = ui.rgba(255, 190, 60, 255);
const hover_colour = ui.rgba(255, 255, 255, 255);
const target_colour = ui.rgba(80, 200, 255, 230);
const pole_colour = ui.rgba(220, 120, 255, 200);
/// How near, in pixels, a click has to be
const pick_radius = 10;

/// Whose skeletons are drawn.
const Show = enum { picked, everyone, nobody };
const show_options = [_][]const u8{ "The one being posed", "Everyone", "No one" };

/// A bone being dragged, its edit and where it was as the drag started.
const Dragged = struct { entity: Entity, bone_buf: [128]u8 = undefined, bone_len: usize = 0, own: Mat4, world: Mat4 };

/// A bone, or a part of it like its IK chain's pole, clicked on over the game, for the scene window to pick.
pub const Clicked = struct { entity: Entity, bone: []const u8, part: Selection.Part = .whole };

/// The nearest thing to the mouse that can be clicked: a bone, or a chain's target or pole, on its tip.
const Hit = struct {
    entity: Entity,
    bone: usize,
    part: Selection.Part,
    at: ui.Vec2,
};

registry: ?*Registry = null,
show: ?*Registry.Setting = null,
thickness: ?*Registry.Setting = null,
gizmo: ?*Gizmos.Gizmo = null,
/// The toolbar's: whether skeletons and the gizmo are drawn, and how the gizmo works
shown: bool = true,
tool: Tool = .rotate,
world_axes: bool = false,
/// What picked bones turn and scale round
pivot: enum { each, middle } = .each,
/// A drag's going on, from where the gizmo was as it started
drag_from: ?Mat4 = null,
/// What moves in it, round the middle, or just the active one each on its own
dragged: std.ArrayList(Dragged) = .empty,
/// Where the gizmo was put last frame, which is where a drag starts from
placed: Mat4 = .identity,
/// The bone it's last come in front for, hashed, so it only does when that changes
shown_for: ?u64 = null,
/// Kept between frames so drawing doesn't allocate each time
entities: std.ArrayList(Entity) = .empty,
posed: std.ArrayList(Mat4) = .empty,
screen: std.ArrayList(?ui.Vec2) = .empty,
/// The clicked bone's name, which `Clicked` lends
clicked_buf: [128]u8 = undefined,

/// Its settings and gizmo, once it's where it'll stay.
pub fn setup(self: *SceneView, registry: *Registry) !void {
    self.registry = registry;
    // Posing's ids still, so what was set carries over
    self.show = try registry.add(.{ .id = "wraith.posing.show", .name = "Draw skeletons of", .help = "While Studio's open.", .group = Settings.group, .section = "Studio", .heading = "Over the game", .kind = .{ .choice = .{ .default = show_options[0], .options = &show_options } } }, .{});
    self.thickness = try registry.add(.{ .id = "wraith.posing.thickness", .name = "Line thickness", .group = Settings.group, .section = "Studio", .heading = "Over the game", .kind = .{ .number = .{ .default = 1.5, .min = 0.5, .max = 5, .step = 0 } } }, .{});
    self.gizmo = try Gizmos.create();
}

pub fn deinit(self: *SceneView) void {
    const gpa = std.heap.smp_allocator;
    if (self.registry) |r| {
        if (self.show) |s| r.remove(s);
        if (self.thickness) |s| r.remove(s);
    }
    if (self.gizmo) |g| Gizmos.destroy(g);
    self.entities.deinit(gpa);
    self.posed.deinit(gpa);
    self.screen.deinit(gpa);
    self.dragged.deinit(gpa);
}

/// Rotate, move or scale, which axes, and whether any of it's drawn, for the scene window's toolbar.
pub fn drawTools(self: *SceneView) void {
    if (toolButton(if (self.shown) icons.eye ++ "##view_shown" else icons.eye_off ++ "##view_shown", self.shown, "{s} the skeletons and gizmo over the game", .{if (self.shown) "Hide" else "Show"})) self.shown = !self.shown;
    const hidden = ui.disabled(!self.shown);
    defer hidden.end();
    inline for (.{ .{ Tool.rotate, icons.rotate_3d, "Rotate" }, .{ Tool.move, icons.move_3d, "Move" }, .{ Tool.scale, icons.scale_3d, "Scale" } }) |t| {
        ui.sameLine();
        if (toolButton(t[1] ++ "##view_" ++ t[2], self.tool == t[0], t[2] ++ " with the gizmo", .{})) self.tool = t[0];
    }
    ui.sameLine();
    if (toolButton(icons.globe ++ "##view_world", self.world_axes, "Line the gizmo up with the world, not the bone", .{})) self.world_axes = !self.world_axes;
    ui.sameLine();
    const round_middle = self.pivot == .middle;
    if (toolButton(icons.boxes ++ "##view_pivot", round_middle, "{s}", .{if (round_middle) "Every bone picked turns and scales round their middle" else "Each bone picked turns and scales round itself"})) {
        self.pivot = if (round_middle) .each else .middle;
    }
}

/// Once a frame while the window's open. A bone clicked on, if any, good till the next call.
pub fn update(self: *SceneView, s: *Scene, sel: *const Selection) ?Clicked {
    const gizmo = self.gizmo orelse return null;
    const p = host.posing.posing orelse return self.hide(gizmo);
    const v = host.frame.view();
    if (!self.shown or !v.known) return self.hide(gizmo);
    const view_proj = v.viewMatrix.mul(v.projection);
    // On the gizmo, a click's for it, not for picking something else
    const on_gizmo = self.updateGizmo(s, p, gizmo, sel);
    return self.drawSkeletons(s, p, view_proj, sel, on_gizmo);
}

/// Its window's closed, so the gizmo goes, and any drag with it.
pub fn close(self: *SceneView) void {
    if (self.gizmo) |g| _ = self.hide(g);
}

fn hide(self: *SceneView, gizmo: *Gizmos.Gizmo) ?Clicked {
    self.endDrag(null);
    // Even when not shown, or it'd be left where it was
    gizmo.hide();
    self.shown_for = null;
    return null;
}

/// Each character's bones, as the setting says whose, nearest the mouse ringed and clickable.
fn drawSkeletons(self: *SceneView, s: *Scene, p: *Posing, view_proj: Mat4, sel: *const Selection, on_gizmo: bool) ?Clicked {
    const gpa = std.heap.smp_allocator;
    const show = self.whose();
    if (show == .nobody) return null;
    const thickness: f32 = if (self.thickness) |t| @floatCast(self.registry.?.get(t).number) else 1.5;
    const draw_list = ui.getBackgroundDrawList();
    const mouse = ui.getMousePos();
    const free = !ui.getIO().WantCaptureMouse and !on_gizmo;
    var best: ?Hit = null;
    var best_dist: f32 = pick_radius * pick_radius;
    const v = s.view();
    defer v.end();
    self.entities.clearRetainingCapacity();
    v.with(C.Skeleton, &s.skeleton, gpa, &self.entities) catch return null;
    const anyone = sel.picks.items.len > 0;
    for (self.entities.items) |e| {
        const is_picked = sel.touches(e);
        if (show == .picked and !is_picked) continue;
        const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse continue).value.bones;
        if (!(p.posed.copy(e, gpa, &self.posed) catch false)) continue;
        const n = @min(bones.len, self.posed.items.len);
        const to_world = if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else Mat4.identity;
        self.screen.resize(gpa, n) catch continue;
        const screen = self.screen.items;
        for (0..n) |i| {
            screen[i] = project(view_proj, to_world.transformPoint(self.posed.items[i].getTranslation()));
            const at = screen[i] orelse continue;
            const parent = bones[i].parent;
            if (parent >= 0 and parent < i) {
                if (screen[@intCast(parent)]) |from| draw_list.addLine(from, at, if (is_picked or !anyone) bone_colour else dim_colour, thickness);
            }
            if (is_picked) draw_list.addCircleFilled(at, thickness + 1.5, joint_colour);
            if (is_picked and sel.has(e, bones[i].name)) draw_list.addCircle(at, 7, picked_colour, 2);
            if (!free) continue;
            const dx = at[0] - mouse[0];
            const dy = at[1] - mouse[1];
            const d = dx * dx + dy * dy;
            if (d < best_dist) {
                best_dist = d;
                best = .{ .entity = e, .bone = i, .part = .whole, .at = at };
            }
        }
    }
    for (self.entities.items) |e| {
        if (!sel.touches(e)) continue;
        if (v.get(posing_parts.IkChains, &p.chains, e) == null) continue;
        // Where they're solved to now, keys and all
        var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
        defer arena.deinit();
        drawTargets(s, v, p, e, p.chainsNow(e, arena.allocator()), view_proj, draw_list, thickness, if (free) .{ .mouse = mouse, .best = &best, .dist = &best_dist } else null);
    }
    const b = best orelse return null;
    const bones = (v.get(C.Skeleton, &s.skeleton, b.entity) orelse return null).value.bones;
    const name = bones[b.bone].name;
    const shown_bone = bones[b.bone].shown();
    draw_list.addCircle(b.at, if (b.part == .whole) 6 else 8, hover_colour, 1.5);
    const who = C.shown(if (v.get(C.Name, &s.name, b.entity)) |n| n.value.text else "", if (v.get(C.Friendly, &s.friendly, b.entity)) |n| n.value.text else "");
    const has_who = who.name.len > 0 or who.friendly.len > 0;
    const what = switch (b.part) {
        .whole => "",
        .ik_target => " IK target",
        .ik_pole => " IK pole",
    };
    ui.mouseTooltip("{f}{s}{f}{s}", .{ who, if (has_who) ": " else "", shown_bone, what });
    if (!ui.isMouseClicked(.left)) return null;
    const n = @min(name.len, self.clicked_buf.len);
    @memcpy(self.clicked_buf[0..n], name[0..n]);
    return .{ .entity = b.entity, .bone = self.clicked_buf[0..n], .part = b.part };
}

/// Looking for what's nearest the mouse.
const Seek = struct {
    mouse: ui.Vec2,
    best: *?Hit,
    dist: *f32,

    /// Handles sit on or near their tip, so they win over a bone as near.
    fn offer(k: Seek, e: Entity, bone: usize, part: Selection.Part, at: ui.Vec2) void {
        const dx = at[0] - k.mouse[0];
        const dy = at[1] - k.mouse[1];
        const d = (dx * dx + dy * dy) * 0.5;
        if (d >= k.dist.*) return;
        k.dist.* = d;
        k.best.* = .{ .entity = e, .bone = bone, .part = part, .at = at };
    }
};

/// Each chain's target, ringed, with a line from its tip, and its pole, if it has one, off its middle.
fn drawTargets(s: *Scene, v: Scene.View, p: *Posing, e: Entity, chains: []const posing_parts.IkChain, view_proj: Mat4, draw_list: anytype, thickness: f32, seek: ?Seek) void {
    const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse return).value.bones;
    const to_world = if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else Mat4.identity;
    for (chains) |c| {
        const space = if (c.space == .character) to_world else Mat4.identity;
        const at = project(view_proj, space.transformPoint(c.target.position)) orelse continue;
        const colour = if (c.enabled) target_colour else dim_colour;
        const tip = Posing.boneIndex(bones, c.tip) orelse continue;
        if (p.posed.at(e, tip)) |m| if (project(view_proj, to_world.transformPoint(m.getTranslation()))) |from| draw_list.addLine(from, at, colour, thickness);
        draw_list.addCircle(at, 6, colour, 2);
        draw_list.addCircleFilled(at, 2.5, colour);
        if (seek) |k| k.offer(e, tip, .ik_target, at);
        const pole = c.pole orelse continue;
        const pole_at = project(view_proj, space.transformPoint(pole)) orelse continue;
        var buf: [Posing.max_chain]u32 = undefined;
        const idx = Posing.chainOf(bones, tip, c.bones, &buf);
        if (idx.len >= 3) if (p.posed.at(e, idx[idx.len / 2])) |m| if (project(view_proj, to_world.transformPoint(m.getTranslation()))) |mid| draw_list.addLine(mid, pole_at, pole_colour, 1);
        draw_list.addCircleFilled(pole_at, 4, pole_colour);
        if (seek) |k| k.offer(e, tip, .ik_pole, pole_at);
    }
}

fn whose(self: *const SceneView) Show {
    const setting = self.show orelse return .picked;
    const value = self.registry.?.get(setting).choice;
    for (show_options, 0..) |o, i| if (std.mem.eql(u8, o, value)) return @fromBackingInt(@intCast(i));
    return .picked;
}

/// World to screen through the camera, or null behind it.
fn project(view_proj: Mat4, p: Vec3) ?ui.Vec2 {
    const clip = view_proj.transformVec4(p.withW(1));
    if (clip.w < 0.01) return null;
    const vp = ui.mainViewport();
    return .{
        vp.pos[0] + (clip.x / clip.w * 0.5 + 0.5) * vp.size[0],
        vp.pos[1] + (0.5 - clip.y / clip.w * 0.5) * vp.size[1],
    };
}

/// On the active bone, while it's posed. True while the mouse is on it.
fn updateGizmo(self: *SceneView, s: *Scene, p: *Posing, g: *Gizmos.Gizmo, sel: *const Selection) bool {
    const pick = sel.active() orelse return self.noGizmo(g);
    const e = pick.entity;
    const name = pick.bone() orelse return self.updateActor(s, g, e);
    if (self.updateTarget(s, p, g, sel, e, name, pick.part)) |hovered| return hovered;
    const own_world = boneWorld(s, p, e, name) orelse return self.noGizmo(g);
    // In front when it's on a new bone, so another's gizmo shown since keeps its place till then
    const key = std.hash.Wyhash.hash(e.id ^ e.owner ^ @backingInt(e.kind), name);
    if (self.shown_for != key) {
        g.show();
        self.shown_for = key;
    }
    g.setTool(self.tool);
    g.setWorldAxes(self.world_axes);
    if (g.takeMoved()) |to| {
        if (self.drag_from == null) self.startDrag(s, p, sel, e, name);
        self.moveTo(s, p, sel, e, name, to);
    }
    if (self.drag_from != null and !g.isDragging()) self.endDrag(s);
    // The active one's axes, at the middle of what's picked when they turn round it
    const at = if (self.pivot == .middle) if (self.middle(s, p, sel)) |c| Mat4.fromRows(own_world.row(0), own_world.row(1), own_world.row(2), c.withW(1)) else own_world else own_world;
    self.placed = at;
    g.place(at);
    return g.isHovered();
}

/// On the target, when the active bone's the tip of a chain that's on, else null. True while hovered.
fn updateTarget(self: *SceneView, s: *Scene, p: *Posing, g: *Gizmos.Gizmo, sel: *const Selection, e: Entity, name: []const u8, part: Selection.Part) ?bool {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    var c = p.chainFor(e, name, arena.allocator()) orelse return null;
    if (!c.enabled) return null;
    const to_world = blk: {
        const v = s.view();
        defer v.end();
        break :blk if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else Mat4.identity;
    };
    const space = if (c.space == .character) to_world else Mat4.identity;
    // On the pole when that's what's picked, while there is one
    const on_pole = part == .ik_pole and c.pole != null;
    const world = if (on_pole)
        Mat4.translation(space.transformPoint(c.pole.?))
    else
        Mat4.transform(c.target.position, c.target.rotation, .one).mul(space);
    // Its own key, so it comes in front as it swaps from the bone to the target or the pole
    const key = std.hash.Wyhash.hash(e.id ^ e.owner ^ @backingInt(e.kind) ^ (if (on_pole) @as(u64, 0x2c) else 0x1c), name);
    if (self.shown_for != key) {
        g.show();
        self.shown_for = key;
    }
    // A target has no size, and a pole's only a place
    g.setTool(if (on_pole or self.tool == .scale) .move else self.tool);
    g.setWorldAxes(on_pole or self.world_axes);
    if (g.takeMoved()) |to| {
        if (self.drag_from == null) {
            self.drag_from = self.placed;
            self.dragged.clearRetainingCapacity();
        }
        const t = to.mul(space.inverse() orelse Mat4.identity);
        if (on_pole) {
            c.pole = t.getTranslation();
            p.setChain(e, c);
        } else {
            // As its boxes show it, so other picks move the same way, their targets too
            const before: ScenePosing.Edited = .of(p, e, name, arena.allocator());
            c.target = .{ .position = t.getTranslation(), .rotation = t.rotation() };
            p.setChain(e, c);
            const after: ScenePosing.Edited = .of(p, e, name, arena.allocator());
            ScenePosing.changePicked(s, p, sel, e, name, before.local, after.local);
        }
        if (c.auto_bake) _ = p.bake(e, c.tip);
    }
    if (self.drag_from != null and !g.isDragging()) self.endDrag(s);
    self.placed = world;
    g.place(world);
    return g.isHovered();
}

/// On an entity itself, when its plugin can move it. True while the mouse is on it.
fn updateActor(self: *SceneView, s: *Scene, g: *Gizmos.Gizmo, e: Entity) bool {
    const game = s.gamePlacement(e) orelse return self.noGizmo(g);
    const undo = game.inverse() orelse return self.noGizmo(g);
    const moved = s.placement(e) orelse Posing.Local{};
    const world = moved.matrix().mul(game);
    const key = std.hash.Wyhash.hash(e.id ^ e.owner ^ @backingInt(e.kind) ^ 0x3c, "");
    if (self.shown_for != key) {
        g.show();
        self.shown_for = key;
    }
    g.setTool(self.tool);
    g.setWorldAxes(self.world_axes);
    if (g.takeMoved()) |to| {
        if (self.drag_from == null) {
            self.drag_from = self.placed;
            self.dragged.clearRetainingCapacity();
        }
        // As a change in its own axes from where the game has it
        s.setPlacement(e, .of(to.mul(undo)));
    }
    if (self.drag_from != null and !g.isDragging()) self.endDrag(s);
    self.placed = world;
    g.place(world);
    return g.isHovered();
}

fn noGizmo(self: *SceneView, g: *Gizmos.Gizmo) bool {
    _ = self.hide(g);
    return false;
}

/// Where every picked bone that moves itself is, on average. Null for none.
fn middle(self: *SceneView, s: *Scene, p: *Posing, sel: *const Selection) ?Vec3 {
    _ = self;
    var sum: Vec3 = .zero;
    var n: f32 = 0;
    for (sel.picks.items) |*pk| {
        const b = pk.bone() orelse continue;
        if (ScenePosing.carried(s, sel, pk.entity, b)) continue;
        const w = boneWorld(s, p, pk.entity, b) orelse continue;
        sum = sum.add(w.getTranslation());
        n += 1;
    }
    return if (n > 0) sum.scale(1 / n) else null;
}

/// What a drag moves, as it starts.
fn startDrag(self: *SceneView, s: *Scene, p: *Posing, sel: *const Selection, e: Entity, name: []const u8) void {
    const gpa = std.heap.smp_allocator;
    self.drag_from = self.placed;
    self.dragged.clearRetainingCapacity();
    for (sel.picks.items) |*pk| {
        const b = pk.bone() orelse continue;
        if (self.pivot == .each and !pk.is(e, name)) continue;
        if (self.pivot == .middle and ScenePosing.carried(s, sel, pk.entity, b)) continue;
        const world = boneWorld(s, p, pk.entity, b) orelse continue;
        var d: Dragged = .{ .entity = pk.entity, .own = if (p.boneChange(pk.entity, b)) |l| l.matrix() else Mat4.identity, .world = world };
        d.bone_len = @min(b.len, d.bone_buf.len);
        @memcpy(d.bone_buf[0..d.bone_len], b[0..d.bone_len]);
        self.dragged.append(gpa, d) catch {};
    }
}

/// Each dragged bone where the gizmo holds it, through its edit, in its own axes.
fn moveTo(self: *SceneView, s: *Scene, p: *Posing, sel: *const Selection, e: Entity, name: []const u8, to: Mat4) void {
    const from = self.drag_from orelse return;
    for (self.dragged.items) |*d| {
        const bone = d.bone_buf[0..d.bone_len];
        const target = held(d.world, from, to);
        const before = p.boneChange(d.entity, bone) orelse Posing.Local{};
        const after: Posing.Local = .of(changedOwn(d.own, d.world, target));
        p.setBoneChange(d.entity, bone, after);
        // Each on its own, the rest take the active one's change, as the boxes do
        if (self.pivot == .each and std.meta.eql(d.entity, e) and std.mem.eql(u8, bone, name)) ScenePosing.changePicked(s, p, sel, e, name, before, after);
    }
}

fn endDrag(self: *SceneView, s: ?*Scene) void {
    if (self.drag_from == null) return;
    self.drag_from = null;
    self.dragged.clearRetainingCapacity();
    if (s) |scene| scene.undo.snapshot(scene);
}

/// Where `bone` of `e` is in the world, as posed this frame.
fn boneWorld(s: *Scene, p: *Posing, e: Entity, bone: []const u8) ?Mat4 {
    const v = s.view();
    defer v.end();
    const skeleton = v.get(C.Skeleton, &s.skeleton, e) orelse return null;
    const b = Posing.boneIndex(skeleton.value.bones, bone) orelse return null;
    const m = p.posed.at(e, b) orelse return null;
    const to_world = if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else Mat4.identity;
    return m.mul(to_world);
}

/// Where something that started at `start` goes, held by the gizmo as it's dragged from `from` to `to`.
fn held(start: Mat4, from: Mat4, to: Mat4) Mat4 {
    const undo = from.inverse() orelse return start;
    // Row vectors: a point held by the gizmo goes from `x * from` to `x * to`
    return start.mul(undo.mul(to));
}

/// A bone's edit as the gizmo on it goes from `from` to `to`, in its own axes.
fn changedOwn(own: Mat4, from: Mat4, to: Mat4) Mat4 {
    const undo = from.inverse() orelse return own;
    // Row vectors: what the gizmo's on goes from `from` to `change * from`
    return to.mul(undo).mul(own);
}

const testing = std.testing;

fn turnZ(degrees: f32) Mat4 {
    return math.Quat.fromAxisAngle(Vec3.unit_z, math.degToRad(degrees)).toMat4();
}

test "held by the gizmo, others swing round it" {
    const from = Mat4.translation(.init(1, 0, 0));
    const to = turnZ(90).mul(Mat4.translation(.init(1, 0, 0)));
    // One along x from it ends up along y from it
    const other = held(Mat4.translation(.init(2, 0, 0)), from, to);
    try testing.expect(other.getTranslation().approxEql(.init(1, 1, 0), 1e-5));
    try testing.expect(held(from, from, to).approxEql(to, 1e-4));
}

test "its own value changed by the gizmo puts it where the gizmo went" {
    // A bone's own value and where it is, from its animation as `base`
    const base = Mat4.translation(.init(0, 1, 0));
    const own = turnZ(30);
    const from = own.mul(base);
    const to = turnZ(90).mul(Mat4.translation(.init(0, 0, 2))).mul(from);
    try testing.expect(changedOwn(own, from, to).mul(base).approxEql(to, 1e-4));
}
