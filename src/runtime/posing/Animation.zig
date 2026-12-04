//! A game engine's own animations: its clips as it lists them, and one playing on a character on its own
//! clock, which posing holds. Any thread.

const Animation = @This();

const std = @import("std");
const sync = @import("tuft_sys").sync;
const api = @import("wraith_api");

const Scene = @import("../scene/Scene.zig");
const Entity = Scene.Entity;

/// For the source.
lock: sync.Mutex = .{},
source: ?Source = null,

pub const Clip = api.wraith.Animation.Clip;
pub const Sample = api.wraith.Animation.Sample;
pub const Clock = api.wraith.Posing.Clock;
/// One of the engine's clips playing on a character in place of its own animation. Kept, see `Scene.kept`.
pub const Playing = api.wraith.Posing.Playing;

/// What lists characters' clips: the posing holder's engine plugin.
pub const Source = struct {
    ctx: *anyopaque,
    /// Into `a`, or null if the character has none
    list: *const fn (ctx: *anyopaque, e: Entity, a: std.mem.Allocator) ?[]const Clip,
    release: *const fn (ctx: *anyopaque) void,
    owner: usize,
};

/// `c`'s seconds at `now`, by `core.timing.now`.
pub fn time(c: Clock, now: u64) f64 {
    if (c.since == 0) return c.at;
    return c.at + @as(f64, @floatFromInt(now -| c.since)) / std.time.ns_per_s * c.rate;
}

pub fn running(c: Clock) bool {
    return c.since != 0;
}

pub fn played(c: Clock, on: bool, now: u64) Clock {
    if (on == running(c)) return c;
    // 0's paused, so a clock that's just started is a tick on
    return .{ .at = time(c, now), .since = if (on) @max(now, 1) else 0, .rate = c.rate };
}

/// At `t`, playing on from there if it was.
pub fn seeked(c: Clock, t: f64, now: u64) Clock {
    return .{ .at = t, .since = if (running(c)) @max(now, 1) else 0, .rate = c.rate };
}

pub fn rated(c: Clock, r: f64, now: u64) Clock {
    return .{ .at = time(c, now), .since = if (running(c)) @max(now, 1) else 0, .rate = r };
}

/// `c` from its start, playing and looping. Its strings are `c`'s.
pub fn start(c: Clip, now: u64) Playing {
    return .{ .clip = c.id, .title = c.title, .clip_length = c.length, .loops = true, .clock = played(.{}, true, now) };
}

/// Seconds into a clip `length` long: wrapped if it loops, else held at its ends.
pub fn clipTime(c: Clock, length: f64, loops: bool, now: u64) f64 {
    const t = time(c, now);
    if (!(length > 0)) return @max(t, 0);
    return if (loops) @mod(t, length) else std.math.clamp(t, 0, length);
}

pub fn at(x: Playing, now: u64) f64 {
    return clipTime(x.clock, x.clip_length, x.loops, now);
}

/// Paused, or playing on. One held at its end plays from the start again.
pub fn pause(x: *Playing, on: bool, now: u64) void {
    if (!on and !x.loops and at(x.*, now) >= x.clip_length) x.clock = seeked(x.clock, 0, now);
    x.clock = played(x.clock, !on, now);
}

/// Looping or not, from where it is, so it doesn't jump.
pub fn setLoops(x: *Playing, on: bool, now: u64) void {
    x.clock = seeked(x.clock, at(x.*, now), now);
    x.loops = on;
}

/// Its title, or the clip's id for none.
pub fn shown(x: Playing) []const u8 {
    return if (x.title.len > 0) x.title else x.clip;
}

pub fn deinit(self: *Animation) void {
    if (self.source) |s| s.release(s.ctx);
}

/// Replaces any before it, which is released.
pub fn setSource(self: *Animation, source: ?Source) void {
    const old = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        const old = self.source;
        self.source = source;
        break :blk old;
    };
    if (old) |s| s.release(s.ctx);
}

/// Drops the source if `owner`'s.
pub fn removeOwner(self: *Animation, owner: usize) void {
    const old = blk: {
        self.lock.lock();
        defer self.lock.unlock();
        const s = self.source orelse return;
        if (s.owner != owner) return;
        self.source = null;
        break :blk s;
    };
    old.release(old.ctx);
}

pub fn hasSource(self: *Animation) bool {
    self.lock.lock();
    defer self.lock.unlock();
    return self.source != null;
}

/// `e`'s clips, into `a`, or null if nothing lists them. One call at a time.
pub fn clips(self: *Animation, e: Entity, a: std.mem.Allocator) ?[]const Clip {
    self.lock.lock();
    defer self.lock.unlock();
    const s = self.source orelse return null;
    return s.list(s.ctx, e, a);
}

const testing = std.testing;
const s_ns = std.time.ns_per_s;

test "a clock pauses, plays at its rate and seeks" {
    var c: Clock = .{};
    try testing.expectEqual(0, time(c, 5 * s_ns));
    c = played(c, true, 10 * s_ns);
    try testing.expectApproxEqAbs(2, time(c, 12 * s_ns), 1e-9);
    c = rated(c, 0.5, 12 * s_ns);
    try testing.expectApproxEqAbs(3, time(c, 14 * s_ns), 1e-9);
    c = played(c, false, 14 * s_ns);
    try testing.expectApproxEqAbs(3, time(c, 100 * s_ns), 1e-9);
    c = seeked(c, 1, 100 * s_ns);
    try testing.expectEqual(1, time(c, 200 * s_ns));
}

test "a clip playing wraps when it loops and holds at its end when not" {
    var x = start(.{ .id = "walk", .length = 2 }, 10 * s_ns);
    try testing.expectApproxEqAbs(1, at(x, 13 * s_ns), 1e-9);
    x.loops = false;
    try testing.expectEqual(2, at(x, 13 * s_ns));
    x.clock = seeked(played(x.clock, false, 13 * s_ns), 0.5, 13 * s_ns);
    try testing.expectEqual(0.5, at(x, 99 * s_ns));
}

test "the engine lists clips, and its source goes with its owner" {
    var a: Animation = .{};
    defer a.deinit();
    const e: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    const Engine = struct {
        released: bool = false,
        fn list(_: *anyopaque, _: Entity, al: std.mem.Allocator) ?[]const Clip {
            return al.dupe(Clip, &.{ .{ .id = "idle", .length = 3, .loops = true }, .{ .id = "jump", .length = 1 } }) catch null;
        }
        fn release(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.released = true;
        }
    };
    var engine: Engine = .{};
    a.setSource(.{ .ctx = &engine, .list = Engine.list, .release = Engine.release, .owner = 42 });
    const list = a.clips(e, testing.allocator).?;
    defer testing.allocator.free(list);
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("jump", list[1].id);
    a.removeOwner(41);
    try testing.expect(a.hasSource());
    a.removeOwner(42);
    try testing.expect(!a.hasSource() and engine.released);
}
