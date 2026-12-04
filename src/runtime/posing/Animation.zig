//! The Studio's clock, and each character's game clips: a track of blocks, or one clip on its own clock. Any thread.

const Animation = @This();

const std = @import("std");
const core = @import("wraith_core");
const sync = @import("tuft_sys").sync;

const Scene = @import("../scene/Scene.zig");
const Entity = Scene.Entity;

allocator: std.mem.Allocator,
scene: *Scene,
tracks: Scene.Table(Track),
/// For the clock and the source.
lock: sync.Mutex = .{},
clock: Clock = .{},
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
pub const Drive = struct { clip: []const u8, time: f64 };

/// What lists characters' clips: the posing holder's engine plugin.
pub const Source = struct {
    ctx: *anyopaque,
    /// Into `a`, or null if the character has none
    list: *const fn (ctx: *anyopaque, e: Entity, a: std.mem.Allocator) ?[]const Clip,
    release: *const fn (ctx: *anyopaque) void,
    owner: usize,
};

/// A clip placed on a track. Seconds throughout.
pub const Block = struct {
    clip: []const u8 = "",
    title: []const u8 = "",
    /// The clip's own length
    clip_length: f64 = 0,
    loops: bool = false,
    /// Where it starts on the clock, never before 0
    start: f64 = 0,
    /// How long it lasts; past the clip's end it loops or holds its last frame
    duration: f64 = 0,
    /// How far into the clip it starts
    trim: f64 = 0,

    pub fn end(b: Block) f64 {
        return b.start + b.duration;
    }

    pub fn covers(b: Block, t: f64) bool {
        return t >= b.start and t < b.end();
    }

    /// Seconds into the clip at clock time `t`: wrapped if it loops, else held at its ends.
    pub fn at(b: Block, t: f64) f64 {
        const x = b.trim + (t - b.start);
        if (!(b.clip_length > 0)) return @max(x, 0);
        return if (b.loops) @mod(x, b.clip_length) else std.math.clamp(x, 0, b.clip_length);
    }

    pub fn shown(b: Block) []const u8 {
        return if (b.title.len > 0) b.title else b.clip;
    }

    fn copy(b: Block, a: std.mem.Allocator) error{OutOfMemory}!Block {
        var out = b;
        out.clip = try a.dupe(u8, b.clip);
        errdefer a.free(out.clip);
        out.title = try a.dupe(u8, b.title);
        return out;
    }

    fn free(b: Block, a: std.mem.Allocator) void {
        a.free(b.clip);
        a.free(b.title);
    }

    fn eql(x: Block, y: Block) bool {
        return std.mem.eql(u8, x.clip, y.clip) and std.mem.eql(u8, x.title, y.title) and x.clip_length == y.clip_length and
            x.loops == y.loops and x.start == y.start and x.duration == y.duration and x.trim == y.trim;
    }
};

/// One clip a character plays on its own clock, from its Animation tab, in place of its blocks.
pub const Solo = struct {
    clip: []const u8,
    title: []const u8 = "",
    clip_length: f64,
    loops: bool,
    clock: Clock = .{},

    /// Seconds into the clip: wrapped if it loops, else held at its ends.
    pub fn at(s: Solo, now: u64) f64 {
        const x = s.clock.time(now);
        if (!(s.clip_length > 0)) return @max(x, 0);
        return if (s.loops) @mod(x, s.clip_length) else std.math.clamp(x, 0, s.clip_length);
    }

    pub fn shown(s: Solo) []const u8 {
        return if (s.title.len > 0) s.title else s.clip;
    }

    fn copy(s: Solo, a: std.mem.Allocator) error{OutOfMemory}!Solo {
        var out = s;
        out.clip = try a.dupe(u8, s.clip);
        errdefer a.free(out.clip);
        out.title = try a.dupe(u8, s.title);
        return out;
    }

    fn free(s: Solo, a: std.mem.Allocator) void {
        a.free(s.clip);
        a.free(s.title);
    }

    fn eql(x: Solo, y: Solo) bool {
        return std.mem.eql(u8, x.clip, y.clip) and std.mem.eql(u8, x.title, y.title) and x.clip_length == y.clip_length and
            x.loops == y.loops and std.meta.eql(x.clock, y.clock);
    }
};

/// A character's clips: blocks by start, where the later of two overlapping plays, unless it has a solo.
pub const Track = struct {
    blocks: []const Block = &.{},
    solo: ?Solo = null,

    pub fn copy(t: Track, a: std.mem.Allocator) error{OutOfMemory}!Track {
        const solo: ?Solo = if (t.solo) |x| try x.copy(a) else null;
        errdefer if (solo) |x| x.free(a);
        const out = try a.alloc(Block, t.blocks.len);
        var n: usize = 0;
        errdefer {
            for (out[0..n]) |b| b.free(a);
            a.free(out);
        }
        for (t.blocks) |b| {
            out[n] = try b.copy(a);
            n += 1;
        }
        return .{ .blocks = out, .solo = solo };
    }

    pub fn free(t: Track, a: std.mem.Allocator) void {
        for (t.blocks) |b| b.free(a);
        a.free(t.blocks);
        if (t.solo) |x| x.free(a);
    }

    pub fn eql(x: Track, y: Track) bool {
        if (x.blocks.len != y.blocks.len or (x.solo == null) != (y.solo == null)) return false;
        if (x.solo) |xs| if (!xs.eql(y.solo.?)) return false;
        for (x.blocks, y.blocks) |a, b| if (!a.eql(b)) return false;
        return true;
    }

    pub fn summary(t: *const Track, buf: []u8) []const u8 {
        if (t.solo) |x| return std.fmt.bufPrint(buf, "playing {s}", .{x.shown()}) catch buf;
        return std.fmt.bufPrint(buf, "a track of {d} clip(s)", .{t.blocks.len}) catch buf;
    }

    /// The block playing at `t`, the latest starting of those covering it.
    pub fn blockAt(t: Track, time_: f64) ?usize {
        var found: ?usize = null;
        for (t.blocks, 0..) |b, i| if (b.covers(time_)) {
            found = i;
        };
        return found;
    }

    /// Where the last block ends, 0 with none.
    pub fn end(t: Track) f64 {
        var e: f64 = 0;
        for (t.blocks) |b| e = @max(e, b.end());
        return e;
    }
};

/// Seconds since the Studio started playing, paused or running at `rate`.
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

/// Where it'll stay, since the scene holds its table by address.
pub fn init(self: *Animation, allocator: std.mem.Allocator, scene: *Scene) error{OutOfMemory}!void {
    self.* = .{ .allocator = allocator, .scene = scene, .tracks = .init(allocator) };
    self.tracks.undoable = true;
    try scene.add(Track, &self.tracks);
}

pub fn deinit(self: *Animation) void {
    self.scene.drop(&self.tracks);
    self.tracks.deinit();
    if (self.source) |s| s.release(s.ctx);
}

// The clock, which anything can read and the Studio sets

pub fn time(self: *Animation) f64 {
    return self.timeAt(core.timing.now());
}

fn timeAt(self: *Animation, now: u64) f64 {
    self.lock.lock();
    defer self.lock.unlock();
    return self.clock.time(now);
}

pub fn playing(self: *Animation) bool {
    self.lock.lock();
    defer self.lock.unlock();
    return self.clock.playing();
}

pub fn rate(self: *Animation) f64 {
    self.lock.lock();
    defer self.lock.unlock();
    return self.clock.rate;
}

pub fn setPlaying(self: *Animation, on: bool) void {
    self.setPlayingAt(on, core.timing.now());
}

fn setPlayingAt(self: *Animation, on: bool, now: u64) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.clock = self.clock.played(on, now);
}

/// Jumps to `t`, playing on from there if it was.
pub fn seek(self: *Animation, t: f64) void {
    self.seekAt(t, core.timing.now());
}

fn seekAt(self: *Animation, t: f64, now: u64) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.clock = self.clock.seeked(t, now);
}

/// Like 0.5 for half speed. Negative plays backwards.
pub fn setRate(self: *Animation, r: f64) void {
    self.setRateAt(r, core.timing.now());
}

fn setRateAt(self: *Animation, r: f64, now: u64) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.clock = self.clock.rated(r, now);
}

// The source, from the posing holder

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

// Tracks, set from the Studio, read by the engine each frame

/// Gives `e` a track, if it hasn't one.
pub fn addTrack(self: *Animation, e: Entity) void {
    if (self.has(e)) return;
    self.scene.set(Track, &self.tracks, e, .{}) catch {};
}

/// Takes `e`'s track off, clips and all, so it's back to its own animation.
pub fn removeTrack(self: *Animation, e: Entity) void {
    self.scene.clear(Track, &self.tracks, e);
}

pub fn has(self: *Animation, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return v.get(Track, &self.tracks, e) != null;
}

/// `e`'s track, into `a`, if it has one.
pub fn trackOf(self: *Animation, e: Entity, a: std.mem.Allocator) ?Track {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(Track, &self.tracks, e) orelse return null;
    return got.value.copy(a) catch null;
}

/// Places all of `clip` on `e`'s track at `at`, adding the track if needed. Its index, or null.
pub fn place(self: *Animation, e: Entity, clip: Clip, at: f64) ?usize {
    return self.putBlock(e, null, .{
        .clip = clip.id,
        .title = clip.title,
        .clip_length = clip.length,
        .loops = clip.loops,
        .start = at,
        .duration = if (clip.length > 0) clip.length else 1,
    });
}

/// Changes block `i` of `e`'s track. Its index after, as blocks stay in order, or null.
pub fn setBlock(self: *Animation, e: Entity, i: usize, b: Block) ?usize {
    return self.putBlock(e, i, b);
}

pub fn removeBlock(self: *Animation, e: Entity, i: usize) void {
    var t = self.trackOf(e, self.allocator) orelse return;
    defer t.free(self.allocator);
    if (i >= t.blocks.len) return;
    var rest: std.ArrayList(Block) = .empty;
    defer rest.deinit(self.allocator);
    for (t.blocks, 0..) |b, k| if (k != i) rest.append(self.allocator, b) catch return;
    self.scene.set(Track, &self.tracks, e, .{ .blocks = rest.items, .solo = t.solo }) catch {};
}

/// Replaces block `replace`, or adds one, which takes over from a solo. Kept to the clock and in order.
fn putBlock(self: *Animation, e: Entity, replace: ?usize, block: Block) ?usize {
    var t = self.trackOf(e, self.allocator) orelse Track{};
    defer t.free(self.allocator);
    var list: std.ArrayList(Block) = .empty;
    defer list.deinit(self.allocator);
    list.appendSlice(self.allocator, t.blocks) catch return null;
    var b = block;
    b.start = @max(b.start, 0);
    b.duration = @max(b.duration, min_duration);
    b.trim = @max(b.trim, 0);
    if (replace) |i| {
        if (i >= list.items.len) return null;
        list.items[i] = b;
    } else list.append(self.allocator, b) catch return null;
    const Order = struct {
        fn less(_: void, x: Block, y: Block) bool {
            return x.start < y.start;
        }
    };
    std.mem.sort(Block, list.items, {}, Order.less);
    const solo = if (replace == null) null else t.solo;
    self.scene.set(Track, &self.tracks, e, .{ .blocks = list.items, .solo = solo }) catch return null;
    for (list.items, 0..) |x, k| if (x.eql(b)) return k;
    return null;
}

/// Shortest a block can be, in seconds
pub const min_duration = 0.05;

/// Plays `clip` on `e` from its start, looping, in place of its blocks till one's placed.
pub fn setSolo(self: *Animation, e: Entity, clip: Clip) void {
    self.setSoloAt(e, clip, core.timing.now());
}

fn setSoloAt(self: *Animation, e: Entity, clip: Clip, now: u64) void {
    self.putSolo(e, .{
        .clip = clip.id,
        .title = clip.title,
        .clip_length = clip.length,
        .loops = true,
        .clock = (Clock{}).played(true, now),
    });
}

/// Changes `e`'s solo, if it has one.
pub fn updateSolo(self: *Animation, e: Entity, solo: Solo) void {
    if (!self.hasSolo(e)) return;
    self.putSolo(e, solo);
}

/// Back to `e`'s blocks, or its own animation if it has none.
pub fn clearSolo(self: *Animation, e: Entity) void {
    var t = self.trackOf(e, self.allocator) orelse return;
    defer t.free(self.allocator);
    if (t.blocks.len == 0) return self.removeTrack(e);
    self.scene.set(Track, &self.tracks, e, .{ .blocks = t.blocks }) catch {};
}

pub fn hasSolo(self: *Animation, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    const got = v.get(Track, &self.tracks, e) orelse return false;
    return got.value.solo != null;
}

fn putSolo(self: *Animation, e: Entity, solo: Solo) void {
    var t = self.trackOf(e, self.allocator) orelse Track{};
    defer t.free(self.allocator);
    self.scene.set(Track, &self.tracks, e, .{ .blocks = t.blocks, .solo = solo }) catch {};
}

/// Where the engine samples `e` this frame, its clip into `a`, or null to animate it itself.
pub fn drive(self: *Animation, e: Entity, a: std.mem.Allocator) ?Drive {
    return self.driveAt(e, a, core.timing.now());
}

fn driveAt(self: *Animation, e: Entity, a: std.mem.Allocator, now: u64) ?Drive {
    const t = self.timeAt(now);
    const v = self.scene.view();
    defer v.end();
    const got = v.get(Track, &self.tracks, e) orelse return null;
    const track = got.value.*;
    if (track.solo) |x| return .{ .clip = a.dupe(u8, x.clip) catch return null, .time = x.at(now) };
    const i = track.blockAt(t) orelse return null;
    const b = track.blocks[i];
    return .{ .clip = a.dupe(u8, b.clip) catch return null, .time = b.at(t) };
}

/// Any character with clips placed, so the engine keeps handing them over.
pub fn any(self: *Animation) bool {
    const v = self.scene.view();
    defer v.end();
    var list: std.ArrayList(Entity) = .empty;
    defer list.deinit(self.allocator);
    v.with(Track, &self.tracks, self.allocator, &list) catch return self.tracks.count() > 0;
    for (list.items) |e| if (self.hasClipsIn(v, e)) return true;
    return false;
}

/// `e` has clips placed, so the game animates it in full.
pub fn hasClips(self: *Animation, e: Entity) bool {
    const v = self.scene.view();
    defer v.end();
    return self.hasClipsIn(v, e);
}

fn hasClipsIn(self: *Animation, v: Scene.View, e: Entity) bool {
    const got = v.get(Track, &self.tracks, e) orelse return false;
    return got.value.blocks.len > 0 or got.value.solo != null;
}

/// Every character with a track, into `out`.
pub fn tracked(self: *Animation, a: std.mem.Allocator, out: *std.ArrayList(Entity)) void {
    const v = self.scene.view();
    defer v.end();
    v.with(Track, &self.tracks, a, out) catch {};
}

const testing = std.testing;
const s_ns = std.time.ns_per_s;

const Rig = struct {
    scene: Scene = undefined,
    animation: Animation = undefined,

    fn init(r: *Rig) !void {
        try r.scene.init(testing.allocator);
        try r.animation.init(testing.allocator, &r.scene);
    }

    fn deinit(r: *Rig) void {
        r.animation.deinit();
        r.scene.deinit();
    }
};

test "the clock pauses, plays at its rate and seeks" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const a = &r.animation;
    try testing.expectEqual(0, a.timeAt(5 * s_ns));
    a.setPlayingAt(true, 10 * s_ns);
    try testing.expectApproxEqAbs(2, a.timeAt(12 * s_ns), 1e-9);
    a.setRateAt(0.5, 12 * s_ns);
    try testing.expectApproxEqAbs(3, a.timeAt(14 * s_ns), 1e-9);
    a.setPlayingAt(false, 14 * s_ns);
    try testing.expectApproxEqAbs(3, a.timeAt(100 * s_ns), 1e-9);
    a.seekAt(1, 100 * s_ns);
    try testing.expectEqual(1, a.timeAt(200 * s_ns));
}

test "a track plays the block over the clock, looped or held, and undoes" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const a = &r.animation;
    const e: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try testing.expect(a.driveAt(e, testing.allocator, s_ns) == null);
    a.addTrack(e);
    try testing.expect(!a.any());
    _ = a.place(e, .{ .id = "walk", .length = 2, .loops = true }, 1).?;
    const b = a.trackOf(e, testing.allocator).?;
    defer b.free(testing.allocator);
    var walk = b.blocks[0];
    walk.duration = 6;
    _ = a.setBlock(e, 0, walk).?;
    a.seekAt(4, s_ns);
    const got = a.driveAt(e, testing.allocator, s_ns).?;
    defer testing.allocator.free(got.clip);
    try testing.expectEqualStrings("walk", got.clip);
    try testing.expectApproxEqAbs(1, got.time, 1e-9);
    // Before it, and after it, it's the character's own
    a.seekAt(0.5, s_ns);
    try testing.expect(a.driveAt(e, testing.allocator, s_ns) == null);
    a.seekAt(7.5, s_ns);
    try testing.expect(a.driveAt(e, testing.allocator, s_ns) == null);
    const held: Block = .{ .clip = "", .clip_length = 2, .loops = false, .duration = 5 };
    try testing.expectEqual(2, held.at(4));
    try testing.expect(a.any());
    r.scene.undo.snapshot(&r.scene);
    a.removeTrack(e);
    r.scene.undo.snapshot(&r.scene);
    try testing.expect(!a.any() and !a.has(e));
    r.scene.undo.undo(&r.scene);
    try testing.expect(a.any());
}

test "blocks stay on the clock and in order, and the later of two overlapping plays" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const a = &r.animation;
    const e: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    try testing.expectEqual(0, a.place(e, .{ .id = "late", .length = 2 }, 3).?);
    try testing.expectEqual(0, a.place(e, .{ .id = "early", .length = 4 }, -2).?);
    const t = a.trackOf(e, testing.allocator).?;
    defer t.free(testing.allocator);
    try testing.expectEqual(0, t.blocks[0].start);
    try testing.expectEqual(1, t.blockAt(3.5).?);
    try testing.expectEqual(0, t.blockAt(1).?);
    a.removeBlock(e, 0);
    const after = a.trackOf(e, testing.allocator).?;
    defer after.free(testing.allocator);
    try testing.expectEqualStrings("late", after.blocks[0].clip);
}

test "a solo plays on its own clock over the blocks till one's placed" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const a = &r.animation;
    const e: Entity = .{ .owner = 1, .kind = .character, .id = 7 };
    _ = a.place(e, .{ .id = "walk", .length = 4 }, 0).?;
    a.setSoloAt(e, .{ .id = "idle", .length = 2 }, 10 * s_ns);
    const got = a.driveAt(e, testing.allocator, 13 * s_ns).?;
    defer testing.allocator.free(got.clip);
    try testing.expectEqualStrings("idle", got.clip);
    try testing.expectApproxEqAbs(1, got.time, 1e-9);
    var t = a.trackOf(e, testing.allocator).?;
    var solo = t.solo.?;
    solo.clock = solo.clock.played(false, 13 * s_ns).seeked(0.5, 13 * s_ns);
    a.updateSolo(e, solo);
    t.free(testing.allocator);
    const held = a.driveAt(e, testing.allocator, 99 * s_ns).?;
    defer testing.allocator.free(held.clip);
    try testing.expectEqual(0.5, held.time);
    // Removing a block keeps it; placing one takes over
    _ = a.place(e, .{ .id = "run", .length = 1 }, 5).?;
    try testing.expect(!a.hasSolo(e));
    a.setSoloAt(e, .{ .id = "idle", .length = 2 }, s_ns);
    a.removeBlock(e, 0);
    try testing.expect(a.hasSolo(e));
    a.clearSolo(e);
    try testing.expect(a.has(e) and !a.hasSolo(e));
    a.removeBlock(e, 0);
    a.setSoloAt(e, .{ .id = "idle", .length = 2 }, s_ns);
    a.clearSolo(e);
    try testing.expect(!a.has(e));
}

test "a clip placed starts where it's put, and the source goes with its owner" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const a = &r.animation;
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
    _ = a.place(e, list[1], 4).?;
    const d = a.trackOf(e, testing.allocator).?;
    defer d.free(testing.allocator);
    try testing.expectEqualStrings("jump", d.blocks[0].clip);
    try testing.expectEqual(0, d.blocks[0].at(4));
    a.removeOwner(41);
    try testing.expect(a.hasSource());
    a.removeOwner(42);
    try testing.expect(!a.hasSource() and engine.released);
}
