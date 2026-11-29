//! Recent log messages, filtered by level and text.

const Log = @This();

const std = @import("std");

const core = @import("wraith_core");
const devtools = @import("tuft_devtools");
const ui = @import("wraith_ui");

const LogHistory = @import("../../../LogHistory.zig");
const Clip = @import("wraith_ui").Clip;
const Entry = LogHistory.Entry;

/// Its own copy, so clearing doesn't touch the log. Render thread only.
ring: LogHistory.Ring = .{},
/// The next line to read from the log.
next_seq: u64 = 0,
/// `ring`'s first since the last clear.
first_seq: u64 = 0,
/// `ring` seqs.
shown: [LogHistory.Ring.entries]u64 = undefined,
levels: std.EnumArray(core.log.Level, bool) = .initFill(true),
filter: [64:0]u8 = @splat(0),
follow: bool = true,
picked: ui.Selection = .{},

pub fn deinit(self: *Log) void {
    self.picked.deinit();
}

pub fn draw(self: *Log) void {
    const added = self.pull();

    inline for (.{ .{ .err, "Errors" }, .{ .warn, "Warnings" }, .{ .info, "Info" }, .{ .debug, "Debug" }, .{ .trace, "Trace" } }) |pair| {
        _ = ui.checkbox(pair[1], self.levels.getPtr(pair[0]));
        ui.sameLine();
    }
    _ = ui.checkbox("Follow", &self.follow);
    ui.setNextItemWidth(ui.fill);
    _ = ui.inputTextHint("##filter", "Filter", &self.filter);

    const count = self.select();
    const child = ui.child("lines", .{ 0, 0 }, .{ .border = true, .horizontal_scrollbar = true }) orelse return;
    defer child.end();
    var picking = self.picked.begin(count, Shown{ .log = self }, .{});
    var rows = ui.clip(count);
    rows.include(picking.keep());
    while (rows.next()) |row| {
        if (self.ring.get(self.shown[row])) |e| self.line(&picking, row, &e);
    }
    picking.end();
    if (self.follow and added and ui.getScrollY() >= ui.getScrollMaxY()) ui.setScrollHereY(1);

    var menu = ui.commands("lines", .{});
    defer menu.end();
    if (menu.item(.{ .label = "Copy", .chord = devtools.keys.copy, .enabled = self.picked.count() > 0, .tooltip = "The picked lines as shown" })) {
        var clip: Clip = .{};
        for (self.shown[0..count]) |seq| {
            const e = self.ring.get(seq) orelse continue;
            if (self.picked.contains(seq)) clip.line(line_fmt, lineArgs(&e));
        }
        clip.copy();
    }
    menu.separator();
    if (menu.item(.{ .label = "Clear", .tooltip = "Forget what's shown so far. New lines still come in" })) {
        self.first_seq = self.ring.next_seq;
        self.picked.clear();
    }
}

const Shown = struct {
    log: *const Log,

    pub fn id(self: Shown, row: usize) u64 {
        return self.log.shown[row];
    }
};

/// Copies what's new, without allocating.
fn pull(self: *Log) bool {
    const before = self.ring.next_seq;
    LogHistory.global.visit(self.next_seq, self, struct {
        fn copy(log: *Log, e: *const Entry) bool {
            log.ring.copy(e);
            log.next_seq = e.seq + 1;
            return true;
        }
    }.copy);
    return self.ring.next_seq != before;
}

/// Whether a line it has says `text`, for tests.
pub fn has(self: *Log, text: []const u8) bool {
    var seq = self.first_seq;
    while (seq < self.ring.next_seq) : (seq += 1) {
        const e = self.ring.get(seq) orelse continue;
        if (std.mem.eql(u8, e.text, text)) return true;
    }
    return false;
}

fn select(self: *Log) usize {
    const Select = struct {
        log: *Log,
        text: []const u8,
        n: usize = 0,

        fn each(s: *@This(), e: *const Entry) bool {
            if (!s.log.levels.get(e.meta.level)) return true;
            if (s.text.len != 0 and std.ascii.findIgnoreCase(e.text, s.text) == null) return true;
            s.log.shown[s.n] = e.seq;
            s.n += 1;
            return true;
        }
    };
    var select_: Select = .{ .log = self, .text = std.mem.sliceTo(&self.filter, 0) };
    self.ring.visit(self.first_seq, &select_, Select.each);
    return select_.n;
}

const line_fmt = "{d:>9.3}  {s:<5}  {t:<8}  {s}";

fn lineArgs(e: *const Entry) struct { f64, []const u8, @TypeOf(e.meta.subsystem), []const u8 } {
    return .{ @as(f64, @floatFromInt(e.time_ns)) / std.time.ns_per_s, @tagName(e.meta.level), e.meta.subsystem, e.text };
}

fn line(_: *Log, picking: anytype, row: usize, e: *const Entry) void {
    // Packed ABGR, like ImGui's
    const colour: ?u32 = switch (e.meta.level) {
        .err => 0xFF6666FF,
        .warn => 0xFF4DCCFF,
        .info => null,
        .debug, .trace => ui.getColorU32(.text_disabled),
    };
    const coloured = ui.withColor(.text, colour);
    defer coloured.end();
    _ = picking.row(row, ui.format(line_fmt ++ "##{d}", lineArgs(e) ++ .{e.seq}));
}
