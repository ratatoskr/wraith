//! A game engine's own animations: its clips as it lists them, and one playing on a character on its own
//! clock, which posing holds. Any thread.

const Animation = @This();

const std = @import("std");
const sync = @import("tuft_sys").sync;

const Scene = @import("../scene/Scene.zig");
const Entity = Scene.Entity;

/// For the source.
lock: sync.Mutex = .{},
source: ?Source = null,

/// One of a character's clips, as its engine lists them.
pub const Clip = struct {
    id: []const u8,
    /// Empty for the id
    title: []const u8 = "",
    /// Seconds
    length: f64,
    loops: bool = false,
};

/// Where the engine samples a character this frame.
pub const Sample = struct { clip: []const u8, time: f64 };

/// What lists characters' clips: the posing holder's engine plugin.
pub const Source = struct {
    ctx: *anyopaque,
    /// Into `a`, or null if the character has none
    list: *const fn (ctx: *anyopaque, e: Entity, a: std.mem.Allocator) ?[]const Clip,
    release: *const fn (ctx: *anyopaque) void,
    owner: usize,
};

/// Seconds played, paused or running at `rate`.
pub const Clock = struct {
    /// As of `since`
    at: f64 = 0,
    /// `core.timing.now` when it last started, 0 while paused
    since: u64 = 0,
    rate: f64 = 1,

    pub fn time(c: Clock, now: u64) f64 {
        if (c.since == 0) return c.at;
        return c.at + @as(f64, @floatFromInt(now -| c.since)) / std.time.ns_per_s * c.rate;
    }

    pub fn playing(c: Clock) bool {
        return c.since != 0;
    }

    pub fn played(c: Clock, on: bool, now: u64) Clock {
        if (on == c.playing()) return c;
        // 0's paused, so a clock that's just started is a tick on
        return .{ .at = c.time(now), .since = if (on) @max(now, 1) else 0, .rate = c.rate };
    }

    /// At `t`, playing on from there if it was.
    pub fn seeked(c: Clock, t: f64, now: u64) Clock {
        return .{ .at = t, .since = if (c.playing()) @max(now, 1) else 0, .rate = c.rate };
    }

    pub fn rated(c: Clock, r: f64, now: u64) Clock {
        return .{ .at = c.time(now), .since = if (c.playing()) @max(now, 1) else 0, .rate = r };
    }
};

/// One of the engine's clips playing on a character in place of its own animation.
pub const Playing = struct {
    clip: []const u8,
    title: []const u8 = "",
    clip_length: f64,
    loops: bool,
    clock: Clock = .{},

    /// `c` from its start, playing and looping.
    pub fn of(c: Clip, now: u64) Playing {
        return .{ .clip = c.id, .title = c.title, .clip_length = c.length, .loops = true, .clock = (Clock{}).played(true, now) };
    }

    /// Seconds into the clip: wrapped if it loops, else held at its ends.
    pub fn at(x: Playing, now: u64) f64 {
        const t = x.clock.time(now);
        if (!(x.clip_length > 0)) return @max(t, 0);
        return if (x.loops) @mod(t, x.clip_length) else std.math.clamp(t, 0, x.clip_length);
    }

    pub fn shown(x: Playing) []const u8 {
        return if (x.title.len > 0) x.title else x.clip;
    }

    pub fn copy(x: Playing, a: std.mem.Allocator) error{OutOfMemory}!Playing {
        var out = x;
        out.clip = try a.dupe(u8, x.clip);
        errdefer a.free(out.clip);
        out.title = try a.dupe(u8, x.title);
        return out;
    }

    pub fn free(x: Playing, a: std.mem.Allocator) void {
        a.free(x.clip);
        a.free(x.title);
    }

    pub fn eql(x: Playing, y: Playing) bool {
        return std.mem.eql(u8, x.clip, y.clip) and std.mem.eql(u8, x.title, y.title) and x.clip_length == y.clip_length and
            x.loops == y.loops and std.meta.eql(x.clock, y.clock);
    }

    pub fn summary(x: *const Playing, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "playing {s}", .{x.shown()}) catch buf;
    }
};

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
    try testing.expectEqual(0, c.time(5 * s_ns));
    c = c.played(true, 10 * s_ns);
    try testing.expectApproxEqAbs(2, c.time(12 * s_ns), 1e-9);
    c = c.rated(0.5, 12 * s_ns);
    try testing.expectApproxEqAbs(3, c.time(14 * s_ns), 1e-9);
    c = c.played(false, 14 * s_ns);
    try testing.expectApproxEqAbs(3, c.time(100 * s_ns), 1e-9);
    c = c.seeked(1, 100 * s_ns);
    try testing.expectEqual(1, c.time(200 * s_ns));
}

test "a clip playing wraps when it loops and holds at its end when not" {
    var x: Playing = .of(.{ .id = "walk", .length = 2 }, 10 * s_ns);
    try testing.expectApproxEqAbs(1, x.at(13 * s_ns), 1e-9);
    x.loops = false;
    try testing.expectEqual(2, x.at(13 * s_ns));
    x.clock = x.clock.played(false, 13 * s_ns).seeked(0.5, 13 * s_ns);
    try testing.expectEqual(0.5, x.at(99 * s_ns));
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
