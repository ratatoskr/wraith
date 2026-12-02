//! The Zig SDK for plugins. Wraith's API is `wraith.sal`, called directly:
//!
//!     const w = sdk.wraith.root().?;
//!     _ = w.ui().toast(.{ .text = "Saved" });
//!     const fov = try w.settings().add(.{ .id = "fov", .kind = .number, .min = 60, .max = 120 }, null);
//!
//! The SDK adds the DLL entry, `Context`, tasks, typed hooks, logging, timing and helpers.

const std = @import("std");

pub const api = @import("wraith_api");

const plugin = @import("plugin.zig");
pub const Config = @import("wraith_core").Config;
pub const arch = @import("wraith_core").arch;
pub const Context = plugin.Context;
pub const exportPlugin = plugin.exportPlugin;
pub const plugin_symbol = plugin.symbol;
pub const PluginEntry = plugin.Entry;
/// A plugin for each game of a schema family, see `multi_game.zig`.
pub const MultiGame = @import("multi_game.zig").MultiGame;

pub const Owner = @import("Owner.zig");

pub const wraith = @import("wraith.zig");
pub const salamander = @import("salamander.zig");

pub const hooks = @import("hooks.zig");
pub const overlay = @import("overlay.zig");
pub const slots = @import("slots.zig");
pub const threads = @import("threads.zig");
pub const display = @import("display.zig");
pub const game = @import("game.zig");
pub const scene = @import("scene.zig");
pub const Lease = @import("lease.zig").Lease;
pub const tasks = @import("tasks.zig");
/// A lock that tasks wait for by parking. See `sync.Mutex`.
pub const sync = @import("sync.zig");
pub const keybinds = @import("keybinds.zig");
pub const tweaks = @import("tweaks.zig");
pub const timing = @import("timing.zig");
pub const ui = @import("wraith_ui");
pub const math = @import("tuft_math");
pub const platform = @import("wraith_platform");
pub const mem = @import("tuft_mem");
pub const memory = mem.With(hooks);
pub const Address = memory.Address;
pub const Module = memory.Module;
pub const CpuContext = hooks.CpuContext;
pub const dyn = @import("tuft_arch").dyn;
pub const atomic = @import("tuft_arch").atomic;
pub const log = @import("log.zig");
pub const logFn = log.logFn;
pub const panic = std.debug.FullPanic(log.onPanic);
pub const signatures = @import("signatures.zig");
pub const images = @import("images.zig");
pub const workbench = @import("workbench.zig");
pub const testing = @import("testing.zig");

test {
    std.testing.refAllDecls(@This());
    _ = log;
    _ = @import("multi_game.zig");
    _ = hooks;
    _ = overlay;
    _ = threads;
    _ = display;
    _ = tasks;
    _ = keybinds;
    _ = timing;
    _ = signatures;
    _ = salamander;
    _ = images;
    _ = workbench;
    _ = Owner;
}
