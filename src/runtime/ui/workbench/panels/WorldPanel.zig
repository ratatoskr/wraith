//! The game's objects, from engine plugins: each one's tree, and the picked one's transform, fields and
//! functions. Plugins read the game on their own threads; what the player does goes back as actions.

const WorldPanel = @This();

const std = @import("std");
const core = @import("wraith_core");
const ui = @import("wraith_ui");

const area = @import("../../../host/world_area.zig");
const shown = @import("../../../scene/components.zig").shown;

const gpa = core.heap.main;
const Node = area.Node;
const Details = area.Details;
const Field = area.Field;
const Action = area.Action;

/// Worlds are looked at again this often
const shelves_every_ns = std.time.ns_per_s;
/// Most a filter lists
const max_matches = 500;
const gizmo_tools = [_][:0]const u8{ "No gizmo", "Move", "Rotate", "Scale" };

shelves_arena: std.heap.ArenaAllocator = .init(gpa),
shelves: []const area.Shelf = &.{},
shelves_at: u64 = 0,
/// The world shown
source: u64 = 0,

tree: Kept(Tree) = .{},
tree_gen: u32 = 0,
details: Kept(Details) = .{},
details_gen: u32 = 0,
copy_gen: u32 = 0,

/// Picked in the tree, and what the inspector shows, which can be one of its links
picked: u64 = 0,
inspected: u64 = 0,
filter: [128:0]u8 = @splat(0),
split: ui.Split = .{ .direction = .down, .ratio = 0.5 },
gizmo_choice: usize = 1,
gizmo_world: bool = false,
/// What's being edited, so a drag or a text box keeps its own value till it's let go
held_key: u64 = 0,
held_floats: [4]f64 = undefined,
held_number: f64 = 0,
held_integer: i64 = 0,
held_text: [256:0]u8 = @splat(0),
/// The section under the mouse when the menu opened, by its key
menu_section: u64 = 0,
picked_function: u64 = 0,

/// The newest of something copied from the area, in one arena while the next goes in the other.
fn Kept(comptime T: type) type {
    return struct {
        arenas: [2]std.heap.ArenaAllocator = .{ .init(gpa), .init(gpa) },
        at: u1 = 0,
        value: ?T = null,

        const Self = @This();

        /// For the next one. Kept if it's taken.
        fn spare(self: *Self) std.mem.Allocator {
            const a = &self.arenas[self.at +% 1];
            _ = a.reset(.retain_capacity);
            return a.allocator();
        }

        fn take(self: *Self, v: T) void {
            self.at +%= 1;
            self.value = v;
        }

        fn clear(self: *Self) void {
            self.value = null;
        }

        fn deinit(self: *Self) void {
            for (&self.arenas) |*a| a.deinit();
        }
    };
}

/// The nodes, and each one's first child and next sibling, by index, in the order they came.
const Tree = struct {
    nodes: []const Node,
    first_child: []const u32,
    next: []const u32,
    first_root: u32,
    cut: bool,

    const none = std.math.maxInt(u32);

    fn of(a: std.mem.Allocator, got: area.Tree) !Tree {
        const n = got.nodes.len;
        const first_child = try a.alloc(u32, n);
        const next = try a.alloc(u32, n);
        @memset(first_child, none);
        @memset(next, none);
        var by_id: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        try by_id.ensureTotalCapacity(a, @intCast(n));
        for (got.nodes, 0..) |node, i| by_id.putAssumeCapacity(node.id, @intCast(i));
        // Last first, so each list ends up in order
        var first_root: u32 = none;
        var i = n;
        while (i > 0) {
            i -= 1;
            const at: u32 = @intCast(i);
            const p = if (got.nodes[i].parent != 0) by_id.get(got.nodes[i].parent) else null;
            if (p) |parent| if (parent != at) {
                next[i] = first_child[parent];
                first_child[parent] = at;
                continue;
            };
            next[i] = first_root;
            first_root = at;
        }
        return .{ .nodes = got.nodes, .first_child = first_child, .next = next, .first_root = first_root, .cut = got.cut };
    }

    fn find(t: *const Tree, id: u64) ?*const Node {
        if (id == 0) return null;
        for (t.nodes) |*n| if (n.id == id) return n;
        return null;
    }
};

pub fn deinit(self: *WorldPanel) void {
    self.shelves_arena.deinit();
    self.tree.deinit();
    self.details.deinit();
}

pub fn draw(self: *WorldPanel) void {
    self.lookAtShelves();
    if (self.shelves.len == 0) {
        ui.textWrapped("Nothing here yet. Engine plugins show the game's objects here, like Unity's GameObjects or Unreal's actors.", .{});
        return;
    }
    if (self.shelves.len > 1) if (ui.tabBar("worlds")) |bar| {
        defer bar.end();
        for (self.shelves) |s| {
            const tab = ui.tabItem(ui.format("{s}###{d}", .{ s.title, s.id }), .{}) orelse continue;
            tab.end();
            if (s.id != self.source) self.show(s.id);
        }
    };
    const shelf = self.current() orelse return;
    area.watch(shelf.id);
    self.takeNewer(shelf.id);
    if (self.split.first("tree")) |part| {
        defer part.end();
        self.drawTree(shelf);
    }
    if (self.split.second("inspector")) |part| {
        defer part.end();
        self.drawInspector(shelf);
    }
}

fn lookAtShelves(self: *WorldPanel) void {
    const now = core.timing.now();
    if (self.shelves_at != 0 and now -| self.shelves_at < shelves_every_ns) return;
    self.shelves_at = now;
    _ = self.shelves_arena.reset(.retain_capacity);
    self.shelves = area.shelves(self.shelves_arena.allocator()) catch &.{};
    if (self.current() == null and self.shelves.len > 0) self.show(self.shelves[0].id);
}

fn current(self: *const WorldPanel) ?area.Shelf {
    for (self.shelves) |s| if (s.id == self.source) return s;
    return null;
}

/// Starts over on another world, picking what it has.
fn show(self: *WorldPanel, id: u64) void {
    self.source = id;
    self.tree.clear();
    self.details.clear();
    self.tree_gen = 0;
    self.details_gen = 0;
    self.held_key = 0;
    self.picked_function = 0;
    self.inspected = area.picked(id);
    self.picked = self.inspected;
    area.setGizmo(id, @intCast(self.gizmo_choice), self.gizmo_world);
}

fn takeNewer(self: *WorldPanel, id: u64) void {
    {
        const a = self.tree.spare();
        if (area.newerTree(a, id, &self.tree_gen)) |got| {
            if (Tree.of(a, got)) |t| self.tree.take(t) else |_| {}
        }
    }
    if (area.newerDetails(self.details.spare(), id, &self.details_gen)) |d| self.details.take(d);
    var lines_arena: std.heap.ArenaAllocator = .init(gpa);
    defer lines_arena.deinit();
    // Each copy goes on the clipboard once
    if (area.newerCopy(lines_arena.allocator(), id, &self.copy_gen)) |lines| {
        var clip: ui.Clip = .{};
        for (lines) |l| clip.line("{s}", .{l});
        clip.copy();
    }
}

fn act(self: *WorldPanel, action: Action) void {
    area.act(self.source, action);
}

/// Shows it in the inspector, and from the tree picks it there too.
fn pick(self: *WorldPanel, id: u64, from_tree: bool) void {
    if (from_tree) self.picked = id;
    self.inspected = id;
    self.picked_function = 0;
    area.pick(self.source, id);
    // In front again, even over posing's
    area.setGizmo(self.source, @intCast(self.gizmo_choice), self.gizmo_world);
}

// The tree

fn drawTree(self: *WorldPanel, shelf: area.Shelf) void {
    ui.setNextItemWidth(220);
    _ = ui.inputTextHint("##filter", "Filter by name or type", &self.filter);
    const tree = if (self.tree.value) |*t| t else {
        ui.sameLine();
        ui.textDisabled("Asking {s}...", .{shelf.title});
        return;
    };
    ui.sameLine();
    ui.textDisabled("{d} {s}{s}", .{ tree.nodes.len, shelf.noun, if (tree.cut) ", and more" else "" });

    const text = std.mem.trim(u8, std.mem.sliceTo(&self.filter, 0), " \t");
    if (ui.child("nodes", .{ 0, 0 }, .{})) |list| {
        defer list.end();
        if (text.len == 0) {
            var at = tree.first_root;
            while (at != Tree.none) : (at = tree.next[at]) self.drawNode(tree, at);
        } else self.drawMatches(tree, text);
        self.treeCommands(shelf, tree);
    }
}

fn drawNode(self: *WorldPanel, tree: *const Tree, i: u32) void {
    const n = &tree.nodes[i];
    const label = if (n.type.len > 0 and !n.group)
        ui.format("{f}  {s}###{x}", .{ shown(n.name, n.friendly), n.type, n.id })
    else
        ui.format("{f}###{x}", .{ shown(n.name, n.friendly), n.id });
    const node = ui.pickNode(label, .{
        .picked = n.id == self.picked,
        .leaf = tree.first_child[i] == Tree.none,
        .open_at_first = n.group,
        .dim = n.hidden,
    });
    if (node.clicked and !n.group) self.pick(n.id, true);
    defer node.end();
    if (!node.open) return;
    var at = tree.first_child[i];
    while (at != Tree.none) : (at = tree.next[at]) self.drawNode(tree, at);
}

/// A flat list of what matches, with each one's parent.
fn drawMatches(self: *WorldPanel, tree: *const Tree, text: []const u8) void {
    var listed: usize = 0;
    for (tree.nodes) |*n| {
        if (n.group) continue;
        const hit = std.ascii.findIgnoreCase(n.name, text) != null or std.ascii.findIgnoreCase(n.friendly, text) != null or std.ascii.findIgnoreCase(n.type, text) != null;
        if (!hit) continue;
        if (listed == max_matches) {
            ui.textDisabled("And more. Type more of the name to narrow it down.", .{});
            break;
        }
        listed += 1;
        const parent = if (tree.find(n.parent)) |p| p.name else "";
        if (ui.selectable(ui.format("{f}  {s}  {s}###{x}", .{ shown(n.name, n.friendly), n.type, parent, n.id }), n.id == self.picked)) self.pick(n.id, true);
    }
    if (listed == 0) ui.textDisabled("Nothing's called that.", .{});
}

fn treeCommands(self: *WorldPanel, shelf: area.Shelf, tree: *const Tree) void {
    var menu = ui.commands("world", .{});
    defer menu.end();
    const node = tree.find(self.picked);
    const any = node != null;
    if (menu.item(.{ .label = "Orbit the camera round it", .enabled = any, .default = true, .tooltip = "The free camera takes over and orbits where it is" })) self.act(.{ .kind = .focus, .id = self.picked });
    const d = self.detailsOf(self.picked);
    const hideable = if (d) |x| x.hideable else false;
    if (menu.item(.{ .label = "Hide or show", .enabled = hideable, .tooltip = if (shelf.hide_help.len > 0) ui.format("{s}", .{shelf.hide_help}) else "" })) {
        self.act(.{ .kind = .set_hidden, .id = self.picked, .hidden = !d.?.hidden });
    }
    if (menu.item(.{ .label = "Copy", .chord = ui.copy_chord, .enabled = any, .tooltip = "It and everything under it, one a line" })) self.act(.{ .kind = .copy, .id = self.picked });
    if (menu.item(.{ .label = "Show class", .enabled = any, .tooltip = "Its class, in Classes" })) self.act(.{ .kind = .show_class, .id = self.picked });
    menu.separator();
    if (menu.item(.{ .label = "Refresh", .tooltip = "Asks again now" })) self.act(.{ .kind = .refresh });
}

/// The details, if they're for `id`.
fn detailsOf(self: *const WorldPanel, id: u64) ?*const Details {
    const d = if (self.details.value) |*x| x else return null;
    return if (id != 0 and d.id == id and !d.gone) d else null;
}

// The inspector

fn drawInspector(self: *WorldPanel, shelf: area.Shelf) void {
    if (self.inspected == 0) return ui.textDisabled("Pick something in the tree to see what's on it.", .{});
    const d = if (self.details.value) |*x| x else return ui.textDisabled("Asking {s}...", .{shelf.title});
    if (d.id != self.inspected) return ui.textDisabled("Asking {s}...", .{shelf.title});
    if (d.gone) return ui.textDisabled("It's gone. The game's destroyed it since.", .{});

    if (d.hideable) {
        var hidden = d.hidden;
        if (ui.checkbox("##hidden", &hidden)) self.act(.{ .kind = .set_hidden, .id = d.id, .hidden = hidden });
        ui.tooltip("Hidden{s}{s}", .{ if (shelf.hide_help.len > 0) ": " else "", shelf.hide_help });
        ui.sameLine();
    }
    ui.text("{f}", .{shown(d.name, d.friendly)});
    if (d.type.len > 0) {
        ui.sameLine();
        ui.textDisabled("{s}", .{d.type});
        if (d.path.len > 0 and ui.isItemHovered()) ui.tooltip("{s}", .{d.path});
    }
    if (d.hidden_above and !d.hidden) {
        ui.sameLine();
        ui.textDisabled("(hidden, since one it's under is)", .{});
    }
    if (self.picked != 0 and self.inspected != self.picked) {
        const back = if (self.tree.value) |*t| t.find(self.picked) else null;
        if (ui.selectable(ui.format("Back to {f}", .{if (back) |b| shown(b.name, b.friendly) else shown("the one picked", "")}), false)) self.pick(self.picked, true);
    }
    if (d.has_transform and ui.collapsingHeader("Transform", true)) self.drawTransform(d);
    if (d.links.len > 0 and ui.collapsingHeader(ui.format("Components ({d})###links", .{d.links.len}), true)) {
        for (d.links) |l| {
            if (ui.selectable(ui.format("{s}  {s}###{x}", .{ l.name, l.type, l.id }), l.id == self.inspected)) self.pick(l.id, false);
        }
    }
    for (d.sections, 0..) |*s, i| {
        const scope = ui.id(@as(i32, @intCast(i)));
        defer scope.end();
        const open = ui.collapsingHeader(ui.format("{s}###section", .{s.title}), s.open);
        if (ui.isItemHovered() and ui.raw("ImGui_IsMouseReleased")(ui.c.ImGuiMouseButton_Right)) self.menu_section = s.key;
        if (!open) continue;
        const first = @min(s.first, d.fields.len);
        const fields = d.fields[first..][0..@min(s.count, d.fields.len - first)];
        self.drawFields(d, s, fields);
    }
    if (d.functions.len > 0 and ui.collapsingHeader(ui.format("Functions ({d})###functions", .{d.functions.len}), false)) self.drawFunctions(d);
    self.inspectorCommands(d);
}

fn drawTransform(self: *WorldPanel, d: *const Details) void {
    self.dragPart(d, "Position", .position, d.position, 0.01);
    self.dragPart(d, "Rotation", .rotation, d.rotation, 0.5);
    self.dragPart(d, "Scale", .scale, d.scale, 0.01);
    ui.setNextItemWidth(120);
    if (ui.combo("##gizmo", &self.gizmo_choice, &gizmo_tools)) area.setGizmo(self.source, @intCast(self.gizmo_choice), self.gizmo_world);
    ui.tooltip("Handles on it in the game. Open the overlay to drag them", .{});
    ui.sameLine();
    if (ui.checkbox("World axes", &self.gizmo_world)) area.setGizmo(self.source, @intCast(self.gizmo_choice), self.gizmo_world);
    ui.tooltip("Along the world's axes rather than its own", .{});
}

fn dragPart(self: *WorldPanel, d: *const Details, label: [:0]const u8, part: area.Part, value: area.Vec3, speed: f32) void {
    const key = std.hash.Wyhash.hash(d.id, label);
    const held = self.held_key == key;
    var v: [3]f32 = if (held) .{ @floatCast(self.held_floats[0]), @floatCast(self.held_floats[1]), @floatCast(self.held_floats[2]) } else .{ value.x, value.y, value.z };
    ui.setNextItemWidth(ui.fill);
    const changed = ui.raw("ImGui_DragFloat3Ex")(ui.str(label), @ptrCast(&v), speed, 0, 0, ui.str("%.3f"), 0);
    self.holdFloats(key, .{ v[0], v[1], v[2], 0 });
    if (part == .rotation and d.rotation_help.len > 0 and ui.isItemHovered()) ui.tooltip("{s}", .{d.rotation_help});
    if (changed) self.act(.{ .kind = .set_part, .id = d.id, .part = part, .vec = .{ .x = v[0], .y = v[1], .z = v[2] } });
}

/// Keeps what's being dragged past the plugin's newest, till it's let go.
fn holdFloats(self: *WorldPanel, key: u64, floats: [4]f64) void {
    if (ui.isItemActive()) {
        self.held_key = key;
        self.held_floats = floats;
    } else if (self.held_key == key) self.held_key = 0;
}

fn drawFields(self: *WorldPanel, d: *const Details, s: *const area.Section, fields: []const Field) void {
    if (fields.len == 0) return ui.textDisabled("No fields of its own.", .{});
    const table = ui.table("fields", 2, .{ .borders = true, .resizable = true, .sizing = .stretch_prop }) orelse return;
    defer table.end();
    ui.tableColumnWith("Field", .{ .stretch = true, .width = 2 });
    ui.tableColumnWith("Value", .{ .stretch = true, .width = 3 });
    for (fields, 0..) |*f, i| {
        const scope = ui.id(@as(i32, @intCast(i)));
        defer scope.end();
        ui.tableNextRow();
        _ = ui.tableNextColumn();
        ui.text("{s}{s}", .{ indentOf(f.depth), f.name });
        if (f.type.len > 0 and ui.isItemHovered()) ui.tooltip("{s}", .{f.type});
        _ = ui.tableNextColumn();
        ui.setNextItemWidth(ui.fill);
        self.drawValue(d, s, f);
    }
}

fn drawValue(self: *WorldPanel, d: *const Details, s: *const area.Section, f: *const Field) void {
    const key = std.hash.Wyhash.hash(s.key ^ f.key, f.name);
    const held = self.held_key == key;
    const v = f.value;
    if (!f.editable) switch (v.kind) {
        .none, .object => {},
        else => {
            const off = ui.disabled(true);
            defer off.end();
            return self.drawEditor(d, s, f, key, held);
        },
    };
    switch (v.kind) {
        .none => ui.textDisabled("{s}", .{if (f.label.len > 0) f.label else f.type}),
        .object => {
            if (v.object == 0) {
                ui.textDisabled("None", .{});
            } else if (ui.selectable(ui.format("{s}###obj", .{if (f.label.len > 0) f.label else f.type}), false)) self.pick(v.object, false);
            if (v.object != 0 and ui.isItemHovered()) ui.tooltip("Look at it", .{});
        },
        else => self.drawEditor(d, s, f, key, held),
    }
}

/// A value the player can change, or greyed out when they can't.
fn drawEditor(self: *WorldPanel, d: *const Details, s: *const area.Section, f: *const Field, key: u64, held: bool) void {
    const v = f.value;
    switch (v.kind) {
        .none, .object, _ => {},
        .flag => {
            var on = v.flag;
            if (ui.checkbox("##v", &on)) self.setField(d, s, f, .{ .kind = .flag, .flag = on });
        },
        .integer => {
            if (f.label.len > 0) {
                ui.textDisabled("{s}", .{f.label});
                ui.sameLine();
                ui.setNextItemWidth(ui.fill);
            }
            var n: i64 = if (held) self.held_integer else v.integer;
            const changed = ui.inputNumber("##v", &n, .{});
            if (ui.isItemActive()) {
                self.held_key = key;
                self.held_integer = n;
            } else if (held) self.held_key = 0;
            if (changed) self.setField(d, s, f, .{ .kind = .integer, .integer = n });
        },
        .number => {
            // Singles drag, doubles are typed so they keep their precision
            if (f.bytes == 4) {
                var x: f32 = @floatCast(if (held) self.held_number else v.number);
                const changed = ui.drag("##v", &x, 0.01);
                self.holdNumber(key, x);
                if (changed) self.setField(d, s, f, .{ .kind = .number, .number = x });
            } else {
                var x: f64 = if (held) self.held_number else v.number;
                const changed = ui.inputNumber("##v", &x, .{});
                self.holdNumber(key, x);
                if (changed) self.setField(d, s, f, .{ .kind = .number, .number = x });
            }
        },
        .text => {
            // The one being typed in keeps its own, the rest show the game's
            var scratch: [256:0]u8 = undefined;
            const buf: *[256:0]u8 = if (held) &self.held_text else blk: {
                const n = @min(v.text.len, scratch.len);
                @memcpy(scratch[0..n], v.text[0..n]);
                scratch[n] = 0;
                break :blk &scratch;
            };
            _ = ui.inputText("##v", buf);
            if (ui.isItemActive()) {
                if (!held) self.held_text = buf.*;
                self.held_key = key;
            } else if (held) self.held_key = 0;
            // Set once it's left, since each change can make a string in the game
            if (ui.isItemDeactivatedAfterEdit()) self.setField(d, s, f, .{ .kind = .text, .text = std.mem.sliceTo(buf, 0) });
        },
        .floats => {
            const n = std.math.clamp(v.count, 1, 4);
            var x: [4]f32 = undefined;
            for (&x, 0..) |*o, i| o.* = @floatCast(if (held) self.held_floats[i] else v.floats[i]);
            const changed = switch (n) {
                1 => ui.drag("##v", &x[0], 0.01),
                2 => ui.raw("ImGui_DragFloat2Ex")(ui.str("##v"), @ptrCast(&x), 0.01, 0, 0, ui.str("%.3f"), 0),
                3 => ui.raw("ImGui_DragFloat3Ex")(ui.str("##v"), @ptrCast(&x), 0.01, 0, 0, ui.str("%.3f"), 0),
                else => ui.raw("ImGui_DragFloat4Ex")(ui.str("##v"), @ptrCast(&x), 0.01, 0, 0, ui.str("%.3f"), 0),
            };
            var wide: [4]f64 = undefined;
            for (&wide, x) |*o, y| o.* = y;
            self.holdFloats(key, wide);
            if (changed) self.setField(d, s, f, .{ .kind = .floats, .floats = wide, .count = n });
        },
    }
}

fn holdNumber(self: *WorldPanel, key: u64, x: f64) void {
    if (ui.isItemActive()) {
        self.held_key = key;
        self.held_number = x;
    } else if (self.held_key == key) self.held_key = 0;
}

fn setField(self: *WorldPanel, d: *const Details, s: *const area.Section, f: *const Field, value: area.Value) void {
    self.act(.{ .kind = .set_field, .id = d.id, .section = s.key, .check = s.check, .field = f.key, .name = f.name, .bytes = f.bytes, .bit = f.bit, .value = value });
}

fn drawFunctions(self: *WorldPanel, d: *const Details) void {
    const table = ui.table("functions", 3, .{ .borders = true, .resizable = true, .sizing = .stretch_prop }) orelse return;
    defer table.end();
    ui.tableColumnWith("Function", .{ .stretch = true, .width = 3 });
    ui.tableColumnWith("Params", .{ .stretch = true, .width = 1 });
    ui.tableColumnWith("Class", .{ .stretch = true, .width = 2 });
    for (d.functions) |f| {
        ui.tableNextRow();
        _ = ui.tableNextColumn();
        if (ui.selectable(ui.format("{s}{s}###{x}", .{ f.name, if (f.is_static) " (static)" else "", f.key }), f.key == self.picked_function)) self.picked_function = f.key;
        _ = ui.tableNextColumn();
        if (f.params == 0) ui.textDisabled("none", .{}) else ui.textDisabled("{d} bytes", .{f.params});
        _ = ui.tableNextColumn();
        ui.textDisabled("{s}", .{f.class});
    }
}

fn inspectorCommands(self: *WorldPanel, d: *const Details) void {
    var menu = ui.commands("inspector", .{});
    defer menu.end();
    const callable = for (d.functions) |f| {
        if (f.key == self.picked_function) break f.params == 0;
    } else false;
    if (menu.item(.{ .label = "Call", .enabled = callable, .default = callable, .tooltip = "Calls the picked function on it. Only ones that take nothing" })) {
        self.act(.{ .kind = .call, .id = d.id, .function = self.picked_function });
    }
    const section = for (d.sections) |s| {
        if (s.key == self.menu_section and s.class.len > 0) break s.key;
    } else 0;
    if (menu.item(.{ .label = "Show class", .tooltip = "Its class, or the section's under the mouse, in Classes" })) self.act(.{ .kind = .show_class, .id = d.id, .section = section });
    if (menu.item(.{ .label = "Orbit the camera round it", .tooltip = "The free camera takes over and orbits where it is" })) self.act(.{ .kind = .focus, .id = d.id });
    if (menu.item(.{ .label = "Copy path", .enabled = d.path.len > 0, .tooltip = "Its full path" })) ui.setClipboard(ui.format("{s}", .{d.path}));
    menu.separator();
    if (menu.item(.{ .label = "Refresh", .tooltip = "Asks again now" })) self.act(.{ .kind = .refresh });
}

fn indentOf(depth: u32) []const u8 {
    const spaces = "                                ";
    return spaces[0..@min(depth * 2, spaces.len)];
}
