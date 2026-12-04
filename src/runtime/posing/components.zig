//! Posing's own undoable components: IK chains and frozen. Edits are the scene's, see `Scene.edit_kinds`.

const std = @import("std");
const math = @import("tuft_math");
const transform = @import("../scene/transform.zig");
const edits = @import("../scene/edits.zig");

pub const Local = transform.Local;

pub const Space = enum(u8) { character, world };

/// Bones turned so the tip reaches a target, solved each frame after the edits. One per tip.
pub const IkChain = struct {
    tip: []const u8 = "",
    /// The tip and those above it
    bones: u32 = 2,
    solver: []const u8 = "wraith.ccd",
    /// In `space`. Its scale's not used, and its rotation only with `match_rotation`
    target: Local = .{},
    space: Space = .character,
    /// Where a bend points, in `space`
    pole: ?math.Vec3 = null,
    weight: f32 = 1,
    enabled: bool = true,
    /// Not solved live; moving the target bakes it into the edits instead
    auto_bake: bool = false,
    match_rotation: bool = false,
    iterations: u32 = 16,
    tolerance: f32 = 1e-3,
    /// The solver's own settings
    options: []const u8 = "",
    /// Its target, pole or weight changed since it was last keyed, so it's solved as it is, not as keyed
    over_keys: bool = false,

    /// Solved each frame.
    pub fn live(c: *const IkChain) bool {
        return c.enabled and !c.auto_bake and c.weight > 0;
    }

    /// What keys hold of it.
    pub fn keyed(c: *const IkChain) IkKey.Value {
        return .{ .target = c.target, .pole = c.pole orelse .zero, .weight = c.weight };
    }

    /// As keyed at a time. A pole's only taken where it has one.
    pub fn withKeyed(c: IkChain, k: IkKey.Value) IkChain {
        var out = c;
        out.target = k.target;
        if (c.pole != null) out.pole = k.pole;
        out.weight = std.math.clamp(k.weight, 0, 1);
        return out;
    }

    fn copy(c: IkChain, a: std.mem.Allocator) error{OutOfMemory}!IkChain {
        var out = c;
        out.tip = try a.dupe(u8, c.tip);
        errdefer a.free(out.tip);
        out.solver = try a.dupe(u8, c.solver);
        errdefer a.free(out.solver);
        out.options = try a.dupe(u8, c.options);
        return out;
    }

    fn free(c: IkChain, a: std.mem.Allocator) void {
        a.free(c.tip);
        a.free(c.solver);
        a.free(c.options);
    }

    fn eql(x: IkChain, y: IkChain) bool {
        var xs = x;
        var ys = y;
        // The same slice in both, so the rest compares by value
        const none: []const u8 = &.{};
        inline for (.{ "tip", "solver", "options" }) |f| {
            if (!std.mem.eql(u8, @field(x, f), @field(y, f))) return false;
            @field(xs, f) = none;
            @field(ys, f) = none;
        }
        return std.meta.eql(xs, ys);
    }
};

pub const IkChains = struct {
    chains: []const IkChain,

    pub fn find(v: *const IkChains, tip: []const u8) ?*const IkChain {
        for (v.chains) |*c| if (std.mem.eql(u8, c.tip, tip)) return c;
        return null;
    }

    pub fn copy(v: IkChains, a: std.mem.Allocator) error{OutOfMemory}!IkChains {
        const out = try a.alloc(IkChain, v.chains.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |c| c.free(a);
            a.free(out);
        }
        for (v.chains, out) |c, *o| {
            o.* = try c.copy(a);
            done += 1;
        }
        return .{ .chains = out };
    }

    pub fn free(v: IkChains, a: std.mem.Allocator) void {
        for (v.chains) |c| c.free(a);
        a.free(v.chains);
    }

    pub fn eql(x: IkChains, y: IkChains) bool {
        if (x.chains.len != y.chains.len) return false;
        for (x.chains, y.chains) |a, b| if (!a.eql(b)) return false;
        return true;
    }

    pub fn summary(v: *const IkChains, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d} IK chains", .{v.chains.len}) catch buf;
    }
};

/// A chain's target, pole and weight, keyed on a channel named by its tip.
pub const IkKey = struct {
    pub const Value = struct { target: Local = .{}, pole: math.Vec3 = .zero, weight: f32 = 1 };
    pub const default_mode: edits.Mode = .absolute;
    pub const noun = "IK chains";
};

/// Held where it was, edits and all, whatever the game animates.
pub const Frozen = struct {
    held: bool = true,

    pub fn summary(_: *const Frozen, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "frozen", .{}) catch buf;
    }
};

const testing = std.testing;

test "IK chains copy whole and compare by value" {
    var tip = "hand".*;
    const v: IkChains = .{ .chains = &.{.{ .tip = &tip, .bones = 3, .solver = "wraith.two_bone", .pole = .init(0, 1, 0) }} };
    const kept = try v.copy(testing.allocator);
    defer kept.free(testing.allocator);
    try testing.expect(kept.eql(v));
    tip[0] = 'x';
    try testing.expect(!kept.eql(v));
    try testing.expect(kept.find("hand") != null);
}
