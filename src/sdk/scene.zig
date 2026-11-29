//! Putting the game's things in Wraith's scene, from `scene.sal`. An entity is a kind and a key the
//! plugin keeps stable, like an address, so different kinds' keys never clash. See docs/scene.md.

const api = @import("wraith_api");
const Owner = @import("Owner.zig");
const Mat4 = @import("tuft_math").Mat4;

const W = api.wraith;

pub const Component = W.Scene.Component;
pub const Space = W.Scene.Space;
pub const Id = W.Scene.Id;
pub const Kind = W.Scene.Kind;

pub fn camera(key: u64) Id {
    return .{ .kind = .camera, .key = key };
}

pub fn character(key: u64) Id {
    return .{ .kind = .character, .key = key };
}

pub fn object(key: u64) Id {
    return .{ .kind = .object, .key = key };
}

/// Gives `entity` the component, or changes it. Setting what's there already just keeps it around.
pub fn set(entity: Id, component: Component) void {
    const owner = Owner.current() orelse return;
    owner.root.scene().set(entity, component);
}

/// It and every component it has.
pub fn remove(entity: Id) void {
    const owner = Owner.current() orelse return;
    owner.root.scene().remove(entity);
}

/// What the game doesn't say is 0.
pub const Lens = struct {
    /// Vertical, in radians
    fov: f32 = 0,
    near: f32 = 0,
    far: f32 = 0,
};

/// The game's camera as drawn, each frame once it's applied: `view` and `projection` Direct3D's way
/// round, row vectors, +z forward, depth 0 to 1. What Wraith draws over the world goes by them.
/// `key` is the camera's, as `steer` gets it.
pub fn setCamera(key: u64, view: Mat4, projection: Mat4, lens: Lens) void {
    const world = view.inverse() orelse return;
    set(camera(key), .{ .transform = world });
    set(camera(key), .{ .camera = .{ .projection = projection, .fov = lens.fov, .near = lens.near, .far = lens.far } });
}

/// How the game's world is laid out, for the free camera. Each frame's fine.
pub fn setSpace(key: u64, space: Space) void {
    set(camera(key), .{ .space = space });
}

pub const ComponentKind = W.Scene.ComponentKind;
pub const Add = W.Scene.Add;
pub const Rename = W.Scene.Rename;
pub const Show = W.Scene.Show;

/// What the plugin does when the player asks, for its entities with a `kind` component, like adding
/// or switching cameras. Each one passed adds its button. They're called under a lock, so they
/// mustn't call this.
pub fn handle(kind: ComponentKind, add: ?Add, rename: ?Rename, show: ?Show) void {
    const owner = Owner.current() orelse {
        if (add) |f| f.release();
        if (rename) |f| f.release();
        if (show) |f| f.release();
        return;
    };
    owner.root.scene().handle(kind, add, rename, show);
}

pub const Bone = W.Scene.Bone;
pub const Shape = W.Scene.Shape;

/// A character for posing: its name, its transform, which takes its bones' space to the world's, and
/// its skeleton. Each frame's fine; what hasn't changed is kept as it is. Then hand its bones to
/// `Posing.pose` as `character(key)`.
pub fn setCharacter(key: u64, name: []const u8, to_world: Mat4, bones: []const Bone) void {
    setSkeleton(character(key), name, to_world, bones);
}

/// Like `setCharacter`, for any entity with bones, like a weapon.
pub fn setSkeleton(entity: Id, name: []const u8, to_world: Mat4, bones: []const Bone) void {
    set(entity, .{ .name = name });
    set(entity, .{ .transform = to_world });
    set(entity, .{ .skeleton = bones });
}

/// `entity` hangs off `bone` of `parent`, one of the plugin's, like a weapon in a hand.
pub fn setAttached(entity: Id, parent: Id, bone: []const u8) void {
    set(entity, .{ .parent = parent });
    set(entity, .{ .attachment = bone });
}

/// A character's blend shapes, in the order `Posing.shapes` gets their weights.
pub fn setShapes(key: u64, shapes: []const Shape) void {
    set(character(key), .{ .shapes = shapes });
}
