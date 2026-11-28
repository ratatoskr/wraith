//! What's running in the background, Wraith's and plugins', then what finished last.

const JobsPanel = @This();

const std = @import("std");
const core = @import("wraith_core");
const ui = @import("wraith_ui");

const Jobs = @import("../../../Jobs.zig");

shown: [Jobs.recent_capacity + 192]Jobs.Info = undefined,

pub fn draw(self: *JobsPanel) void {
    const n = Jobs.global.list(&self.shown);
    const rows = self.shown[0..n];
    var running: usize = 0;
    for (rows) |r| running += @intFromBool(r.ended_ns == 0);
    ui.textDisabled("{d} running, the last {d} finished after", .{ running, n - running });

    const table = ui.table("jobs", 5, .{
        .borders = true,
        .row_background = true,
        .resizable = true,
        .sizing = .fixed_fit,
        .scroll_y = true,
    }) orelse return;
    defer table.end();
    inline for (.{ "Name", "Owner", "Kind", "State", "Time" }) |label| ui.tableColumn(label);
    ui.tableHeaders();
    const now = core.timing.now();
    var clipper = ui.clip(rows.len);
    while (clipper.next()) |i| {
        const r = &rows[i];
        ui.tableNextRow();
        _ = ui.tableNextColumn();
        ui.text("{s}", .{r.name});
        _ = ui.tableNextColumn();
        ui.text("{s}", .{r.group});
        _ = ui.tableNextColumn();
        ui.text("{s}", .{if (r.kind == .thread) "thread" else "job"});
        _ = ui.tableNextColumn();
        if (r.ended_ns == 0) ui.text("running", .{}) else ui.textDisabled("done", .{});
        _ = ui.tableNextColumn();
        const end = if (r.ended_ns == 0) now else r.ended_ns;
        ui.text("{d:.1} ms", .{@as(f64, @floatFromInt(end -| r.started_ns)) / std.time.ns_per_ms});
    }
}
