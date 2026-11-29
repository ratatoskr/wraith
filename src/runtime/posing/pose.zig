//! Putting edits on a skeleton: each bone's change, in its own axes, carried down to the bones under
//! it. Plain functions, so they're easy to test.

const std = @import("std");
const math = @import("tuft_math");
const transform = @import("../scene/transform.zig");

const Mat4 = math.Mat4;

/// A bone's edit, found in this frame's skeleton.
pub const Placed = struct {
    bone: u32,
    matrix: Mat4,

    fn lessThan(_: void, a: Placed, b: Placed) bool {
        return a.bone < b.bone;
    }
};

/// Puts each edit on its bone and everything under it. `parents` must come before their children.
/// `inside` is room for a flag a bone.
pub fn apply(parents: []const i32, world: []Mat4, edits: []Placed, inside: []bool) void {
    std.mem.sort(Placed, edits, {}, Placed.lessThan);
    const n = @min(parents.len, world.len, inside.len);
    for (edits) |e| {
        const b = e.bone;
        if (b >= n) continue;
        const undo = world[b].inverse() orelse continue;
        // Into the bone's space, changed there, then back out
        const change = undo.mul(e.matrix).mul(world[b]);
        for (b..n) |j| {
            const p = parents[j];
            inside[j] = j == b or (p >= b and p < j and inside[@intCast(p)]);
            if (inside[j]) world[j] = world[j].mul(change);
        }
    }
}

/// A shape's name after the last dot, so `Face.blink` and `Lashes.blink` match.
pub fn shapeKey(name: []const u8) []const u8 {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    return if (dot + 1 < name.len) name[dot + 1 ..] else name;
}

/// Closer than this is the same, since a saved pose comes back with float noise.
pub const same_weight = 1e-3;
const same_distance = 1e-4;
const same_turn = 1e-5;

/// Near enough no change that it's left to its animation.
pub fn nearlyNothing(l: transform.Local) bool {
    const r = l.rotation;
    return l.position.length() <= same_distance and @abs(r.x) <= same_turn and @abs(r.y) <= same_turn and @abs(r.z) <= same_turn and
        l.scale.approxEql(.one, same_distance);
}

/// No turn, move or scale at all.
pub fn isNothing(l: transform.Local) bool {
    const r = l.rotation;
    return r.x == 0 and r.y == 0 and r.z == 0 and std.meta.eql(l.position, math.Vec3.zero) and std.meta.eql(l.scale, math.Vec3.one);
}

const testing = std.testing;
const euler = transform.euler;

fn at(x: f32, y: f32, z: f32) Mat4 {
    return .translation(.init(x, y, z));
}

test "turning a bone swings its children round it" {
    // An arm along x: shoulder at 0, elbow at 1, hand at 2
    const parents = [_]i32{ -1, 0, 1 };
    var world = [_]Mat4{ at(0, 0, 0), at(1, 0, 0), at(2, 0, 0) };
    var edits = [_]Placed{.{ .bone = 1, .matrix = .transform(.zero, euler(.init(0, 0, 90)), .one) }};
    var inside: [parents.len]bool = undefined;
    apply(&parents, &world, &edits, &inside);
    try testing.expect(world[0].getTranslation().approxEql(.init(0, 0, 0), 1e-5));
    try testing.expect(world[1].getTranslation().approxEql(.init(1, 0, 0), 1e-5));
    // 90 degrees round z takes x onto y
    try testing.expect(world[2].getTranslation().approxEql(.init(1, 1, 0), 1e-5));
}

test "a parent's edit goes on before its child's" {
    const parents = [_]i32{ -1, 0, 1, 0 };
    var world = [_]Mat4{ at(0, 0, 0), at(1, 0, 0), at(2, 0, 0), at(0, 5, 0) };
    // Given child first, it still turns the shoulder first, then bends the elbow in its turned axes
    var edits = [_]Placed{
        .{ .bone = 1, .matrix = .transform(.zero, euler(.init(0, 0, 90)), .one) },
        .{ .bone = 0, .matrix = .transform(.zero, euler(.init(0, 0, 90)), .one) },
    };
    var inside: [parents.len]bool = undefined;
    apply(&parents, &world, &edits, &inside);
    try testing.expect(world[1].getTranslation().approxEql(.init(0, 1, 0), 1e-5));
    try testing.expect(world[2].getTranslation().approxEql(.init(-1, 1, 0), 1e-5));
    // Not under the elbow, so only the shoulder's turn moves it
    try testing.expect(world[3].getTranslation().approxEql(.init(-5, 0, 0), 1e-5));
}

test "no turn, move or scale is nothing" {
    var l: transform.Local = .{};
    try testing.expect(isNothing(l));
    l.rotation = euler(.zero);
    try testing.expect(isNothing(l));
    l.rotation = euler(.init(0, 0, 1));
    try testing.expect(!isNothing(l));
}

test "a shape's key is what's after its last dot" {
    try testing.expectEqualStrings("blink", shapeKey("Face_BS.blink"));
    try testing.expectEqualStrings("blink", shapeKey("blink"));
    try testing.expectEqualStrings("odd.", shapeKey("odd."));
}
