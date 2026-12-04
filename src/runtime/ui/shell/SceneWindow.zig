//! The Studio: the outliner, the inspector, and the timeline under them. Render thread.

const SceneWindow = @This();

const std = @import("std");
const core = @import("wraith_core");
const ui = @import("wraith_ui");

const icons = @import("wraith_ui").icons;
const host = @import("../../host/root.zig");
const Scene = @import("../../scene/Scene.zig");
const Loaded = @import("../../PluginLoader.zig").Loaded;
const Owner = @import("tuft_event").Owner;
const Rename = @import("../Rename.zig");
const FreeCamera = @import("../../camera/Camera.zig");
const SceneKeys = @import("../SceneKeys.zig");
const ScenePosing = @import("ScenePosing.zig");
const SceneView = @import("SceneView.zig");
const SceneTimeline = @import("SceneTimeline.zig");
const SceneAnimation = @import("SceneAnimation.zig");
const Animation = @import("../../posing/Animation.zig");
const UiHold = @import("UiHold.zig");
const GameSpeed = @import("../GameSpeed.zig");
const Screenshot = @import("../../Screenshot.zig");
const Selection = @import("Selection.zig");
const pose_file = @import("../../posing/pose_file.zig");
const scene_file = @import("../../posing/scene_file.zig");
const transform_ = @import("../../scene/transform.zig");
const buttons = @import("buttons.zig");
const Registry = @import("../../settings/Registry.zig");
const Settings = @import("../../Settings.zig");
const math = @import("tuft_math");
const slots = host.slots;

const C = Scene.components;
const Entity = Scene.Entity;

window: ui.Window = .{ .title = "Studio###wraith.scene", .size = .{ 760, 520 } },
split: ui.Split = .{ .ratio = 0.4, .min = 160 },
/// The panes above, the timeline below, while it's open
rows: ui.Split = .{ .direction = .down, .ratio = 0.7, .min = 90 },
timeline: SceneTimeline = .{},
/// The scene whose undo auto-keys through us
hooked: ?*Scene = null,
/// The Animation tab, for one clip without the timeline
animation: SceneAnimation = .{},
/// Entities and bones, the last active
selection: Selection = .{},
/// Picked over the game, to show in the outliner, inspector and bone tree
reveal: ?Reveal = null,
filter: [64]u8 = @splat(0),
/// Each frame's lists, kept between frames so it doesn't allocate each time.
arena: std.heap.ArenaAllocator = .init(core.heap.main),
rename: Rename = .{},
/// The free camera, which moves the camera on screen. Null without the game's files.
camera: ?*FreeCamera = null,
/// Its keys, once `setup`'s added them.
keys: ?SceneKeys = null,
/// Characters' posing, under their components
posing: ScenePosing = .{},
/// Skeletons and the gizmo over the game
view: SceneView = .{},
/// The game's input while it's open, so clicks over the game pick bones and drag the gizmo
hold: UiHold = .{},
/// The game's speed and pause, on the toolbar
speed: GameSpeed = .{},
/// The shell's, for the toolbar's button. Null without one
screenshot: ?*Screenshot = null,
/// The degrees shown for `shown_turn`, kept while it's the same turn, since one turn has many.
shown_degrees: math.Vec3 = .zero,
shown_turn: math.Quat = .identity,
/// How many steps undo goes back, in `registry`. Null till `setup`.
registry: ?*Registry = null,
undo_steps: ?*Registry.Setting = null,

/// Its settings, once it's where it'll stay.
pub fn setup(self: *SceneWindow, registry: *Registry) !void {
    self.registry = registry;
    self.keys = .{ .registry = registry };
    errdefer self.keys = null;
    try self.keys.?.init(registry);
    errdefer self.keys.?.deinit();
    try self.view.setup(registry);
    self.undo_steps = try registry.add(.{
        .id = "wraith.scene.undo_steps",
        .name = "Undo steps",
        .help = "How many changes Undo can go back.",
        .group = Settings.group,
        .section = "Studio",
        .kind = .{ .number = .{ .default = 100, .min = 1, .max = 10000, .step = 1 } },
    }, .{});
}

pub fn deinit(self: *SceneWindow) void {
    if (self.hooked) |s| if (s.undo.before) |h| if (h.ctx == @as(*anyopaque, self)) {
        s.undo.before = null;
    };
    if (self.undo_steps) |s| self.registry.?.remove(s);
    if (self.keys) |*k| k.deinit();
    self.view.deinit();
    self.posing.deinit();
    self.timeline.deinit();
    self.selection.deinit();
    self.arena.deinit();
}

/// With auto-key on, each action's edits are keyed at the clock, in the same step.
fn autoKey(ctx: *anyopaque, _: *Scene) void {
    const self: *SceneWindow = @ptrCast(@alignCast(ctx));
    if (!SceneTimeline.enabled.load(.monotonic) or !self.timeline.auto_key) return;
    if (self.camera) |c| c.autoKey(FreeCamera.keyTime());
    const p = host.posing.posing orelse return;
    p.keyEdits(p.keyTime());
}

/// Steps kept, as the player has it.
fn keep(self: *const SceneWindow) usize {
    const s = self.undo_steps orelse return 100;
    return @intFromFloat(@max(1, self.registry.?.get(s).number));
}

/// One frame's look at the scene.
/// A pick to bring into view, over a few frames, as a tab takes a frame to switch.
const Reveal = struct {
    pick: Selection.Pick,
    frames: u8 = 3,
    outliner: bool = false,
    tab: bool = false,
};

const Frame = struct {
    a: std.mem.Allocator,
    scene: *Scene,
    view: Scene.View,
    /// Every entity, once each
    all: std.ArrayList(Entity) = .empty,
    /// Each entity's children
    children: std.AutoHashMapUnmanaged(Entity, std.ArrayList(Entity)) = .empty,
    /// Each plugin's entities without a parent, and the plugins in the order they're shown
    roots: std.AutoArrayHashMapUnmanaged(usize, std.ArrayList(Entity)) = .empty,
    /// What's being revealed, then what it's under, up to the top
    reveal_chain: []const Entity = &.{},

    fn revealing(f: *const Frame, e: Entity) bool {
        for (f.reveal_chain) |r| if (std.meta.eql(r, e)) return true;
        return false;
    }

    fn gather(f: *Frame) error{OutOfMemory}!void {
        const s = f.scene;
        var listed: std.AutoHashMapUnmanaged(Entity, void) = .empty;
        var each: std.ArrayList(Entity) = .empty;
        try f.view.with(C.Name, &s.name, f.a, &each);
        try f.view.with(C.Friendly, &s.friendly, f.a, &each);
        try f.view.with(C.Parent, &s.parent, f.a, &each);
        try f.view.with(C.Transform, &s.transform, f.a, &each);
        try f.view.with(C.Skeleton, &s.skeleton, f.a, &each);
        try f.view.with(C.Attachment, &s.attachment, f.a, &each);
        try f.view.with(C.Camera, &s.camera, f.a, &each);
        for (each.items) |e| {
            const got = try listed.getOrPut(f.a, e);
            if (!got.found_existing) try f.all.append(f.a, e);
        }
        std.mem.sort(Entity, f.all.items, {}, lessThan);
        for (f.all.items) |e| {
            const parent = f.parentOf(e);
            // One whose parent isn't in the scene shows at the top, so nothing's lost
            if (parent != null and listed.contains(parent.?)) {
                const got = try f.children.getOrPut(f.a, parent.?);
                if (!got.found_existing) got.value_ptr.* = .empty;
                try got.value_ptr.append(f.a, e);
            } else {
                const got = try f.roots.getOrPut(f.a, e.owner);
                if (!got.found_existing) got.value_ptr.* = .empty;
                try got.value_ptr.append(f.a, e);
            }
        }
    }

    fn parentOf(f: *const Frame, e: Entity) ?Entity {
        const p = f.view.get(C.Parent, &f.scene.parent, e) orelse return null;
        return .{ .owner = e.owner, .kind = p.value.kind, .id = p.value.id };
    }

    /// `Friendly (name)`, else its id.
    fn label(f: *const Frame, e: Entity) []const u8 {
        const name = if (f.view.get(C.Name, &f.scene.name, e)) |n| n.value.text else "";
        const friendly = if (f.view.get(C.Friendly, &f.scene.friendly, e)) |n| n.value.text else "";
        if (name.len > 0 or friendly.len > 0) return std.fmt.allocPrint(f.a, "{f}", .{C.shown(name, friendly)}) catch name;
        return std.fmt.allocPrint(f.a, "{t} #{x}", .{ e.kind, e.id }) catch "?";
    }

    fn lessThan(_: void, x: Entity, y: Entity) bool {
        return if (x.owner != y.owner) x.owner < y.owner else x.id < y.id;
    }
};

pub fn draw(self: *SceneWindow) void {
    _ = self.arena.reset(.retain_capacity);
    const s = host.scene.scene orelse {
        ui.textDisabled("Studio isn't available.", .{});
        return;
    };
    s.undo.keep = self.keep();
    if (self.hooked != s) {
        s.undo.before = .{ .ctx = self, .run = autoKey };
        self.hooked = s;
    }
    self.drawUndo(s);
    ui.sameLineWith(0, ui.scaled(12));
    self.view.drawTools();
    ui.sameLine();
    {
        const none = ui.disabled(self.focusPoint(s) == null);
        defer none.end();
        var buf: [64]u8 = undefined;
        const key = if (self.keys) |*k| k.name(.focus, &buf) else "";
        if (buttons.toolButton(icons.locate ++ "##scene_focus", false, "Orbit the camera round what's picked. {s}", .{key})) self.focusOn(s, null);
    }
    ui.sameLineWith(0, ui.scaled(12));
    self.speed.draw(.{ .width = 90, .label = false });
    ui.tooltip("The game's speed. Right-click for normal speed.", .{});
    if (!SceneTimeline.enabled.load(.monotonic)) self.timeline.open = false else {
        ui.sameLine();
        if (buttons.toolButton(icons.film ++ "##scene_timeline", self.timeline.open, "{s} the timeline, for playing the game's clips on characters", .{if (self.timeline.open) "Hide" else "Show"})) self.timeline.open = !self.timeline.open;
    }
    ui.sameLineWith(0, ui.scaled(12));
    self.drawCameraTools();
    drawToolbarParts();
    self.updatePosing(s);
    if (self.view.update(s, &self.selection)) |clicked| {
        self.selection.clickPart(clicked.entity, clicked.bone, clicked.part, ui.mods().ctrl);
        self.reveal = .{ .pick = .of(clicked.entity, clicked.bone) };
    }
    var f: Frame = .{ .a = self.arena.allocator(), .scene = s, .view = s.view() };
    defer f.view.end();
    f.gather() catch {
        ui.textDisabled("Out of memory.", .{});
        return;
    };
    self.startReveal(&f);
    defer self.endReveal();
    if (!self.timeline.open) return self.drawPanes(&f);
    if (self.rows.first("panes")) |child| {
        defer child.end();
        self.drawPanes(&f);
    }
    if (self.rows.second("timeline")) |child| {
        defer child.end();
        self.timeline.camera = self.camera;
        self.timeline.toasts = self.posing.toasts;
        self.timeline.draw(f.a, s, self.timelineCast(&f));
        if (self.timeline.clicked) |e| self.selection.click(e, null, ui.mods().ctrl);
    }
}

/// The outliner and the inspector, side by side.
fn drawPanes(self: *SceneWindow, f: *Frame) void {
    if (self.split.first("tree")) |child| {
        defer child.end();
        self.drawTree(f);
    }
    if (self.split.second("inspector")) |child| {
        defer child.end();
        self.drawInspector(f);
    }
}

/// The characters picked, then any others playing a clip.
fn startReveal(self: *SceneWindow, f: *Frame) void {
    const r = &(self.reveal orelse return);
    var chain: std.ArrayList(Entity) = .empty;
    var at: ?Entity = r.pick.entity;
    while (at) |e| : (at = f.parentOf(e)) {
        if (chain.items.len >= max_depth) break;
        chain.append(f.a, e) catch break;
    }
    f.reveal_chain = chain.items;
    if (r.pick.bone() != null and self.posing.reveal == null and r.frames == 3) self.posing.reveal = r.pick;
}

fn endReveal(self: *SceneWindow) void {
    const r = &(self.reveal orelse return);
    r.frames -|= 1;
    if (r.frames == 0) {
        self.reveal = null;
        self.posing.reveal = null;
    }
}

/// Characters with a skeleton, and which are picked, for the timeline.
fn timelineCast(self: *SceneWindow, f: *Frame) SceneTimeline.Cast {
    var all: std.ArrayList(SceneTimeline.Row) = .empty;
    var ids: std.ArrayList(Entity) = .empty;
    f.view.with(C.Skeleton, &f.scene.skeleton, f.a, &ids) catch {};
    for (ids.items) |e| {
        if (e.kind != .character) continue;
        all.append(f.a, .{ .entity = e, .label = f.label(e) }) catch break;
    }
    var picked: std.ArrayList(Entity) = .empty;
    self.selection.entities(f.a, &picked) catch {};
    return .{ .all = all.items, .picked = picked.items };
}

/// Undo and redo, by button, or by key while it or the game has focus.
fn drawUndo(self: *SceneWindow, s: *Scene) void {
    const own = ui.isWindowFocusedWith(.{ .children = true });
    const other = ui.isWindowFocusedWith(.{ .any = true });
    // Not halfway through a drag, which is one step once it's let go
    const focused = (own or !other) and self.view.drag_from == null;
    var undo_pressed = false;
    var redo_pressed = false;
    var undo_buf: [64]u8 = undefined;
    var redo_buf: [64]u8 = undefined;
    var undo_name: []const u8 = "";
    var redo_name: []const u8 = "";
    if (self.keys) |*k| {
        undo_name = k.name(.undo, &undo_buf);
        redo_name = k.name(.redo, &redo_buf);
        // Pressed while it didn't have focus, they're not its
        const undo = k.take(.undo);
        const redo = k.take(.redo);
        if (focused) {
            // While typing, the box's own undo has them
            const free = !ui.getIO().WantTextInput and !ui.isAnyItemActive();
            undo_pressed = undo and free;
            redo_pressed = redo and free;
        }
    }
    {
        const none = ui.disabled(!s.undo.canUndo());
        defer none.end();
        if (buttons.toolButton(icons.undo_2 ++ "##scene_undo", false, "Undo. {s}", .{undo_name}) or undo_pressed) s.undo.undo(s);
    }
    ui.sameLine();
    const none = ui.disabled(!s.undo.canRedo());
    defer none.end();
    if (buttons.toolButton(icons.redo_2 ++ "##scene_redo", false, "Redo. {s}", .{redo_name}) or redo_pressed) s.undo.redo(s);
}

/// Posing, each frame the window's open.
fn updatePosing(self: *SceneWindow, s: *Scene) void {
    const p = host.posing.posing orelse return;
    p.watch();
    const a = self.arena.allocator();
    const v = s.view();
    defer v.end();
    const character = if (self.selection.activeEntity()) |e| (if (v.get(C.Skeleton, &s.skeleton, e) != null) e else null) else null;
    const all = if (character) |e| ScenePosing.characters(a, s, v, &self.selection, e) else &.{};
    p.setPicked(all);
    if (pose_file.take()) |loaded| {
        defer loaded.destroy();
        self.posing.putLoaded(loaded);
    }
    if (scene_file.take()) |loaded| {
        defer loaded.destroy();
        self.timeline.camera = self.camera;
        self.timeline.toasts = self.posing.toasts;
        self.timeline.putLoaded(loaded);
    }
    if (self.posing.focus_wanted) |pick| {
        self.posing.focus_wanted = null;
        self.focusOn(s, pick);
    }
    const k = if (self.keys) |*k| k else return;
    const freeze = k.take(.freeze);
    // Only while it's focused, so the game keeps the key otherwise
    const focused = ui.isWindowFocusedWith(.{ .children = true });
    if (k.take(.focus) and focused) self.focusOn(s, null);
    const e = character orelse return;
    if (freeze) ScenePosing.toggleFrozen(p, s, e, all);
}

/// The free camera on and off, and a screenshot.
fn drawCameraTools(self: *SceneWindow) void {
    {
        const cam = self.camera;
        const none = ui.disabled(cam == null or !cam.?.hasCamera());
        defer none.end();
        var buf: [96]u8 = undefined;
        const on = if (cam) |c| c.isOn() else false;
        const key = if (cam) |c| c.toggleKeyName(&buf) else "";
        if (buttons.toolButton(if (on) icons.video ++ "##scene_free" else icons.video_off ++ "##scene_free", on, "{s} the free camera. {s}", .{ if (on) "Stop" else "Start", key })) if (cam) |c| c.flip();
    }
    ui.sameLine();
    const none = ui.disabled(self.screenshot == null);
    defer none.end();
    if (buttons.toolButton(icons.aperture ++ "##scene_shot", false, "Take a screenshot of the game without Wraith's windows, unless Settings says to keep them", .{})) {
        if (self.screenshot) |shot| shot.take();
    }
    self.drawCleanShot();
}

/// Once a plugin can hide the game's UI.
fn drawCleanShot(self: *SceneWindow) void {
    if (!host.clean_shot.any()) return;
    ui.sameLine();
    const on = host.clean_shot.isOn();
    var buf: [96]u8 = undefined;
    const key = if (self.keys) |*k| k.name(.clean, &buf) else "";
    if (buttons.toolButton(if (on) icons.eye_off ++ "##scene_clean" else icons.eye ++ "##scene_clean", on, "{s} the game's UI, for a clean shot. {s}", .{ if (on) "Show" else "Hide", key })) host.clean_shot.set(!on);
}

/// Plugins' buttons, like a clean shot, after Wraith's.
fn drawToolbarParts() void {
    var held = slots.take(.scene_toolbar);
    defer held.end();
    for (held.items()) |part| {
        ui.sameLine();
        const scope = ui.id(part.label);
        defer scope.end();
        const g = ui.group();
        defer g.end();
        slots.draw(part, .{});
    }
}

/// Opens and closes it by its key. From the shell each frame, open or not.
/// Closed, its gizmo goes with it.
pub fn onClose(self: *SceneWindow) void {
    self.view.close();
}

/// Also clean shot's, which works with it closed.
pub fn takeWindowKey(self: *SceneWindow) void {
    const k = if (self.keys) |*k| k else return;
    if (k.take(.clean) and host.clean_shot.any()) host.clean_shot.set(!host.clean_shot.isOn());
    if (!k.take(.window)) return;
    self.window.open = !self.window.open;
    if (self.window.open) self.window.raise = true;
}

/// Where the active pick is, for the camera to orbit.
fn focusPoint(self: *const SceneWindow, s: *Scene) ?math.Vec3 {
    const pick = self.selection.active() orelse return null;
    return ScenePosing.positionOf(s, pick.entity, pick.bone());
}

/// Orbits the free camera round `pick`, or the active pick, turning it on.
fn focusOn(self: *SceneWindow, s: *Scene, pick: ?Selection.Pick) void {
    const cam = self.camera orelse return;
    const point = if (pick) |p| ScenePosing.positionOf(s, p.entity, p.bone()) else self.focusPoint(s);
    cam.focus(point orelse return);
}

fn drawTree(self: *SceneWindow, f: *Frame) void {
    ui.setNextItemWidth(ui.fill);
    _ = ui.inputTextHint("##filter", "Filter", &self.filter);
    const filter = std.mem.sliceTo(&self.filter, 0);
    if (f.all.items.len == 0) {
        ui.textDisabled("Nothing yet. Game and engine plugins put what's in the game here.", .{});
        return;
    }
    // Filtering shows what matches as one list
    if (filter.len > 0) {
        for (f.all.items) |e| {
            const text = f.label(e);
            if (std.ascii.findIgnoreCase(text, filter) == null) continue;
            self.row(f, e, true).end();
        }
        return;
    }
    for (f.roots.keys(), f.roots.values()) |owner, roots| {
        const name = std.fmt.allocPrintSentinel(f.a, "{s}  {s}##plugin{x}", .{ icons.puzzle, pluginName(owner), owner }, 0) catch continue;
        const adds = host.scene.has(owner, .camera).add;
        const right = rightEdge();
        const opening = f.reveal_chain.len > 0 and f.reveal_chain[0].owner == owner;
        const node = ui.pickNode(name, .{ .open_at_first = true, .overlap = adds, .open = if (opening) true else null });
        defer node.end();
        pluginMenu(owner);
        if (adds) {
            rowButtons(1, right);
            if (buttons.rowIcon(ui.format("{s}##add{x}", .{ icons.plus, owner }), false, "Add a camera where the view is", .{})) host.scene.add(owner, .camera);
        }
        if (node.open) self.folders(f, owner, roots.items);
    }
}

/// A plugin's top entities, in a folder for each kind, by name.
fn folders(self: *SceneWindow, f: *Frame, owner: usize, roots: []const Entity) void {
    const named = f.a.alloc(Named, roots.len) catch return;
    for (roots, named) |e, *n| n.* = .{ .entity = e, .label = f.label(e) };
    std.mem.sort(Named, named, {}, Named.lessThan);
    const kinds = [_]struct { Scene.Kind, []const u8 }{ .{ .camera, "Cameras" }, .{ .character, "Characters" }, .{ .object, "Objects" } };
    for (kinds) |k| {
        var count: usize = 0;
        for (named) |n| count += @intFromBool(n.entity.kind == k[0]);
        if (count == 0) continue;
        // The folder its top-most parent's in
        const top = if (f.reveal_chain.len > 0) f.reveal_chain[f.reveal_chain.len - 1] else null;
        const opening = if (top) |t| t.owner == owner and t.kind == k[0] else false;
        const node = ui.pickNode(ui.format("{s}  {s} ({d})##{s}{x}", .{ icons.folder, k[1], count, k[1], owner }), .{ .open_at_first = true, .open = if (opening) true else null });
        defer node.end();
        if (node.open) for (named) |n| if (n.entity.kind == k[0]) self.branch(f, n.entity, 0);
    }
}

const Named = struct {
    entity: Entity,
    label: []const u8,

    fn lessThan(_: void, x: Named, y: Named) bool {
        return switch (std.ascii.orderIgnoreCase(x.label, y.label)) {
            .lt => true,
            .gt => false,
            .eq => x.entity.id < y.entity.id,
        };
    }
};

/// `e` and what's under it.
fn branch(self: *SceneWindow, f: *Frame, e: Entity, depth: usize) void {
    const kids = f.children.get(e);
    const node = self.row(f, e, kids == null or depth >= max_depth);
    defer node.end();
    if (node.open) if (kids) |list| for (list.items) |child| self.branch(f, child, depth + 1);
}

/// Deeper than any real scene, in case a plugin's parents go round in a circle.
const max_depth = 64;

/// A pickable row, to `end` after what's under it.
fn row(self: *SceneWindow, f: *Frame, e: Entity, leaf: bool) ui.PickNode {
    const icon = if (f.view.get(C.Skeleton, &f.scene.skeleton, e) != null) icons.user else if (f.view.get(C.Attachment, &f.scene.attachment, e) != null) icons.paperclip else if (f.view.get(C.Camera, &f.scene.camera, e) != null) icons.camera else icons.box;
    const label = ui.format("{s}  {s}##{x}-{t}-{x}", .{ icon, f.label(e), e.owner, e.kind, e.id });
    // Picked itself, or one of its bones
    const picked = self.selection.touches(e);
    const is_camera = f.view.get(C.Camera, &f.scene.camera, e) != null;
    const right = rightEdge();
    // What it's under opens; it scrolls into view
    const target = f.reveal_chain.len > 0 and std.meta.eql(f.reveal_chain[0], e);
    const opening = !leaf and !target and f.revealing(e);
    const node = ui.pickNode(label, .{ .picked = picked, .leaf = leaf, .overlap = is_camera, .open = if (opening) true else null });
    if (target) if (self.reveal) |*r| if (!r.outliner) {
        ui.setScrollHereY(0.5);
        r.outliner = true;
    };
    if (node.clicked) self.selection.click(e, null, ui.mods().ctrl);
    if (is_camera) {
        self.cameraRow(e, right);
    } else if (ui.contextMenu(ui.format("##row{x}-{t}-{x}", .{ e.owner, e.kind, e.id }))) |m| {
        defer m.end();
        const none = ui.disabled(ScenePosing.positionOf(f.scene, e, null) == null);
        defer none.end();
        if (ui.menuItem("Focus the camera here", .{})) self.focusOn(f.scene, .of(e, null));
    }
    return node;
}

fn rightEdge() f32 {
    return ui.getCursorPosXPixels() + ui.getContentRegionAvailPixels()[0];
}

/// Room for `n` row buttons, ending at `right`.
fn rowButtons(n: usize, right: f32) void {
    const width = (ui.getTextLineHeight() + ui.scaled(4) + ui.scaled(2)) * @as(f32, @floatFromInt(n));
    ui.sameLineWith(@max(0, right - width), ui.scaled(2));
}

/// A camera row's menu, then its buttons: the free camera on the one on screen, and which is.
fn cameraRow(self: *SceneWindow, e: Entity, right: f32) void {
    const scope = ui.id(ui.format("camera{x}-{x}", .{ e.owner, e.id }));
    defer scope.end();
    if (ui.contextMenu("##menu")) |m| {
        defer m.end();
        self.cameraMenu(e);
    }
    const can = host.scene.has(e.owner, .camera);
    const on_screen = isViewed(e);
    const free = if (on_screen and holds(e.owner)) self.camera else null;
    const n = @as(usize, @intFromBool(can.show)) + @intFromBool(free != null);
    if (n == 0) return;
    rowButtons(n, right);
    if (free) |cam| {
        var buf: [96]u8 = undefined;
        const on = cam.isOn();
        if (buttons.rowIcon(if (on) icons.video ++ "##free" else icons.video_off ++ "##free", on, "{s} the free camera. {s}", .{ if (on) "Stop" else "Start", cam.toggleKeyName(&buf) })) cam.flip();
        if (can.show) ui.sameLineWith(0, ui.scaled(2));
    }
    if (can.show) {
        if (buttons.rowIcon(if (on_screen) icons.eye ++ "##view" else icons.eye_off ++ "##view", on_screen, "{s}", .{if (on_screen) "On screen" else "Show this one"}) and !on_screen) host.scene.show(e, .camera);
    }
}

/// Showing it, and the free camera, on right-click.
fn cameraMenu(self: *SceneWindow, e: Entity) void {
    const on_screen = isViewed(e);
    if (host.scene.has(e.owner, .camera).show) {
        if (ui.menuItem("Show this one", .{ .enabled = !on_screen })) host.scene.show(e, .camera);
        if (ui.menuItem("Let the game pick", .{})) host.scene.show(gameCamera(e), .camera);
    }
    const cam = self.camera orelse return;
    var on = cam.isOn();
    if (ui.menuItem("Free camera", .{ .checked = &on, .enabled = on_screen and holds(e.owner) and cam.hasCamera() })) cam.flip();
}

/// Key 0 of `e`'s plugin's cameras, which asks for the game's own.
fn gameCamera(e: Entity) Entity {
    return .{ .owner = e.owner, .kind = .camera, .id = 0 };
}

fn isViewed(e: Entity) bool {
    const viewed = host.frame.viewedEntity() orelse return false;
    return std.meta.eql(viewed, e);
}

fn drawInspector(self: *SceneWindow, f: *Frame) void {
    const e = self.selection.activeEntity() orelse {
        ui.textDisabled("Pick something in the tree to see what it has.", .{});
        return;
    };
    const s = f.scene;
    const name = f.view.get(C.Name, &s.name, e);
    const friendly = f.view.get(C.Friendly, &s.friendly, e);
    const parent = f.view.get(C.Parent, &s.parent, e);
    const transform = f.view.get(C.Transform, &s.transform, e);
    const skeleton = f.view.get(C.Skeleton, &s.skeleton, e);
    const shapes = f.view.get(C.Shapes, &s.shapes, e);
    const attachment = f.view.get(C.Attachment, &s.attachment, e);
    const camera = f.view.get(C.Camera, &s.camera, e);
    if (name == null and friendly == null and parent == null and transform == null and skeleton == null and attachment == null and camera == null) {
        ui.textDisabled("It's gone.", .{});
        return;
    }
    ui.text("{s}", .{f.label(e)});
    ui.textDisabled("{s}, {t} #{x}", .{ pluginName(e.owner), e.kind, e.id });
    const keys = if (self.keys) |*k| k else null;
    if (skeleton != null) self.posing.drawToolRow(f.a, s, f.view, e, keys, &self.selection);

    const has = [_]struct { []const u8, bool }{
        .{ "name", name != null or friendly != null },
        .{ "parent", parent != null },
        .{ "transform", transform != null },
        .{ "skeleton", skeleton != null },
        .{ "attachment", attachment != null },
        .{ "camera", camera != null },
    };
    const tabs = ui.tabBar("inspector") orelse return;
    defer tabs.end();
    if (skeleton != null) {
        const to_pose = if (self.reveal) |*r| blk: {
            const want = !r.tab and r.pick.bone() != null and std.meta.eql(r.pick.entity, e);
            if (want) r.tab = true;
            break :blk want;
        } else false;
        if (ui.tabItem("Pose", .{ .select = to_pose })) |t| {
            defer t.end();
            inlineParts("skeleton", e);
            self.posing.drawPose(f.a, s, f.view, e, &self.selection);
        }
        if (ui.tabItem("IK", .{})) |t| {
            defer t.end();
            self.posing.drawIk(f.a, s, f.view, e, &self.selection);
        }
        if (shapes != null) if (ui.tabItem("Shapes", .{})) |t| {
            defer t.end();
            self.posing.drawShapesTab(f.a, s, f.view, e);
        };
        if (SceneTimeline.available()) if (host.animation.animation) |anim| if (ui.tabItem("Animation", .{})) |t| {
            defer t.end();
            self.animation.draw(f.a, s, anim, &self.timeline.lists, e);
        };
    }
    if (camera) |cam| if (ui.tabItem("Camera", .{})) |t| {
        defer t.end();
        self.drawCamera(e, cam.value.*, host.game.world(), f.label(e));
        inlineParts("camera", e);
    };
    if (transform) |tr| if (ui.tabItem("Placement", .{})) |t| {
        defer t.end();
        self.drawTransform(e, tr.value.world, camera != null);
        inlineParts("transform", e);
    };
    partTabs(&has, e);
    if (ui.tabItem("Details", .{})) |t| {
        defer t.end();
        self.drawDetails(f, e, name, friendly, parent, attachment);
    }
}

/// Its names, what it's under or on, and what's under it.
fn drawDetails(self: *SceneWindow, f: *Frame, e: Entity, name: anytype, friendly: anytype, parent: anytype, attachment: anytype) void {
    if (name != null or friendly != null) {
        ui.separatorText("Name");
        if (friendly) |n| ui.text("{s}", .{n.value.text});
        if (name) |n| if (friendly != null) ui.textDisabled("{s}", .{n.value.text}) else ui.text("{s}", .{n.value.text});
        inlineParts("name", e);
    }
    if (parent) |p| {
        ui.separatorText("Parent");
        const pe: Entity = .{ .owner = e.owner, .kind = p.value.kind, .id = p.value.id };
        if (ui.selectable(ui.format("{s}##parent", .{f.label(pe)}), false)) self.selection.set(pe, null);
        inlineParts("parent", e);
    }
    if (attachment) |at| {
        ui.separatorText("Attachment");
        ui.text("On {s}", .{at.value.bone});
        inlineParts("attachment", e);
    }
    if (f.children.get(e)) |kids| {
        ui.separatorText("Children");
        for (kids.items) |k| if (ui.selectable(ui.format("{s}##child{x}", .{ f.label(k), k.id }), false)) {
            self.selection.set(k, null);
        };
    }
}

/// A camera: its lens, whether it's on screen, and what its plugin does with it.
fn drawCamera(self: *SceneWindow, e: Entity, cam: C.Camera, space: ?C.World, label: []const u8) void {
    if (self.movable(e, true)) |f| {
        if (f.fovNow()) |degrees| {
            var fov = degrees;
            ui.setNextItemWidth(160);
            if (ui.sliderWith("Field of view", &fov, 5, 150, .{ .format = "%.0f°" })) if (f.placementNow()) |now| {
                var after = now;
                after.fov = std.math.degreesToRadians(fov);
                placeCamera(f, e, after);
            };
            actionDone();
            var keys: [200]u8 = undefined;
            ui.tooltip("Zoom in and out with {s}. Ctrl-click to type. Changing it turns the free camera on.", .{f.zoomKeyNames(&keys)});
            if (f.isOn()) {
                ui.sameLine();
                if (ui.smallButton("Game's")) f.resetFov();
                ui.tooltip("Back to the field of view the game had.", .{});
            }
        }
    } else if (cam.fov > 0) ui.text("Field of view  {d:.0}°", .{std.math.radiansToDegrees(cam.fov)});
    if (cam.near > 0 or cam.far > 0) ui.text("Near  {d:.3}  Far  {d:.1}", .{ cam.near, cam.far });
    if (space) |sp| ui.textDisabled("{t} up, looking {t}, {s}-handed, {d} a metre", .{ sp.up, sp.look, if (sp.left_handed) "left" else "right", sp.metre });
    const can = host.scene.has(e.owner, .camera);
    const viewed = host.frame.viewedEntity();
    if (viewed != null and std.meta.eql(viewed.?, e)) {
        ui.textDisabled("On screen.", .{});
    } else if (can.show) {
        if (ui.button("Show this one")) host.scene.show(e, .camera);
    }
    if (can.show) {
        ui.sameLine();
        if (ui.button("Let the game pick")) host.scene.show(gameCamera(e), .camera);
    }
    if (can.rename) {
        ui.sameLine();
        if (ui.button("Rename")) self.rename.start(e.id, label);
        if (self.rename.draw()) |r| host.scene.rename(.{ .owner = e.owner, .kind = e.kind, .id = r.id }, .camera, r.name);
    }
    // The free camera moves what's on screen, for the plugin holding the camera
    const on_screen = viewed != null and std.meta.eql(viewed.?, e);
    if (self.camera) |free| if (holds(e.owner)) free.drawPanel(on_screen);
}

/// Whether the plugin at `owner` holds the camera.
fn holds(owner: usize) bool {
    var ask: Holds = .{ .owner = owner };
    _ = host.leases.withHolder(.camera, &ask, Holds.check);
    return ask.yes;
}

const Holds = struct {
    owner: usize,
    yes: bool = false,

    fn check(self: *Holds, h: *host.leases.Lease) void {
        self.yes = @intFromPtr(&h.loaded.owner) == self.owner;
    }
};

/// Plugins' inline parts for an entity with a `kind` component, in that component's tab.
fn inlineParts(kind: []const u8, e: Entity) void {
    var held = slots.take(.scene_inspector);
    defer held.end();
    for (held.items()) |part| if (part.presentation != .foldout and part.showsFor(kind)) {
        const scope = ui.id(part.label);
        defer scope.end();
        slots.draw(part, .{ .kind = kind, .id = e.id });
    };
}

/// Plugins' foldout parts, like a camera's Lens, each a tab of its own.
fn partTabs(has: []const struct { []const u8, bool }, e: Entity) void {
    var held = slots.take(.scene_inspector);
    defer held.end();
    for (held.items()) |part| {
        if (part.presentation != .foldout) continue;
        const kind = for (has) |h| {
            if (h[1] and part.showsFor(h[0])) break h[0];
        } else continue;
        const scope = ui.id(part.label);
        defer scope.end();
        const t = ui.tabItem(part.label, .{ .select = part.focus_wanted.swap(false, .acq_rel) }) orelse continue;
        defer t.end();
        slots.draw(part, .{ .kind = kind, .id = e.id });
    }
}

/// What a plugin makes when asked, in its row's right-click menu.
fn pluginMenu(owner: usize) void {
    if (!host.scene.has(owner, .camera).add) return;
    const menu = ui.contextMenu(ui.format("##plugin{x}", .{owner})) orelse return;
    defer menu.end();
    if (ui.menuItem("Add a camera", .{})) host.scene.add(owner, .camera);
    ui.tooltip("Where the view is.", .{});
}

/// Turn, position and scale, editable for the camera on screen and characters that can be moved.
fn drawTransform(self: *SceneWindow, e: Entity, world: math.Mat4, is_camera: bool) void {
    const free = self.movable(e, is_camera);
    const scene = host.scene.scene;
    // Where the game has it, for one its plugin can move
    const game: ?math.Mat4 = if (is_camera) null else if (scene) |s| s.gamePlacement(e) else null;
    var current: transform_.Local = .of(if (free) |f| f.transform() orelse world else world);
    // Another's degrees still do if it has the same turn
    if (@abs(self.shown_turn.dot(current.rotation)) < 1 - 1e-6) {
        self.shown_degrees = transform_.eulerOf(current.rotation);
        self.shown_turn = current.rotation;
    }
    const fixed = ui.disabled(free == null and game == null);
    defer fixed.end();
    var changed = false;
    if (ui.drag("Rotation", &self.shown_degrees, 0.25)) {
        current.rotation = transform_.euler(self.shown_degrees);
        self.shown_turn = current.rotation;
        changed = true;
    }
    actionDone();
    changed = ui.drag("Position", &current.position, 0.002 * host.game.metre()) or changed;
    actionDone();
    // A camera's scale means nothing
    if (!is_camera) {
        if (ui.drag("Scale", &current.scale, 0.002)) changed = changed or game != null;
        actionDone();
    }
    if (free != null) {
        ui.textDisabled("Moving it turns the free camera on. Double-click a box to type.", .{});
    } else if (is_camera) {
        ui.textDisabled("Show it to move it.", .{});
    } else if (game != null) {
        const s = scene.?;
        {
            const none = ui.disabled(s.placement(e) == null);
            defer none.end();
            if (ui.smallButton("Put back")) {
                s.setPlacement(e, null);
                s.undo.snapshot(s);
            }
        }
        ui.sameLine();
        ui.textDisabled("Only how it looks: the game still has it where it was.", .{});
    } else ui.textDisabled("Where the game has it.", .{});
    if (changed) if (free) |f| {
        var after = f.placementNow() orelse return;
        after.world = current.matrix();
        placeCamera(f, e, after);
    } else if (game) |g| {
        // As a change in its own axes from where the game has it
        const undo = g.inverse() orelse return;
        scene.?.setPlacement(e, .of(current.matrix().mul(undo)));
    };
}

/// Moves the camera on screen there, an edit in the scene, kept for undo.
fn placeCamera(free: *FreeCamera, e: Entity, after: FreeCamera.Placement) void {
    free.keepPlacement();
    free.place(after);
    const s = free.in_scene orelse return;
    const one = [_]FreeCamera.Views.One{.{ .value = after }};
    s.set(FreeCamera.Views, &free.placements.?, e, .{ .edits = &one }) catch {};
}

/// Once the widget just drawn's let go after changing something, that's one step to undo.
fn actionDone() void {
    if (!ui.isItemDeactivatedAfterEdit()) return;
    const s = host.scene.scene orelse return;
    s.undo.snapshot(s);
}

/// The free camera, if `e` is the camera it moves: on screen, and its plugin's holding the camera.
fn movable(self: *SceneWindow, e: Entity, is_camera: bool) ?*FreeCamera {
    if (!is_camera) return null;
    const free = self.camera orelse return null;
    const viewed = host.frame.viewedEntity() orelse return null;
    if (!std.meta.eql(viewed, e) or !holds(e.owner) or !free.hasCamera()) return null;
    return free;
}

/// The plugin with the owner at `owner`. Its entities go as it closes, so it's still there.
fn pluginName(owner: usize) []const u8 {
    const o: *Owner = @ptrFromInt(owner);
    const loaded: *Loaded = @alignCast(@fieldParentPtr("owner", o));
    return loaded.displayName();
}
