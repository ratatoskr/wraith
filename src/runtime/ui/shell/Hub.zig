//! The overlay's bar of tiles for Wraith's windows, plugins and the workbench. Holds the mouse and
//! keyboard while up, unless the game leaves its mouse free. Tile order is kept. Render thread.

const Hub = @This();

const std = @import("std");

const ui = @import("wraith_ui");

const slots = @import("../../host/root.zig").slots;
const icons = @import("../fonts.zig").icons;
const Dim = @import("Dim.zig");
const UiHold = @import("UiHold.zig");
const Shell = @import("Shell.zig");

open: bool = false,
/// The bar's slide. Nothing's drawn.
dim: Dim = .{},
hold: UiHold = .{},
/// Last frame's, to slide it by.
bar_height: f32 = 0,
/// Last frame, so Escape only closes it when no window has the keys.
bar_focused: bool = false,
/// Tiles move along the bar, within their group.
reorder: ui.Reorder = .{ .kind = "wraith.hub", .siblings_only = true, .horizontal = true },
/// Kept in the shell's `hub_order` setting.
order: ui.Reorder.Arrangement = .{},
order_loaded: bool = false,

const windows_group = 1;
const plugins_group = 2;

/// A tile, by `tileId`, and where it came from.
const Tile = struct {
    id: u64,
    index: usize = 0,
};

/// They're all at the top of their own list.
const Flat = struct {
    pub fn id(_: Flat, t: *const Tile) u64 {
        return t.id;
    }
    pub fn depth(_: Flat, _: *const Tile) u32 {
        return 0;
    }
};

pub fn tileId(kind: []const u8, name: []const u8) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(kind);
    h.update(&.{0});
    h.update(name);
    return h.final() | 1;
}

const Button = struct {
    /// In `Shell.Windows`.
    field: [:0]const u8,
    label: []const u8,
    icon: []const u8,
};

const buttons = [_]Button{
    .{ .field = "mods", .label = "Mods", .icon = icons.puzzle },
    .{ .field = "tweaks", .label = "Tweaks", .icon = icons.sliders_horizontal },
    .{ .field = "scene", .label = "Photo Mode", .icon = icons.camera },
    .{ .field = "settings", .label = "Settings", .icon = icons.settings },
    .{ .field = "about", .label = "About", .icon = icons.info },
};

/// Unscaled. Between the dock and the edge of the screen.
const margin = 12;
/// Unscaled, a tile's square and the icon in it.
const tile_size = 56;
const icon_size = 30;
/// Under each tile, for the dot that says it's open. Unscaled.
const dot_room = 8;
/// How far a tile rises when hovered. Unscaled.
const lift = 4;

pub fn toggle(self: *Hub) void {
    self.open = !self.open;
}

pub fn draw(self: *Hub, shell: *Shell) void {
    self.hold.set(shell.overlay, self.open);
    const fade = self.dim.update(self.open, .none, "##wraith.hub");
    const tweaks = &shell.windows.tweaks;
    if (!tweaks.window.open) tweaks.drawOnScreen(shell, self.open);
    if (fade == 0) return;
    // Unless a window, menu, popup, text box or a key being picked has it
    const io = ui.getIO();
    const in_popup = ui.isAnyPopupOpen();
    const window_has_it = ui.isAnyWindowFocused() and !self.bar_focused;
    if (self.open and ui.isKeyPressed(.escape, false) and !window_has_it and !io.WantTextInput and !in_popup and !ui.listeningForKeys()) self.open = false;
    const faded = ui.styleVars(.{ .alpha = fade });
    defer faded.end();
    // Still drawn while it slides away
    self.drawBar(shell, fade);
}

pub fn deinit(self: *Hub, shell: *Shell) void {
    self.hold.release(shell.overlay);
    self.reorder.deinit();
    self.order.deinit();
}

fn loadOrder(self: *Hub, shell: *Shell) void {
    if (self.order_loaded) return;
    self.order_loaded = true;
    var ids: std.ArrayList(u64) = .empty;
    defer ids.deinit(shell.allocator);
    var it = std.mem.tokenizeScalar(u8, shell.registry.get(shell.own.hub_order).text, ',');
    while (it.next()) |hex| {
        const id = std.fmt.parseInt(u64, hex, 16) catch continue;
        ids.append(shell.allocator, id) catch break;
    }
    self.order.load(ids.items, &.{});
}

fn saveOrder(self: *Hub, shell: *Shell) void {
    if (!self.order.takeChanged()) return;
    var w: std.Io.Writer.Allocating = .init(shell.allocator);
    defer w.deinit();
    for (self.order.orderIds(), 0..) |id, i| {
        if (i > 0) w.writer.writeByte(',') catch return;
        w.writer.print("{x}", .{id}) catch return;
    }
    shell.registry.set(shell.own.hub_order, .{ .text = w.written() }) catch {};
}

fn drawBar(self: *Hub, shell: *Shell, fade: f32) void {
    const viewport = ui.mainViewport();
    const top = shell.own.barAtTop();
    const eased = 1 - std.math.pow(f32, 1 - fade, 3);
    const gap = ui.scaled(margin);
    const tucked = (1 - eased) * (self.bar_height + gap);
    const x = viewport.work_pos[0] + viewport.work_size[0] / 2;
    const y = if (top) viewport.work_pos[1] + gap - tucked else viewport.work_pos[1] + viewport.work_size[1] - gap + tucked;
    ui.setNextWindowOnMainViewport();
    ui.setNextWindowPos(.{ x, y }, .always, .{ 0.5, if (top) 0 else 1 });
    ui.setNextWindowBgAlpha(0.85);
    const style = ui.styleVars(.{
        .window_rounding = ui.scaled(18),
        .window_padding = .{ ui.scaled(10), ui.scaled(8) },
        .item_spacing = .{ ui.scaled(6), 0 },
    });
    const win = ui.window("##wraith.bar", .{ .flags = .{
        .no_title_bar = true,
        .no_resize = true,
        .no_move = true,
        .no_scrollbar = true,
        .no_collapse = true,
        .always_auto_resize = true,
        .no_saved_settings = true,
        .no_docking = true,
        .no_inputs = !self.open,
    } }) orelse {
        style.end();
        return;
    };
    defer win.end();
    style.end();
    self.bar_height = ui.getWindowSize()[1];
    self.bar_focused = ui.isWindowFocused();

    self.loadOrder(shell);
    self.reorder.begin();
    const on = tweaksOn(shell);
    var windows: [buttons.len]Tile = undefined;
    inline for (buttons, 0..) |b, i| windows[i] = .{ .id = tileId("window", b.field), .index = i };
    self.order.arrange(Tile, &windows, Flat{});
    for (windows, 0..) |w_tile, i| {
        if (i > 0) ui.sameLine();
        inline for (buttons, 0..) |b, k| if (w_tile.index == k) {
            const w = &@field(shell.windows, b.field).window;
            const count = if (comptime std.mem.eql(u8, b.field, "tweaks")) on else 0;
            if (tile(b.field, b.icon, w.open, count)) w.toggle();
            self.reorder.item(.{ .id = w_tile.id, .parent = windows_group, .label = b.label });
            ui.tooltip("{s}", .{b.label});
        };
    }
    const plugins = self.slotButtons(shell.frame.allocator());
    divider();
    if (tile("workbench", icons.square_terminal, shell.workbench.isOpen(), 0)) shell.toggleWorkbench();
    var key_buf: [64]u8 = undefined;
    if (shell.workbenchKey()) |k| {
        ui.tooltip("Workbench  {s}", .{ui.chordName(&key_buf, k)});
    } else ui.tooltip("Workbench", .{});
    _ = self.reorder.drawMenu(null);
    if (self.reorder.take()) |move| {
        if (!self.order.apply(Tile, &windows, Flat{}, move)) _ = self.order.apply(Tile, plugins, Flat{}, move);
        self.saveOrder(shell);
    }
}

fn tweaksOn(shell: *Shell) usize {
    const tweaks = shell.tweaks orelse return 0;
    return tweaks.countOn();
}

/// A dock tile that rises when hovered, with a dot while open and an optional count badge.
fn tile(id: [:0]const u8, icon: []const u8, lit: bool, count: usize) bool {
    const size = ui.scaled(tile_size);
    const at = ui.getCursorScreenPos();
    const clicked = ui.invisibleButton(id, .{ size, size + ui.scaled(dot_room) });
    const hovered = ui.isItemHovered();
    const held = ui.isItemActive();
    const up = if (hovered and !held) ui.scaled(lift) else 0;
    const min: ui.Vec2 = .{ at[0], at[1] - up };
    const max: ui.Vec2 = .{ at[0] + size, at[1] + size - up };
    const list = ui.getWindowDrawList();
    list.pushClipRectFullScreen();
    defer list.popClipRect();
    const fill: ui.Col = if (held) .button_active else if (hovered or lit) .button_hovered else .button;
    list.addRectFilledRounded(min, max, ui.getColorU32(fill), ui.scaled(14));
    {
        const big = ui.fontSized(icon_size);
        defer big.end();
        const box = ui.calcTextSize(icon);
        list.addText(.{ min[0] + (size - box[0]) / 2, min[1] + (size - box[1]) / 2 }, ui.getColorU32(.text), icon);
    }
    if (lit) list.addCircleFilled(.{ at[0] + size / 2, at[1] + size + ui.scaled(dot_room) / 2 }, ui.scaled(2.5), ui.getColorU32(.text));
    if (count > 0) badge(count, max[0], min[1]);
    return clicked;
}

/// A tile showing the first letter of `name`, for one without an icon.
fn letterTile(id: [:0]const u8, name: []const u8, lit: bool) bool {
    var buf: [4]u8 = undefined;
    const first = if (name.len > 0) std.ascii.toUpper(name[0]) else '?';
    buf[0] = first;
    return tile(id, buf[0..1], lit, 0);
}

/// On the corner at `right`, `top`.
fn badge(count: usize, right: f32, top: f32) void {
    var buf: [8]u8 = undefined;
    const text = if (count > 99) "99+" else std.fmt.bufPrint(&buf, "{d}", .{count}) catch return;
    const size = ui.calcTextSize(text);
    const r = @max(size[0], size[1]) / 2 + ui.scaled(3);
    const centre: ui.Vec2 = .{ right - r * 0.4, top + r * 0.4 };
    const list = ui.getWindowDrawList();
    list.addCircleFilled(centre, r, ui.rgba(214, 72, 84, 255));
    list.addText(.{ centre[0] - size[0] / 2, centre[1] - size[1] / 2 }, ui.rgba(255, 255, 255, 255), text);
}

/// A thin line between groups of tiles, like the dock's.
fn divider() void {
    ui.sameLine();
    const at = ui.getCursorScreenPos();
    const h = ui.scaled(tile_size);
    const colour = ui.getColorU32(.separator);
    ui.getWindowDrawList().addLine(.{ at[0] + ui.scaled(3), at[1] + h * 0.15 }, .{ at[0] + ui.scaled(3), at[1] + h * 0.85 }, colour, 1);
    ui.dummy(.{ ui.scaled(6), h });
    ui.sameLine();
}

/// The `hub` slot's tiles, plugins' own and their windows', after Wraith's. In draw order, in `a`.
fn slotButtons(self: *Hub, a: std.mem.Allocator) []Tile {
    var held = slots.take(.hub);
    defer held.end();
    const items = held.items();
    var tiles: std.ArrayList(Tile) = .empty;
    var key_buf: [192]u8 = undefined;
    for (items, 0..) |e, i| tiles.append(a, .{ .id = tileId("slot", e.key(&key_buf)), .index = i }) catch break;
    self.order.arrange(Tile, tiles.items, Flat{});
    for (tiles.items, 0..) |t, k| {
        const e = items[t.index];
        if (k == 0) divider() else ui.sameLine();
        const scope = ui.id(e.label);
        defer scope.end();
        const lit = slots.hubOpen(e);
        const clicked = if (e.icon.len > 0) tile("##slot", ui.iconOf(e.icon), lit, 0) else letterTile("##slot", e.title, lit);
        if (clicked) slots.hubClick(e);
        self.reorder.item(.{ .id = t.id, .parent = plugins_group, .label = e.title });
        ui.tooltip("{s}", .{e.title});
    }
    return tiles.items;
}
