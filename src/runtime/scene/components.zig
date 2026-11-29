//! The components several systems and plugins share. Systems keep their own types to themselves.
//! A type with heap data says how to `copy`, `free` and compare it (`eql`); the rest are plain
//! values. See docs/scene.md.

const std = @import("std");
const Mat4 = @import("tuft_math").Mat4;

/// A value in a few words, for diagnostics: its type's own `summary`, else as Zig prints it, cut
/// to `buf`.
pub fn summarize(comptime T: type, v: *const T, buf: []u8) []const u8 {
    if (comptime @hasDecl(T, "summary")) return v.summary(buf);
    return std.fmt.bufPrint(buf, "{any}", .{v.*}) catch buf;
}

fn print(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch buf;
}

/// Where `m` puts things, for summaries.
pub fn positionOf(m: Mat4, buf: []u8) []const u8 {
    return print(buf, "at {d:.3}, {d:.3}, {d:.3}", .{ m.m[12], m.m[13], m.m[14] });
}

/// Shown in lists, like a character's name or a model's file.
pub const Name = struct {
    text: []const u8,

    pub fn summary(v: *const Name, buf: []u8) []const u8 {
        return print(buf, "{s}", .{v.text});
    }

    pub fn copy(v: Name, a: std.mem.Allocator) error{OutOfMemory}!Name {
        return .{ .text = try a.dupe(u8, v.text) };
    }

    pub fn free(v: Name, a: std.mem.Allocator) void {
        a.free(v.text);
    }

    pub fn eql(x: Name, y: Name) bool {
        return std.mem.eql(u8, x.text, y.text);
    }
};

/// The entity it belongs to, from the same plugin.
pub const Parent = struct {
    kind: @import("Table.zig").Kind,
    id: u64,

    pub fn summary(v: *const Parent, buf: []u8) []const u8 {
        return print(buf, "{t} #{x}", .{ v.kind, v.id });
    }
};

/// Where it is in the world, row-vector style.
pub const Transform = struct {
    world: Mat4,

    pub fn summary(v: *const Transform, buf: []u8) []const u8 {
        return positionOf(v.world, buf);
    }
};

pub const Bone = struct {
    /// Kept by it, so stable across frames
    name: []const u8,
    /// Its parent's index, before it, or -1
    parent: i32,
};

/// Its bones, parents first.
pub const Skeleton = struct {
    bones: []const Bone,

    pub fn summary(v: *const Skeleton, buf: []u8) []const u8 {
        return print(buf, "{d} bones", .{v.bones.len});
    }

    /// With every name in one block, after the bones.
    pub fn copy(v: Skeleton, a: std.mem.Allocator) error{OutOfMemory}!Skeleton {
        var total: usize = 0;
        for (v.bones) |b| total += b.name.len;
        const bytes = try a.alignedAlloc(u8, .of(Bone), v.bones.len * @sizeOf(Bone) + total);
        const bones: []Bone = @ptrCast(bytes[0 .. v.bones.len * @sizeOf(Bone)]);
        var at: usize = v.bones.len * @sizeOf(Bone);
        for (v.bones, bones) |b, *c| {
            @memcpy(bytes[at..][0..b.name.len], b.name);
            c.* = .{ .name = bytes[at..][0..b.name.len], .parent = b.parent };
            at += b.name.len;
        }
        return .{ .bones = bones };
    }

    pub fn free(v: Skeleton, a: std.mem.Allocator) void {
        var total: usize = 0;
        for (v.bones) |b| total += b.name.len;
        const start: [*]align(@alignOf(Bone)) u8 = @ptrCast(@constCast(v.bones.ptr));
        a.free(start[0 .. v.bones.len * @sizeOf(Bone) + total]);
    }

    pub fn eql(x: Skeleton, y: Skeleton) bool {
        if (x.bones.len != y.bones.len) return false;
        for (x.bones, y.bones) |a, b| {
            if (a.parent != b.parent or !std.mem.eql(u8, a.name, b.name)) return false;
        }
        return true;
    }
};

pub const Shape = struct {
    /// Kept by it and its mesh, so stable across frames
    name: []const u8,
    mesh: []const u8,
    /// Only ever on or off
    toggle: bool,
};

/// Its blend shapes, in the order its weights come in.
pub const Shapes = struct {
    shapes: []const Shape,

    /// With every name in one block, after the shapes.
    pub fn copy(v: Shapes, a: std.mem.Allocator) error{OutOfMemory}!Shapes {
        const head = v.shapes.len * @sizeOf(Shape);
        const bytes = try a.alignedAlloc(u8, .of(Shape), head + textLen(v));
        const shapes: []Shape = @ptrCast(bytes[0..head]);
        var at: usize = head;
        for (v.shapes, shapes) |s, *c| {
            @memcpy(bytes[at..][0..s.name.len], s.name);
            const name = bytes[at..][0..s.name.len];
            at += s.name.len;
            @memcpy(bytes[at..][0..s.mesh.len], s.mesh);
            const mesh = bytes[at..][0..s.mesh.len];
            at += s.mesh.len;
            c.* = .{ .name = name, .mesh = mesh, .toggle = s.toggle };
        }
        return .{ .shapes = shapes };
    }

    fn textLen(v: Shapes) usize {
        var n: usize = 0;
        for (v.shapes) |s| n += s.name.len + s.mesh.len;
        return n;
    }

    pub fn free(v: Shapes, a: std.mem.Allocator) void {
        const start: [*]align(@alignOf(Shape)) u8 = @ptrCast(@constCast(v.shapes.ptr));
        a.free(start[0 .. v.shapes.len * @sizeOf(Shape) + v.textLen()]);
    }

    pub fn eql(x: Shapes, y: Shapes) bool {
        if (x.shapes.len != y.shapes.len) return false;
        for (x.shapes, y.shapes) |a, b| {
            if (a.toggle != b.toggle or !std.mem.eql(u8, a.name, b.name) or !std.mem.eql(u8, a.mesh, b.mesh)) return false;
        }
        return true;
    }

    pub fn summary(v: *const Shapes, buf: []u8) []const u8 {
        return print(buf, "{d} shapes", .{v.shapes.len});
    }
};

/// A camera: what the game projects its view through. Its Transform is where it is, the view's inverse.
pub const Camera = struct {
    /// The game's own, exactly, row-vector style, since each engine's differs
    projection: Mat4,
    /// Vertical, in radians
    fov: f32,
    near: f32,
    far: f32,

    pub fn summary(v: *const Camera, buf: []u8) []const u8 {
        return print(buf, "{d:.0} degrees, near {d:.3}, far {d:.1}", .{ std.math.radiansToDegrees(v.fov), v.near, v.far });
    }
};

pub const Axis = enum(u8) { pos_y, neg_y, pos_z, neg_z, pos_x, neg_x };

/// How the game's world is laid out, so moving and looking go the right way.
pub const Space = struct {
    up: Axis,
    look: Axis,
    left_handed: bool,
    /// Game units per metre, like 100 in Unreal
    metre: f32,

    pub fn summary(v: *const Space, buf: []u8) []const u8 {
        return print(buf, "{t} up, looking {t}, {s}-handed, {d} a metre", .{ v.up, v.look, if (v.left_handed) "left" else "right", v.metre });
    }
};

/// The parent's bone it hangs off, by name, for an entity whose parent has a Skeleton.
pub const Attachment = struct {
    bone: []const u8,

    pub fn summary(v: *const Attachment, buf: []u8) []const u8 {
        return print(buf, "on {s}", .{v.bone});
    }

    pub fn copy(v: Attachment, a: std.mem.Allocator) error{OutOfMemory}!Attachment {
        return .{ .bone = try a.dupe(u8, v.bone) };
    }

    pub fn free(v: Attachment, a: std.mem.Allocator) void {
        a.free(v.bone);
    }

    pub fn eql(x: Attachment, y: Attachment) bool {
        return std.mem.eql(u8, x.bone, y.bone);
    }
};

test "a skeleton copies into one block, names and all" {
    const a = std.testing.allocator;
    var name = "hand_R".*;
    const bones = [_]Bone{ .{ .name = "root", .parent = -1 }, .{ .name = &name, .parent = 0 } };
    const kept = try (Skeleton{ .bones = &bones }).copy(a);
    defer kept.free(a);
    name[0] = 'x';
    try std.testing.expectEqualStrings("hand_R", kept.bones[1].name);
    try std.testing.expect(!kept.eql(.{ .bones = &bones }));
}
