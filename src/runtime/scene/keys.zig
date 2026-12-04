//! Keys: an edit kind's values at times on the Studio's clock, a channel per thing keyed, like a
//! bone. Sampled each frame into edits, under the player's live ones. Undoable scene components.

const std = @import("std");
const math = @import("tuft_math");
const edits = @import("edits.zig");
const transform = @import("transform.zig");
const Table = @import("Table.zig").Table;
const Entity = @import("Table.zig").Entity;
const Scene = @import("Scene.zig");

const Quat = math.Quat;
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;
const Local = transform.Local;
const Mode = edits.Mode;

/// How it gets from a key to the next.
pub const Interp = enum(u8) {
    /// Eased through the keys around it
    smooth,
    linear,
    /// Holds till the next
    step,
};

/// Keys this close are at the same time, in seconds.
pub const same_time = 1e-4;

pub fn Key(comptime V: type) type {
    return struct { time: f64 = 0, value: V, interp: Interp = .smooth };
}

/// One thing's keys, by time.
pub fn Channel(comptime K: type) type {
    return struct {
        const Self = @This();
        pub const One = Key(K.Value);

        /// As an edit's: what it's within and on
        scope: []const u8 = "",
        key: []const u8 = "",
        mode: Mode = K.default_mode,
        keys: []const One = &.{},

        pub fn is(c: Self, scope: []const u8, key: []const u8) bool {
            return std.mem.eql(u8, c.scope, scope) and std.mem.eql(u8, c.key, key);
        }

        /// The key at `t`, if there's one.
        pub fn at(c: Self, t: f64) ?usize {
            for (c.keys, 0..) |k, i| if (@abs(k.time - t) <= same_time) return i;
            return null;
        }

        /// Its value at `t`: held before the first key and after the last.
        pub fn sample(c: Self, t: f64) ?K.Value {
            const ks = c.keys;
            if (ks.len == 0) return null;
            if (t <= ks[0].time) return ks[0].value;
            if (t >= ks[ks.len - 1].time) return ks[ks.len - 1].value;
            var i: usize = 0;
            while (i + 1 < ks.len and ks[i + 1].time <= t) i += 1;
            const a = ks[i];
            const b = ks[i + 1];
            const span = b.time - a.time;
            if (span <= 0) return b.value;
            const s: f32 = @floatCast((t - a.time) / span);
            return switch (a.interp) {
                .step => a.value,
                .linear => blend(K.Value, a.value, b.value, s),
                .smooth => smooth(K.Value, if (i > 0) ks[i - 1] else a, a, b, if (i + 2 < ks.len) ks[i + 2] else b, s),
            };
        }

        fn copy(c: Self, a: std.mem.Allocator) error{OutOfMemory}!Self {
            const scope = try a.dupe(u8, c.scope);
            errdefer a.free(scope);
            const key = try a.dupe(u8, c.key);
            errdefer a.free(key);
            return .{ .scope = scope, .key = key, .mode = c.mode, .keys = try a.dupe(One, c.keys) };
        }

        fn free(c: Self, a: std.mem.Allocator) void {
            a.free(c.scope);
            a.free(c.key);
            a.free(c.keys);
        }
    };
}

/// An entity's keys of `K`'s kind, a scene component.
pub fn Keyed(comptime K: type) type {
    return struct {
        const Self = @This();
        pub const Kind = K;
        pub const Chan = Channel(K);

        channels: []const Chan = &.{},

        pub fn find(v: *const Self, scope: []const u8, key: []const u8) ?Chan {
            for (v.channels) |c| if (c.is(scope, key)) return c;
            return null;
        }

        /// Every channel's value at `t`, as edits into `out`. Strings are the component's.
        pub fn sample(v: *const Self, t: f64, a: std.mem.Allocator, out: *std.ArrayList(edits.Edit(K))) error{OutOfMemory}!void {
            for (v.channels) |c| {
                const value = c.sample(t) orelse continue;
                try out.append(a, .{ .scope = c.scope, .key = c.key, .mode = c.mode, .value = value });
            }
        }

        pub fn copy(v: Self, a: std.mem.Allocator) error{OutOfMemory}!Self {
            const out = try a.alloc(Chan, v.channels.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |c| c.free(a);
                a.free(out);
            }
            for (v.channels, out) |c, *o| {
                o.* = try c.copy(a);
                done += 1;
            }
            return .{ .channels = out };
        }

        pub fn free(v: Self, a: std.mem.Allocator) void {
            for (v.channels) |c| c.free(a);
            a.free(v.channels);
        }

        pub fn eql(x: Self, y: Self) bool {
            if (x.channels.len != y.channels.len) return false;
            for (x.channels, y.channels) |a, b| {
                if (!a.is(b.scope, b.key) or a.mode != b.mode or a.keys.len != b.keys.len) return false;
                for (a.keys, b.keys) |ka, kb| if (!std.meta.eql(ka, kb)) return false;
            }
            return true;
        }

        pub fn summary(v: *const Self, buf: []u8) []const u8 {
            return std.fmt.bufPrint(buf, "{d} {s} keyed", .{ v.channels.len, K.noun }) catch buf;
        }
    };
}

/// Straight from `a` to `b`. A struct of these goes field by field.
fn blend(comptime V: type, a: V, b: V, s: f32) V {
    return switch (V) {
        f32 => math.lerp(a, b, s),
        Vec3 => a.lerp(b, s),
        Local => .{
            .rotation = a.rotation.slerp(b.rotation, s),
            .position = a.position.lerp(b.position, s),
            .scale = a.scale.lerp(b.scale, s),
        },
        View => blk: {
            const l = blend(Local, .of(a.world), .of(b.world), s);
            break :blk .{ .world = l.matrix(), .fov = if (a.fov > 0 and b.fov > 0) math.lerp(a.fov, b.fov, s) else a.fov };
        },
        else => blk: {
            var out: V = undefined;
            inline for (@typeInfo(V).@"struct".field_names) |n| @field(out, n) = blend(@FieldType(V, n), @field(a, n), @field(b, n), s);
            break :blk out;
        },
    };
}

const View = edits.View.Value;

/// Hermite from `a` to `b`, with tangents through the keys either side, scaled to each gap.
fn smooth(comptime V: type, before: Key(V), a: Key(V), b: Key(V), after: Key(V), s: f32) V {
    const gap: f32 = @floatCast(b.time - a.time);
    // Tangents over the gap's time, so uneven keys don't overshoot
    const ta: f32 = if (before.time < a.time) gap / @as(f32, @floatCast(b.time - before.time)) else 0;
    const tb: f32 = if (after.time > b.time) gap / @as(f32, @floatCast(after.time - a.time)) else 0;
    const s2 = s * s;
    const s3 = s2 * s;
    const h = [4]f32{ 2 * s3 - 3 * s2 + 1, s3 - 2 * s2 + s, -2 * s3 + 3 * s2, s3 - s2 };
    return between(V, before.value, a.value, b.value, after.value, ta, tb, h);
}

/// `p1` to `p2` eased, `p0` and `p3` the values either side. A struct of these goes field by field.
fn between(comptime V: type, p0: V, p1: V, p2: V, p3: V, ta: f32, tb: f32, h: [4]f32) V {
    return switch (V) {
        f32 => hermite(p0, p1, p2, p3, ta, tb, h),
        Vec3 => hermite3(p0, p1, p2, p3, ta, tb, h),
        Local => .{
            .rotation = smoothTurn(p0.rotation, p1.rotation, p2.rotation, p3.rotation, ta, tb, h),
            .position = hermite3(p0.position, p1.position, p2.position, p3.position, ta, tb, h),
            .scale = hermite3(p0.scale, p1.scale, p2.scale, p3.scale, ta, tb, h),
        },
        View => blk: {
            const l = between(Local, .of(p0.world), .of(p1.world), .of(p2.world), .of(p3.world), ta, tb, h);
            // 0 is the game's field of view, which can't be eased to
            const fov = if (p1.fov > 0 and p2.fov > 0)
                hermite(if (p0.fov > 0) p0.fov else p1.fov, p1.fov, p2.fov, if (p3.fov > 0) p3.fov else p2.fov, ta, tb, h)
            else
                p1.fov;
            break :blk .{ .world = l.matrix(), .fov = fov };
        },
        else => blk: {
            var out: V = undefined;
            inline for (@typeInfo(V).@"struct".field_names) |n| @field(out, n) = between(@FieldType(V, n), @field(p0, n), @field(p1, n), @field(p2, n), @field(p3, n), ta, tb, h);
            break :blk out;
        },
    };
}

fn hermite(p0: f32, p1: f32, p2: f32, p3: f32, ta: f32, tb: f32, h: [4]f32) f32 {
    const m1 = (p2 - p0) * ta;
    const m2 = (p3 - p1) * tb;
    return h[0] * p1 + h[1] * m1 + h[2] * p2 + h[3] * m2;
}

fn hermite3(p0: Vec3, p1: Vec3, p2: Vec3, p3: Vec3, ta: f32, tb: f32, h: [4]f32) Vec3 {
    return .init(hermite(p0.x, p1.x, p2.x, p3.x, ta, tb, h), hermite(p0.y, p1.y, p2.y, p3.y, ta, tb, h), hermite(p0.z, p1.z, p2.z, p3.z, ta, tb, h));
}

/// Per component, each on the same side as `p1`, then normalised. Close to squad for posing's turns.
fn smoothTurn(p0: Quat, p1: Quat, p2: Quat, p3: Quat, ta: f32, tb: f32, h: [4]f32) Quat {
    const q0 = sameSide(p1, p0);
    const q2 = sameSide(p1, p2);
    const q3 = sameSide(q2, p3);
    const out: Quat = .init(
        hermite(q0.x, p1.x, q2.x, q3.x, ta, tb, h),
        hermite(q0.y, p1.y, q2.y, q3.y, ta, tb, h),
        hermite(q0.z, p1.z, q2.z, q3.z, ta, tb, h),
        hermite(q0.w, p1.w, q2.w, q3.w, ta, tb, h),
    );
    return out.normalize();
}

fn sameSide(ref: Quat, q: Quat) Quat {
    return if (ref.dot(q) < 0) .init(-q.x, -q.y, -q.z, -q.w) else q;
}

/// `e`'s keys of `K`'s kind, copied into `a`, if it has any.
pub fn get(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, a: std.mem.Allocator) ?Keyed(K) {
    const v = s.view();
    defer v.end();
    const got = v.get(Keyed(K), t, e) orelse return null;
    return got.value.copy(a) catch null;
}

/// Changes `e`'s channels through `f` on a copy, then keeps what's left. Empty channels go.
pub fn update(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, ctx: anytype, comptime f: fn (@TypeOf(ctx), std.mem.Allocator, *std.ArrayList(Channel(K))) error{OutOfMemory}!void) void {
    var arena: std.heap.ArenaAllocator = .init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(Channel(K)) = .empty;
    {
        const v = s.view();
        defer v.end();
        if (v.get(Keyed(K), t, e)) |got| for (got.value.channels) |c| {
            list.append(a, c.copy(a) catch return) catch return;
        };
    }
    f(ctx, a, &list) catch return;
    var i: usize = 0;
    while (i < list.items.len) {
        if (list.items[i].keys.len == 0) _ = list.orderedRemove(i) else i += 1;
    }
    if (list.items.len == 0) return s.clear(Keyed(K), t, e);
    s.set(Keyed(K), t, e, .{ .channels = list.items }) catch {};
}

/// Takes the channel for `key` in `scope` off, keys and all.
pub fn removeChannel(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, scope: []const u8, key: []const u8) void {
    const Drop = struct {
        scope: []const u8,
        key: []const u8,
        fn f(p: @This(), _: std.mem.Allocator, list: *std.ArrayList(Channel(K))) error{OutOfMemory}!void {
            for (list.items) |*c| if (c.is(p.scope, p.key)) {
                c.keys = &.{};
            };
        }
    };
    update(K, s, t, e, Drop{ .scope = scope, .key = key }, Drop.f);
}

/// Keys `value` at `time` on `key` in `scope`, replacing one there. A channel takes the mode of its latest key.
pub fn set(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, scope: []const u8, key: []const u8, time: f64, value: K.Value, mode: Mode) void {
    const Set = struct {
        scope: []const u8,
        key: []const u8,
        time: f64,
        value: K.Value,
        mode: Mode,
        fn f(p: @This(), a: std.mem.Allocator, list: *std.ArrayList(Channel(K))) error{OutOfMemory}!void {
            const c = for (list.items) |*c| {
                if (c.is(p.scope, p.key)) break c;
            } else blk: {
                try list.append(a, .{ .scope = p.scope, .key = p.key, .mode = p.mode, .keys = &.{} });
                break :blk &list.items[list.items.len - 1];
            };
            var keys: std.ArrayList(Key(K.Value)) = .empty;
            try keys.appendSlice(a, c.keys);
            const interp: Interp = if (c.at(p.time)) |i| keys.items[i].interp else .smooth;
            if (c.at(p.time)) |i| _ = keys.orderedRemove(i);
            const where = for (keys.items, 0..) |k, i| {
                if (k.time > p.time) break i;
            } else keys.items.len;
            try keys.insert(a, where, .{ .time = p.time, .value = p.value, .interp = interp });
            c.keys = keys.items;
            c.mode = p.mode;
        }
    };
    update(K, s, t, e, Set{ .scope = scope, .key = key, .time = time, .value = value, .mode = mode }, Set.f);
}

/// Takes the key at `time` off `key` in `scope`, or off every channel for a null `key`.
pub fn remove(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, scope: []const u8, key: ?[]const u8, time: f64) void {
    const Remove = struct {
        scope: []const u8,
        key: ?[]const u8,
        time: f64,
        fn f(p: @This(), a: std.mem.Allocator, list: *std.ArrayList(Channel(K))) error{OutOfMemory}!void {
            for (list.items) |*c| {
                if (p.key) |k| if (!c.is(p.scope, k)) continue;
                const i = c.at(p.time) orelse continue;
                var keys: std.ArrayList(Key(K.Value)) = .empty;
                try keys.appendSlice(a, c.keys);
                _ = keys.orderedRemove(i);
                c.keys = keys.items;
            }
        }
    };
    update(K, s, t, e, Remove{ .scope = scope, .key = key, .time = time }, Remove.f);
}

/// Every key at `from` on every channel moved to `to`, replacing any there.
pub fn move(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, from: f64, to: f64) void {
    const Move = struct {
        from: f64,
        to: f64,
        fn f(p: @This(), a: std.mem.Allocator, list: *std.ArrayList(Channel(K))) error{OutOfMemory}!void {
            for (list.items) |*c| {
                const i = c.at(p.from) orelse continue;
                var moved = c.keys[i];
                moved.time = p.to;
                var keys: std.ArrayList(Key(K.Value)) = .empty;
                for (c.keys, 0..) |k, j| if (j != i and @abs(k.time - p.to) > same_time) try keys.append(a, k);
                const where = for (keys.items, 0..) |k, j| {
                    if (k.time > p.to) break j;
                } else keys.items.len;
                try keys.insert(a, where, moved);
                c.keys = keys.items;
            }
        }
    };
    update(K, s, t, e, Move{ .from = from, .to = @max(to, 0) }, Move.f);
}

/// Every key at `time`'s interpolation to the next.
pub fn setInterp(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, time: f64, interp: Interp) void {
    const SetInterp = struct {
        time: f64,
        interp: Interp,
        fn f(p: @This(), a: std.mem.Allocator, list: *std.ArrayList(Channel(K))) error{OutOfMemory}!void {
            for (list.items) |*c| {
                const i = c.at(p.time) orelse continue;
                const keys = try a.dupe(Key(K.Value), c.keys);
                keys[i].interp = p.interp;
                c.keys = keys;
            }
        }
    };
    update(K, s, t, e, SetInterp{ .time = time, .interp = interp }, SetInterp.f);
}

/// The times `e` has keys at, on any channel, into `out`, sorted, once each.
pub fn times(comptime K: type, s: *Scene, t: *Table(Keyed(K)), e: Entity, a: std.mem.Allocator, out: *std.ArrayList(f64)) error{OutOfMemory}!void {
    const v = s.view();
    defer v.end();
    const got = v.get(Keyed(K), t, e) orelse return;
    for (got.value.channels) |c| for (c.keys) |k| try addTime(a, out, k.time);
}

/// `time` into `out`, sorted, unless one's that close already.
pub fn addTime(a: std.mem.Allocator, out: *std.ArrayList(f64), time: f64) error{OutOfMemory}!void {
    const where = for (out.items, 0..) |x, i| {
        if (@abs(x - time) <= same_time) return;
        if (x > time) break i;
    } else out.items.len;
    try out.insert(a, where, time);
}

const testing = std.testing;
const Bones = Keyed(edits.Transform);
const Weights = Keyed(edits.Weight);

const Rig = struct {
    scene: Scene = undefined,
    bones: Table(Bones) = undefined,
    weights: Table(Weights) = undefined,

    fn init(r: *Rig) !void {
        try r.scene.init(testing.allocator);
        r.bones = .init(testing.allocator);
        r.weights = .init(testing.allocator);
        r.bones.undoable = true;
        try r.scene.add(Bones, &r.bones);
        try r.scene.add(Weights, &r.weights);
    }

    fn deinit(r: *Rig) void {
        r.scene.drop(&r.bones);
        r.scene.drop(&r.weights);
        r.bones.deinit();
        r.weights.deinit();
        r.scene.deinit();
    }
};

const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };

test "keys sample held at the ends, eased between, and stepped or straight when asked" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    set(edits.Weight, &r.scene, &r.weights, kai, "Face", "blink", 1, 0, .absolute);
    set(edits.Weight, &r.scene, &r.weights, kai, "Face", "blink", 3, 1, .absolute);
    const k = get(edits.Weight, &r.scene, &r.weights, kai, testing.allocator).?;
    defer k.free(testing.allocator);
    const c = k.find("Face", "blink").?;
    try testing.expectEqual(0, c.sample(0).?);
    try testing.expectEqual(1, c.sample(9).?);
    // Two keys ease in and out, so it's halfway at the middle and slower near the ends
    try testing.expectApproxEqAbs(0.5, c.sample(2).?, 1e-5);
    try testing.expect(c.sample(1.2).? < 0.1);
    setInterp(edits.Weight, &r.scene, &r.weights, kai, 1, .step);
    const stepped = get(edits.Weight, &r.scene, &r.weights, kai, testing.allocator).?;
    defer stepped.free(testing.allocator);
    try testing.expectEqual(0, stepped.find("Face", "blink").?.sample(2.9).?);
}

test "keys replace at the same time, stay in order, move, come off, and undo" {
    var r: Rig = .{};
    try r.init();
    defer r.deinit();
    const turn: Local = .{ .rotation = Quat.fromAxisAngle(.init(0, 0, 1), 1) };
    set(edits.Transform, &r.scene, &r.bones, kai, "", "arm", 2, turn, .relative);
    set(edits.Transform, &r.scene, &r.bones, kai, "", "arm", 0, .{}, .relative);
    set(edits.Transform, &r.scene, &r.bones, kai, "", "arm", 2, .{ .position = .init(1, 0, 0) }, .relative);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const k = get(edits.Transform, &r.scene, &r.bones, kai, a).?;
    const c = k.find("", "arm").?;
    try testing.expectEqual(2, c.keys.len);
    try testing.expectEqual(0, c.keys[0].time);
    try testing.expectEqual(1, c.keys[1].value.position.x);
    var sampled: std.ArrayList(edits.Edit(edits.Transform)) = .empty;
    try k.sample(1, a, &sampled);
    try testing.expectApproxEqAbs(0.5, sampled.items[0].value.position.x, 1e-5);

    r.scene.undo.snapshot(&r.scene);
    move(edits.Transform, &r.scene, &r.bones, kai, 2, 4);
    var at: std.ArrayList(f64) = .empty;
    try times(edits.Transform, &r.scene, &r.bones, kai, a, &at);
    try testing.expectEqualSlices(f64, &.{ 0, 4 }, at.items);
    remove(edits.Transform, &r.scene, &r.bones, kai, "", null, 0);
    remove(edits.Transform, &r.scene, &r.bones, kai, "", null, 4);
    r.scene.undo.snapshot(&r.scene);
    try testing.expect(get(edits.Transform, &r.scene, &r.bones, kai, a) == null);
    r.scene.undo.undo(&r.scene);
    try testing.expect(get(edits.Transform, &r.scene, &r.bones, kai, a) != null);
}

test "views ease where they are, their turn and field of view, holding the game's" {
    const K = Key(View);
    const turn = Quat.fromAxisAngle(.init(0, 1, 0), 1);
    const ks = [_]K{
        .{ .time = 0, .value = .{ .world = .identity, .fov = 1 }, .interp = .linear },
        .{ .time = 2, .value = .{ .world = Mat4.transform(.init(4, 0, 0), turn, .one), .fov = 0.5 }, .interp = .linear },
        .{ .time = 4, .value = .{ .world = .identity, .fov = 0 } },
    };
    const c: Channel(edits.View) = .{ .keys = &ks };
    const at2 = c.sample(2).?;
    try testing.expect(at2.world.getTranslation().approxEql(.init(4, 0, 0), 1e-4));
    try testing.expectApproxEqAbs(0.5, at2.fov, 1e-5);
    const mid = c.sample(1).?;
    try testing.expectApproxEqAbs(2, mid.world.getTranslation().x, 1e-4);
    try testing.expectApproxEqAbs(0.75, mid.fov, 1e-5);
    // Toward the game's, it holds its own
    try testing.expectApproxEqAbs(0.5, c.sample(3).?.fov, 1e-5);
    try testing.expect(c.sample(3).?.world.rotation().approxEql(turn.slerp(.identity, 0.5), 1e-4));
}

test "smooth turns pass through their keys" {
    const K = Key(Local);
    const q = [_]Quat{ .identity, Quat.fromAxisAngle(.init(0, 1, 0), 1), Quat.fromAxisAngle(.init(0, 1, 0), 2) };
    const ks = [_]K{ .{ .time = 0, .value = .{ .rotation = q[0] } }, .{ .time = 1, .value = .{ .rotation = q[1] } }, .{ .time = 3, .value = .{ .rotation = q[2] } } };
    const c: Channel(edits.Transform) = .{ .keys = &ks };
    try testing.expect(c.sample(1).?.rotation.approxEql(q[1], 1e-5));
    const mid = c.sample(2).?.rotation;
    try testing.expectApproxEqAbs(1, mid.length(), 1e-5);
}
