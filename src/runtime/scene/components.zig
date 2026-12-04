//! The shared components. Types with heap data have `copy`, `free` and `eql`.

const std = @import("std");
const math = @import("tuft_math");
const Mat4 = math.Mat4;
const Local = @import("transform.zig").Local;

/// A value in a few words, for diagnostics.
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

/// `Friendly (name)`, or whichever there is, with `{f}`.
pub const Shown = struct {
    name: []const u8,
    friendly: []const u8,

    pub fn format(v: Shown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (v.friendly.len == 0 or std.mem.eql(u8, v.friendly, v.name)) return w.writeAll(v.name);
        if (v.name.len == 0) return w.writeAll(v.friendly);
        try w.print("{s} ({s})", .{ v.friendly, v.name });
    }
};

pub fn shown(name: []const u8, friendly: []const u8) Shown {
    return .{ .name = name, .friendly = friendly };
}

/// What players call it, like a character's name, for an entity whose Name is the game's own.
pub const Friendly = struct {
    text: []const u8,

    pub fn summary(v: *const Friendly, buf: []u8) []const u8 {
        return print(buf, "{s}", .{v.text});
    }

    pub fn copy(v: Friendly, a: std.mem.Allocator) error{OutOfMemory}!Friendly {
        return .{ .text = try a.dupe(u8, v.text) };
    }

    pub fn free(v: Friendly, a: std.mem.Allocator) void {
        a.free(v.text);
    }

    pub fn eql(x: Friendly, y: Friendly) bool {
        return std.mem.eql(u8, x.text, y.text);
    }
};

/// The game's own, like a character's id or a model's file.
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
    /// The game's own. Kept by it, so stable across frames
    name: []const u8,
    /// What players call it, or empty
    friendly: []const u8 = "",
    /// Its parent's index, before it, or -1
    parent: i32,

    /// `Friendly (name)`, or its name, with `{f}`.
    pub fn shown(b: Bone) Shown {
        return .{ .name = b.name, .friendly = b.friendly };
    }
};

/// Its bones, parents first.
pub const Skeleton = struct {
    bones: []const Bone,

    pub fn summary(v: *const Skeleton, buf: []u8) []const u8 {
        return print(buf, "{d} bones", .{v.bones.len});
    }

    /// With every name in one block, after the bones.
    pub fn copy(v: Skeleton, a: std.mem.Allocator) error{OutOfMemory}!Skeleton {
        const total = v.textLen();
        const bytes = try a.alignedAlloc(u8, .of(Bone), v.bones.len * @sizeOf(Bone) + total);
        const bones: []Bone = @ptrCast(bytes[0 .. v.bones.len * @sizeOf(Bone)]);
        var at: usize = v.bones.len * @sizeOf(Bone);
        for (v.bones, bones) |b, *c| {
            @memcpy(bytes[at..][0..b.name.len], b.name);
            const name = bytes[at..][0..b.name.len];
            at += b.name.len;
            @memcpy(bytes[at..][0..b.friendly.len], b.friendly);
            const friendly = bytes[at..][0..b.friendly.len];
            at += b.friendly.len;
            c.* = .{ .name = name, .friendly = friendly, .parent = b.parent };
        }
        return .{ .bones = bones };
    }

    fn textLen(v: Skeleton) usize {
        var n: usize = 0;
        for (v.bones) |b| n += b.name.len + b.friendly.len;
        return n;
    }

    pub fn free(v: Skeleton, a: std.mem.Allocator) void {
        const total = v.textLen();
        const start: [*]align(@alignOf(Bone)) u8 = @ptrCast(@constCast(v.bones.ptr));
        a.free(start[0 .. v.bones.len * @sizeOf(Bone) + total]);
    }

    pub fn eql(x: Skeleton, y: Skeleton) bool {
        if (x.bones.len != y.bones.len) return false;
        for (x.bones, y.bones) |a, b| {
            if (a.parent != b.parent or !std.mem.eql(u8, a.name, b.name) or !std.mem.eql(u8, a.friendly, b.friendly)) return false;
        }
        return true;
    }
};

/// A bone at rest, relative to its parent, in plugins' field order so theirs are taken as they are.
pub const RestBone = struct {
    position: math.Vec3,
    rotation: math.Quat,
    scale: math.Vec3,

    pub fn local(b: RestBone) Local {
        return .{ .position = b.position, .rotation = b.rotation, .scale = b.scale };
    }
};

/// Each bone at rest, relative to its parent, in its Skeleton's order.
pub const Rest = struct {
    locals: []const RestBone,

    pub fn summary(v: *const Rest, buf: []u8) []const u8 {
        return print(buf, "{d} bones at rest", .{v.locals.len});
    }

    pub fn copy(v: Rest, a: std.mem.Allocator) error{OutOfMemory}!Rest {
        return .{ .locals = try a.dupe(RestBone, v.locals) };
    }

    pub fn free(v: Rest, a: std.mem.Allocator) void {
        a.free(v.locals);
    }

    pub fn eql(x: Rest, y: Rest) bool {
        return x.locals.len == y.locals.len and std.mem.eql(u8, std.mem.sliceAsBytes(x.locals), std.mem.sliceAsBytes(y.locals));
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

test "names show as Friendly (name), or whichever there is" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Rean (chr001)", try std.fmt.bufPrint(&buf, "{f}", .{shown("chr001", "Rean")}));
    try std.testing.expectEqualStrings("chr001", try std.fmt.bufPrint(&buf, "{f}", .{shown("chr001", "")}));
    try std.testing.expectEqualStrings("Rean", try std.fmt.bufPrint(&buf, "{f}", .{shown("", "Rean")}));
    try std.testing.expectEqualStrings("Rean", try std.fmt.bufPrint(&buf, "{f}", .{shown("Rean", "Rean")}));
}

pub const Axis = enum(u8) { pos_y, neg_y, pos_z, neg_z, pos_x, neg_x };

/// How the game's world is laid out, from `Game.setWorld`. Not a component.
pub const World = struct {
    up: Axis,
    look: Axis,
    left_handed: bool,
    /// Game units per metre, like 100 in Unreal
    metre: f32,

    pub fn summary(v: *const World, buf: []u8) []const u8 {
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
    var friendly = "Right hand".*;
    const bones = [_]Bone{ .{ .name = "root", .parent = -1 }, .{ .name = &name, .friendly = &friendly, .parent = 0 } };
    const kept = try (Skeleton{ .bones = &bones }).copy(a);
    defer kept.free(a);
    name[0] = 'x';
    friendly[0] = 'x';
    try std.testing.expectEqualStrings("hand_R", kept.bones[1].name);
    try std.testing.expectEqualStrings("Right hand", kept.bones[1].friendly);
    try std.testing.expectEqualStrings("", kept.bones[0].friendly);
    try std.testing.expect(!kept.eql(.{ .bones = &bones }));
}
