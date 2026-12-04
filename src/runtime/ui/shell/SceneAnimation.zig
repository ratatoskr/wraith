//! A character's Animation tab: one of the game's clips to play on it, without the timeline. Render thread.

const SceneAnimation = @This();

const std = @import("std");
const core = @import("wraith_core");
const ui = @import("wraith_ui");

const icons = @import("wraith_ui").icons;
const Scene = @import("../../scene/Scene.zig");
const Animation = @import("../../posing/Animation.zig");
const ClipLists = @import("ClipLists.zig");
const buttons = @import("buttons.zig");

const Entity = Scene.Entity;

search: [96]u8 = @splat(0),

pub fn draw(self: *SceneAnimation, a: std.mem.Allocator, s: *Scene, anim: *Animation, lists: *ClipLists, e: Entity) void {
    const track = anim.trackOf(e, a);
    const solo = if (track) |t| t.solo else null;
    if (solo) |x| {
        if (!drawPlaying(s, anim, e, x)) return;
    } else {
        ui.alignTextToFramePadding();
        const on_timeline = if (track) |t| t.blocks.len > 0 else false;
        ui.textDisabled("{s} Pick a clip to play it instead.", .{if (on_timeline) "Playing its timeline clips." else "Playing its own animation."});
    }

    ui.setNextItemWidth(ui.fill);
    _ = ui.inputTextWith("##anim_search", &self.search, .{ .hint = "Search clips" });
    const query = std.mem.sliceTo(&self.search, 0);
    const clips = lists.of(anim, e);
    if (clips.len == 0) {
        ui.textDisabled("No clips listed for it yet.", .{});
        if (ui.smallButton("List again##anim_relist")) lists.relist(anim, e);
        return;
    }
    const list = ui.child("##anim_clips", .{ 0, 0 }, .{}) orelse return;
    defer list.end();
    const length_x = @max(ui.getContentRegionAvailPixels()[0] - ui.scaled(70), ui.scaled(120));
    var shown: usize = 0;
    for (clips, 0..) |clip, i| {
        if (!ClipLists.matches(clip, query)) continue;
        shown += 1;
        const on = if (solo) |x| std.mem.eql(u8, x.clip, clip.id) else false;
        if (ui.selectable(ui.format("{s}##clip{d}", .{ ClipLists.titleOf(clip), i }), on)) {
            anim.setSolo(e, clip);
            s.undo.snapshot(s);
        }
        if (!std.mem.eql(u8, ClipLists.titleOf(clip), clip.id)) ui.tooltip("{s}", .{clip.id});
        ui.sameLineWith(length_x, -1);
        ui.textDisabled("{d:.2} s", .{clip.length});
    }
    if (shown == 0) ui.textDisabled("None match.", .{});
}

/// The clip playing, its time and speed. False once it's stopped.
fn drawPlaying(s: *Scene, anim: *Animation, e: Entity, x: Animation.Solo) bool {
    const now = core.timing.now();
    ui.alignTextToFramePadding();
    {
        const strong = ui.bold();
        defer strong.end();
        ui.text("{s}", .{x.shown()});
    }
    if (!std.mem.eql(u8, x.shown(), x.clip)) ui.tooltip("{s}", .{x.clip});
    ui.sameLine();
    if (ui.smallButton("Stop##anim_stop")) {
        anim.clearSolo(e);
        s.undo.snapshot(s);
        return false;
    }
    ui.tooltip("Back to its timeline clips, or its own animation", .{});

    var next = x;
    var changed = false;
    var done = false;
    const playing = x.clock.playing();
    if (buttons.toolButton(if (playing) icons.pause ++ "##anim_play" else icons.play ++ "##anim_play", playing, "{s}", .{if (playing) "Pause" else "Play"})) {
        // Held at its end, so it plays from the start again
        if (!playing and !x.loops and x.at(now) >= x.clip_length) next.clock = next.clock.seeked(0, now);
        next.clock = next.clock.played(!playing, now);
        changed = true;
        done = true;
    }
    ui.sameLine();
    var t: f32 = @floatCast(x.at(now));
    ui.setNextItemWidth(ui.fill);
    if (ui.sliderWith("##anim_time", &t, 0, @floatCast(@max(x.clip_length, 0.01)), .{ .format = "%.2f s", .clamp = true })) {
        next.clock = next.clock.played(false, now).seeked(t, now);
        changed = true;
    }
    if (ui.isItemDeactivatedAfterEdit()) done = true;
    ui.tooltip("Drag to scrub, which pauses it", .{});

    var r: f32 = @floatCast(x.clock.rate);
    ui.setNextItemWidth(150);
    if (ui.sliderWith("##anim_rate", &r, 0.1, 4, .{ .format = "Speed %.2fx", .logarithmic = true })) {
        next.clock = next.clock.rated(r, now);
        changed = true;
    }
    if (ui.isItemDeactivatedAfterEdit()) done = true;
    ui.tooltip("How fast it plays, apart from the game's speed. Ctrl+click to type one", .{});
    ui.sameLine();
    if (ui.checkbox("Loops##anim_loops", &next.loops)) {
        // From where it's shown, so it doesn't jump
        next.clock = next.clock.seeked(x.at(now), now);
        changed = true;
        done = true;
    }
    ui.tooltip("Past the clip's end it starts again, rather than holding its last frame", .{});

    if (changed) anim.updateSolo(e, next);
    if (done) s.undo.snapshot(s);
    ui.separator();
    return true;
}
