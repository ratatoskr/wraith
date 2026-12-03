//! What plugins can find in the game, like an engine's bundles: each library's files in folders, what's
//! in the picked one, and an item's first bytes. Libraries are asked from jobs, never on this thread.
//! **Only opened** keeps what the game's asked for, as Requests has it.

const ResourceExplorer = @This();

const std = @import("std");
const core = @import("wraith_core");
const ui = @import("wraith_ui");
const Clip = ui.Clip;
const imgui = @import("../../imgui.zig").c;

const Jobs = @import("../../../Jobs.zig");
const Workbench = @import("../Workbench.zig");
const Resources = @import("../../../Resources.zig");
const area = @import("../../../host/resources_area.zig");

const gpa = core.heap.main;
const Item = area.Item;

/// Libraries are looked at again this often, and more often while one's working
const shelves_every_ns = std.time.ns_per_s;
const shelves_busy_ns = std.time.ns_per_s / 4;
/// What the game's asked for is gone over again this often, while it's wanted
const asked_every_ns = 2 * std.time.ns_per_s;
/// Bytes shown
const preview_len = 512;
/// How deep containers inside open
const max_nesting = 4;
/// What says it's working
const working_color: ui.Color = .{ 1, 0.75, 0.3, 1 };

/// Opens textures in viewers. Null in tests
wb: ?*Workbench = null,
shelves_arena: std.heap.ArenaAllocator = .init(gpa),
shelves: []const area.Shelf = &.{},
shelves_at: u64 = 0,
/// The library shown, and its files' generation when they were asked for.
library: u64 = 0,
generation: u32 = 0,

files: Job = .{},
inside: Job = .{},
bytes: Job = .{},
tree: Tree = .{},
/// Which folders are open, by node, and the nodes shown, in order, while there's no filter.
open: std.DynamicBitSetUnmanaged = .{},
rows: std.ArrayList(u32) = .empty,
rows_stale: bool = true,
split: ui.Split = .{ .ratio = 0.35 },
/// A container's items over the picked one's bytes
picked_split: ui.Split = .{ .direction = .down, .ratio = 0.65 },
filter: [128:0]u8 = @splat(0),
find: [128:0]u8 = @splat(0),
only_opened: bool = false,
asked: Asked = .{},

/// Into the files, and what's inside it by path, since rows move as containers open.
picked: ?u32 = null,
picked_inside: std.ArrayList(u8) = .empty,
/// Containers inside that are open, each with what's in it.
nests: std.ArrayList(*Nest) = .empty,
/// Double-clicked this frame, for their menus.
file_activated: bool = false,
inside_activated: bool = false,
/// What's inside, as shown, opened containers' items under them. Remade each frame.
shown: std.ArrayList(Row) = .empty,

const Nest = struct { path: []u8, job: Job = .{} };

const Row = struct {
    item: ?*const Item,
    depth: u8,
    /// For a row with no item: what its container's doing
    note: enum { none, looking, nothing, failed } = .none,
};

pub fn deinit(self: *ResourceExplorer) void {
    self.files.deinit();
    self.inside.deinit();
    self.bytes.deinit();
    self.tree.deinit();
    self.open.deinit(gpa);
    self.rows.deinit(gpa);
    self.shown.deinit(gpa);
    self.closeNests();
    self.nests.deinit(gpa);
    self.picked_inside.deinit(gpa);
    self.asked.deinit();
    self.shelves_arena.deinit();
}

pub fn draw(self: *ResourceExplorer) void {
    self.lookAtShelves();
    if (self.shelves.len == 0) {
        ui.textWrapped("Nothing to look through yet. Engine and game plugins list what they can find in the game here, like Unity's bundles and what's in them.", .{});
        return;
    }
    if (self.shelves.len > 1) if (ui.tabBar("libraries")) |bar| {
        defer bar.end();
        for (self.shelves) |s| {
            const tab = ui.tabItem(ui.format("{s}###{d}", .{ s.title, s.id }), .{}) orelse continue;
            tab.end();
            if (s.id != self.library) self.show(s);
        }
    };
    const shelf = self.current() orelse return;
    self.pollFiles();
    if (self.split.first("files")) |part| {
        defer part.end();
        self.drawFiles(shelf);
    }
    if (self.split.second("picked")) |part| {
        defer part.end();
        self.drawPicked();
    }
}

// Libraries

fn lookAtShelves(self: *ResourceExplorer) void {
    const now = core.timing.now();
    const every: u64 = if (self.working()) shelves_busy_ns else shelves_every_ns;
    if (self.shelves_at != 0 and now -| self.shelves_at < every) return;
    self.shelves_at = now;
    _ = self.shelves_arena.reset(.retain_capacity);
    self.shelves = area.shelves(self.shelves_arena.allocator()) catch &.{};
    const shelf = self.current() orelse {
        if (self.shelves.len > 0) self.show(self.shelves[0]);
        return;
    };
    if (shelf.generation != self.generation) {
        self.generation = shelf.generation;
        self.files.want(.{ .what = .files, .library = self.library });
    }
}

/// Listing, or its plugin's still finding more.
fn working(self: *const ResourceExplorer) bool {
    if (self.files.busy()) return true;
    return if (self.current()) |s| s.finding else false;
}

fn current(self: *const ResourceExplorer) ?area.Shelf {
    for (self.shelves) |s| if (s.id == self.library) return s;
    return null;
}

/// Starts over on another library.
fn show(self: *ResourceExplorer, shelf: area.Shelf) void {
    self.library = shelf.id;
    self.generation = shelf.generation;
    self.unpick();
    self.tree.deinit();
    self.tree = .{};
    self.rows_stale = true;
    self.files.forget();
    self.files.want(.{ .what = .files, .library = shelf.id });
}

fn unpick(self: *ResourceExplorer) void {
    self.picked = null;
    self.picked_inside.clearRetainingCapacity();
    self.closeNests();
    self.inside.forget();
    self.bytes.forget();
}

fn closeNests(self: *ResourceExplorer) void {
    for (self.nests.items) |n| freeNest(n);
    self.nests.clearRetainingCapacity();
}

fn freeNest(n: *Nest) void {
    n.job.deinit();
    gpa.free(n.path);
    gpa.destroy(n);
}

fn nestOf(self: *const ResourceExplorer, path: []const u8) ?*Nest {
    for (self.nests.items) |n| if (std.mem.eql(u8, n.path, path)) return n;
    return null;
}

/// Opens a container inside, asking what's in it, or closes it.
fn setNest(self: *ResourceExplorer, path: []const u8, open: bool) void {
    if (self.nestOf(path)) |n| {
        if (open) return;
        for (self.nests.items, 0..) |m, i| if (m == n) {
            _ = self.nests.swapRemove(i);
            break;
        };
        return freeNest(n);
    }
    if (!open) return;
    const n = gpa.create(Nest) catch return;
    n.* = .{ .path = gpa.dupe(u8, path) catch return gpa.destroy(n) };
    self.nests.append(gpa, n) catch return freeNest(n);
    n.job.want(.{ .what = .inside, .library = self.library, .path = path });
}

/// The newest files, kept in their folders with the same ones open.
fn pollFiles(self: *ResourceExplorer) void {
    // What's picked and open goes by path, saved before the old list goes
    if (!self.files.done()) return;
    const picked_path = if (self.picked) |p| self.tree.items[p].path else "";
    var was_open: std.ArrayList([]const u8) = .empty;
    defer {
        for (was_open.items) |f| gpa.free(f);
        was_open.deinit(gpa);
    }
    var it = self.open.iterator(.{});
    while (it.next()) |n| {
        const path = self.tree.folderPath(@intCast(n));
        was_open.append(gpa, gpa.dupe(u8, path) catch continue) catch {};
    }
    const picked_copy: ?[]u8 = if (picked_path.len > 0) gpa.dupe(u8, picked_path) catch null else null;
    defer if (picked_copy) |p| gpa.free(p);
    if (!self.files.poll()) return;
    const items = self.files.items();

    self.tree.deinit();
    self.tree = Tree.build(items) catch .{};
    self.open.resize(gpa, self.tree.nodes.len, false) catch {};
    self.open.unsetAll();
    for (was_open.items) |f| if (self.tree.findFolder(f)) |n| self.open.set(n);
    self.rows_stale = true;
    self.picked = null;
    if (picked_copy) |p| {
        for (self.tree.items, 0..) |item, i| if (std.mem.eql(u8, item.path, p)) {
            self.picked = @intCast(i);
        };
    }
    if (self.picked == null) self.unpick();
}

// The files

fn drawFiles(self: *ResourceExplorer, shelf: area.Shelf) void {
    ui.setNextItemWidth(ui.fill);
    _ = ui.inputTextHint("##filter", "Filter by path, name or type", &self.filter);
    _ = ui.checkbox("Only opened", &self.only_opened);
    ui.tooltip("Only what the game's asked for, as Requests has it", .{});
    if (self.only_opened) self.asked.refresh();
    const listing = self.files.busy();
    const busy = listing or shelf.finding;
    if (busy) busyBar();
    const footer = ui.raw("ImGui_GetFrameHeightWithSpacing")();
    if (ui.child("paths", .{ 0, -footer }, .{})) |paths| {
        defer paths.end();
        if (self.tree.items.len == 0) {
            if (listing) {
                ui.textColored(working_color, "Listing {s}'s files...", .{shelf.title});
            } else if (self.files.failed()) |err| {
                ui.textDisabled("Couldn't list them: {t}", .{err});
            } else if (shelf.finding) {
                ui.textColored(working_color, "{s} is still looking...", .{shelf.title});
            } else if (shelf.help.len == 0) ui.textDisabled("Nothing here.", .{});
            if (!listing and self.files.failed() == null and shelf.help.len > 0) ui.textWrapped("{s}", .{shelf.help});
        } else if (trimmed(&self.filter).len > 0 or self.only_opened) {
            self.drawMatches();
        } else self.drawTree();
    }
    self.fileCommands();
    ui.textDisabled("{d} files from {s}", .{ self.tree.items.len, shelf.plugin });
    ui.sameLine();
    {
        const off = ui.disabled(busy);
        defer off.end();
        if (ui.smallButton("Refresh")) self.files.want(.{ .what = .files, .library = self.library });
    }
    if (busy) {
        ui.sameLine();
        ui.textColored(working_color, "{s}{s}", .{ if (listing) "Refreshing" else "Still finding more", dots() });
    }
}

/// What the bytes were asked of: the item picked inside, else the file.
fn bytesKind(self: *const ResourceExplorer) ?Resources.Kind {
    if (self.pickedInside()) |it| return it.kind;
    const p = self.picked orelse return null;
    return self.tree.items[p].kind;
}

/// A bar that runs back and forth while something's working.
fn busyBar() void {
    const t: f32 = @floatCast(ui.raw("ImGui_GetTime")());
    imgui.ImGui_ProgressBar(-t, .{ .x = -std.math.floatMin(f32), .y = 3 }, "");
}

/// Dots that count up, so it's plain it's still going.
fn dots() []const u8 {
    const t: f64 = ui.raw("ImGui_GetTime")();
    const n: usize = @intFromFloat(@mod(t * 3, 4));
    return "..."[0..n];
}

fn drawMatches(self: *ResourceExplorer) void {
    const text = trimmed(&self.filter);
    var n: usize = 0;
    for (self.tree.items, 0..) |*item, i| {
        if (text.len > 0 and !matches(item, text)) continue;
        if (self.only_opened and !self.asked.has(item)) continue;
        n += 1;
        const picked = self.picked == @as(u32, @intCast(i));
        if (ui.selectable(ui.format("{s}###f{d}", .{ item.path, i }), picked) and !picked) self.pick(@intCast(i));
        self.rowClicks(@intCast(i), picked);
    }
    if (n == 0) ui.textDisabled("{s}", .{if (self.only_opened) "Nothing here that the game's asked for." else "Nothing matches."});
}

fn drawTree(self: *ResourceExplorer) void {
    if (self.rows_stale) self.layOut();
    const tree = &self.tree;
    const indent = ui.raw("ImGui_GetStyle")().*.IndentSpacing;
    var clip = ui.clip(self.rows.items.len);
    while (clip.next()) |i| {
        const n = self.rows.items[i];
        const node = tree.nodes[n];
        ui.raw("ImGui_SetCursorPosX")(ui.raw("ImGui_GetCursorPosX")() + indent * @as(f32, @floatFromInt(node.depth -| 1)));
        const label = ui.format("{s}###n{d}", .{ node.name, n });
        if (node.folder) {
            const row = ui.pickNode(label, .{ .open = self.open.isSet(n), .flat = true });
            if (row.open != self.open.isSet(n)) {
                self.open.setValue(n, row.open);
                self.rows_stale = true;
            }
            ui.sameLine();
            ui.textDisabled("{d}", .{node.files});
        } else {
            const picked = self.picked == node.item;
            const row = ui.pickNode(label, .{ .picked = picked, .leaf = true });
            if (row.clicked and !picked) self.pick(node.item);
            self.rowClicks(node.item, picked);
        }
    }
}

/// Right-click picks it for its menu; double-click previews it.
fn rowClicks(self: *ResourceExplorer, i: u32, picked: bool) void {
    if (ui.isItemClicked(.right) and !picked) self.pick(i);
    if (ui.isItemDoubleClicked()) self.file_activated = true;
}

/// The picked file's menu.
fn fileCommands(self: *ResourceExplorer) void {
    var menu = ui.commands("files", .{ .activated = self.file_activated });
    defer menu.end();
    self.file_activated = false;
    const item: ?*const Item = if (self.picked) |i| &self.tree.items[i] else null;
    self.previewItem(&menu, item);
    if (menu.item(.{ .label = "Copy path", .chord = ui.copy_chord, .enabled = item != null, .tooltip = "Its path in its library" })) {
        var clip: Clip = .{};
        clip.line("{s}", .{item.?.path});
        clip.copy();
    }
}

/// Preview, for an item that's a texture. A double-click or Enter does it too.
fn previewItem(self: *ResourceExplorer, menu: *ui.Commands, item: ?*const Item) void {
    const texture = if (item) |it| self.wb != null and it.previews.texture else false;
    if (menu.item(.{ .label = "Preview", .default = true, .enabled = texture, .tooltip = "Copies it from the GPU into a viewer" })) {
        const it = item.?;
        self.wb.?.openTexture(self.library, it.path, it.name, it.type);
    }
}

/// The open folders' nodes, in order.
fn layOut(self: *ResourceExplorer) void {
    self.rows_stale = false;
    self.rows.clearRetainingCapacity();
    if (self.tree.nodes.len > 0) self.addChildren(0);
}

fn addChildren(self: *ResourceExplorer, n: u32) void {
    const node = self.tree.nodes[n];
    for (node.first..node.first + node.count) |child| {
        self.rows.append(gpa, @intCast(child)) catch return;
        if (self.tree.nodes[child].folder and self.open.isSet(child)) self.addChildren(@intCast(child));
    }
}

fn pick(self: *ResourceExplorer, i: u32) void {
    self.unpick();
    self.picked = i;
    const item = &self.tree.items[i];
    if (item.container) self.inside.want(.{ .what = .inside, .library = self.library, .path = item.path });
    self.bytes.want(.{ .what = .bytes, .library = self.library, .path = item.path });
}

// The picked one

fn drawPicked(self: *ResourceExplorer) void {
    const i = self.picked orelse return ui.textDisabled("Pick a file to see what's in it.", .{});
    const item = &self.tree.items[i];
    _ = self.inside.poll();
    _ = self.bytes.poll();
    ui.copyableText("path", "{s}", .{item.path});
    describe(item);
    ui.separator();
    if (!item.container) return self.drawBytes();
    if (self.picked_split.first("inside")) |part| {
        defer part.end();
        self.drawInside();
    }
    if (self.picked_split.second("bytes")) |part| {
        defer part.end();
        self.drawBytes();
    }
}

/// Its name, if it's not its path, then its kind, type and size.
fn describe(item: *const Item) void {
    if (item.name.len > 0) {
        ui.text("{s}", .{item.name});
        ui.sameLine();
    }
    ui.textDisabled("{s}", .{@tagName(item.kind)});
    if (item.type.len > 0) {
        ui.sameLine();
        ui.textDisabled("{s}", .{item.type});
    }
    if (item.size > 0) {
        ui.sameLine();
        ui.textDisabled("{f}", .{Size{ .bytes = item.size }});
    }
}

fn drawInside(self: *ResourceExplorer) void {
    const items = self.inside.items();
    if (items.len == 0) {
        if (self.inside.failed()) |err| return ui.textDisabled("Couldn't look inside: {t}", .{err});
        return ui.textDisabled("{s}", .{if (self.inside.busy()) "Looking inside..." else "Nothing inside."});
    }
    for (self.nests.items) |n| _ = n.job.poll();
    ui.setNextItemWidth(260);
    _ = ui.inputTextHint("##find", "Find by name, path or type", &self.find);
    ui.sameLine();
    ui.textDisabled("{d} inside", .{items.len});
    self.layOutInside(items);
    const table = ui.table("inside", 4, .{
        .borders = true,
        .row_background = true,
        .resizable = true,
        .scroll_y = true,
    }) orelse return;
    ui.tableColumnWith("Name", .{ .stretch = true });
    ui.tableColumnWith("Type", .{ .fixed = true });
    ui.tableColumnWith("Size", .{ .fixed = true });
    ui.tableColumnWith("Path", .{ .stretch = true });
    ui.tableHeaders();
    const indent = ui.raw("ImGui_GetStyle")().*.IndentSpacing;
    var rows = ui.clip(self.shown.items.len);
    while (rows.next()) |r| {
        const row = self.shown.items[r];
        ui.tableNextRow();
        _ = ui.tableNextColumn();
        ui.raw("ImGui_SetCursorPosX")(ui.raw("ImGui_GetCursorPosX")() + indent * @as(f32, @floatFromInt(row.depth)));
        const it = row.item orelse {
            ui.textDisabled("{s}", .{switch (row.note) {
                .looking => "Looking inside...",
                .failed => "Couldn't look inside",
                else => "Nothing inside",
            }});
            continue;
        };
        self.drawInsideRow(it, r);
    }
    table.end();
    self.insideCommands();
}

/// One item inside: an arrow to open it if it's a container, then its type, size and path.
fn drawInsideRow(self: *ResourceExplorer, it: *const Item, r: usize) void {
    const picked = std.mem.eql(u8, self.picked_inside.items, it.path);
    const open = it.container and self.nestOf(it.path) != null;
    var flags: c_int = imgui.ImGuiTreeNodeFlags_SpanAllColumns | imgui.ImGuiTreeNodeFlags_NoTreePushOnOpen;
    flags |= if (it.container) imgui.ImGuiTreeNodeFlags_OpenOnArrow else imgui.ImGuiTreeNodeFlags_Leaf;
    if (picked) flags |= imgui.ImGuiTreeNodeFlags_Selected;
    if (it.container) ui.raw("ImGui_SetNextItemOpen")(open, imgui.ImGuiCond_Always);
    const name = if (it.name.len > 0) it.name else std.fs.path.basenamePosix(it.path);
    _ = ui.raw("ImGui_TreeNodeEx")(ui.format("{s}###i{d}", .{ name, r }), flags);
    const toggled = ui.raw("ImGui_IsItemToggledOpen")();
    if (toggled) self.setNest(it.path, !open);
    if (!toggled and !picked and (ui.isItemClicked(.left) or ui.isItemClicked(.right))) self.pickInside(it);
    if (ui.isItemDoubleClicked()) self.inside_activated = true;
    _ = ui.tableNextColumn();
    if (it.type.len > 0) ui.text("{s}", .{it.type}) else ui.textDisabled("{s}", .{@tagName(it.kind)});
    _ = ui.tableNextColumn();
    if (it.size > 0) ui.text("{f}", .{Size{ .bytes = it.size }}) else ui.textDisabled("-", .{});
    _ = ui.tableNextColumn();
    ui.textDisabled("{s}", .{it.path});
}

/// The rows: the items that match, and under each open container what's in it.
fn layOutInside(self: *ResourceExplorer, items: []const Item) void {
    self.shown.clearRetainingCapacity();
    const text = trimmed(&self.find);
    for (items) |*it| {
        if (text.len > 0 and !matches(it, text)) continue;
        if (self.only_opened and !self.asked.has(it)) continue;
        self.addRow(it, 0);
    }
}

fn addRow(self: *ResourceExplorer, it: *const Item, depth: u8) void {
    self.shown.append(gpa, .{ .item = it, .depth = depth }) catch return;
    if (!it.container) return;
    const n = self.nestOf(it.path) orelse return;
    const under = depth + 1;
    if (under > max_nesting) return;
    const children = n.job.items();
    if (children.len == 0) {
        const note: @FieldType(Row, "note") = if (n.job.busy()) .looking else if (n.job.failed() != null) .failed else .nothing;
        self.shown.append(gpa, .{ .item = null, .depth = under, .note = note }) catch {};
        return;
    }
    for (children) |*child| self.addRow(child, under);
}

/// The item picked inside, from the rows laid out this frame.
fn pickedInside(self: *const ResourceExplorer) ?*const Item {
    if (self.picked_inside.items.len == 0) return null;
    for (self.shown.items) |row| if (row.item) |it| if (std.mem.eql(u8, it.path, self.picked_inside.items)) return it;
    return null;
}

fn pickInside(self: *ResourceExplorer, it: *const Item) void {
    self.picked_inside.clearRetainingCapacity();
    self.picked_inside.appendSlice(gpa, it.path) catch return;
    self.bytes.want(.{ .what = .bytes, .library = self.library, .path = it.path });
}

fn insideCommands(self: *ResourceExplorer) void {
    var menu = ui.commands("inside", .{ .activated = self.inside_activated });
    defer menu.end();
    self.inside_activated = false;
    const picked = self.pickedInside();
    self.previewItem(&menu, picked);
    if (menu.item(.{ .label = "Copy path", .chord = ui.copy_chord, .enabled = picked != null, .tooltip = "The picked one's path in its library" })) {
        var clip: Clip = .{};
        clip.line("{s}", .{picked.?.path});
        clip.copy();
    }
    if (menu.item(.{ .label = "Copy every one shown", .tooltip = "Tab-separated: name, type, size and path" })) {
        var clip: Clip = .{};
        for (self.shown.items) |row| if (row.item) |it| clip.line("{s}\t{s}\t{d}\t{s}", .{ it.name, it.type, it.size, it.path });
        clip.copy();
    }
}

fn drawBytes(self: *ResourceExplorer) void {
    const bytes = self.bytes.bytes();
    if (self.bytes.failed()) |err| {
        // A library that has no bytes for it
        if (err == error.NotFound) {
            if (self.bytesKind() == .asset) return ui.textWrapped("An asset lives inside its bundle, packed with the rest, so it has no bytes of its own here. Pick the bundle for its file's bytes.", .{});
            return ui.textDisabled("No bytes to show.", .{});
        }
        return ui.textDisabled("Can't read it: {t}", .{err});
    }
    if (bytes.len == 0) return ui.textDisabled("{s}", .{if (self.bytes.busy()) "Reading..." else "No bytes."});
    ui.textDisabled("The first {d} bytes", .{bytes.len});
    if (ui.child("bytes", .{ 0, 0 }, .{})) |c| {
        defer c.end();
        drawHex(bytes);
    }
}

/// Rows of 16, with the offset and the printable ones as text.
fn drawHex(bytes: []const u8) void {
    var line: [16 * 3 + 2 + 16]u8 = undefined;
    var at: usize = 0;
    while (at < bytes.len) : (at += 16) {
        const row = bytes[at..@min(at + 16, bytes.len)];
        var w: std.Io.Writer = .fixed(&line);
        for (0..16) |i| if (i < row.len) w.print("{x:0>2} ", .{row[i]}) catch {} else w.writeAll("   ") catch {};
        w.writeAll(" ") catch {};
        for (row) |b| w.writeByte(if (b >= 0x20 and b < 0x7F) b else '.') catch {};
        ui.text("{x:0>4}  {s}", .{ at, w.buffered() });
    }
}

fn matches(item: *const Item, text: []const u8) bool {
    return std.ascii.findIgnoreCase(item.path, text) != null or
        std.ascii.findIgnoreCase(item.name, text) != null or
        std.ascii.findIgnoreCase(item.type, text) != null;
}

fn trimmed(buf: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.sliceTo(buf, 0), " \t");
}

const Size = struct {
    bytes: u64,

    pub fn format(self: Size, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const b: f64 = @floatFromInt(self.bytes);
        if (self.bytes < 1024) return w.print("{d} B", .{self.bytes});
        if (self.bytes < 1024 * 1024) return w.print("{d:.1} KB", .{b / 1024});
        if (self.bytes < 1024 * 1024 * 1024) return w.print("{d:.1} MB", .{b / (1024 * 1024)});
        return w.print("{d:.2} GB", .{b / (1024 * 1024 * 1024)});
    }
};

/// A question for a library, asked from a job, and its newest answer. Only what's still wanted is kept.
const Job = struct {
    const What = enum { files, inside, bytes };

    pub const Request = struct {
        what: What,
        library: u64,
        path: []const u8 = "",
    };

    const Answer = union(enum) { none, items: []Item, bytes: []u8, failed: anyerror };

    /// What's wanted next, its path in `want_path`.
    wanted: ?Request = null,
    want_path: std.ArrayList(u8) = .empty,
    /// Asked and not answered.
    pending: ?*Jobs.Pending = null,
    asking: Request = undefined,
    asking_arena: ?std.heap.ArenaAllocator = null,
    asking_got: Answer = .none,
    /// The newest answer to what's wanted.
    arena: ?std.heap.ArenaAllocator = null,
    answer: Answer = .none,

    /// Asks once what's under way is done, in place of anything else wanted.
    fn want(self: *Job, r: Request) void {
        self.want_path.clearRetainingCapacity();
        self.want_path.appendSlice(gpa, r.path) catch return;
        self.wanted = .{ .what = r.what, .library = r.library };
        self.start();
    }

    /// Drops what it has and wants.
    fn forget(self: *Job) void {
        self.wanted = null;
        self.dropAnswer();
    }

    fn dropAnswer(self: *Job) void {
        if (self.arena) |*a| a.deinit();
        self.arena = null;
        self.answer = .none;
    }

    fn start(self: *Job) void {
        if (self.pending != null) return;
        const w = self.wanted orelse return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const path = arena.allocator().dupe(u8, self.want_path.items) catch {
            arena.deinit();
            return;
        };
        self.asking = .{ .what = w.what, .library = w.library, .path = path };
        self.asking_arena = arena;
        self.asking_got = .none;
        self.wanted = null;
        self.pending = Jobs.global.spawn(.{ .name = "ask a resource library" }, go, .{self}) catch {
            self.asking_arena.?.deinit();
            self.asking_arena = null;
            return;
        };
    }

    fn go(self: *Job) void {
        const a = self.asking_arena.?.allocator();
        const r = self.asking;
        self.asking_got = switch (r.what) {
            .files => if (area.listItems(a, r.library, null)) |got| .{ .items = got } else |err| .{ .failed = err },
            .inside => if (area.listItems(a, r.library, r.path)) |got| .{ .items = got } else |err| .{ .failed = err },
            .bytes => if (area.readItem(a, r.library, r.path, preview_len)) |b| .{ .bytes = b } else |err| .{ .failed = err },
        };
    }

    /// Takes an answer once there is one, and asks for what's wanted next. True if the answer changed.
    fn poll(self: *Job) bool {
        const p = self.pending orelse return false;
        if (!p.isDone()) return false;
        p.wait();
        self.pending = null;
        var changed = false;
        if (self.wanted == null) {
            // Still what's wanted, so it's kept
            self.dropAnswer();
            self.arena = self.asking_arena;
            self.answer = self.asking_got;
            changed = true;
        } else if (self.asking_arena) |*a| a.deinit();
        self.asking_arena = null;
        self.start();
        return changed;
    }

    /// An answer's waiting for `poll`.
    fn done(self: *const Job) bool {
        const p = self.pending orelse return false;
        return p.isDone();
    }

    fn busy(self: *const Job) bool {
        return self.pending != null or self.wanted != null;
    }

    fn items(self: *const Job) []Item {
        return switch (self.answer) {
            .items => |i| i,
            else => &.{},
        };
    }

    fn bytes(self: *const Job) []const u8 {
        return switch (self.answer) {
            .bytes => |b| b,
            else => &.{},
        };
    }

    fn failed(self: *const Job) ?anyerror {
        return switch (self.answer) {
            .failed => |err| err,
            else => null,
        };
    }

    fn deinit(self: *Job) void {
        if (self.pending) |p| p.wait();
        self.pending = null;
        if (self.asking_arena) |*a| a.deinit();
        self.asking_arena = null;
        self.dropAnswer();
        self.want_path.deinit(gpa);
    }
};

/// A library's files in folders, by their paths. Nodes point into `items`, which it doesn't own.
const Tree = struct {
    items: []const Item = &.{},
    /// The root's first, then each folder's children together, folders before files.
    nodes: []Node = &.{},
    /// Into `items`, sorted by path.
    order: []u32 = &.{},

    const Node = struct {
        name: []const u8,
        depth: u16,
        folder: bool,
        /// A folder's children.
        first: u32 = 0,
        count: u32 = 0,
        /// A folder's files are `order[under..][0..files]`, at any depth. A file's item is `item`.
        under: u32 = 0,
        files: u32 = 1,
        item: u32 = 0,
    };

    fn deinit(self: *Tree) void {
        gpa.free(self.nodes);
        gpa.free(self.order);
        self.* = .{};
    }

    fn build(items: []const Item) !Tree {
        const order = try gpa.alloc(u32, items.len);
        errdefer gpa.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, items, lessThan);
        var self: Tree = .{ .items = items, .order = order };
        var nodes: std.ArrayList(Node) = .empty;
        errdefer nodes.deinit(gpa);
        try nodes.append(gpa, .{ .name = "", .depth = 0, .folder = true, .files = @intCast(items.len) });
        try self.addFolder(&nodes, 0, 0, items.len, 0);
        self.nodes = try nodes.toOwnedSlice(gpa);
        return self;
    }

    fn pathOf(self: *const Tree, at: usize) []const u8 {
        return self.items[self.order[at]].path;
    }

    /// The children of `n`, whose paths are `order[lo..hi]` and share their first `prefix` bytes.
    fn addFolder(self: *Tree, nodes: *std.ArrayList(Node), n: u32, lo: usize, hi: usize, prefix: usize) !void {
        const Folder = struct { name: []const u8, lo: u32, hi: u32 };
        var folders: std.ArrayList(Folder) = .empty;
        defer folders.deinit(gpa);
        var files: std.ArrayList(u32) = .empty;
        defer files.deinit(gpa);
        var i = lo;
        while (i < hi) {
            const rest = self.pathOf(i)[prefix..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
                try files.append(gpa, @intCast(i));
                i += 1;
                continue;
            };
            // Sorted, so what's in it comes together
            const folder = rest[0 .. slash + 1];
            var j = i + 1;
            while (j < hi and std.ascii.startsWithIgnoreCase(self.pathOf(j)[prefix..], folder)) j += 1;
            try folders.append(gpa, .{ .name = rest[0..slash], .lo = @intCast(i), .hi = @intCast(j) });
            i = j;
        }
        const depth = nodes.items[n].depth + 1;
        const first: u32 = @intCast(nodes.items.len);
        nodes.items[n].first = first;
        nodes.items[n].count = @intCast(folders.items.len + files.items.len);
        for (folders.items) |f| try nodes.append(gpa, .{ .name = f.name, .depth = depth, .folder = true, .under = f.lo, .files = f.hi - f.lo });
        for (files.items) |at| try nodes.append(gpa, .{ .name = self.pathOf(at)[prefix..], .depth = depth, .folder = false, .under = at, .item = self.order[at] });
        for (folders.items, 0..) |f, k| try self.addFolder(nodes, first + @as(u32, @intCast(k)), f.lo, f.hi, prefix + f.name.len + 1);
    }

    /// A folder's own path, without the last slash.
    fn folderPath(self: *const Tree, n: u32) []const u8 {
        const node = self.nodes[n];
        if (!node.folder or n == 0) return "";
        const path = self.pathOf(node.under);
        const end = @intFromPtr(node.name.ptr) - @intFromPtr(path.ptr) + node.name.len;
        return path[0..end];
    }

    /// The folder node at a path like `aa/StandaloneWindows64`, ignoring case.
    fn findFolder(self: *const Tree, folder: []const u8) ?u32 {
        if (self.nodes.len == 0) return null;
        var n: u32 = 0;
        var parts = std.mem.splitScalar(u8, folder, '/');
        while (parts.next()) |part| {
            const node = self.nodes[n];
            n = for (node.first..node.first + node.count) |c| {
                if (self.nodes[c].folder and std.ascii.eqlIgnoreCase(self.nodes[c].name, part)) break @intCast(c);
            } else return null;
        }
        return if (n == 0) null else n;
    }

    fn lessThan(items: []const Item, a: u32, b: u32) bool {
        return std.ascii.lessThanIgnoreCase(items[a].path, items[b].path);
    }
};

/// What the game's asked for, as Requests has it, by every tail of each path, so a library's
/// relative paths and names match the game's own.
const Asked = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    tails: std.StringHashMapUnmanaged(void) = .empty,
    seq: u64 = std.math.maxInt(u64),
    at: u64 = 0,

    fn deinit(self: *Asked) void {
        self.arena.deinit();
    }

    fn refresh(self: *Asked) void {
        const now = core.timing.now();
        if (self.at != 0 and now -| self.at < asked_every_ns) return;
        self.at = now;
        const entries = gpa.alloc(Resources.Entry, Resources.capacity) catch return;
        defer gpa.free(entries);
        const got = Resources.global.readSince(0, entries);
        const newest = if (got.len > 0) got[got.len - 1].seq +% 1 else 0;
        if (newest == self.seq) return;
        self.seq = newest;
        self.tails = .empty;
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        for (got) |*e| for (e.idList()) |*id| self.add(a, id.text.message());
    }

    fn add(self: *Asked, a: std.mem.Allocator, text: []const u8) void {
        if (text.len == 0) return;
        const norm = a.alloc(u8, text.len) catch return;
        for (norm, text) |*o, ch| o.* = if (ch == '\\') '/' else std.ascii.toLower(ch);
        self.tails.put(a, norm, {}) catch return;
        for (norm, 0..) |ch, i| if (ch == '/' and i + 1 < norm.len) self.tails.put(a, norm[i + 1 ..], {}) catch return;
    }

    fn has(self: *const Asked, item: *const Item) bool {
        return self.hasText(item.path) or (item.name.len > 0 and self.hasText(item.name));
    }

    fn hasText(self: *const Asked, text: []const u8) bool {
        var buf: [512]u8 = undefined;
        if (text.len > buf.len) return false;
        for (buf[0..text.len], text) |*o, ch| o.* = if (ch == '\\') '/' else std.ascii.toLower(ch);
        return self.tails.contains(buf[0..text.len]);
    }
};

test "files make folders, folders first, and folders are found by path" {
    const t = std.testing;
    const items = [_]Item{
        .{ .path = "StreamingAssets/aa/b.bundle", .name = "", .kind = .bundle, .type = "", .size = 0, .container = true },
        .{ .path = "resources.assets", .name = "", .kind = .file, .type = "", .size = 0, .container = true },
        .{ .path = "StreamingAssets/aa/a.bundle", .name = "", .kind = .bundle, .type = "", .size = 0, .container = true },
        .{ .path = "StreamingAssets/x.bundle", .name = "", .kind = .bundle, .type = "", .size = 0, .container = true },
    };
    var tree = try Tree.build(&items);
    defer tree.deinit();
    const root = tree.nodes[0];
    try t.expectEqual(2, root.count);
    try t.expectEqualStrings("StreamingAssets", tree.nodes[root.first].name);
    try t.expectEqualStrings("resources.assets", tree.nodes[root.first + 1].name);
    const sa = tree.nodes[root.first];
    try t.expectEqual(3, sa.files);
    try t.expectEqualStrings("aa", tree.nodes[sa.first].name);
    const aa: u32 = sa.first;
    try t.expectEqualStrings("StreamingAssets/aa", tree.folderPath(aa));
    try t.expectEqual(aa, tree.findFolder("streamingassets/AA").?);
    const a_bundle = tree.nodes[tree.nodes[aa].first];
    try t.expectEqualStrings("a.bundle", a_bundle.name);
    try t.expectEqual(2, a_bundle.item);
}

test "what the game asked for matches by any tail of its path" {
    const t = std.testing;
    var asked: Asked = .{};
    defer asked.deinit();
    asked.add(asked.arena.allocator(), "C:\\Games\\Example\\Example_Data\\StreamingAssets\\aa\\a.bundle");
    asked.add(asked.arena.allocator(), "Hero");
    const bundle: Item = .{ .path = "StreamingAssets/aa/a.bundle", .name = "", .kind = .bundle, .type = "", .size = 0, .container = true };
    const other: Item = .{ .path = "StreamingAssets/aa/b.bundle", .name = "", .kind = .bundle, .type = "", .size = 0, .container = true };
    const hero: Item = .{ .path = "a.bundle/123", .name = "hero", .kind = .asset, .type = "", .size = 0, .container = false };
    try t.expect(asked.has(&bundle));
    try t.expect(!asked.has(&other));
    try t.expect(asked.has(&hero));
}
