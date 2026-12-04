//! Posing in the Studio's inspector: the tool row and the Pose, IK and Shapes tabs. Render thread.

const ScenePosing = @This();

const std = @import("std");
const ui = @import("wraith_ui");
const math = @import("tuft_math");

const icons = @import("wraith_ui").icons;
const host = @import("../../host/root.zig");
const Scene = @import("../../scene/Scene.zig");
const Posing = @import("../../posing/Posing.zig");
const own = @import("../../posing/components.zig");
const pose_file = @import("../../posing/pose_file.zig");
const transform_ = @import("../../scene/transform.zig");
const buttons = @import("buttons.zig");
const SceneTimeline = @import("SceneTimeline.zig");
const SceneKeys = @import("../SceneKeys.zig");
const Selection = @import("Selection.zig");
const SceneIk = @import("SceneIk.zig");

const C = Scene.components;
const Entity = Scene.Entity;

/// A bone's right-click asked for the camera to orbit it, for the scene window to do.
focus_wanted: ?Selection.Pick = null,
/// A bone picked over the game, to open the tree to and scroll to, then null
reveal: ?Selection.Pick = null,
/// The bones shown last frame, in order, on `order_of`, so Shift-click can pick those between.
order: std.ArrayList(u32) = .empty,
order_of: ?Entity = null,
filter: [64]u8 = @splat(0),
/// The Shapes tab's
link_shapes: bool = true,
changed_only: bool = false,
/// The degrees shown for `shown_turn`, kept while it's the same turn, since one turn has many.
shown_degrees: math.Vec3 = .zero,
shown_turn: math.Quat = .identity,
/// The Bones tab's IK
ik: SceneIk = .{},
/// For saying how saving and loading went. Null till Shell sets it.
toasts: ?*ui.Toasts = null,

pub fn deinit(self: *ScenePosing) void {
    self.order.deinit(std.heap.smp_allocator);
}

/// Where `bone` of `e` is as posed, else `e`'s root bone or transform. Null for a camera.
pub fn positionOf(s: *Scene, e: Entity, bone_name: ?[]const u8) ?math.Vec3 {
    if (e.kind == .camera) return null;
    const v = s.view();
    defer v.end();
    const to_world = if (v.get(C.Transform, &s.transform, e)) |t| t.value.world else null;
    posed: {
        const p = host.posing.posing orelse break :posed;
        const skeleton = v.get(C.Skeleton, &s.skeleton, e) orelse break :posed;
        const b = if (bone_name) |name| Posing.boneIndex(skeleton.value.bones, name) orelse return null else 0;
        const m = p.posed.at(e, b) orelse break :posed;
        return (to_world orelse math.Mat4.identity).transformPoint(m.getTranslation());
    }
    if (bone_name != null) return null;
    return if (to_world) |w| w.getTranslation() else null;
}

/// A pose file read in, onto the character it was asked for.
pub fn putLoaded(self: *ScenePosing, loaded: *pose_file.Loaded) void {
    const p = host.posing.posing orelse return;
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const got = pose_file.apply(p, loaded.entity, loaded.file, loaded.as, arena.allocator()) catch {
        return self.toast(.@"error", "Pose", "Not enough memory to load the pose.");
    };
    if (got.total > 0 and got.matched == 0) return self.toast(.warning, loaded.name, "None of its bones are on this one.");
    var buf: [128]u8 = undefined;
    const said = if (got.matched == got.total)
        std.fmt.bufPrint(&buf, "{d} bones", .{got.total}) catch ""
    else
        std.fmt.bufPrint(&buf, "{d} of its {d} bones are on this one", .{ got.matched, got.total }) catch "";
    self.toast(if (got.matched == got.total) .success else .warning, loaded.name, said);
}

fn toast(self: *ScenePosing, kind: ui.Toasts.Kind, title: []const u8, text: []const u8) void {
    const t = self.toasts orelse return;
    _ = t.push(.{ .kind = kind, .title = title, .text = text, .seconds = 3 });
}

/// Ends the action a widget just let go of, as one undo step.
fn actionDone(s: *Scene) void {
    if (ui.isItemDeactivatedAfterEdit()) s.undo.snapshot(s);
}

/// Freezing, resetting and pose files, above the tabs.
pub fn drawToolRow(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, v: Scene.View, e: Entity, keys: ?*SceneKeys, sel: *Selection) void {
    const p = host.posing.posing orelse return;
    self.drawTools(a, s, v, p, e, keys, sel);
}

/// The Pose tab: the picked bone's edit, then the bone tree in the rest of the room.
pub fn drawPose(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, v: Scene.View, e: Entity, sel: *Selection) void {
    const p = host.posing.posing orelse return;
    const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse return).value.bones;
    self.drawBones(a, s, v, p, e, bones, sel);
}

/// The IK tab: the character's chains, and the picked bone's.
pub fn drawIk(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, v: Scene.View, e: Entity, sel: *Selection) void {
    const p = host.posing.posing orelse return;
    const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse return).value.bones;
    const active = if (sel.activeBone(e)) |name| (if (Posing.boneIndex(bones, name) != null) name else null) else null;
    self.ik.draw(a, s, v, p, e, bones, active, sel);
}

/// The Shapes tab, for a character with blend shapes.
pub fn drawShapesTab(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, v: Scene.View, e: Entity) void {
    const p = host.posing.posing orelse return;
    const list = (v.get(C.Shapes, &s.shapes, e) orelse return).value.shapes;
    self.drawShapes(a, s, p, e, list);
}

/// The characters picked, or with a bone picked, `e` among them.
pub fn characters(a: std.mem.Allocator, s: *Scene, v: Scene.View, sel: *const Selection, e: Entity) []const Entity {
    var all: std.ArrayList(Entity) = .empty;
    sel.entities(a, &all) catch {};
    var out: std.ArrayList(Entity) = .empty;
    out.append(a, e) catch return &.{e};
    for (all.items) |o| {
        if (std.meta.eql(o, e) or v.get(C.Skeleton, &s.skeleton, o) == null) continue;
        out.append(a, o) catch break;
    }
    return out.items;
}

/// Freezes or unfreezes every picked character, as `e` isn't or is.
pub fn toggleFrozen(p: *Posing, s: *Scene, e: Entity, all: []const Entity) void {
    const on = !p.isFrozen(e);
    for (all) |c| p.setFrozen(c, on);
    s.undo.snapshot(s);
}

/// Freezing, resetting, and saving and loading pose files.
fn drawTools(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, v: Scene.View, p: *Posing, e: Entity, keys: ?*SceneKeys, sel: *Selection) void {
    const all = characters(a, s, v, sel, e);
    const several = all.len > 1;
    var buf: [64]u8 = undefined;
    const frozen = p.isFrozen(e);
    const key_name = if (keys) |k| k.name(.freeze, &buf) else "";
    if (buttons.toolButton(icons.snowflake ++ "##posing_freeze", frozen, "{s} {s}, edits and all. {s}", .{ if (frozen) "Unfreeze" else "Freeze", if (several) "the characters picked" else "it", key_name })) toggleFrozen(p, s, e, all);
    ui.sameLine();
    {
        var any = false;
        for (all) |c| any = any or p.hasEdits(c);
        const none = ui.disabled(!any);
        defer none.end();
        if (buttons.toolButton(icons.rotate_ccw ++ "##posing_reset", false, "{s} back to {s} animation, every bone, shape and IK chain", .{ if (several) "The characters picked" else "It", if (several) "their" else "its" })) {
            for (all) |c| p.reset(c);
            s.undo.snapshot(s);
        }
    }
    ui.sameLine();
    {
        var any = false;
        for (all) |c| any = any or p.hasRest(c);
        const none = ui.disabled(!any);
        defer none.end();
        const bones = pickedBones(a, sel);
        if (buttons.toolButton(icons.person_standing ++ "##posing_rest", false, "{s} at rest, as {s} bound to {s} mesh{s}", .{
            if (bones.len > 0) (if (bones.len > 1) "The bones picked" else "The bone picked") else if (several) "The characters picked" else "Every bone",
            if (bones.len == 1) "it was" else "they were",
            if (several) "their" else "its",
            if (any) "" else ". Its game hasn't sent its rest pose",
        })) {
            if (bones.len > 0) {
                for (sel.picks.items) |*pk| if (pk.bone()) |b| p.toRest(pk.entity, &.{b});
            } else for (all) |c| p.toRest(c, &.{});
            s.undo.snapshot(s);
        }
    }
    ui.sameLine();
    if (buttons.toolButton(icons.save ++ "##posing_save", false, "Save the pose to a file", .{})) self.savePose(p, e);
    ui.sameLine();
    if (buttons.toolButton(icons.folder_open ++ "##posing_load", false, "Load a pose from a file onto it", .{})) ui.openPopup("##posing_load");
    if (ui.popup("##posing_load")) |menu| {
        defer menu.end();
        const diff: ?pose_file.LoadAs = if (ui.menuItem("Apply diff", .{})) .diff else null;
        ui.tooltip("Edits that take each bone from where it is now to where the file has it", .{});
        const on_top: ?pose_file.LoadAs = if (ui.menuItem("Apply on top", .{})) .on_top else null;
        ui.tooltip("The file's edits, as they were made, on this character", .{});
        if (diff orelse on_top) |how| if (self.toasts) |t| {
            if (!pose_file.load(e, how, t)) self.toast(.info, "Pose", "A pose file's already being picked.");
        };
    }
    if (SceneTimeline.enabled.load(.monotonic)) {
        ui.sameLine();
        const t = p.keyTime();
        if (buttons.toolButton(icons.diamond_plus ++ "##posing_key_pose", false, "Key {s} at {d:.2} s: every bone and shape edited or keyed already", .{ if (several) "the characters picked" else "its pose", t })) {
            for (all) |c| p.keyPose(c, t);
            s.undo.snapshot(s);
        }
    }
}

/// The bones picked, any character's.
fn pickedBones(a: std.mem.Allocator, sel: *const Selection) []const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (sel.picks.items) |*pk| if (pk.bone()) |b| out.append(a, b) catch break;
    return out.items;
}

fn savePose(self: *ScenePosing, p: *Posing, e: Entity) void {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const file = (pose_file.capture(arena.allocator(), p, e) catch {
        return self.toast(.@"error", "Pose", "Not enough memory to save the pose.");
    }) orelse return self.toast(.info, "Pose", "It hasn't been posed yet. Let the game run a frame.");
    const t = self.toasts orelse return;
    if (!pose_file.save(file, t)) self.toast(.info, "Pose", "Still saving the last one.");
}

/// The picked bone's edit, then the bones as a tree.
fn drawBones(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, v: Scene.View, p: *Posing, e: Entity, bones: []const C.Bone, sel: *Selection) void {
    const edits = v.get(Posing.BoneEdits, &p.edits, e);
    if (sel.activeBone(e)) |name| {
        if (Posing.boneIndex(bones, name) != null) self.drawEdit(a, s, p, e, name, sel) else ui.textDisabled("That bone's gone.", .{});
    } else ui.textDisabled("Pick a bone to pose it. Ctrl-click picks more, Shift-click those between.", .{});
    const last = self.order.items;
    var next: std.ArrayList(u32) = .empty;
    const chains: []const own.IkChain = if (v.get(own.IkChains, &p.chains, e)) |got| got.value.chains else &.{};
    var rows: Rows = .{ .panel = self, .sel = sel, .last = if (self.order_of) |o| (if (std.meta.eql(o, e)) last else &.{}) else &.{}, .next = &next, .a = a, .chains = chains, .edited = editedOf(a, bones, edits) };
    if (self.reveal) |*r| if (std.meta.eql(r.entity, e)) if (r.bone()) |name| if (Posing.boneIndex(bones, name)) |i| {
        rows.target = i;
        // Its parents, to open
        if (a.alloc(bool, bones.len)) |up| {
            @memset(up, false);
            var up_at = bones[i].parent;
            var n: usize = 0;
            while (up_at >= 0 and up_at < bones.len and n < max_depth) : (n += 1) {
                up[@intCast(up_at)] = true;
                up_at = bones[@intCast(up_at)].parent;
            }
            rows.opening = up;
        } else |_| {}
    };

    ui.setNextItemWidth(ui.fill);
    _ = ui.inputTextHint("##bone_filter", "Filter bones", &self.filter);
    const filter = std.mem.sliceTo(&self.filter, 0);
    // The rest of the tab, so it scrolls itself and the edit above stays put
    const room = ui.getContentRegionAvailPixels()[1];
    const c = ui.child("bones", .{ 0, @max(room, ui.scaled(160)) }, .{ .border = true }) orelse return;
    defer c.end();
    const tree = Tree.of(a, bones) catch return;
    if (filter.len > 0) {
        var shown: usize = 0;
        for (bones, 0..) |b, i| {
            if (std.ascii.findIgnoreCase(b.name, filter) == null and std.ascii.findIgnoreCase(b.friendly, filter) == null) continue;
            shown += 1;
            bone(rows, e, bones, i, true).end();
        }
        if (shown == 0) ui.textDisabled("No bones called that.", .{});
    } else for (tree.roots) |r| branch(rows, e, bones, &tree, r, 0);
    // What's shown this frame, for the next's Shift-click
    self.order.clearRetainingCapacity();
    self.order.appendSlice(std.heap.smp_allocator, next.items) catch {};
    self.order_of = e;
}

/// What a bone row needs: what's picked, last frame's rows in order, and this frame's.
const Rows = struct {
    panel: *ScenePosing,
    sel: *Selection,
    last: []const u32,
    next: *std.ArrayList(u32),
    a: std.mem.Allocator,
    /// The character's IK chains, whose tips are marked
    chains: []const own.IkChain = &.{},
    /// A bone to reveal, and its parents, by index
    target: ?usize = null,
    opening: []const bool = &.{},
    /// Which bones have edits, by index
    edited: []const bool = &.{},

    fn isTip(rows: Rows, name: []const u8) bool {
        for (rows.chains) |c| if (std.mem.eql(u8, c.tip, name)) return true;
        return false;
    }
};

/// Each bone's children, from the parents, which come first.
const Tree = struct {
    children: []std.ArrayList(u32),
    roots: []const u32,

    fn of(a: std.mem.Allocator, bones: []const C.Bone) !Tree {
        const children = try a.alloc(std.ArrayList(u32), bones.len);
        for (children) |*k| k.* = .empty;
        var roots: std.ArrayList(u32) = .empty;
        for (bones, 0..) |b, i| {
            const p = b.parent;
            if (p >= 0 and p < i) try children[@intCast(p)].append(a, @intCast(i)) else try roots.append(a, @intCast(i));
        }
        return .{ .children = children, .roots = roots.items };
    }
};

/// Deeper than any real skeleton, in case one's parents go round.
const max_depth = 128;

fn branch(rows: Rows, e: Entity, bones: []const C.Bone, tree: *const Tree, i: u32, depth: usize) void {
    const kids = tree.children[i].items;
    const node = bone(rows, e, bones, i, kids.len == 0 or depth >= max_depth);
    defer node.end();
    if (node.open) for (kids) |k| branch(rows, e, bones, tree, k, depth + 1);
}

/// Which bones have edits, by index, found once rather than a row at a time.
fn editedOf(a: std.mem.Allocator, bones: []const C.Bone, edits: anytype) []const bool {
    const got = edits orelse return &.{};
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (got.value.edits) |ed| if (ed.scope.len == 0) names.put(a, ed.key, {}) catch return &.{};
    const out = a.alloc(bool, bones.len) catch return &.{};
    for (bones, out) |b, *o| o.* = names.contains(b.name);
    return out;
}

/// A bone's row, picked by clicking, marked when it's edited.
fn bone(rows: Rows, e: Entity, bones: []const C.Bone, i: usize, leaf: bool) ui.PickNode {
    const name = bones[i].name;
    rows.next.append(rows.a, @intCast(i)) catch {};
    const edited = i < rows.edited.len and rows.edited[i];
    const opening = i < rows.opening.len and rows.opening[i];
    const node = ui.pickNode(ui.format("{f}{s}{s}##{d}", .{ bones[i].shown(), if (edited) "  *" else "", if (rows.isTip(name)) "  IK" else "", i }), .{ .picked = rows.sel.has(e, name), .leaf = leaf, .open_at_first = i == 0, .open = if (opening) true else null });
    if (rows.target == i) {
        ui.setScrollHereY(0.5);
        rows.panel.reveal = null;
    }
    if (node.clicked) clickBone(rows, e, bones, @intCast(i));
    if (ui.contextMenu(ui.format("##bone{d}", .{i}))) |m| {
        defer m.end();
        if (ui.menuItem("Focus the camera here", .{})) rows.panel.focus_wanted = .of(e, name);
    }
    return node;
}

/// Shift picks every bone shown from the active one to it; otherwise as a click picks.
fn clickBone(rows: Rows, e: Entity, bones: []const C.Bone, i: u32) void {
    const sel = rows.sel;
    const mods = ui.mods();
    if (mods.shift) if (sel.activeBone(e)) |from_name| if (Posing.boneIndex(bones, from_name)) |from| {
        const x = std.mem.indexOfScalar(u32, rows.last, from);
        const y = std.mem.indexOfScalar(u32, rows.last, i);
        if (x != null and y != null) {
            // Toward the one clicked, so it ends up active
            var r = x.?;
            while (true) {
                sel.add(e, bones[rows.last[r]].name);
                if (r == y.?) break;
                if (y.? > r) r += 1 else r -= 1;
            }
            return;
        }
    };
    sel.click(e, bones[i].name, mods.ctrl);
}

/// The picked bone's change from its animation, in its own axes, as boxes.
fn drawEdit(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, p: *Posing, e: Entity, name: []const u8, sel: *Selection) void {
    const edited: Edited = .of(p, e, name, a);
    var current = edited.local;
    const before = current;
    var bones_picked: usize = 0;
    for (sel.picks.items) |*pk| bones_picked += @intFromBool(pk.bone() != null);
    if (bones_picked > 1) ui.text("{s} and {d} more", .{ name, bones_picked - 1 }) else ui.text("{s}", .{name});
    if (@abs(self.shown_turn.dot(current.rotation)) < 1 - 1e-6) {
        self.shown_degrees = transform_.eulerOf(current.rotation);
        self.shown_turn = current.rotation;
    }
    var changed = false;
    if (ui.drag(if (edited.targetRotation()) "IK target rotation##bone" else "Rotation##bone", &self.shown_degrees, 0.25)) {
        current.rotation = transform_.euler(self.shown_degrees);
        self.shown_turn = current.rotation;
        changed = true;
    }
    actionDone(s);
    // A couple of millimetres a pixel, in the game's units
    changed = ui.drag(if (edited.chain != null) "IK target##bone" else "Position##bone", &current.position, 0.002 * host.game.metre()) or changed;
    actionDone(s);
    changed = ui.drag("Scale##bone", &current.scale, 0.002) or changed;
    actionDone(s);
    if (changed) {
        edited.put(p, e, name, current);
        changePicked(s, p, sel, e, name, before, current);
    }
    var any = false;
    for (sel.picks.items) |*pk| if (pk.bone()) |b| {
        any = any or p.boneEdit(pk.entity, b) != null;
    };
    {
        const none = ui.disabled(!any);
        defer none.end();
        if (ui.smallButton(if (bones_picked > 1) "Reset bones" else "Reset bone")) {
            for (sel.picks.items) |*pk| if (pk.bone()) |b| p.setBone(pk.entity, b, null);
            s.undo.snapshot(s);
        }
    }
    if (SceneTimeline.enabled.load(.monotonic)) {
        ui.sameLine();
        drawKeyButton(s, p, sel, e, name, bones_picked > 1);
    }
    ui.sameLine();
    if (edited.chain != null)
        ui.textDisabled("IK puts it on its target. Rotation and scale are its own change, in its own axes.", .{})
    else if (p.boneAbsolute(e, name))
        ui.textDisabled("Its place on its parent outright, like at rest, in place of its animation. Reset to animate it again.", .{})
    else
        ui.textDisabled("The change from its animation, in the bone's own axes. Double-click a box to type.", .{});
}

/// What a bone's boxes edit: its own change, or at the tip of a chain that's on, its target.
/// Keys the picked bones at the clock, lit when the active one has a key there. Right-click takes theirs off.
fn drawKeyButton(s: *Scene, p: *Posing, sel: *const Selection, e: Entity, name: []const u8, several: bool) void {
    const t = p.keyTime();
    // At a chain's tip, its boxes are the target's, so that's what's keyed
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const chain = p.chainFor(e, name, arena.allocator());
    const on_chain = if (chain) |c| c.enabled else false;
    const state = if (on_chain) p.chainKeyed(e, name, t) else p.boneKeyed(e, name, t);
    const icon = if (state == .none) icons.diamond_plus else icons.diamond;
    if (buttons.toolButton(ui.format("{s}##bone_key", .{icon}), state == .here, "Key {s} at {d:.2} s, as posed now.{s}", .{
        if (several) "the bones picked" else "it",
        t,
        if (state == .here) " Right-click to take the key off" else "",
    })) {
        for (sel.picks.items) |*pk| if (pk.bone()) |b| {
            const tip = if (p.chainFor(pk.entity, b, arena.allocator())) |c| c.enabled else false;
            if (tip) p.keyChain(pk.entity, b, t) else p.keyBone(pk.entity, b, t);
        };
        s.undo.snapshot(s);
    }
    if (ui.isItemClicked(.right) and state == .here) {
        for (sel.picks.items) |*pk| if (pk.bone()) |b| {
            p.removeBoneKey(pk.entity, b, t);
            p.removeChainKey(pk.entity, b, t);
        };
        s.undo.snapshot(s);
    }
}

pub const Edited = struct {
    local: Posing.Local,
    /// The live chain it ends, strings in the caller's allocator
    chain: ?Posing.IkChain = null,

    pub fn of(p: *Posing, e: Entity, bone_name: []const u8, a: std.mem.Allocator) Edited {
        var l: Posing.Local = p.boneChange(e, bone_name) orelse .{};
        const c = p.chainFor(e, bone_name, a) orelse return .{ .local = l };
        if (!c.enabled) return .{ .local = l };
        l.position = c.target.position;
        if (c.match_rotation) l.rotation = c.target.rotation;
        return .{ .local = l, .chain = c };
    }

    pub fn targetRotation(ed: Edited) bool {
        return if (ed.chain) |c| c.match_rotation else false;
    }

    /// Puts `l` back where each part of it came from.
    pub fn put(ed: Edited, p: *Posing, e: Entity, bone_name: []const u8, l: Posing.Local) void {
        var c = ed.chain orelse return p.setBoneChange(e, bone_name, l);
        var mine: Posing.Local = p.boneChange(e, bone_name) orelse .{};
        c.target.position = l.position;
        if (c.match_rotation) c.target.rotation = l.rotation else mine.rotation = l.rotation;
        mine.scale = l.scale;
        p.setBoneChange(e, bone_name, mine);
        p.setChain(e, c);
        if (c.auto_bake) _ = p.bake(e, bone_name);
    }
};

/// The active bone's change, `before` to `after`, put on every other bone picked, or its IK target.
pub fn changePicked(s: *Scene, p: *Posing, sel: *const Selection, e: Entity, name: []const u8, before: Posing.Local, after: Posing.Local) void {
    if (sel.picks.items.len < 2) return;
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    const change: transform_.Change = .between(before, after);
    for (sel.picks.items) |*pk| {
        const b = pk.bone() orelse continue;
        if (pk.is(e, name)) continue;
        const ed: Edited = .of(p, pk.entity, b, arena.allocator());
        var l = ed.local;
        // A target isn't carried by the bones above
        change.apply(&l, ed.chain == null and carried(s, sel, pk.entity, b));
        ed.put(p, pk.entity, b, l);
    }
}

/// Whether a bone picked above `bone` on `e` moves it along anyway.
pub fn carried(s: *Scene, sel: *const Selection, e: Entity, bone_name: []const u8) bool {
    const v = s.view();
    defer v.end();
    const bones = (v.get(C.Skeleton, &s.skeleton, e) orelse return false).value.bones;
    var at = Posing.boneIndex(bones, bone_name) orelse return false;
    // Parents come first, so this ends
    while (true) {
        const parent = bones[at].parent;
        if (parent < 0 or parent >= at) return false;
        at = @intCast(parent);
        if (sel.has(e, bones[at].name)) return true;
    }
}

/// A slider for each blend shape. Linked, one stands for every mesh's shape of the same name.
fn drawShapes(self: *ScenePosing, a: std.mem.Allocator, s: *Scene, p: *Posing, e: Entity, list: []const C.Shape) void {
    _ = ui.checkbox("Same name on every mesh", &self.link_shapes);
    ui.tooltip("One slider for each name, so the lashes blink along with the face.", .{});
    ui.sameLine();
    _ = ui.checkbox("Changed only", &self.changed_only);
    if (p.hasShapeEdits(e)) {
        ui.sameLine();
        if (ui.smallButton("Reset shapes")) {
            p.resetShapes(e);
            s.undo.snapshot(s);
        }
    }
    ui.textDisabled("Ctrl-click a slider to type, even past 0 or 1. Right-click to reset. Some games' shapes are only on or off.", .{});
    var weights: std.ArrayList(f32) = .empty;
    _ = p.weights.copy(e, a, &weights) catch {};
    const c = ui.child("shapes", .{ 0, ui.scaled(320) }, .{ .border = true }) orelse return;
    defer c.end();
    const filter = std.mem.sliceTo(&self.filter, 0);
    var shown: usize = 0;
    for (list, 0..) |sh, i| {
        const key = Posing.shapeKey(sh.name);
        if (self.link_shapes) {
            const seen = for (list[0..i]) |other| {
                if (std.mem.eql(u8, Posing.shapeKey(other.name), key)) break true;
            } else false;
            if (seen) continue;
        }
        if (filter.len > 0 and std.ascii.findIgnoreCase(sh.name, filter) == null) continue;
        const changed = p.shapeEditFor(e, sh.mesh, sh.name) != null;
        if (self.changed_only and !changed) continue;
        shown += 1;
        const edit_mesh = if (self.link_shapes) "" else sh.mesh;
        const edit_name = if (self.link_shapes) key else sh.name;
        const mark = if (changed) " *" else "";
        const label = if (self.link_shapes) ui.format("{s}{s}##{d}", .{ key, mark, i }) else ui.format("{s} ({s}){s}##{d}", .{ sh.name, sh.mesh, mark, i });
        const row = ui.id(@as(i32, @intCast(i)));
        defer row.end();
        var weight = if (i < weights.items.len) weights.items[i] else 0;
        if (sh.toggle) {
            // On or off only, like FFXIV's
            var on = weight >= 0.5;
            if (ui.checkbox(label, &on)) {
                p.setShape(e, edit_mesh, edit_name, if (on) 1 else 0);
                s.undo.snapshot(s);
            }
        } else {
            if (ui.sliderWith(label, &weight, 0, 1, .{ .format = "%.2f" })) p.setShape(e, edit_mesh, edit_name, weight);
            actionDone(s);
        }
        if (ui.contextMenu("reset")) |m| {
            defer m.end();
            if (ui.menuItem("Reset", .{ .enabled = changed })) {
                p.setShape(e, edit_mesh, edit_name, null);
                s.undo.snapshot(s);
            }
        }
    }
    if (shown == 0) {
        if (self.changed_only) ui.textDisabled("No changed shapes.", .{}) else ui.textDisabled("No shapes called that.", .{});
    }
}
