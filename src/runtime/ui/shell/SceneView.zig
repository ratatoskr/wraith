//! The scene editor over the game: characters' skeletons, as posed, to hover and click on, and a
//! gizmo on the active bone that edits every bone picked like the boxes do, one undo step a drag. Drawn while the
//! scene window's open. Render thread. See docs/scene.md.

const SceneView = @This();

const std = @import("std");
const ui = @import("wraith_ui");
const math = @import("tuft_math");

const host = @import("../../host/root.zig");
const Scene = @import("../../scene/Scene.zig");
const Posing = @import("../../posing/Posing.zig");
const Gizmos = @import("../Gizmos.zig");

const Registry = @import("../../settings/Registry.zig");
const Settings = @import("../../Settings.zig");
const icons = @import("../icons.zig");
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
/// How near, in pixels, a click has to be
const pick_radius = 10;

/// Whose skeletons are drawn.
const Show = enum { picked, everyone, nobody };
const show_options = [_][]const u8{ "The one being posed", "Everyone", "No one" };

/// A bone being dragged, its edit and where it was as the drag started.
const Dragged = struct { entity: Entity, bone_buf: [128]u8 = undefined, bone_len: usize = 0, own: Mat4, world: Mat4 };

/// A bone clicked on over the game, for the scene window to pick.
pub const Clicked = struct { entity: Entity, bone: []const u8 };

registry: ?*Registry = null,
show: ?*Registry.Setting = null,
thickness: ?*Registry.Setting = null,
gizmo: ?*Gizmos.Gizmo = null,
/// The toolbar's: whether skeletons and the gizmo are drawn, and how the gizmo works
shown: bool = true,
tool: Tool = .rotate,
world_axes: bool = false,
/// Each picked bone turns and scales round itself, the active one where the gizmo goes, or
/// everything picked round their middle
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
    self.show = try registry.add(.{ .id = "wraith.posing.show", .name = "Draw skeletons of", .help = "While Photo Mode's open.", .group = Settings.group, .section = "Photo Mode", .heading = "Over the game", .kind = .{ .choice = .{ .default = show_options[0], .options = &show_options } } }, .{});
    self.thickness = try registry.add(.{ .id = "wraith.posing.thickness", .name = "Line thickness", .group = Settings.group, .section = "Photo Mode", .heading = "Over the game", .kind = .{ .number = .{ .default = 1.5, .min = 0.5, .max = 5, .step = 0 } } }, .{});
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

/// Once a frame while the window's open: skeletons, hovering, clicks and the gizmo on the active
/// bone. A bone clicked on, if any, good till the next call.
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
    var best: ?struct { entity: Entity, bone: usize, at: ui.Vec2 } = null;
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
                best = .{ .entity = e, .bone = i, .at = at };
            }
        }
    }
    const b = best orelse return null;
    const bones = (v.get(C.Skeleton, &s.skeleton, b.entity) orelse return null).value.bones;
    const name = bones[b.bone].name;
    draw_list.addCircle(b.at, 6, hover_colour, 1.5);
    const who = if (v.get(C.Name, &s.name, b.entity)) |n| n.value.text else "";
    ui.mouseTooltip("{s}{s}{s}", .{ who, if (who.len > 0) ": " else "", name });
    if (!ui.isMouseClicked(.left)) return null;
    const n = @min(name.len, self.clicked_buf.len);
    @memcpy(self.clicked_buf[0..n], name[0..n]);
    return .{ .entity = b.entity, .bone = self.clicked_buf[0..n] };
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
    const name = pick.bone() orelse return self.noGizmo(g);
    const own_world = boneWorld(s, p, e, name) orelse return self.noGizmo(g);
    // In front when it's on a new bone, so another's gizmo shown since keeps its place till then
    const key = std.hash.Wyhash.hash(e.id ^ e.owner ^ @intFromEnum(e.kind), name);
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

/// What moves, as it starts: round the middle, every bone picked that a picked one above doesn't
/// carry; each on its own, just the active one, whose change goes on the rest.
fn startDrag(self: *SceneView, s: *Scene, p: *Posing, sel: *const Selection, e: Entity, name: []const u8) void {
    const gpa = std.heap.smp_allocator;
    self.drag_from = self.placed;
    self.dragged.clearRetainingCapacity();
    for (sel.picks.items) |*pk| {
        const b = pk.bone() orelse continue;
        if (self.pivot == .each and !pk.is(e, name)) continue;
        if (self.pivot == .middle and ScenePosing.carried(s, sel, pk.entity, b)) continue;
        const world = boneWorld(s, p, pk.entity, b) orelse continue;
        var d: Dragged = .{ .entity = pk.entity, .own = if (p.boneEdit(pk.entity, b)) |l| l.matrix() else Mat4.identity, .world = world };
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
        const before = p.boneEdit(d.entity, bone) orelse Posing.Local{};
        const after: Posing.Local = .of(changedOwn(d.own, d.world, target));
        p.setBone(d.entity, bone, after);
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

/// Something's own value, like a bone's change from its animation, as the gizmo on it is dragged from
/// `from` to `to`: the same change, in its own axes.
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
