//! The game Wraith's in, from code that doesn't have the plugin's context to hand.

const api = @import("wraith_api");
const Owner = @import("Owner.zig");

const W = api.wraith;

pub const World = W.Game.World;
pub const Axis = W.Game.Axis;

/// How the game's world is laid out, and game units per metre. Once's enough; any thread.
pub fn setWorld(world: World) void {
    const owner = Owner.current() orelse return;
    owner.root.game().setWorld(world);
}
