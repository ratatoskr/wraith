//! The `Posing` area: plugins handing over bones and weights each frame. Posing lease holder only.

const std = @import("std");

const api = @import("wraith_api");
const math = @import("tuft_math");

const Loaded = @import("../PluginLoader.zig").Loaded;
const leases = @import("leases.zig");
const camera_area = @import("camera_area.zig");
const scene_area = @import("scene_area.zig");
const animation_area = @import("animation_area.zig");
const PosingSystem = @import("../posing/Posing.zig");
const Scene = @import("../scene/Scene.zig");
const Entity = Scene.Entity;
const Solvers = PosingSystem.Solvers;
const ik = @import("../posing/ik.zig");
const OnGone = @import("Owned.zig").OnGone;
const Owner = @import("tuft_event").Owner;
const core = @import("wraith_core");
const sal = @import("salamander_runtime");

const W = api.wraith;
pub const Area = W.Posing;

/// The one posing system, on the scene. Null till `start`.
pub var posing: ?*PosingSystem = null;

/// After the scene starts.
pub fn start(allocator: std.mem.Allocator) error{OutOfMemory}!void {
    const s = scene_area.scene orelse return;
    const p = try allocator.create(PosingSystem);
    errdefer allocator.destroy(p);
    try p.init(allocator, s);
    p.clock = clock;
    posing = p;
}

/// The Studio's clock, for keys.
fn clock() f64 {
    const a = animation_area.animation orelse return 0;
    return a.time();
}

/// Before the scene stops, once nothing poses through it.
pub fn stop(allocator: std.mem.Allocator) void {
    const p = posing orelse return;
    posing = null;
    p.deinit();
    allocator.destroy(p);
}

/// Null for a kind from a newer API this Wraith doesn't know.
fn entityOf(loaded: *Loaded, id: W.Scene.Id) ?Entity {
    const kind: Scene.Kind = switch (id.kind) {
        _ => return null,
        inline else => |k| @field(Scene.Kind, @tagName(k)),
    };
    return .{ .owner = @intFromPtr(&loaded.owner), .kind = kind, .id = id.key };
}

const gpa = core.heap.main;

var cleanup: OnGone(.closing, ownerGone) = .{};

fn ownerGone(owner: *Owner) void {
    const p = posing orelse return;
    p.solvers.removeOwner(@intFromPtr(owner));
}

/// `plugin.id`, as chains name a plugin's solver.
fn fullId(buf: []u8, loaded: *Loaded, id: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}.{s}", .{ loaded.name, id }) catch null;
}

/// A plugin's solver, called through its callbacks under the solvers' lock, so one call at a time.
const PluginSolver = struct {
    solve: W.Ik.Solve,
    options: ?W.Ik.DrawOptions,
    names: std.ArrayList(sal.String) = .empty,

    fn solveFn(ctx: *anyopaque, req: *const ik.Request, names: []const []const u8, chain: []math.Mat4) void {
        const self: *PluginSolver = @ptrCast(@alignCast(ctx));
        self.names.resize(gpa, names.len) catch return;
        for (names, self.names.items) |n, *o| o.* = .init(n);
        const got = self.solve.invoke(.{.{
            .chain = .init(chain),
            .bones = .init(self.names.items),
            .target = req.target,
            .has_pole = req.pole != null,
            .pole = req.pole orelse .zero,
            .iterations = req.iterations,
            .tolerance = req.tolerance,
            .options = .init(req.options),
        }});
        const out = got;
        // Empty leaves it, and the wrong length's ignored
        if (out.len == chain.len) @memcpy(chain, out);
    }

    fn drawFn(ctx: *anyopaque, options: []const u8) []const u8 {
        const self: *PluginSolver = @ptrCast(@alignCast(ctx));
        const f = self.options orelse return options;
        return f.invoke(.{options});
    }

    fn releaseFn(ctx: *anyopaque) void {
        const self: *PluginSolver = @ptrCast(@alignCast(ctx));
        self.solve.release();
        if (self.options) |o| o.release();
        self.names.deinit(gpa);
        gpa.destroy(self);
    }
};

fn addSolverFor(loaded: *Loaded, info: W.Ik.Info, solve: W.Ik.Solve, options: ?W.Ik.DrawOptions) api.salamander.Plain(W.Posing, "addSolver") {
    var kept = true;
    defer if (!kept) {
        solve.release();
        if (options) |o| o.release();
    };
    const p = posing orelse {
        kept = false;
        return error.Unavailable;
    };
    var buf: [256]u8 = undefined;
    const id = if (Solvers.validId(info.id)) fullId(&buf, loaded, info.id) else null;
    if (id == null) {
        kept = false;
        return error.InvalidId;
    }
    if (info.min_bones == 0 or info.min_bones > ik.max_bones or (info.max_bones != 0 and info.max_bones < info.min_bones)) {
        kept = false;
        return error.InvalidInfo;
    }
    const lease = cleanup.lease(&loaded.owner) orelse {
        kept = false;
        return error.Failed;
    };
    defer lease.end();
    const ps = gpa.create(PluginSolver) catch {
        kept = false;
        return error.Failed;
    };
    ps.* = .{ .solve = solve, .options = options };
    // Released by `add` on error too
    p.solvers.add(@intFromPtr(&loaded.owner), .{
        .id = id.?,
        .title = info.title,
        .help = info.help,
        .min_bones = info.min_bones,
        .max_bones = info.max_bones,
        .pole = info.pole,
        .default_bones = info.min_bones,
    }, .{
        .ctx = ps,
        .solve = PluginSolver.solveFn,
        .draw = if (options != null) PluginSolver.drawFn else null,
        .release = PluginSolver.releaseFn,
    }) catch return error.Failed;
}

pub const Impl = struct {
    pub fn claim(loaded: *Loaded, changed: ?W.Lease.Changed) api.salamander.Plain(W.Posing, "claim") {
        return camera_area.claimFor(loaded, .posing, changed);
    }

    /// False for a plugin that doesn't hold posing, so it can skip handing bones over.
    pub fn active(loaded: *Loaded) bool {
        if (!leases.holds(loaded, .posing)) return false;
        const p = posing orelse return false;
        return p.active() or animation_area.any();
    }

    pub fn pose(loaded: *Loaded, entity: W.Scene.Id, matrices: *math.Mat4) void {
        if (!leases.holds(loaded, .posing)) return;
        const p = posing orelse return;
        p.pose(entityOf(loaded, entity) orelse return, @ptrCast(matrices));
    }

    pub fn shapes(loaded: *Loaded, entity: W.Scene.Id, weights: *f32) void {
        if (!leases.holds(loaded, .posing)) return;
        const p = posing orelse return;
        p.shapes(entityOf(loaded, entity) orelse return, @ptrCast(weights));
    }

    pub fn wanted(loaded: *Loaded, entity: W.Scene.Id) bool {
        if (!leases.holds(loaded, .posing)) return false;
        const p = posing orelse return false;
        const e = entityOf(loaded, entity) orelse return false;
        return p.wanted(e) or animation_area.driven(e);
    }

    /// `Scene.place`, without the lease, since moving isn't posing's any more.
    pub fn place(loaded: *Loaded, entity: W.Scene.Id, to_world: *math.Mat4) bool {
        const p = posing orelse return false;
        return p.place(entityOf(loaded, entity) orelse return false, to_world);
    }

    pub fn addSolver(loaded: *Loaded, info: W.Ik.Info, solve: W.Ik.Solve, options: ?W.Ik.DrawOptions) api.salamander.Plain(W.Posing, "addSolver") {
        return addSolverFor(loaded, info, solve, options);
    }

    pub fn removeSolver(loaded: *Loaded, id: []const u8) void {
        const p = posing orelse return;
        var buf: [256]u8 = undefined;
        p.solvers.remove(@intFromPtr(&loaded.owner), fullId(&buf, loaded, id) orelse return);
    }
};

test "a plugin's IK solver is called by its full id, and goes with the plugin" {
    const testing = std.testing;
    try scene_area.start(testing.allocator);
    defer scene_area.stop(testing.allocator);
    try start(testing.allocator);
    defer stop(testing.allocator);
    var game: Loaded = undefined;
    game.initForTest(testing.allocator, "kai");
    var gone = false;
    defer if (!gone) game.deinitForTest();
    const Foot = struct {
        out: [2]math.Mat4 = undefined,
        bones: usize = 0,
        fn solve(self: *@This(), req: W.Ik.Request) []const math.Mat4 {
            const chain = req.chain;
            self.bones = req.bones.len;
            if (chain.len != 2) return &.{};
            self.out = .{ chain[0], .translation(req.target) };
            return &self.out;
        }
    };
    var foot: Foot = .{};
    try testing.expectError(error.InvalidId, Impl.addSolver(&game, .{ .id = "foot ik", .min_bones = 2 }, W.Ik.Solve.init(&foot, Foot.solve), null));
    try testing.expectError(error.InvalidInfo, Impl.addSolver(&game, .{ .id = "foot", .min_bones = 3, .max_bones = 2 }, W.Ik.Solve.init(&foot, Foot.solve), null));
    try Impl.addSolver(&game, .{ .id = "foot", .title = "Foot", .min_bones = 2, .max_bones = 2 }, W.Ik.Solve.init(&foot, Foot.solve), null);
    const p = posing.?;
    var chain = [_]math.Mat4{ .identity, .translation(.init(1, 0, 0)) };
    const req: ik.Request = .{ .target = .init(0, 3, 0) };
    try testing.expect(p.solvers.solve("kai.foot", &req, &.{ "knee", "ankle" }, &chain));
    try testing.expectEqual(2, foot.bones);
    try testing.expect(chain[1].getTranslation().approxEql(.init(0, 3, 0), 1e-6));
    game.deinitForTest();
    gone = true;
    try testing.expect(!p.solvers.solve("kai.foot", &req, &.{}, &chain));
}
