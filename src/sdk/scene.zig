//! Putting the game's things in Wraith's scene. An entity is a kind and a stable key.

const api = @import("wraith_api");
const Owner = @import("Owner.zig");
const Mat4 = @import("tuft_math").Mat4;

const W = api.wraith;

pub const Component = W.Scene.Component;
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

/// Takes the component off `entity`.
pub fn clear(entity: Id, kind: W.Scene.ComponentKind) void {
    const owner = Owner.current() orelse return;
    owner.root.scene().clear(entity, kind);
}

/// What players call `entity`, shown as `Friendly (name)` with its name the game's own. Empty for none.
pub fn setFriendly(entity: Id, friendly: []const u8) void {
    if (friendly.len == 0) clear(entity, .friendly) else set(entity, .{ .friendly = friendly });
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

/// The game's camera as drawn, each frame: Direct3D's way round, row vectors, +z forward, depth 0 to 1.
pub fn setCamera(key: u64, view: Mat4, projection: Mat4, lens: Lens) void {
    const world = view.inverse() orelse return;
    set(camera(key), .{ .transform = world });
    set(camera(key), .{ .camera = .{ .projection = projection, .fov = lens.fov, .near = lens.near, .far = lens.far } });
}

pub const ComponentKind = W.Scene.ComponentKind;
pub const Add = W.Scene.Add;
pub const Rename = W.Scene.Rename;
pub const Show = W.Scene.Show;

/// What the plugin does when asked, for its entities with a `kind` component. Called under a lock, so
/// not from them.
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

/// A character for posing, then hand its bones to `Posing.pose` as `character(key)`. Each frame's fine.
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

pub const Transform = W.Posing.Transform;

/// Each of `entity`'s bones at rest, relative to its parent, in its skeleton's order. Set it with the skeleton.
pub fn setRest(entity: Id, locals: []const Transform) void {
    set(entity, .{ .rest = locals });
}

/// A character's blend shapes, in the order `Posing.shapes` gets their weights.
pub fn setShapes(key: u64, shapes: []const Shape) void {
    set(character(key), .{ .shapes = shapes });
}
