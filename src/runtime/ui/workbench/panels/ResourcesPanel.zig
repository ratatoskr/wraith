//! What the game asks for by name, as engine and game plugins report it: each request's kind, the
//! id it asked with, what that resolved to, and whether it loaded.

const ResourcesPanel = @This();

const std = @import("std");

const devtools = @import("tuft_devtools");
const ui = @import("wraith_ui");

const Resources = @import("../../../Resources.zig");
const Workbench = @import("../Workbench.zig");
const TextureViewer = @import("../documents/TextureViewer.zig");
const Clip = @import("wraith_ui").Clip;
const Entry = Resources.Entry;
const Kind = Resources.Kind;

/// Opens textures in viewers. Null in tests
wb: ?*Workbench = null,
/// Render thread only, oldest at `head`.
entries: [Resources.capacity]Entry = undefined,
head: usize = 0,
len: usize = 0,
next_seq: u64 = 0,
shown: [Resources.capacity]u16 = undefined,
kinds: std.EnumArray(Kind, bool) = .initFill(true),
filter: [128:0]u8 = @splat(0),
follow: bool = true,
picked: ui.Selection = .{},

pub fn deinit(self: *ResourcesPanel) void {
    self.picked.deinit();
}

pub fn draw(self: *ResourcesPanel) void {
    const added = self.pull();
    inline for (@typeInfo(Kind).@"enum".field_names) |name| {
        _ = ui.checkbox(kindTitle(@field(Kind, name)), self.kinds.getPtr(@field(Kind, name)));
        ui.sameLine();
    }
    var recording = Resources.global.recording.load(.monotonic);
    if (ui.checkbox("Record", &recording)) Resources.global.recording.store(recording, .monotonic);
    ui.sameLine();
    _ = ui.checkbox("Follow", &self.follow);
    ui.setNextItemWidth(ui.fill);
    _ = ui.inputTextHint("##filter", "Filter names, scopes and types", &self.filter);

    if (self.len == 0) {
        ui.textDisabled("Nothing yet. Engine and game plugins report what the game asks for here, as it asks.", .{});
        return;
    }
    const count = self.select();
    const table = ui.table("requests", 9, .{
        .borders = true,
        .row_background = true,
        .resizable = true,
        .sizing = .fixed_fit,
        .scroll_y = true,
    }) orelse return;
    inline for (.{ "Time", "Kind", "Asked for", "Resolved to", "Type", "Outcome", "Times", "Thread", "From" }) |label| ui.tableColumn(label);
    ui.tableHeaders();
    var picking = self.picked.begin(count, Shown{ .panel = self }, .{});
    var rows = ui.clip(count);
    rows.include(picking.keep());
    while (rows.next()) |row| drawRow(&picking, row, self.at(self.shown[row]));
    picking.end();
    if (self.follow and added and ui.getScrollY() >= ui.getScrollMaxY()) ui.setScrollHereY(1);
    table.end();

    var menu = ui.commands("requests", .{ .activated = self.picked.activated });
    defer menu.end();
    const any = self.picked.count() > 0;
    const texture = self.textureEntry(count);
    if (menu.item(.{ .label = "Preview", .default = true, .enabled = texture != null, .tooltip = "Copies the texture it asked for from the GPU into a viewer" })) {
        const e = texture.?;
        self.wb.?.openAskedTexture(.{ .plugin = e.source, .id = e.ids[0] }, std.fs.path.basenamePosix(e.ids[0].text.message()), e.type.message());
    }
    menu.separator();
    if (menu.item(.{ .label = "Copy", .chord = devtools.keys.copy, .enabled = any, .tooltip = "The picked lines as shown" })) {
        var clip: Clip = .{};
        for (self.shown[0..count]) |i| {
            const e = self.at(i);
            if (!self.picked.contains(e.seq)) continue;
            var buf: [1024]u8 = undefined;
            clip.line("{d:.3}\t{s}\t{s}\t{s}\t{s}\t{d}\t{d}\t{s}", .{ seconds(e.time_ns), kindTitle(e.kind), idText(&buf, e.idList()), e.type.message(), outcomeTitle(e.outcome), e.count, e.thread, e.source.message() });
        }
        clip.copy();
    }
    if (menu.item(.{ .label = "Copy name", .chord = devtools.keys.copy_address, .enabled = any, .tooltip = "What each picked line asked for" })) {
        var clip: Clip = .{};
        for (self.shown[0..count]) |i| {
            const e = self.at(i);
            if (self.picked.contains(e.seq) and e.id_count > 0) clip.line("{s}", .{e.ids[0].text.message()});
        }
        clip.copy();
    }
    menu.separator();
    if (menu.item(.{ .label = "Clear", .tooltip = "Forget what's shown so far. New requests still come in" })) {
        self.head = 0;
        self.len = 0;
        self.picked.clear();
    }
}

/// The line in focus, else the first picked, if it's an asset that may be a texture.
fn textureEntry(self: *const ResourcesPanel, count: usize) ?*const Entry {
    if (self.wb == null) return null;
    const e = for (self.shown[0..count]) |i| {
        const e = self.at(i);
        if (self.picked.current == e.seq and self.picked.contains(e.seq)) break e;
    } else for (self.shown[0..count]) |i| {
        const e = self.at(i);
        if (self.picked.contains(e.seq)) break e;
    } else return null;
    if (e.kind != .asset or e.id_count == 0 or !TextureViewer.mayShow(e.type.message())) return null;
    return e;
}

fn drawRow(picking: anytype, row: usize, e: *const Entry) void {
    const scope = ui.id(@as(i32, @truncate(@as(i64, @bitCast(e.seq)))));
    defer scope.end();
    ui.tableNextRow();
    _ = ui.tableNextColumn();
    _ = picking.row(row, ui.format("{d:.3}", .{seconds(e.time_ns)}));
    _ = ui.tableNextColumn();
    ui.text("{s}", .{@tagName(e.kind)});
    _ = ui.tableNextColumn();
    if (e.id_count > 0) drawId(&e.ids[0]) else ui.textDisabled("-", .{});
    _ = ui.tableNextColumn();
    for (e.idList()[@min(e.id_count, 1)..], 0..) |*id, i| {
        if (i > 0) {
            ui.sameLine();
            ui.textDisabled(",", .{});
            ui.sameLine();
        }
        drawId(id);
    }
    _ = ui.tableNextColumn();
    if (e.type.message().len > 0) ui.text("{s}", .{e.type.message()}) else ui.textDisabled("-", .{});
    _ = ui.tableNextColumn();
    switch (e.outcome) {
        .missing => ui.textColored(.{ 1, 0.45, 0.4, 1 }, "missing", .{}),
        .asked => ui.textDisabled("asked", .{}),
        .loaded => ui.text("loaded", .{}),
    }
    _ = ui.tableNextColumn();
    if (e.count > 1) ui.text("{d}", .{e.count}) else ui.textDisabled("1", .{});
    _ = ui.tableNextColumn();
    ui.text("{d}", .{e.thread});
    _ = ui.tableNextColumn();
    ui.text("{s}", .{e.source.message()});
}

/// Its text, then what kind of id it is when that's not plain, then where it's from.
fn drawId(id: *const Resources.Id) void {
    ui.text("{s}", .{id.text.message()});
    switch (id.form) {
        .path, .name => {},
        else => {
            ui.sameLine();
            ui.textDisabled("({s})", .{@tagName(id.form)});
        },
    }
    if (id.scope.message().len > 0) {
        ui.sameLine();
        ui.textDisabled("in {s}", .{id.scope.message()});
    }
}

/// Every id as one line, for copying.
fn idText(buf: []u8, ids: []const Resources.Id) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for (ids, 0..) |*id, i| {
        if (i > 0) w.writeAll(" -> ") catch break;
        w.writeAll(id.text.message()) catch break;
        if (id.scope.message().len > 0) w.print(" in {s}", .{id.scope.message()}) catch break;
    }
    return w.buffered();
}

const Shown = struct {
    panel: *const ResourcesPanel,

    pub fn id(self: Shown, row: usize) u64 {
        return self.panel.at(self.panel.shown[row]).seq;
    }
};

/// Takes what's new, and the newest again since a repeat grows it.
fn pull(self: *ResourcesPanel) bool {
    var added = false;
    var batch: [32]Entry = undefined;
    var from = if (self.len > 0) self.next_seq -| 1 else self.next_seq;
    while (true) {
        const got = Resources.global.readSince(from, &batch);
        if (got.len == 0) return added;
        for (got) |e| {
            if (self.len > 0 and self.atMut(self.len - 1).seq == e.seq) {
                self.atMut(self.len - 1).* = e;
            } else if (e.seq >= self.next_seq) {
                self.push(e);
                added = true;
            }
        }
        self.next_seq = got[got.len - 1].seq + 1;
        from = self.next_seq;
        if (got.len < batch.len) return added;
    }
}

fn push(self: *ResourcesPanel, e: Entry) void {
    if (self.len < self.entries.len) {
        self.entries[(self.head + self.len) % self.entries.len] = e;
        self.len += 1;
    } else {
        self.entries[self.head] = e;
        self.head = (self.head + 1) % self.entries.len;
    }
}

fn at(self: *const ResourcesPanel, i: usize) *const Entry {
    return &self.entries[(self.head + i) % self.entries.len];
}

fn atMut(self: *ResourcesPanel, i: usize) *Entry {
    return &self.entries[(self.head + i) % self.entries.len];
}

fn select(self: *ResourcesPanel) usize {
    const text = std.mem.sliceTo(&self.filter, 0);
    var n: usize = 0;
    for (0..self.len) |i| {
        const e = self.at(i);
        if (!self.kinds.get(e.kind)) continue;
        if (text.len != 0 and !matches(e, text)) continue;
        self.shown[n] = @intCast(i);
        n += 1;
    }
    return n;
}

fn matches(e: *const Entry, text: []const u8) bool {
    if (std.ascii.findIgnoreCase(e.type.message(), text) != null) return true;
    for (e.idList()) |*id| {
        if (std.ascii.findIgnoreCase(id.text.message(), text) != null) return true;
        if (std.ascii.findIgnoreCase(id.scope.message(), text) != null) return true;
    }
    return false;
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

fn kindTitle(k: Kind) [:0]const u8 {
    return switch (k) {
        .file => "Files",
        .bundle => "Bundles",
        .asset => "Assets",
        .package => "Packages",
        .scene => "Scenes",
        .other => "Other",
    };
}

fn outcomeTitle(o: Resources.Outcome) []const u8 {
    return @tagName(o);
}
