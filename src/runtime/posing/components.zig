//! Posing's own components: the player's edits to a character, and whether it's frozen. Undoable,
//! so each is one value, copied whole when it changes. See docs/scene.md.

const std = @import("std");
const transform = @import("../scene/transform.zig");
const pose = @import("pose.zig");

pub const Local = transform.Local;

pub const BoneEdit = struct { bone: []const u8, local: Local };

/// Each edited bone's change from its animation, in the bone's own axes, by name.
pub const BoneEdits = struct {
    edits: []const BoneEdit,

    pub fn find(v: *const BoneEdits, bone: []const u8) ?Local {
        for (v.edits) |e| if (std.mem.eql(u8, e.bone, bone)) return e.local;
        return null;
    }

    pub fn copy(v: BoneEdits, a: std.mem.Allocator) error{OutOfMemory}!BoneEdits {
        const out = try a.alloc(BoneEdit, v.edits.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |e| a.free(e.bone);
            a.free(out);
        }
        for (v.edits, out) |e, *o| {
            o.* = .{ .bone = try a.dupe(u8, e.bone), .local = e.local };
            done += 1;
        }
        return .{ .edits = out };
    }

    pub fn free(v: BoneEdits, a: std.mem.Allocator) void {
        for (v.edits) |e| a.free(e.bone);
        a.free(v.edits);
    }

    pub fn eql(x: BoneEdits, y: BoneEdits) bool {
        if (x.edits.len != y.edits.len) return false;
        for (x.edits, y.edits) |a, b| {
            if (!std.mem.eql(u8, a.bone, b.bone) or !std.meta.eql(a.local, b.local)) return false;
        }
        return true;
    }

    pub fn summary(v: *const BoneEdits, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d} bones edited", .{v.edits.len}) catch buf;
    }
};

/// A blend shape's weight, set outright. With no mesh it's every mesh's shape of that name.
pub const ShapeEdit = struct {
    /// Empty for every mesh
    mesh: []const u8,
    /// The whole name for one mesh, or `shapeKey` of it for every mesh
    shape: []const u8,
    weight: f32,

    fn fits(e: ShapeEdit, mesh: []const u8, shape: []const u8) bool {
        if (e.mesh.len == 0) return std.mem.eql(u8, e.shape, pose.shapeKey(shape));
        return std.mem.eql(u8, e.mesh, mesh) and std.mem.eql(u8, e.shape, shape);
    }
};

pub const ShapeEdits = struct {
    edits: []const ShapeEdit,

    /// What goes on a shape: its mesh's own edit, else one for every mesh.
    pub fn weightFor(v: *const ShapeEdits, mesh: []const u8, shape: []const u8) ?f32 {
        var every: ?f32 = null;
        for (v.edits) |e| {
            if (!e.fits(mesh, shape)) continue;
            if (e.mesh.len > 0) return e.weight;
            every = e.weight;
        }
        return every;
    }

    /// Exactly this one, by mesh, empty for every mesh, and shape.
    pub fn exact(v: *const ShapeEdits, mesh: []const u8, shape: []const u8) ?f32 {
        for (v.edits) |e| if (std.mem.eql(u8, e.mesh, mesh) and std.mem.eql(u8, e.shape, shape)) return e.weight;
        return null;
    }

    pub fn copy(v: ShapeEdits, a: std.mem.Allocator) error{OutOfMemory}!ShapeEdits {
        const out = try a.alloc(ShapeEdit, v.edits.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |e| {
                a.free(e.mesh);
                a.free(e.shape);
            }
            a.free(out);
        }
        for (v.edits, out) |e, *o| {
            const mesh = try a.dupe(u8, e.mesh);
            errdefer a.free(mesh);
            o.* = .{ .mesh = mesh, .shape = try a.dupe(u8, e.shape), .weight = e.weight };
            done += 1;
        }
        return .{ .edits = out };
    }

    pub fn free(v: ShapeEdits, a: std.mem.Allocator) void {
        for (v.edits) |e| {
            a.free(e.mesh);
            a.free(e.shape);
        }
        a.free(v.edits);
    }

    pub fn eql(x: ShapeEdits, y: ShapeEdits) bool {
        if (x.edits.len != y.edits.len) return false;
        for (x.edits, y.edits) |a, b| {
            if (a.weight != b.weight or !std.mem.eql(u8, a.mesh, b.mesh) or !std.mem.eql(u8, a.shape, b.shape)) return false;
        }
        return true;
    }

    pub fn summary(v: *const ShapeEdits, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{d} shapes edited", .{v.edits.len}) catch buf;
    }
};

/// Held where it was, edits and all, whatever the game animates.
pub const Frozen = struct {
    held: bool = true,

    pub fn summary(_: *const Frozen, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "frozen", .{}) catch buf;
    }
};

const testing = std.testing;

test "a shape edit for every mesh goes on each that has it, and a mesh's own wins" {
    const edits: ShapeEdits = .{ .edits = &.{
        .{ .mesh = "", .shape = "blink", .weight = 1 },
        .{ .mesh = "Lashes", .shape = "Lashes.blink", .weight = 0.5 },
    } };
    try testing.expectEqual(1, edits.weightFor("Face", "Face.blink").?);
    try testing.expectEqual(0.5, edits.weightFor("Lashes", "Lashes.blink").?);
    try testing.expectEqual(null, edits.weightFor("Face", "smile"));
}

test "edits copy whole, names and all" {
    var name = "head".*;
    const v: BoneEdits = .{ .edits = &.{.{ .bone = &name, .local = .{ .position = .init(0, 1, 0) } }} };
    const kept = try v.copy(testing.allocator);
    defer kept.free(testing.allocator);
    name[0] = 'x';
    try testing.expect(kept.find("head") != null);
    try testing.expect(!kept.eql(v));
}
