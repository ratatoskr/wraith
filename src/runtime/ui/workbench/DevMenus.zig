//! The workbench's ImGui, Labs and Danger menus, and the demo windows they open. Its thread.

const DevMenus = @This();

const std = @import("std");

const sys = @import("tuft_sys");
const ui = @import("wraith_ui");
const SceneTimeline = @import("../shell/SceneTimeline.zig");

show_demo: bool = false,
show_metrics: bool = false,
show_id_stack: bool = false,
show_debug_log: bool = false,
guizmo: ui.GuizmoDemo = .{},
plot: ui.PlotDemo = .{},

pub fn drawMenus(self: *DevMenus) void {
    if (ui.menu("ImGui")) |menu| {
        defer menu.end();
        _ = ui.menuItem("Demo", .{ .checked = &self.show_demo });
        _ = ui.menuItem("Metrics", .{ .checked = &self.show_metrics });
        _ = ui.menuItem("ID stack tool", .{ .checked = &self.show_id_stack });
        _ = ui.menuItem("Debug log", .{ .checked = &self.show_debug_log });
        ui.separator();
        self.guizmo.menuItems();
        self.plot.menuItems();
    }

    // Unfinished features, off by default
    if (ui.menu("Labs")) |menu| {
        defer menu.end();
        var timeline = SceneTimeline.enabled.load(.monotonic);
        if (ui.menuItem("Studio timeline", .{ .checked = &timeline })) SceneTimeline.enabled.store(timeline, .monotonic);
    }

    if (ui.menu("Danger")) |menu| {
        defer menu.end();
        // Ends it on the spot, running no one's shutdown code, like the crash window's
        if (ui.menuItem("Abort", .{})) _ = sys.win.TerminateProcess(sys.win.GetCurrentProcess(), 3);
        if (ui.menuItem("Trigger Panic", .{})) @panic("Triggered panic from the workbench");
        if (ui.menuItem("Trigger Breakpoint", .{})) @breakpoint();
    }
}

pub fn drawWindows(self: *DevMenus) void {
    if (self.show_demo) ui.showDemoWindow(&self.show_demo);
    if (self.show_metrics) ui.showMetricsWindow(&self.show_metrics);
    if (self.show_id_stack) ui.showIdStackToolWindow(&self.show_id_stack);
    if (self.show_debug_log) ui.showDebugLogWindow(&self.show_debug_log);
    self.guizmo.draw();
    self.plot.draw();
}

pub fn deinit(self: *DevMenus) void {
    self.guizmo.deinit();
}
