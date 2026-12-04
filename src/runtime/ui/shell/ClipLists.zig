//! Characters' clips as their engines listed them, so the engine isn't asked each frame. Render thread.

const ClipLists = @This();

const std = @import("std");
const core = @import("wraith_core");

const Scene = @import("../../scene/Scene.zig");
const Animation = @import("../../posing/Animation.zig");

const Entity = Scene.Entity;
const Clip = Animation.Clip;
const gpa = std.heap.smp_allocator;

lists: std.AutoHashMapUnmanaged(Entity, Listed) = .empty,

const Listed = struct {
    arena: std.heap.ArenaAllocator,
    clips: []const Clip = &.{},
    /// When to ask again while none are listed, by `core.timing.now`
    retry_at: u64 = 0,
};

pub fn deinit(self: *ClipLists) void {
    var it = self.lists.valueIterator();
    while (it.next()) |l| l.arena.deinit();
    self.lists.deinit(gpa);
}

/// `e`'s clips, asking again now and then while there are none, as engines list them on their own thread.
pub fn of(self: *ClipLists, anim: *Animation, e: Entity) []const Clip {
    const got = self.lists.getOrPut(gpa, e) catch return &.{};
    if (!got.found_existing) got.value_ptr.* = .{ .arena = .init(gpa) };
    const l = got.value_ptr;
    if (!got.found_existing or (l.clips.len == 0 and core.timing.now() >= l.retry_at)) relistInto(anim, e, l);
    return l.clips;
}

pub fn relist(self: *ClipLists, anim: *Animation, e: Entity) void {
    if (self.lists.getPtr(e)) |l| relistInto(anim, e, l);
}

fn relistInto(anim: *Animation, e: Entity, l: *Listed) void {
    _ = l.arena.reset(.retain_capacity);
    l.clips = anim.clips(e, l.arena.allocator()) orelse &.{};
    l.retry_at = core.timing.now() + std.time.ns_per_s / 2;
}

/// `query` in the clip's title or id, case ignored.
pub fn matches(c: Clip, query: []const u8) bool {
    return query.len == 0 or contains(titleOf(c), query) or contains(c.id, query);
}

fn contains(hay: []const u8, needle: []const u8) bool {
    if (needle.len > hay.len) return false;
    for (0..hay.len - needle.len + 1) |i| if (std.ascii.eqlIgnoreCase(hay[i..][0..needle.len], needle)) return true;
    return false;
}

pub fn titleOf(c: Clip) []const u8 {
    return if (c.title.len > 0) c.title else c.id;
}

test "matches the title or id, case ignored" {
    const c: Clip = .{ .id = "Anim/Walk_Fwd", .title = "Walk", .length = 1 };
    try std.testing.expect(matches(c, "walk") and matches(c, "FWD") and matches(c, ""));
    try std.testing.expect(!matches(c, "run"));
}
