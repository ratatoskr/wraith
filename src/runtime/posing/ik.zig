//! Wraith's own IK solvers: each turns a chain, root first, so its tip reaches a target, in the
//! character's space. What hangs off follows later.

const std = @import("std");
const math = @import("tuft_math");

const Mat4 = math.Mat4;
const Vec3 = math.Vec3;
const Quat = math.Quat;

/// Longer chains are cut to this.
pub const max_bones = 64;

pub const Request = struct {
    target: Vec3,
    /// Where a bend points, for solvers that take one
    pole: ?Vec3 = null,
    iterations: u32 = 16,
    tolerance: f32 = 1e-3,
    /// The chain's settings, its solver's to read
    options: []const u8 = "",
};

pub const Solve = *const fn (req: *const Request, chain: []Mat4) void;

pub const Builtin = struct {
    id: []const u8,
    title: []const u8,
    help: []const u8,
    min_bones: u32,
    /// 0 for no most
    max_bones: u32,
    pole: bool,
    /// How many a new chain has
    default_bones: u32,
    solve: Solve,
};

pub const builtins = [_]Builtin{
    .{ .id = "wraith.two_bone", .title = "Two bone", .help = "Arms and legs: exact, bending toward the pole.", .min_bones = 3, .max_bones = 3, .pole = true, .default_bones = 3, .solve = twoBone },
    .{ .id = "wraith.ccd", .title = "CCD", .help = "Any length, like tails and spines. Turns each bone toward the target from the tip down.", .min_bones = 2, .max_bones = 0, .pole = false, .default_bones = 3, .solve = ccd },
    .{ .id = "wraith.fabrik", .title = "FABRIK", .help = "Any length, bending more evenly than CCD.", .min_bones = 2, .max_bones = 0, .pole = false, .default_bones = 3, .solve = fabrik },
    .{ .id = "wraith.look_at", .title = "Look at", .help = "Turns one bone to point at the target, like a head or an eye.", .min_bones = 1, .max_bones = 1, .pole = false, .default_bones = 1, .solve = lookAt },
};

const tiny = 1e-6;

fn pos(chain: []const Mat4, i: usize) Vec3 {
    return chain[i].getTranslation();
}

/// Turns `chain[from..]` by `q`, in the character's axes, round `chain[from]`.
pub fn turnAt(chain: []Mat4, from: usize, q: Quat) void {
    const p = pos(chain, from);
    const m = Mat4.translation(p.neg()).mul(q.toMat4()).mul(Mat4.translation(p));
    for (chain[from..]) |*c| c.* = c.mul(m);
}

/// Turns `chain[from..]` round `chain[from]` so `dir` points along `to`. Nothing for a zero either.
fn turnToward(chain: []Mat4, from: usize, dir: Vec3, to: Vec3) void {
    if (dir.lengthSq() < tiny or to.lengthSq() < tiny) return;
    turnAt(chain, from, .between(dir, to));
}

/// Any direction at right angles to `v`.
fn anyPerpendicular(v: Vec3) Vec3 {
    const c = Vec3.unit_x.cross(v);
    return if (c.lengthSq() > tiny) c.normalize() else Vec3.unit_y.cross(v).normalize();
}

fn clampedAcos(x: f32) f32 {
    return std.math.acos(std.math.clamp(x, -1, 1));
}

/// Root, middle and tip: bends the middle in its own plane to the reach needed, swings the root to the
/// target, then turns the whole limb round that line so the middle points at the pole.
fn twoBone(req: *const Request, chain: []Mat4) void {
    if (chain.len != 3) return;
    const a = pos(chain, 0);
    const b = pos(chain, 1);
    const c = pos(chain, 2);
    const la = b.distance(a);
    const lb = c.distance(b);
    if (la < tiny or lb < tiny or req.target.distance(a) < tiny) return;
    const reach = std.math.clamp(req.target.distance(a), @abs(la - lb) + 1e-4, la + lb - 1e-4);
    // The middle's inside angle for that reach
    const want = clampedAcos((la * la + lb * lb - reach * reach) / (2 * la * lb));
    const u = a.sub(b).normalize();
    const w = c.sub(b).normalize();
    // At right angles to `u` in the bend's plane, on the side it bends now, else toward the pole
    var v = w.sub(u.scale(w.dot(u)));
    if (v.lengthSq() < tiny) {
        const away = if (req.pole) |p| b.sub(p) else Vec3.zero;
        v = away.sub(u.scale(away.dot(u)));
        if (v.lengthSq() < tiny) v = anyPerpendicular(u);
    }
    v = v.normalize();
    turnToward(chain, 1, w, u.scale(@cos(want)).add(v.scale(@sin(want))));
    turnToward(chain, 0, pos(chain, 2).sub(a), req.target.sub(a));
    const pole = req.pole orelse return;
    // Round the root-to-target line, the middle toward the pole
    const axis = req.target.sub(a).normalize();
    const mid = pos(chain, 1).sub(a);
    const toward = pole.sub(a);
    const from = mid.sub(axis.scale(mid.dot(axis)));
    const to = toward.sub(axis.scale(toward.dot(axis)));
    if (from.lengthSq() < tiny or to.lengthSq() < tiny) return;
    // Round that line itself, as the short way between them is any way when they're opposite
    turnAt(chain, 0, .fromAxisAngle(axis, std.math.atan2(axis.dot(from.cross(to)), from.dot(to))));
}

/// From the bone above the tip back to the root, each turned to put the tip on the line to the target.
fn ccd(req: *const Request, chain: []Mat4) void {
    const n = chain.len;
    if (n < 2) return;
    for (0..@max(req.iterations, 1)) |_| {
        if (pos(chain, n - 1).distance(req.target) <= req.tolerance) return;
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            const p = pos(chain, i);
            turnToward(chain, i, pos(chain, n - 1).sub(p), req.target.sub(p));
        }
    }
}

/// Joints moved to the target and back to the root, keeping their lengths, then bones turned to them.
fn fabrik(req: *const Request, chain: []Mat4) void {
    const n = chain.len;
    if (n < 2 or n > max_bones) return;
    var p: [max_bones]Vec3 = undefined;
    var len: [max_bones]f32 = undefined;
    var total: f32 = 0;
    for (0..n) |i| p[i] = pos(chain, i);
    for (0..n - 1) |i| {
        len[i] = p[i + 1].distance(p[i]);
        total += len[i];
    }
    const root = p[0];
    if (req.target.distance(root) >= total) {
        // Out of reach, so straight at it
        for (0..n - 1) |i| p[i + 1] = p[i].add(towards(p[i], req.target, p[i + 1]).scale(len[i]));
    } else for (0..@max(req.iterations, 1)) |_| {
        if (p[n - 1].distance(req.target) <= req.tolerance) break;
        p[n - 1] = req.target;
        var i = n - 1;
        while (i > 0) {
            i -= 1;
            p[i] = p[i + 1].add(towards(p[i + 1], p[i], p[i]).scale(len[i]));
        }
        p[0] = root;
        for (0..n - 1) |j| p[j + 1] = p[j].add(towards(p[j], p[j + 1], p[j + 1]).scale(len[j]));
    }
    for (0..n - 1) |i| {
        const from = pos(chain, i);
        turnToward(chain, i, pos(chain, i + 1).sub(from), p[i + 1].sub(from));
    }
}

/// The way from `from` to `to`, or to `fallback` when they're the same place.
fn towards(from: Vec3, to: Vec3, fallback: Vec3) Vec3 {
    const d = to.sub(from);
    if (d.lengthSq() > tiny) return d.normalize();
    const f = fallback.sub(from);
    return if (f.lengthSq() > tiny) f.normalize() else Vec3.unit_x;
}

/// One bone, its `options` axis, like `+x`, pointed at the target.
fn lookAt(req: *const Request, chain: []Mat4) void {
    if (chain.len < 1) return;
    const last = chain.len - 1;
    turnToward(chain, last, chain[last].transformDir(axisOf(req.options)), req.target.sub(pos(chain, last)));
}

pub const axes = [_][]const u8{ "+x", "-x", "+y", "-y", "+z", "-z" };

/// `+x` and the like, else `+x`.
pub fn axisOf(options: []const u8) Vec3 {
    const t = std.mem.trim(u8, options, " ");
    if (t.len != 2) return Vec3.unit_x;
    const sign: f32 = if (t[0] == '-') -1 else 1;
    const v: Vec3 = switch (t[1]) {
        'y' => Vec3.unit_y,
        'z' => Vec3.unit_z,
        else => Vec3.unit_x,
    };
    return v.scale(sign);
}

/// The axis, of `axes`, that points most along `dir`, which is in the bone's own axes.
pub fn nearestAxis(dir: Vec3) []const u8 {
    const ax = @abs(dir.x);
    const ay = @abs(dir.y);
    const az = @abs(dir.z);
    if (ax >= ay and ax >= az) return if (dir.x >= 0) axes[0] else axes[1];
    if (ay >= az) return if (dir.y >= 0) axes[2] else axes[3];
    return if (dir.z >= 0) axes[4] else axes[5];
}

pub fn builtin(id: []const u8) ?*const Builtin {
    for (&builtins) |*b| if (std.mem.eql(u8, b.id, id)) return b;
    return null;
}

const testing = std.testing;

fn at(x: f32, y: f32, z: f32) Mat4 {
    return .translation(.init(x, y, z));
}

/// An arm along x: shoulder, elbow, hand, a little bent up at the elbow.
fn arm() [3]Mat4 {
    return .{ at(0, 0, 0), at(1, 0, 0), at(1.99, 0.1, 0) };
}

fn lengthsKept(before: []const Mat4, after: []const Mat4) !void {
    for (1..before.len) |i| {
        try testing.expectApproxEqAbs(pos(before, i).distance(pos(before, i - 1)), pos(after, i).distance(pos(after, i - 1)), 1e-4);
    }
    // The root stays put
    try testing.expect(pos(after, 0).approxEql(pos(before, 0), 1e-5));
}

test "two bone reaches the target, keeps its lengths, and bends toward the pole" {
    // A target in the pole's plane, where the limb has to swing right round to it
    for ([_][2]Vec3{ .{ .init(1, 1, 0.5), .init(0, 1, 0) }, .{ .init(1, 1, 0.5), .init(0, -1, 0) }, .{ .init(1, 1, 0.5), .init(0, 0, 1) }, .{ .init(1, 1, 0), .init(0, 1, 0) } }) |tp| {
        const pole = tp[1];
        const before = arm();
        var chain = before;
        const req: Request = .{ .target = tp[0], .pole = pole };
        twoBone(&req, &chain);
        try testing.expect(pos(&chain, 2).approxEql(req.target, 1e-3));
        try lengthsKept(&before, &chain);
        // The elbow's on the pole's side of the shoulder-to-target line
        const axis = req.target.normalize();
        const elbow = pos(&chain, 1);
        const off = elbow.sub(axis.scale(elbow.dot(axis)));
        const toward = pole.sub(axis.scale(pole.dot(axis)));
        try testing.expect(off.dot(toward) > 0);
    }
}

test "two bone out of reach points straight at it" {
    const before = arm();
    var chain = before;
    const req: Request = .{ .target = .init(0, 10, 0) };
    twoBone(&req, &chain);
    try lengthsKept(&before, &chain);
    try testing.expect(pos(&chain, 2).normalize().approxEql(.init(0, 1, 0), 1e-2));
}

test "ccd and fabrik reach a target in range with any length" {
    inline for (.{ ccd, fabrik }) |solve| {
        const before = [_]Mat4{ at(0, 0, 0), at(1, 0, 0), at(2, 0, 0), at(3, 0, 0), at(4, 0, 0) };
        var chain = before;
        const req: Request = .{ .target = .init(1, 2, 1), .iterations = 64, .tolerance = 1e-3 };
        solve(&req, &chain);
        try testing.expect(pos(&chain, 4).distance(req.target) < 1e-2);
        try lengthsKept(&before, &chain);
    }
}

test "look at points the bone's axis at the target" {
    var chain = [_]Mat4{Mat4.transform(.init(1, 1, 1), Quat.fromAxisAngle(Vec3.unit_z, 0.4), .one)};
    const req: Request = .{ .target = .init(1, 5, 1), .options = "-x" };
    lookAt(&req, &chain);
    try testing.expect(chain[0].transformDir(.init(-1, 0, 0)).approxEql(.init(0, 1, 0), 1e-4));
    try testing.expect(pos(&chain, 0).approxEql(.init(1, 1, 1), 1e-5));
    try testing.expectEqualStrings("-y", nearestAxis(.init(0.1, -0.9, 0.2)));
}

test "a turned bone keeps its scale" {
    var chain = [_]Mat4{ Mat4.transform(.zero, .identity, .init(2, 2, 2)), Mat4.transform(.init(1, 0, 0), .identity, .init(2, 2, 2)) };
    const req: Request = .{ .target = .init(0, 1, 0) };
    ccd(&req, &chain);
    try testing.expectApproxEqAbs(2, chain[1].row(0).xyz().length(), 1e-4);
}
