//! What each plugin may do, and what it and Wraith did that permissions cover: files, the network, the
//! screen and the clipboard, with what was refused standing out.

const PermissionsPanel = @This();

const std = @import("std");
const ui = @import("wraith_ui");

const Activity = @import("../../../Activity.zig");
const PluginLoader = @import("../../../PluginLoader.zig");
const files_area = @import("../../../host/files_area.zig");
const Shell = @import("../../shell/Shell.zig");
const Clip = ui.Clip;

allocator: std.mem.Allocator,
shell: ?*Shell,
/// Kept between frames, so listing them doesn't allocate once it's grown.
plugins: std.ArrayList(PluginLoader.Info) = .empty,
/// Its own copy of what's happened, so rows hold still while more comes in. Render thread only.
seen: Activity.Ring = .{},
next_seq: u64 = 0,
/// `seen`'s first since the last clear.
first_seq: u64 = 0,
/// `seen` seqs.
shown: [Activity.Ring.entries]u64 = undefined,
areas: std.EnumArray(Activity.Area, bool) = .initFill(true),
refused_only: bool = false,
who: [64:0]u8 = @splat(0),
follow: bool = true,
/// Plugins above, what they did below.
split: ui.Split = .{ .direction = .down, .ratio = 0.3 },

const red: ui.Color = .{ 1, 0.4, 0.4, 1 };

pub fn deinit(self: *PermissionsPanel) void {
    self.plugins.deinit(self.allocator);
}

pub fn draw(self: *PermissionsPanel) void {
    if (self.split.first("plugins")) |part| {
        defer part.end();
        self.drawPlugins();
    }
    if (self.split.second("activity")) |part| {
        defer part.end();
        self.drawActivity();
    }
}

fn drawPlugins(self: *PermissionsPanel) void {
    const shell = self.shell orelse return;
    {
        const loader = shell.acquireLoader() orelse return ui.textDisabled("No plugins yet", .{});
        defer shell.releaseLoader();
        loader.listInto(self.allocator, &self.plugins);
    }
    const table = ui.table("plugins", 4, .{ .borders = true, .row_background = true, .resizable = true, .sizing = .stretch_prop, .scroll_y = true }) orelse return;
    defer table.end();
    ui.tableColumnWith("Plugin", .{ .width = 2 });
    ui.tableColumnWith("State", .{ .width = 1 });
    ui.tableColumnWith("May use", .{ .width = 5 });
    ui.tableColumnWith("Picked", .{ .width = 1 });
    ui.tableHeaders();
    for (self.plugins.items) |*p| {
        const scope = ui.id(p.name.get());
        defer scope.end();
        ui.tableNextRow();
        _ = ui.tableNextColumn();
        ui.text("{s}", .{p.name.get()});
        _ = ui.tableNextColumn();
        ui.textDisabled("{t}", .{p.state});
        _ = ui.tableNextColumn();
        const may = p.about.permissions.get();
        if (may.len == 0) ui.textDisabled("its own folders, and nothing else", .{}) else ui.textWrapped("{s}", .{may});
        _ = ui.tableNextColumn();
        const owner = p.owner orelse continue;
        const n = files_area.pickedCount(owner);
        if (n == 0) {
            ui.textDisabled("-", .{});
            continue;
        }
        ui.text("{d}", .{n});
        if (ui.raw("ImGui_BeginItemTooltip")()) {
            defer ui.raw("ImGui_EndTooltip")();
            ui.textDisabled("Picked by the player, so it may use them:", .{});
            files_area.eachPicked(owner, {}, struct {
                fn line(_: void, g: files_area.Picked) void {
                    const how = if (g.folder) "folder" else if (g.write) "to save" else "to open";
                    ui.text("{s}  ({s})", .{ g.path, how });
                }
            }.line);
        }
    }
}

fn drawActivity(self: *PermissionsPanel) void {
    const added = self.pull();
    inline for (.{ .{ .files, "Files" }, .{ .net, "Network" }, .{ .capture, "Screen" }, .{ .clipboard, "Clipboard" } }) |pair| {
        _ = ui.checkbox(pair[1], self.areas.getPtr(pair[0]));
        ui.sameLine();
    }
    _ = ui.checkbox("Refused only", &self.refused_only);
    ui.sameLine();
    _ = ui.checkbox("Follow", &self.follow);
    ui.sameLine();
    if (ui.button("Clear")) self.first_seq = self.seen.next_seq;
    ui.sameLine();
    const copy = ui.button("Copy");
    ui.setNextItemWidth(ui.fill);
    _ = ui.inputTextHint("##who", "Who, like a plugin's name or wraith", &self.who);

    const count = self.select();
    if (copy) self.copyShown(count);
    const table = ui.table("activity", 7, .{ .borders = true, .row_background = true, .resizable = true, .sizing = .fixed_fit, .scroll_y = true }) orelse return;
    defer table.end();
    inline for (.{ "Time", "Who", "What", "On", "Size", "Took", "Result" }) |label| ui.tableColumn(label);
    ui.tableHeaders();
    var rows = ui.clip(count);
    while (rows.next()) |row| {
        const e = self.seen.get(self.shown[row]) orelse continue;
        drawRow(&e);
    }
    if (self.follow and added and ui.getScrollY() >= ui.getScrollMaxY()) ui.setScrollHereY(1);
}

fn drawRow(e: *const Activity.Entry) void {
    ui.tableNextRow();
    _ = ui.tableNextColumn();
    ui.textDisabled("{d:.3}", .{seconds(e.time_ns)});
    _ = ui.tableNextColumn();
    ui.text("{s}", .{Activity.whoOf(e)});
    _ = ui.tableNextColumn();
    ui.text("{t} {s}", .{ e.meta.area, e.meta.what });
    _ = ui.tableNextColumn();
    const on = Activity.onOf(e);
    ui.text("{s}", .{on});
    if (on.len > 0 and ui.isItemHovered()) ui.tooltip("{s}", .{on});
    _ = ui.tableNextColumn();
    if (e.meta.size) |n| ui.text("{Bi:.1}", .{n}) else ui.textDisabled("-", .{});
    _ = ui.tableNextColumn();
    if (e.meta.ns > 0) ui.text("{d:.1} ms", .{@as(f64, @floatFromInt(e.meta.ns)) / std.time.ns_per_ms}) else ui.textDisabled("-", .{});
    _ = ui.tableNextColumn();
    switch (e.meta.result) {
        .ok => ui.textDisabled("ok", .{}),
        .failed => ui.textColored(red, "{t}", .{e.meta.err orelse error.Failed}),
        .refused => ui.textColored(red, "refused, not in its permissions", .{}),
    }
}

/// Copies what's new, without allocating.
fn pull(self: *PermissionsPanel) bool {
    const before = self.seen.next_seq;
    Activity.ring.visit(self.next_seq, self, struct {
        fn copy(p: *PermissionsPanel, e: *const Activity.Entry) bool {
            p.seen.copy(e);
            p.next_seq = e.seq + 1;
            return true;
        }
    }.copy);
    return self.seen.next_seq != before;
}

fn select(self: *PermissionsPanel) usize {
    const Select = struct {
        panel: *PermissionsPanel,
        who: []const u8,
        n: usize = 0,

        fn each(s: *@This(), e: *const Activity.Entry) bool {
            if (!s.panel.areas.get(e.meta.area)) return true;
            if (s.panel.refused_only and e.meta.result != .refused) return true;
            if (s.who.len > 0 and std.ascii.findIgnoreCase(Activity.whoOf(e), s.who) == null) return true;
            s.panel.shown[s.n] = e.seq;
            s.n += 1;
            return true;
        }
    };
    var select_: Select = .{ .panel = self, .who = std.mem.sliceTo(&self.who, 0) };
    self.seen.visit(self.first_seq, &select_, Select.each);
    return select_.n;
}

fn copyShown(self: *PermissionsPanel, count: usize) void {
    var clip: Clip = .{};
    for (self.shown[0..count]) |seq| {
        const e = self.seen.get(seq) orelse continue;
        const result = switch (e.meta.result) {
            .ok => "ok",
            .failed => @errorName(e.meta.err orelse error.Failed),
            .refused => "refused",
        };
        clip.line("{d:.3}\t{s}\t{t} {s}\t{s}\t{d}\t{s}", .{ seconds(e.time_ns), Activity.whoOf(&e), e.meta.area, e.meta.what, Activity.onOf(&e), e.meta.size orelse 0, result });
    }
    clip.copy();
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}
