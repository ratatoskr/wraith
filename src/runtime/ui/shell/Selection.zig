//! What's picked in the scene window, entities and bones, in order. The last is active. Render thread.
//! A bone's pick can be on a part of it, like its IK chain's pole, which the gizmo moves instead.

const Selection = @This();

const std = @import("std");
const core = @import("wraith_core");

const Scene = @import("../../scene/Scene.zig");
const Entity = Scene.Entity;

const max_bone = 128;

/// What of a bone the gizmo's on. Picks are the same whatever their part.
pub const Part = enum { whole, ik_target, ik_pole };

pub const Pick = struct {
    entity: Entity,
    bone_buf: [max_bone]u8 = undefined,
    /// 0 for the entity itself
    bone_len: u8 = 0,
    part: Part = .whole,

    pub fn of(e: Entity, name: ?[]const u8) Pick {
        var p: Pick = .{ .entity = e };
        if (name) |b| {
            const n: u8 = @intCast(@min(b.len, max_bone));
            @memcpy(p.bone_buf[0..n], b[0..n]);
            p.bone_len = n;
        }
        return p;
    }

    /// The bone, or null for the entity itself.
    pub fn bone(p: *const Pick) ?[]const u8 {
        return if (p.bone_len == 0) null else p.bone_buf[0..p.bone_len];
    }

    pub fn is(p: *const Pick, e: Entity, b: ?[]const u8) bool {
        if (!std.meta.eql(p.entity, e)) return false;
        const mine = p.bone() orelse return b == null;
        const other = b orelse return false;
        return std.mem.eql(u8, mine, other);
    }
};

picks: std.ArrayList(Pick) = .empty,

pub fn deinit(self: *Selection) void {
    self.picks.deinit(core.heap.main);
}

pub fn active(self: *const Selection) ?*const Pick {
    if (self.picks.items.len == 0) return null;
    return &self.picks.items[self.picks.items.len - 1];
}

/// The active pick's entity, which the inspector shows.
pub fn activeEntity(self: *const Selection) ?Entity {
    return if (self.active()) |p| p.entity else null;
}

/// The active pick's bone, if it's one of `e`'s.
pub fn activeBone(self: *const Selection, e: Entity) ?[]const u8 {
    const p = self.active() orelse return null;
    if (!std.meta.eql(p.entity, e)) return null;
    return p.bone();
}

pub fn has(self: *const Selection, e: Entity, bone: ?[]const u8) bool {
    for (self.picks.items) |*p| if (p.is(e, bone)) return true;
    return false;
}

/// It, or one of its bones, is picked.
pub fn touches(self: *const Selection, e: Entity) bool {
    for (self.picks.items) |p| if (std.meta.eql(p.entity, e)) return true;
    return false;
}

/// Just this.
pub fn set(self: *Selection, e: Entity, bone: ?[]const u8) void {
    self.picks.clearRetainingCapacity();
    self.add(e, bone);
}

/// This too, as the active one.
pub fn add(self: *Selection, e: Entity, bone: ?[]const u8) void {
    self.addPart(e, bone, .whole);
}

/// This too, as the active one, on `part` of it.
pub fn addPart(self: *Selection, e: Entity, bone: ?[]const u8, part: Part) void {
    self.remove(e, bone);
    var p: Pick = .of(e, bone);
    p.part = part;
    self.picks.append(core.heap.main, p) catch {};
}

pub fn remove(self: *Selection, e: Entity, bone: ?[]const u8) void {
    for (self.picks.items, 0..) |*p, i| if (p.is(e, bone)) {
        _ = self.picks.orderedRemove(i);
        return;
    };
}

pub fn toggle(self: *Selection, e: Entity, bone: ?[]const u8) void {
    if (self.has(e, bone)) self.remove(e, bone) else self.add(e, bone);
}

/// As a click does: Ctrl adds or takes it off, otherwise it's just this.
pub fn click(self: *Selection, e: Entity, bone: ?[]const u8, ctrl: bool) void {
    self.clickPart(e, bone, .whole, ctrl);
}

/// A click on `part` of it. Ctrl on another part of what's picked moves it there rather than off.
pub fn clickPart(self: *Selection, e: Entity, bone: ?[]const u8, part: Part, ctrl: bool) void {
    if (!ctrl) self.picks.clearRetainingCapacity();
    const was = for (self.picks.items) |*p| {
        if (p.is(e, bone)) break p.part;
    } else null;
    if (ctrl and was == part) return self.remove(e, bone);
    self.addPart(e, bone, part);
}

/// The entities picked, or with a bone picked, once each, into `out`.
pub fn entities(self: *const Selection, a: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
    for (self.picks.items) |p| {
        if (!contains(out.items, p.entity)) try out.append(a, p.entity);
    }
}

pub fn contains(all: []const Entity, e: Entity) bool {
    for (all) |o| if (std.meta.eql(o, e)) return true;
    return false;
}

const testing = std.testing;

test "picks keep their order, the last active, and Ctrl adds or takes off" {
    var s: Selection = .{};
    defer s.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    const mira: Entity = .{ .owner = 1, .kind = .character, .id = 8 };
    s.click(kai, "arm", false);
    s.click(mira, "head", true);
    try testing.expectEqualStrings("head", s.activeBone(mira).?);
    try testing.expect(s.has(kai, "arm") and s.touches(kai) and !s.has(kai, null));
    // Picked again, it's active
    s.add(kai, "arm");
    try testing.expectEqualStrings("arm", s.activeBone(kai).?);
    try testing.expectEqual(2, s.picks.items.len);
    s.click(kai, "arm", true);
    try testing.expect(!s.has(kai, "arm"));
    s.click(kai, null, false);
    try testing.expectEqual(1, s.picks.items.len);
    try testing.expectEqual(null, s.activeBone(kai));
}

test "a bone's picked the same on any part of it, and clicking another part moves it there" {
    var s: Selection = .{};
    defer s.deinit();
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    s.clickPart(kai, "hand", .ik_pole, false);
    try testing.expect(s.has(kai, "hand"));
    try testing.expectEqual(.ik_pole, s.active().?.part);
    s.click(kai, "foot", true);
    s.clickPart(kai, "hand", .ik_target, true);
    try testing.expectEqual(2, s.picks.items.len);
    try testing.expectEqual(.ik_target, s.active().?.part);
    s.clickPart(kai, "hand", .ik_target, true);
    try testing.expect(!s.has(kai, "hand"));
}
