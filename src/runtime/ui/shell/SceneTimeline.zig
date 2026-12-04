//! The Studio's timeline: transport, ruler, and a track of clip blocks per character. Render thread.

const SceneTimeline = @This();

const std = @import("std");
const ui = @import("wraith_ui");
const core = @import("wraith_core");

const icons = @import("wraith_ui").icons;
const host = @import("../../host/root.zig");
const Scene = @import("../../scene/Scene.zig");
const Animation = @import("../../posing/Animation.zig");
const Posing = @import("../../posing/Posing.zig");
const FreeCamera = @import("../../camera/Camera.zig");
const scene_file = @import("../../posing/scene_file.zig");
const buttons = @import("buttons.zig");
const ClipLists = @import("ClipLists.zig");

const Entity = Scene.Entity;
const Block = Animation.Block;
const gpa = std.heap.smp_allocator;

/// Frames a second for stepping
const step_rate = 30;
/// Pixels from a block's edge that trim it, and that snap
const edge_px = 5;
const snap_px = 8;

/// Off till Labs turns it on. Set on the workbench's thread.
pub var enabled: std.atomic.Value(bool) = .init(false);

/// Shown under the panes, from the toolbar's button
open: bool = false,
/// The seconds shown, which a dope sheet and graph would share
view: View = .{},
/// Each character's clips, so its engine isn't asked each frame
lists: ClipLists = .{},
/// Paused for a scrub, to play on after
resume_after: bool = false,
scrubbing: bool = false,
/// Where this frame's held ruler or lane wants the clock, applied once all are drawn
scrub_to: ?f64 = null,
/// The block picked, for its details, Delete and the menu
selected: ?Pick = null,
/// A block being moved or trimmed
drag: ?Drag = null,
/// Times blocks snap to this frame: 0, the clock, and every other block's ends
snaps: std.ArrayList(f64) = .empty,
/// Edits keyed at the clock as each action ends
auto_key: bool = false,
/// A character's keys at one time, picked for Delete and the menu
key_pick: ?KeyPick = null,
/// Keys being dragged to another time
key_drag: ?KeyDrag = null,
/// Asked for by a track this frame, opened once they're drawn
want: ?Want = null,
/// The character clicked this frame, for the window to pick
clicked: ?Entity = null,
/// Where the clip browser adds to
browse: ?Browse = null,
/// The free camera, for its keys. Set by the window before each draw
camera: ?*FreeCamera = null,
/// For saying how saving and opening went. Set by the window
toasts: ?*ui.Toasts = null,
search: [96:0]u8 = @splat(0),

const Pick = struct { entity: Entity, index: usize };
const Browse = struct { entity: Entity, at: f64 };
const Want = union(enum) { browse: Browse, block_menu, key_menu, add_track };

const KeyPick = struct { entity: Entity, time: f64 };
const KeyDrag = struct { entity: Entity, from: f64, to: f64 };

/// Height of a key's diamond, as a share of the lane's.
const key_size = 0.32;

const Part = enum { move, left, right };

const Drag = struct {
    entity: Entity,
    index: usize,
    part: Part,
    /// The block as it was picked up, and the clock time under the mouse then
    start: f64,
    duration: f64,
    trim: f64,
    from: f64,
};

/// A character, and what it's called.
pub const Row = struct { entity: Entity, label: []const u8 };

/// The characters there are to give tracks to.
pub const Cast = struct {
    all: []const Row,
    picked: []const Entity,

    fn isPicked(c: Cast, e: Entity) bool {
        for (c.picked) |p| if (std.meta.eql(p, e)) return true;
        return false;
    }

    fn labelOf(c: Cast, e: Entity) ?[]const u8 {
        for (c.all) |r| if (std.meta.eql(r.entity, e)) return r.label;
        return null;
    }
};

/// Seconds across the lanes, from `start`, `span` wide.
pub const View = struct {
    start: f64 = -0.25,
    span: f64 = 10.25,

    pub fn xOf(v: View, t: f64, left: f32, width: f32) f32 {
        return left + @as(f32, @floatCast((t - v.start) / v.span)) * width;
    }

    pub fn timeAt(v: View, x: f32, left: f32, width: f32) f64 {
        return v.start + @as(f64, (x - left) / @max(width, 1)) * v.span;
    }

    /// Keeps `at` where it is on screen.
    pub fn zoom(v: *View, at: f64, factor: f64) void {
        const span = std.math.clamp(v.span * factor, 0.1, 3600);
        v.start = at - (at - v.start) * (span / v.span);
        v.span = span;
        v.keep();
    }

    /// Never far before 0, where there's nothing.
    pub fn keep(v: *View) void {
        v.start = @max(v.start, -v.span * 0.03);
    }

    /// Seconds between labelled ticks, about `px` apart.
    pub fn tick(v: View, width: f32, px: f32) f64 {
        const steps = [_]f64{ 0.05, 0.1, 0.25, 0.5, 1, 2, 5, 10, 15, 30, 60, 120, 300, 600 };
        const want = v.span * px / @max(width, 1);
        for (steps) |s| if (s >= want) return s;
        return steps[steps.len - 1];
    }
};

pub fn deinit(self: *SceneTimeline) void {
    self.lists.deinit();
    self.snaps.deinit(gpa);
}

/// Something to show: an engine lists clips. The clock works either way.
pub fn available() bool {
    const anim = host.animation.animation orelse return false;
    return anim.hasSource();
}

pub fn draw(self: *SceneTimeline, a: std.mem.Allocator, s: *Scene, cast: Cast) void {
    const anim = host.animation.animation orelse {
        ui.textDisabled("The timeline isn't available.", .{});
        return;
    };
    self.scrub_to = null;
    self.want = null;
    self.clicked = null;
    defer self.applyScrub(anim);
    const rows = rowsOf(a, anim, cast);
    self.findSnaps(a, anim, rows);
    self.drawTransport(a, anim, rows);
    self.drawDetails(a, s, anim);
    const name_w = ui.scaled(200);
    const left = ui.getCursorScreenPos()[0] + name_w;
    const width = @max(ui.getContentRegionAvailPixels()[0] - name_w, 1);
    self.drawRuler(anim, left, width);
    const lanes = ui.child("lanes", .{ 0, 0 }, .{}) orelse return;
    defer lanes.end();
    if (self.cameraEntity()) |e| self.drawCameraTrack(a, s, anim, e, cast.isPicked(e), left, width);
    for (rows) |r| self.drawTrack(a, s, anim, r, cast.isPicked(r.entity), left, width);
    if (rows.len == 0) {
        ui.alignTextToFramePadding();
        ui.textDisabled("No tracks yet. Add a character to play its clips.", .{});
    }
    if (ui.button(icons.plus ++ " Track##tl_add")) self.want = .add_track;
    ui.tooltip("Give a character a track, for placing its clips", .{});
    playhead(anim, self.view, left, width);
    self.wheel(left, width);
    self.keys(s, anim);
    self.drawPopups(a, s, anim, cast);
}

/// The characters with tracks, named, in a steady order.
fn rowsOf(a: std.mem.Allocator, anim: *Animation, cast: Cast) []const Row {
    var ids: std.ArrayList(Entity) = .empty;
    anim.tracked(a, &ids);
    if (host.posing.posing) |p| {
        var keyed: std.ArrayList(Entity) = .empty;
        p.keyedCharacters(a, &keyed);
        for (keyed.items) |e| {
            const known = for (ids.items) |i| {
                if (std.meta.eql(i, e)) break true;
            } else false;
            if (!known) ids.append(a, e) catch break;
        }
    }
    var out: std.ArrayList(Row) = .empty;
    for (ids.items) |e| out.append(a, .{ .entity = e, .label = cast.labelOf(e) orelse "" }) catch break;
    const Order = struct {
        fn less(_: void, x: Row, y: Row) bool {
            const o = std.ascii.orderIgnoreCase(x.label, y.label);
            if (o != .eq) return o == .lt;
            return x.entity.id < y.entity.id;
        }
    };
    std.mem.sort(Row, out.items, {}, Order.less);
    return out.items;
}

fn drawTransport(self: *SceneTimeline, a: std.mem.Allocator, anim: *Animation, rows: []const Row) void {
    const playing = anim.playing();
    if (buttons.toolButton(icons.skip_back ++ "##tl_start", false, "Back to 0", .{})) anim.seek(0);
    ui.sameLine();
    if (buttons.toolButton(icons.step_back ++ "##tl_prev", false, "A frame back", .{})) anim.seek(@max(0, anim.time() - 1.0 / @as(f64, step_rate)));
    ui.sameLine();
    if (buttons.toolButton(if (playing) icons.pause ++ "##tl_play" else icons.play ++ "##tl_play", playing, "{s} the Studio's clock", .{if (playing) "Pause" else "Play"})) anim.setPlaying(!playing);
    ui.sameLine();
    if (buttons.toolButton(icons.step_forward ++ "##tl_next", false, "A frame on", .{})) anim.seek(anim.time() + 1.0 / @as(f64, step_rate));
    ui.sameLine();
    if (buttons.toolButton(icons.skip_forward ++ "##tl_end", false, "To the end of the last clip", .{})) anim.seek(self.endOf(a, anim, rows));
    ui.sameLine();
    ui.alignTextToFramePadding();
    ui.text("{d:.2} s", .{anim.time()});
    ui.sameLineWith(0, ui.scaled(16));
    var r = anim.rate();
    ui.setNextItemWidth(150);
    if (ui.sliderWith("##tl_rate", &r, 0.1, 4, .{ .format = "Clip speed %.2fx", .logarithmic = true })) anim.setRate(r);
    ui.tooltip("How fast the Studio's clock plays clips, apart from the game's speed. Ctrl+click to type one", .{});
    ui.sameLine();
    if (buttons.toolButton(icons.circle_dot ++ "##tl_auto_key", self.auto_key, "Auto-key: {s}. Each change to a bone, shape or the camera's placement is keyed at the clock as it's made", .{if (self.auto_key) "on" else "off"})) self.auto_key = !self.auto_key;
    ui.sameLine();
    if (buttons.toolButton(icons.scan ++ "##tl_fit", false, "Fit the clips in view. Ctrl+wheel zooms, Shift+wheel scrolls", .{})) self.fit(a, anim, rows);
    ui.sameLineWith(0, ui.scaled(16));
    if (buttons.toolButton(icons.save ++ "##tl_save", false, "Save the timeline to a file: each character's clips, keys, edits and IK chains, and the camera's keys", .{})) self.save(a, anim);
    ui.sameLine();
    if (buttons.toolButton(icons.folder_open ++ "##tl_open", false, "Open a saved timeline in place of this one. Characters are found by name", .{})) if (self.toasts) |t| {
        if (!scene_file.load(t)) self.toast(.info, "A scene file's already being picked or saved.");
    };
    if (!available()) {
        ui.sameLine();
        ui.textDisabled("No engine here lists clips yet.", .{});
    }
}

/// The camera's keys, for scene files.
pub fn cameraKeys(self: *const SceneTimeline) ?scene_file.Camera {
    const c = self.camera orelse return null;
    const e = c.keyable() orelse return null;
    return .{ .table = &c.shot_keys.?, .entity = e };
}

fn save(self: *SceneTimeline, a: std.mem.Allocator, anim: *Animation) void {
    const p = host.posing.posing orelse return self.toast(.info, "Nothing's posing here yet.");
    const file = scene_file.capture(a, p, anim, self.cameraKeys()) catch return self.toast(.@"error", "Not enough memory to save the scene.");
    const t = self.toasts orelse return;
    if (!scene_file.save(file, t)) self.toast(.info, "A scene file's already being picked or saved.");
}

/// A scene file read in, in place of the timeline.
pub fn putLoaded(self: *SceneTimeline, loaded: *scene_file.Loaded) void {
    const p = host.posing.posing orelse return;
    const anim = host.animation.animation orelse return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const got = scene_file.apply(p, anim, self.cameraKeys(), loaded.file, a) catch return self.toast(.@"error", "Not enough memory to open the scene.");
    self.selected = null;
    self.key_pick = null;
    const t = self.toasts orelse return;
    if (got.missing.len == 0) {
        _ = t.push(.{ .kind = .success, .title = loaded.name, .text = ui.format("{d} characters", .{got.found}), .seconds = 3 });
        return;
    }
    var names: std.ArrayList(u8) = .empty;
    for (got.missing, 0..) |n, i| {
        if (i > 0) names.appendSlice(a, ", ") catch break;
        names.appendSlice(a, n) catch break;
    }
    _ = t.push(.{ .kind = .warning, .title = loaded.name, .text = ui.format("Found {d}. Not here: {s}", .{ got.found, names.items }), .seconds = 5 });
}

fn toast(self: *const SceneTimeline, kind: ui.Toasts.Kind, text: []const u8) void {
    const t = self.toasts orelse return;
    _ = t.push(.{ .kind = kind, .title = "Scene", .text = text, .seconds = 3 });
}

fn endOf(self: *SceneTimeline, a: std.mem.Allocator, anim: *Animation, rows: []const Row) f64 {
    var hi: f64 = 0;
    for (rows) |r| if (anim.trackOf(r.entity, a)) |t| {
        hi = @max(hi, t.end());
    };
    for (rows) |r| for (self.keyTimes(a, r.entity)) |t| {
        hi = @max(hi, t);
    };
    if (self.cameraEntity()) |e| for (self.keyTimes(a, e)) |t| {
        hi = @max(hi, t);
    };
    return hi;
}

/// From 0 to the latest clip's end.
fn fit(self: *SceneTimeline, a: std.mem.Allocator, anim: *Animation, rows: []const Row) void {
    const hi = @max(self.endOf(a, anim, rows), 5);
    self.view = .{ .start = -hi * 0.03, .span = hi * 1.08 };
}

/// The picked block, or null if it's gone.
fn pickedBlock(self: *SceneTimeline, a: std.mem.Allocator, anim: *Animation) ?Block {
    const p = self.selected orelse return null;
    const t = anim.trackOf(p.entity, a) orelse {
        self.selected = null;
        return null;
    };
    if (p.index >= t.blocks.len) {
        self.selected = null;
        return null;
    }
    return t.blocks[p.index];
}

/// The picked block's name and numbers, to change, or how to pick one.
fn drawDetails(self: *SceneTimeline, a: std.mem.Allocator, s: *Scene, anim: *Animation) void {
    const b = self.pickedBlock(a, anim) orelse {
        ui.alignTextToFramePadding();
        ui.textDisabled("Click a clip to see and change it. Drag it to move, its ends to trim. Right-click for more, Delete removes it.", .{});
        return;
    };
    const p = self.selected.?;
    ui.alignTextToFramePadding();
    {
        const strong = ui.bold();
        defer strong.end();
        ui.text("{s}", .{b.shown()});
    }
    if (!std.mem.eql(u8, b.shown(), b.clip)) ui.tooltip("{s}", .{b.clip});
    var changed = b;
    var edited = false;
    var done = false;
    const Field = struct { label: [:0]const u8, value: *f64, tip: []const u8 };
    const fields = [_]Field{
        .{ .label = "Start##tl_start_at", .value = &changed.start, .tip = "Where it starts on the clock, in seconds" },
        .{ .label = "Length##tl_length", .value = &changed.duration, .tip = "How long it plays. Past the clip's end it loops or holds its last frame" },
        .{ .label = "From##tl_trim", .value = &changed.trim, .tip = "How far into the clip it starts" },
    };
    for (fields) |f| {
        ui.sameLineWith(0, ui.scaled(14));
        var v: f32 = @floatCast(f.value.*);
        ui.setNextItemWidth(70);
        if (ui.drag(f.label, &v, 0.01)) {
            f.value.* = v;
            edited = true;
        }
        if (ui.isItemDeactivatedAfterEdit()) done = true;
        ui.tooltip("{s}", .{f.tip});
    }
    ui.sameLineWith(0, ui.scaled(14));
    if (ui.checkbox("Loops##tl_loops", &changed.loops)) {
        edited = true;
        done = true;
    }
    ui.tooltip("Past the clip's end it starts again, rather than holding its last frame", .{});
    ui.sameLineWith(0, ui.scaled(14));
    const now = anim.time();
    if (b.covers(now)) ui.textDisabled("{d:.2} of {d:.2} s in", .{ b.at(now), b.clip_length }) else ui.textDisabled("{d:.2} s clip", .{b.clip_length});
    ui.sameLineWith(0, ui.scaled(14));
    if (ui.smallButton("Remove##tl_remove")) {
        anim.removeBlock(p.entity, p.index);
        self.selected = null;
        s.undo.snapshot(s);
        return;
    }
    if (edited) if (anim.setBlock(p.entity, p.index, changed)) |i| {
        self.selected = .{ .entity = p.entity, .index = i };
    };
    if (done) s.undo.snapshot(s);
}

/// Ticks and seconds; dragging it scrubs.
fn drawRuler(self: *SceneTimeline, anim: *Animation, left: f32, width: f32) void {
    const at = ui.getCursorScreenPos();
    const h = ui.getTextLineHeightWithSpacing();
    ui.dummy(.{ left - at[0], h });
    ui.sameLineWith(0, 0);
    _ = ui.invisibleButton("##tl_ruler", .{ width, h });
    if (ui.isItemActive()) self.scrubTo(left, width);
    const dl = ui.getWindowDrawList();
    dl.addRectFilled(.{ left, at[1] }, .{ left + width, at[1] + h }, ui.getColorU32(.frame_bg));
    beforeZero(dl, self.view, left, width, at[1], h);
    const step = self.view.tick(width, ui.scaled(70));
    var t = @max(@ceil(self.view.start / step) * step, 0);
    const end = self.view.start + self.view.span;
    const minor = ui.getColorU32(.text_disabled);
    while (t <= end) : (t += step) {
        const x = self.view.xOf(t, left, width);
        dl.addLine(.{ x, at[1] + h * 0.55 }, .{ x, at[1] + h }, minor, 1);
        dl.addText(.{ x + ui.scaled(3), at[1] }, minor, ui.format("{d}", .{@round(t * 100) / 100}));
    }
    playhead(anim, self.view, left, width);
}

/// Darkens what's before 0, where nothing goes.
fn beforeZero(dl: ui.DrawList, view: View, left: f32, width: f32, top: f32, h: f32) void {
    const zero = @min(view.xOf(0, left, width), left + width);
    if (zero > left) dl.addRectFilled(.{ left, top }, .{ zero, top + h }, ui.colorU32(.{ 0, 0, 0, 0.35 }));
}

fn scrubTo(self: *SceneTimeline, left: f32, width: f32) void {
    self.scrub_to = @max(0, self.view.timeAt(ui.getMousePos()[0], left, width));
}

/// Paused while scrubbed, and played on after if it was playing.
fn applyScrub(self: *SceneTimeline, anim: *Animation) void {
    if (self.scrub_to) |t| {
        if (!self.scrubbing) {
            self.resume_after = anim.playing();
            anim.setPlaying(false);
        }
        anim.seek(t);
        self.scrubbing = true;
    } else if (self.scrubbing) {
        if (self.resume_after) anim.setPlaying(true);
        self.scrubbing = false;
    }
}

/// The clock's line, down what was drawn in this window.
fn playhead(anim: *Animation, view: View, left: f32, width: f32) void {
    const x = view.xOf(anim.time(), left, width);
    if (x < left or x > left + width) return;
    const top = ui.getWindowPos()[1];
    const dl = ui.getWindowDrawList();
    dl.addLine(.{ x, top }, .{ x, top + ui.getWindowHeight() }, ui.colorU32(.{ 0.8, 0.65, 1, 1 }), 2);
}

/// Ctrl zooms round the mouse; Shift scrolls through time.
fn wheel(self: *SceneTimeline, left: f32, width: f32) void {
    if (!ui.isWindowHovered()) return;
    const w = ui.getMouseWheel();
    if (w == 0) return;
    const m = ui.mods();
    if (m.ctrl) {
        self.view.zoom(self.view.timeAt(ui.getMousePos()[0], left, width), std.math.pow(f64, 0.85, w));
    } else if (m.shift) {
        self.view.start -= w * self.view.span * 0.1;
        self.view.keep();
    }
}

/// Delete takes the picked block off, while the lanes have focus.
fn keys(self: *SceneTimeline, s: *Scene, anim: *Animation) void {
    if (!ui.isWindowFocused() or ui.isAnyItemActive() or ui.getIO().WantTextInput) return;
    if (!ui.isKeyPressed(.delete, false) and !ui.isKeyPressed(.backspace, false)) return;
    if (self.key_pick) |k| {
        self.removeKeysAt(k.entity, k.time);
        self.key_pick = null;
        s.undo.snapshot(s);
        return;
    }
    const p = self.selected orelse return;
    anim.removeBlock(p.entity, p.index);
    self.selected = null;
    s.undo.snapshot(s);
}

/// Every block's ends, the clock and 0, but the block being dragged.
fn findSnaps(self: *SceneTimeline, a: std.mem.Allocator, anim: *Animation, rows: []const Row) void {
    self.snaps.clearRetainingCapacity();
    self.snaps.append(gpa, 0) catch return;
    self.snaps.append(gpa, anim.time()) catch return;
    for (rows) |r| {
        const t = anim.trackOf(r.entity, a) orelse continue;
        for (t.blocks, 0..) |b, i| {
            if (self.drag) |d| if (std.meta.eql(d.entity, r.entity) and d.index == i) continue;
            self.snaps.append(gpa, b.start) catch return;
            self.snaps.append(gpa, b.end()) catch return;
        }
    }
    var keyed: std.ArrayList(Entity) = .empty;
    for (rows) |r| keyed.append(a, r.entity) catch return;
    if (self.cameraEntity()) |e| keyed.append(a, e) catch return;
    for (keyed.items) |e| for (self.keyTimes(a, e)) |t| {
        if (self.key_drag) |d| if (std.meta.eql(d.entity, e) and @abs(d.from - t) < 1e-4) continue;
        self.snaps.append(gpa, t) catch return;
    };
}

// Keys, the camera's or a character's by what `e` is

/// The camera on screen, while it can be keyed.
fn cameraEntity(self: *const SceneTimeline) ?Entity {
    const c = self.camera orelse return null;
    return c.keyable();
}

/// The times `e` has keys at, sorted.
fn keyTimes(self: *const SceneTimeline, a: std.mem.Allocator, e: Entity) []const f64 {
    var out: std.ArrayList(f64) = .empty;
    if (e.kind == .camera) {
        if (self.camera) |c| c.keyTimes(e, a, &out);
    } else if (host.posing.posing) |p| p.keyTimes(e, a, &out);
    return out.items;
}

fn removeKeysAt(self: *const SceneTimeline, e: Entity, time: f64) void {
    if (e.kind == .camera) {
        if (self.camera) |c| c.removeKeysAt(e, time);
    } else if (host.posing.posing) |p| p.removeKeysAt(e, time);
}

fn moveKeys(self: *const SceneTimeline, e: Entity, from: f64, to: f64) void {
    if (e.kind == .camera) {
        if (self.camera) |c| c.moveKeys(e, from, to);
    } else if (host.posing.posing) |p| p.moveKeys(e, from, to);
}

fn setKeyInterp(self: *const SceneTimeline, e: Entity, time: f64, interp: Posing.Interp) void {
    if (e.kind == .camera) {
        if (self.camera) |c| c.setKeyInterp(e, time, interp);
    } else if (host.posing.posing) |p| p.setKeyInterp(e, time, interp);
}

/// How far to move `t` to the nearest snap within reach. Alt turns it off.
fn snapBy(self: *const SceneTimeline, t: f64, width: f32) ?f64 {
    if (ui.mods().alt) return null;
    const reach = self.view.span * snap_px / @max(width, 1);
    var best: ?f64 = null;
    for (self.snaps.items) |s| {
        const d = s - t;
        if (@abs(d) <= reach and (best == null or @abs(d) < @abs(best.?))) best = d;
    }
    return best;
}

/// The track's name and buttons, then its lane.
fn drawTrack(self: *SceneTimeline, a: std.mem.Allocator, s: *Scene, anim: *Animation, r: Row, picked: bool, left: f32, width: f32) void {
    const scope = ui.id(ui.format("{x}-{t}-{x}", .{ r.entity.owner, r.entity.kind, r.entity.id }));
    defer scope.end();
    if (buttons.toolButton(icons.x ++ "##remove_track", false, "Take the track off, its clips and keys", .{})) {
        anim.removeTrack(r.entity);
        if (host.posing.posing) |p| p.clearKeys(r.entity);
        if (self.selected) |p| if (std.meta.eql(p.entity, r.entity)) {
            self.selected = null;
        };
        s.undo.snapshot(s);
        return;
    }
    ui.sameLine();
    if (buttons.toolButton(icons.plus ++ "##add_clip", false, "Add one of its clips at the clock", .{})) self.want = .{ .browse = .{ .entity = r.entity, .at = anim.time() } };
    ui.sameLine();
    // Picks the character, as the tree does; Ctrl adds it
    const room = left - ui.getCursorScreenPos()[0] - ui.scaled(6);
    {
        const gone = ui.disabled(r.label.len == 0);
        defer gone.end();
        if (ui.selectableWith(ui.format("{s}##name", .{if (r.label.len > 0) r.label else "Not here"}), picked, .{ .size = .{ @max(room, 1), ui.getFrameHeight() } })) self.clicked = r.entity;
    }
    // Listed early, so they're ready by the time the browser opens
    _ = self.lists.of(anim, r.entity);
    ui.sameLine();
    ui.setCursorScreenPos(.{ left, ui.getCursorScreenPos()[1] });
    const track = anim.trackOf(r.entity, a) orelse Animation.Track{};
    self.drawLane(s, anim, r.entity, track, self.keyTimes(a, r.entity), picked, left, width);
}

/// The camera on screen's keys: keying it at the clock, and its lane.
fn drawCameraTrack(self: *SceneTimeline, a: std.mem.Allocator, s: *Scene, anim: *Animation, e: Entity, picked: bool, left: f32, width: f32) void {
    const c = self.camera orelse return;
    const scope = ui.id("camera_track");
    defer scope.end();
    {
        const none = ui.disabled(!c.hasKeys(e));
        defer none.end();
        if (buttons.toolButton(icons.x ++ "##clear_keys", false, "Take the camera's keys off", .{})) {
            c.clearKeys(e);
            if (self.key_pick) |k| if (std.meta.eql(k.entity, e)) {
                self.key_pick = null;
            };
            s.undo.snapshot(s);
        }
    }
    ui.sameLine();
    if (buttons.toolButton(icons.diamond_plus ++ "##key_camera", false, "Key the camera where it is, at the clock", .{})) {
        c.keyCamera(anim.time());
        s.undo.snapshot(s);
    }
    ui.sameLine();
    const room = left - ui.getCursorScreenPos()[0] - ui.scaled(6);
    if (ui.selectableWith(icons.camera ++ " Camera##name", picked, .{ .size = .{ @max(room, 1), ui.getFrameHeight() } })) self.clicked = e;
    ui.sameLine();
    ui.setCursorScreenPos(.{ left, ui.getCursorScreenPos()[1] });
    self.drawLane(s, anim, e, .{}, self.keyTimes(a, e), picked, left, width);
}

/// The blocks: click picks, drag moves or trims, right-click's the menu; double-click adds, empty drag scrubs.
fn drawLane(self: *SceneTimeline, s: *Scene, anim: *Animation, e: Entity, track: Animation.Track, times: []const f64, picked: bool, left: f32, width: f32) void {
    const top = ui.getCursorScreenPos()[1];
    const h = ui.getFrameHeight();
    _ = ui.invisibleButtonWith("##lane", .{ width, h }, .{ .right = true });
    const hovered = ui.isItemHovered();
    const active = ui.isItemActive();
    const dl = ui.getWindowDrawList();
    dl.addRectFilled(.{ left, top }, .{ left + width, top + h }, ui.getColorU32(.frame_bg));
    if (picked) dl.addRectFilled(.{ left, top }, .{ left + width, top + h }, ui.getColorU32(.header));
    beforeZero(dl, self.view, left, width, top, h);
    const is_camera = e.kind == .camera;
    if (track.blocks.len == 0 and times.len == 0) dl.addText(.{ @max(left, self.view.xOf(0, left, width)) + ui.scaled(6), top + (h - ui.getTextLineHeight()) / 2 }, ui.getColorU32(.text_disabled), if (is_camera) "Where it's flown. Double-click to key it there" else "Its own animation. Double-click to add a clip");

    // What's under the mouse: a key, else the last block drawn, which is the one that plays
    const mouse = ui.getMousePos()[0];
    const key_hit = if (hovered) self.keyAt(times, ui.getMousePos(), left, width, top, h) else null;
    var hit: ?usize = null;
    var part: Part = .move;
    if (hovered and key_hit == null) for (track.blocks, 0..) |b, i| {
        const x0 = self.view.xOf(b.start, left, width);
        const x1 = self.view.xOf(b.end(), left, width);
        if (mouse < x0 - edge_px or mouse > x1 + edge_px) continue;
        const wide = x1 - x0 > edge_px * 3;
        if (wide and mouse <= x0 + edge_px) {
            part = .left;
        } else if (wide and mouse >= x1 - edge_px) {
            part = .right;
        } else if (mouse < x0 or mouse > x1) {
            continue;
        } else part = .move;
        hit = i;
    };
    if (hovered and hit != null and part != .move) ui.setMouseCursor(.resize_ew);

    if (ui.isItemClicked(.left)) if (key_hit) |t| {
        self.key_pick = .{ .entity = e, .time = t };
        self.key_drag = .{ .entity = e, .from = t, .to = t };
        self.selected = null;
        self.clicked = e;
        anim.seek(t);
    } else {
        self.key_pick = null;
        if (hit) |i| {
            const b = track.blocks[i];
            self.selected = .{ .entity = e, .index = i };
            self.clicked = e;
            self.drag = .{ .entity = e, .index = i, .part = part, .start = b.start, .duration = b.duration, .trim = b.trim, .from = self.view.timeAt(mouse, left, width) };
        } else self.selected = null;
    };
    if (ui.isItemClicked(.right)) if (key_hit) |t| {
        self.key_pick = .{ .entity = e, .time = t };
        self.want = .key_menu;
    };
    if (ui.isItemClicked(.right) and key_hit == null) if (hit) |i| {
        self.selected = .{ .entity = e, .index = i };
        self.want = .block_menu;
    };
    if (hovered and hit == null and key_hit == null and ui.isMouseDoubleClicked(.left)) {
        const at = @max(0, self.view.timeAt(mouse, left, width));
        if (!is_camera) self.want = .{ .browse = .{ .entity = e, .at = at } } else if (self.camera) |c| {
            c.keyCamera(at);
            s.undo.snapshot(s);
        }
    }

    if (self.drag) |d| if (std.meta.eql(d.entity, e)) {
        if (active) self.dragTo(anim, d, track, mouse, left, width) else {
            self.drag = null;
            s.undo.snapshot(s);
        }
    };
    if (self.key_drag) |*d| if (std.meta.eql(d.entity, e)) {
        if (active) {
            var t = @max(0, self.view.timeAt(mouse, left, width));
            if (self.snapBy(t, width)) |by| t += by;
            d.to = t;
            anim.seek(t);
        } else {
            if (@abs(d.to - d.from) > 1e-4) {
                self.moveKeys(e, d.from, d.to);
                self.key_pick = .{ .entity = e, .time = d.to };
                s.undo.snapshot(s);
            }
            self.key_drag = null;
        }
    };
    if (active and self.drag == null and self.key_drag == null) self.scrubTo(left, width);

    for (track.blocks, 0..) |b, i| {
        const chosen = if (self.selected) |p| std.meta.eql(p.entity, e) and p.index == i else false;
        self.drawBlock(dl, b, chosen, hit == i, left, width, top, h);
    }
    if (track.solo) |x| {
        // Faded over its blocks, which play again once the tab lets go
        dl.addRectFilled(.{ left, top }, .{ left + width, top + h }, (ui.getColorU32(.frame_bg) & 0x00ffffff) | 0xc0000000);
        dl.addText(.{ left + ui.scaled(6), top + (h - ui.getTextLineHeight()) / 2 }, ui.getColorU32(.text), ui.format("Playing {s} from its Animation tab", .{x.shown()}));
        return;
    }
    self.drawKeys(dl, e, times, left, width, top, h);
    if (key_hit) |t| if (self.key_drag == null) ui.tooltip("Keys at {d:.2} s. Drag to move them, right-click for more", .{t});
    if (hit) |i| if (self.drag == null) blockTip(track.blocks[i]);
}

/// The key time under `at`, if a diamond's there.
fn keyAt(self: *const SceneTimeline, times: []const f64, at: ui.Vec2, left: f32, width: f32, top: f32, h: f32) ?f64 {
    const r = h * key_size;
    const y = top + h - r - ui.scaled(2);
    if (@abs(at[1] - y) > r + ui.scaled(2)) return null;
    var best: ?f64 = null;
    var best_d: f32 = r + ui.scaled(3);
    for (times) |t| {
        const d = @abs(self.view.xOf(t, left, width) - at[0]);
        if (d <= best_d) {
            best = t;
            best_d = d;
        }
    }
    return best;
}

/// A diamond at each key time along the lane's foot, the one being dragged where it's going.
fn drawKeys(self: *const SceneTimeline, dl: ui.DrawList, e: Entity, times: []const f64, left: f32, width: f32, top: f32, h: f32) void {
    const r = h * key_size;
    const y = top + h - r - ui.scaled(2);
    const fill = ui.getColorU32(.text);
    const lit = ui.getColorU32(.plot_histogram);
    for (times) |t| {
        var at = t;
        var picked = false;
        if (self.key_drag) |d| if (std.meta.eql(d.entity, e) and @abs(d.from - t) < 1e-4) {
            at = d.to;
            picked = true;
        };
        if (self.key_pick) |k| if (std.meta.eql(k.entity, e) and @abs(k.time - t) < 1e-4) {
            picked = true;
        };
        const x = self.view.xOf(at, left, width);
        if (x < left - r or x > left + width + r) continue;
        dl.addQuadFilled(.{ x, y - r }, .{ x + r, y }, .{ x, y + r }, .{ x - r, y }, if (picked) lit else fill);
    }
}

/// Moves or trims the block being dragged, snapping its ends.
fn dragTo(self: *SceneTimeline, anim: *Animation, d: Drag, track: Animation.Track, mouse: f32, left: f32, width: f32) void {
    if (d.index >= track.blocks.len) {
        self.drag = null;
        return;
    }
    var b = track.blocks[d.index];
    const moved = self.view.timeAt(mouse, left, width) - d.from;
    const end = d.start + d.duration;
    switch (d.part) {
        .move => {
            var start = @max(0, d.start + moved);
            const by_start = self.snapBy(start, width);
            const by_end = self.snapBy(start + d.duration, width);
            if (by_start != null and (by_end == null or @abs(by_start.?) <= @abs(by_end.?))) {
                start += by_start.?;
            } else if (by_end) |x| start += x;
            b.start = @max(0, start);
        },
        .left => {
            // No further back than the clip's start, nor past its other end
            const lo = @max(0, d.start - d.trim);
            const hi = end - Animation.min_duration;
            var start = std.math.clamp(d.start + moved, lo, hi);
            if (self.snapBy(start, width)) |x| start = std.math.clamp(start + x, lo, hi);
            b.start = start;
            b.trim = d.trim + (start - d.start);
            b.duration = end - start;
        },
        .right => {
            const lo = d.start + Animation.min_duration;
            var to = @max(end + moved, lo);
            if (self.snapBy(to, width)) |x| to = @max(to + x, lo);
            b.duration = to - b.start;
        },
    }
    if (anim.setBlock(d.entity, d.index, b)) |i| {
        self.drag.?.index = i;
        self.selected = .{ .entity = d.entity, .index = i };
    }
}

fn drawBlock(self: *SceneTimeline, dl: ui.DrawList, b: Block, picked: bool, hot: bool, left: f32, width: f32, top: f32, h: f32) void {
    const x0 = self.view.xOf(b.start, left, width);
    const x1 = @max(self.view.xOf(b.end(), left, width), x0 + 2);
    if (x1 < left or x0 > left + width) return;
    const r = ui.scaled(3);
    dl.addRectFilledRounded(.{ x0, top + 1 }, .{ x1, top + h - 1 }, ui.colorU32(.{ 0.55, 0.45, 0.85, if (hot or picked) 0.95 else 0.8 }), r);
    // Where the clip comes round again, or runs out and holds
    if (b.clip_length > 0) {
        const mark = ui.colorU32(.{ 0, 0, 0, 0.35 });
        var at = b.start + (b.clip_length - b.trim);
        var n: usize = 0;
        while (at < b.end() and n < 200) : (n += 1) {
            const x = self.view.xOf(at, left, width);
            if (!b.loops) {
                dl.addRectFilled(.{ x, top + 1 }, .{ x1, top + h - 1 }, mark);
                break;
            }
            dl.addLine(.{ x, top + 3 }, .{ x, top + h - 3 }, mark, 1);
            at += b.clip_length;
        }
    }
    if (picked) dl.addRect(.{ x0, top + 1 }, .{ x1, top + h - 1 }, ui.colorU32(.{ 1, 1, 1, 0.9 }), r, 2);
    const label = b.shown();
    const room = x1 - @max(x0, left) - ui.scaled(12);
    if (ui.calcTextSize(label)[0] < room) dl.addText(.{ @max(x0, left) + ui.scaled(6), top + (h - ui.getTextLineHeight()) / 2 }, ui.getColorU32(.text), label);
}

fn blockTip(b: Block) void {
    const tail = if (b.loops) "loops past its end" else "holds its last frame past its end";
    if (std.mem.eql(u8, b.shown(), b.clip)) {
        ui.mouseTooltip("{s}\n{d:.2} to {d:.2} s, {d:.2} s long\nA {d:.2} s clip from {d:.2} s in, that {s}", .{ b.shown(), b.start, b.end(), b.duration, b.clip_length, b.trim, tail });
    } else {
        ui.mouseTooltip("{s}\n{s}\n{d:.2} to {d:.2} s, {d:.2} s long\nA {d:.2} s clip from {d:.2} s in, that {s}", .{ b.shown(), b.clip, b.start, b.end(), b.duration, b.clip_length, b.trim, tail });
    }
}

/// What tracks asked for, opened here where they share one id.
fn drawPopups(self: *SceneTimeline, a: std.mem.Allocator, s: *Scene, anim: *Animation, cast: Cast) void {
    if (self.want) |w| switch (w) {
        .browse => |b| {
            self.browse = b;
            self.search[0] = 0;
            ui.openPopup("##tl_clips");
        },
        .block_menu => ui.openPopup("##tl_block"),
        .key_menu => ui.openPopup("##tl_key"),
        .add_track => ui.openPopup("##tl_add_track"),
    };
    if (ui.popup("##tl_clips")) |pop| {
        defer pop.end();
        self.drawBrowser(s, anim);
    }
    if (ui.popup("##tl_block")) |pop| {
        defer pop.end();
        self.drawBlockMenu(a, s, anim);
    }
    if (ui.popup("##tl_key")) |pop| {
        defer pop.end();
        self.drawKeyMenu(s, anim);
    }
    if (ui.popup("##tl_add_track")) |pop| {
        defer pop.end();
        drawAddTrack(s, anim, cast);
    }
}

/// What can be done to the keys picked: how they lead to the next, moving them to the clock, taking them off.
fn drawKeyMenu(self: *SceneTimeline, s: *Scene, anim: *Animation) void {
    const k = self.key_pick orelse return ui.closeCurrentPopup();
    ui.textDisabled("Keys at {d:.2} s", .{k.time});
    ui.separator();
    const ways = [_]struct { Posing.Interp, [:0]const u8, []const u8 }{
        .{ .smooth, "Smooth", "Eased through the keys either side" },
        .{ .linear, "Linear", "Straight to the next key" },
        .{ .step, "Step", "Held till the next key" },
    };
    for (ways) |w| {
        if (ui.menuItem(w[1], .{})) {
            self.setKeyInterp(k.entity, k.time, w[0]);
            s.undo.snapshot(s);
        }
        ui.tooltip("{s}", .{w[2]});
    }
    ui.separator();
    if (ui.menuItem("Move to the clock", .{})) {
        const now = anim.time();
        self.moveKeys(k.entity, k.time, now);
        self.key_pick = .{ .entity = k.entity, .time = now };
        s.undo.snapshot(s);
    }
    if (ui.menuItem("Remove", .{ .shortcut = "Delete" })) {
        self.removeKeysAt(k.entity, k.time);
        self.key_pick = null;
        s.undo.snapshot(s);
    }
}

/// The track's clips, searched, to add one where it was asked.
fn drawBrowser(self: *SceneTimeline, s: *Scene, anim: *Animation) void {
    const b = self.browse orelse return ui.closeCurrentPopup();
    ui.textDisabled("Adds at {d:.2} s", .{b.at});
    if (ui.isWindowAppearing()) ui.setKeyboardFocusHere();
    ui.setNextItemWidth(320);
    _ = ui.inputTextWith("##tl_search", &self.search, .{ .hint = "Search clips" });
    const query = std.mem.sliceTo(&self.search, 0);
    const clips = self.lists.of(anim, b.entity);
    {
        const list = ui.child("##tl_clip_list", .{ 320, 300 }, .{}) orelse return;
        defer list.end();
        var shown: usize = 0;
        for (clips, 0..) |clip, i| {
            if (!ClipLists.matches(clip, query)) continue;
            shown += 1;
            if (ui.selectable(ui.format("{s}##clip{d}", .{ ClipLists.titleOf(clip), i }), false)) {
                if (anim.place(b.entity, clip, b.at)) |at| self.selected = .{ .entity = b.entity, .index = at };
                s.undo.snapshot(s);
                ui.closeCurrentPopup();
            }
            if (!std.mem.eql(u8, ClipLists.titleOf(clip), clip.id)) ui.tooltip("{s}", .{clip.id});
            ui.sameLineWith(ui.scaled(240), -1);
            ui.textDisabled("{d:.2} s{s}", .{ clip.length, if (clip.loops) "  loops" else "" });
        }
        if (clips.len == 0) ui.textDisabled("No clips listed for it yet", .{}) else if (shown == 0) ui.textDisabled("None match", .{});
    }
    if (ui.smallButton("List again")) self.lists.relist(anim, b.entity);
}

/// What can be done to the picked block.
fn drawBlockMenu(self: *SceneTimeline, a: std.mem.Allocator, s: *Scene, anim: *Animation) void {
    const b = self.pickedBlock(a, anim) orelse return ui.closeCurrentPopup();
    const p = self.selected.?;
    ui.textDisabled("{s}", .{b.shown()});
    ui.separator();
    var changed = b;
    var change = false;
    if (ui.menuItem("Loops", .{ .checked = &changed.loops })) change = true;
    if (ui.menuItem("Full clip length", .{ .enabled = b.clip_length > b.trim })) {
        changed.duration = b.clip_length - b.trim;
        change = true;
    }
    const now = anim.time();
    if (ui.menuItem("Move to the clock", .{})) {
        changed.start = now;
        change = true;
    }
    const can_split = now > b.start + Animation.min_duration and now < b.end() - Animation.min_duration;
    if (ui.menuItem("Split at the clock", .{ .enabled = can_split })) {
        var first = b;
        first.duration = now - b.start;
        var second = b;
        second.start = now;
        second.trim = b.trim + (now - b.start);
        second.duration = b.end() - now;
        _ = anim.setBlock(p.entity, p.index, first);
        if (anim.place(p.entity, .{ .id = b.clip, .title = b.title, .length = b.clip_length, .loops = b.loops }, now)) |i| {
            if (anim.setBlock(p.entity, i, second)) |k| self.selected = .{ .entity = p.entity, .index = k };
        }
        s.undo.snapshot(s);
        return;
    }
    ui.separator();
    if (ui.menuItem("Remove", .{ .shortcut = "Delete" })) {
        anim.removeBlock(p.entity, p.index);
        self.selected = null;
        s.undo.snapshot(s);
        return;
    }
    if (change) {
        if (anim.setBlock(p.entity, p.index, changed)) |i| self.selected = .{ .entity = p.entity, .index = i };
        s.undo.snapshot(s);
    }
}

/// Characters to give a track: the picked first, then the rest.
fn drawAddTrack(s: *Scene, anim: *Animation, cast: Cast) void {
    var any = false;
    for ([_]bool{ true, false }) |picked_pass| {
        for (cast.all) |r| {
            const picked = for (cast.picked) |e| {
                if (std.meta.eql(e, r.entity)) break true;
            } else false;
            if (picked != picked_pass or anim.has(r.entity)) continue;
            any = true;
            if (ui.selectable(ui.format("{s}{s}##add{x}-{x}", .{ r.label, if (picked) "  (picked)" else "", r.entity.owner, r.entity.id }), false)) {
                anim.addTrack(r.entity);
                s.undo.snapshot(s);
                ui.closeCurrentPopup();
            }
        }
    }
    if (!any) ui.textDisabled("{s}", .{if (cast.all.len == 0) "No characters in the scene yet" else "Every character has a track"});
}
