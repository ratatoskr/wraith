//! The scene, for diagnostics: the epoch and the views holding it back, what each component's table
//! keeps for them, every entity with its components, and the scene's undo. Workbench thread.

const ScenePanel = @This();

const std = @import("std");
const ui = @import("wraith_ui");

const host = @import("../../../host/root.zig");
const Scene = @import("../../../scene/Scene.zig");
const Undo = @import("../../../scene/Undo.zig");

const Entity = Scene.Entity;

allocator: std.mem.Allocator,
/// Each frame's lists, kept so it doesn't allocate each time.
arena: std.heap.ArenaAllocator,
filter: [64]u8 = @splat(0),

pub fn init(allocator: std.mem.Allocator) ScenePanel {
    return .{ .allocator = allocator, .arena = .init(allocator) };
}

pub fn deinit(self: *ScenePanel) void {
    self.arena.deinit();
}

pub fn draw(self: *ScenePanel) void {
    _ = self.arena.reset(.retain_capacity);
    const s = host.scene.scene orelse {
        ui.textDisabled("There's no scene.", .{});
        return;
    };
    self.drawEpoch(s);
    s.withTables(Drawing{ .panel = self, .scene = s }, Drawing.tables);
    self.drawUndo(s);
}

/// The epoch, and the views open, the oldest of which holds back reuse.
fn drawEpoch(self: *ScenePanel, s: *Scene) void {
    const a = self.arena.allocator();
    var views: std.ArrayList(Scene.OpenViews) = .empty;
    s.openViews(a, &views) catch {};
    std.mem.sort(Scene.OpenViews, views.items, {}, byEpoch);
    ui.text("Epoch {d}", .{s.epoch.load(.acquire)});
    ui.sameLine();
    if (views.items.len == 0) {
        ui.textDisabled("No views open, so everything replaced is reused next frame.", .{});
        return;
    }
    var text: std.ArrayList(u8) = .empty;
    for (views.items, 0..) |v, i| {
        text.print(a, "{s}{d} in {d}", .{ if (i > 0) ", " else "", v.count, v.epoch }) catch break;
    }
    ui.textDisabled("Views open: {s}. Nothing replaced since epoch {d} is reused till they close.", .{ text.items, views.items[0].epoch });
}

fn byEpoch(_: void, x: Scene.OpenViews, y: Scene.OpenViews) bool {
    return x.epoch < y.epoch;
}

/// What's drawn while the tables are held.
const Drawing = struct {
    panel: *ScenePanel,
    scene: *Scene,

    fn tables(d: Drawing, all: []const Scene.AnyTable) void {
        d.panel.drawTables(all);
        d.panel.drawEntities(d.scene, all);
    }
};

/// Each component's table: what's in it, and what's kept for views.
fn drawTables(_: *ScenePanel, all: []const Scene.AnyTable) void {
    if (!ui.collapsingHeader("Components", true)) return;
    const table = ui.table("tables", 6, .{ .borders = true, .row_background = true, .resizable = true, .sizing = .fixed_fit }) orelse return;
    defer table.end();
    inline for (.{ "Component", "Entities", "Changes", "Kept for views", "Replaced in epochs", "Free to reuse" }) |label| ui.tableColumn(label);
    ui.tableHeaders();
    for (all) |t| {
        const st = t.stats(t.ctx);
        ui.tableNextRow();
        _ = ui.tableNextColumn();
        ui.text("{s}", .{t.name});
        _ = ui.tableNextColumn();
        ui.text("{d}", .{st.entities});
        _ = ui.tableNextColumn();
        ui.text("{d}", .{st.changes});
        _ = ui.tableNextColumn();
        ui.text("{d}", .{st.retired});
        _ = ui.tableNextColumn();
        if (st.oldest_retired) |o| {
            if (o == st.newest_retired.?) ui.text("{d}", .{o}) else ui.text("{d} to {d}", .{ o, st.newest_retired.? });
        } else ui.textDisabled("None", .{});
        _ = ui.tableNextColumn();
        ui.text("{d}", .{st.free});
    }
}

/// Every entity, by plugin and id, with each component's generation and value.
fn drawEntities(self: *ScenePanel, s: *Scene, all: []const Scene.AnyTable) void {
    if (!ui.collapsingHeader("Entities", true)) return;
    const a = self.arena.allocator();
    var each: std.ArrayList(Entity) = .empty;
    // Pinned, so what's described stays put while it's drawn
    const v = s.view();
    defer v.end();
    for (all) |t| t.entities(t.ctx, a, &each) catch {};
    std.mem.sort(Entity, each.items, {}, lessThan);
    ui.setNextItemWidth(ui.scaled(240));
    _ = ui.inputTextHint("##filter", "Filter by plugin, id or value", &self.filter);
    const filter = std.mem.sliceTo(&self.filter, 0);
    var distinct: usize = 0;
    var last: ?Entity = null;
    for (each.items) |e| {
        if (last != null and std.meta.eql(last.?, e)) continue;
        last = e;
        distinct += 1;
    }
    ui.textDisabled("{d} entities", .{distinct});
    const table = ui.table("entities", 4, .{ .borders = true, .row_background = true, .resizable = true, .sizing = .fixed_fit }) orelse return;
    defer table.end();
    inline for (.{ "Entity", "Component", "Generation", "Value" }) |label| ui.tableColumn(label);
    ui.tableHeaders();
    last = null;
    for (each.items) |e| {
        if (last != null and std.meta.eql(last.?, e)) continue;
        last = e;
        var name_buf: [64]u8 = undefined;
        const plugin = host.scene.pluginName(e.owner, &name_buf);
        const label = std.fmt.allocPrint(a, "{s} {t} #{x}", .{ plugin, e.kind, e.id }) catch continue;
        if (filter.len > 0 and !matches(a, all, e, label, filter)) continue;
        var first = true;
        for (all) |t| {
            var buf: [160]u8 = undefined;
            const got = t.describe(t.ctx, e, &buf) orelse continue;
            ui.tableNextRow();
            _ = ui.tableNextColumn();
            if (first) ui.text("{s}", .{label});
            first = false;
            _ = ui.tableNextColumn();
            ui.text("{s}", .{t.name});
            _ = ui.tableNextColumn();
            ui.text("{d}", .{got.generation});
            _ = ui.tableNextColumn();
            ui.text("{s}", .{got.text});
        }
    }
}

/// Whether `e`'s label or any of its values has `filter` in it.
fn matches(_: std.mem.Allocator, all: []const Scene.AnyTable, e: Entity, label: []const u8, filter: []const u8) bool {
    if (std.ascii.findIgnoreCase(label, filter) != null) return true;
    for (all) |t| {
        var buf: [160]u8 = undefined;
        const got = t.describe(t.ctx, e, &buf) orelse continue;
        if (std.ascii.findIgnoreCase(got.text, filter) != null or std.ascii.findIgnoreCase(t.name, filter) != null) return true;
    }
    return false;
}

fn lessThan(_: void, x: Entity, y: Entity) bool {
    return if (x.owner != y.owner) x.owner < y.owner else x.id < y.id;
}

/// A change in the undo stack, copied out.
const Row = struct { list: Undo.List, step: usize, entity: []const u8, component: []const u8, before: []const u8, after: []const u8 };

const Gather = struct {
    a: std.mem.Allocator,
    rows: *std.ArrayList(Row),

    fn change(g: Gather, c: Undo.Described) void {
        var name_buf: [64]u8 = undefined;
        const plugin = host.scene.pluginName(c.entity.owner, &name_buf);
        g.rows.append(g.a, .{
            .list = c.list,
            .step = c.step,
            .entity = std.fmt.allocPrint(g.a, "{s} {t} #{x}", .{ plugin, c.entity.kind, c.entity.id }) catch "?",
            .component = c.component,
            .before = g.a.dupe(u8, c.before orelse "(none)") catch "?",
            .after = g.a.dupe(u8, c.after orelse if (c.list == .pending) "(at the snapshot)" else "(none)") catch "?",
        }) catch {};
    }
};

/// The scene's undo: what's changed since the last snapshot, then what undo and redo would do, the
/// next first.
fn drawUndo(self: *ScenePanel, s: *Scene) void {
    if (!ui.collapsingHeader("Undo", true)) return;
    const a = self.arena.allocator();
    var rows: std.ArrayList(Row) = .empty;
    s.undo.inspect(Gather{ .a = a, .rows = &rows }, Gather.change);
    if (rows.items.len == 0) {
        ui.textDisabled("Nothing to undo or redo.", .{});
        return;
    }
    const table = ui.table("undo", 6, .{ .borders = true, .row_background = true, .resizable = true, .sizing = .fixed_fit }) orelse return;
    defer table.end();
    inline for (.{ "Stack", "Step", "Entity", "Component", "Before", "After" }) |label| ui.tableColumn(label);
    ui.tableHeaders();
    for (rows.items) |r| {
        ui.tableNextRow();
        _ = ui.tableNextColumn();
        ui.text("{s}", .{switch (r.list) {
            .pending => "Since the snapshot",
            .undo => "Undo",
            .redo => "Redo",
        }});
        _ = ui.tableNextColumn();
        ui.text("{d}", .{r.step + 1});
        _ = ui.tableNextColumn();
        ui.text("{s}", .{r.entity});
        _ = ui.tableNextColumn();
        ui.text("{s}", .{r.component});
        _ = ui.tableNextColumn();
        ui.text("{s}", .{r.before});
        _ = ui.tableNextColumn();
        ui.text("{s}", .{r.after});
    }
}
