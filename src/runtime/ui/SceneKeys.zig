//! The scene window's keys. Bindings, not ImGui's keys, so they work while the free camera has Ctrl
//! or Z.

const SceneKeys = @This();

const std = @import("std");
const ui = @import("wraith_ui");
const Atomic = @import("tuft_arch").atomic.Value;
const tuft_input = @import("tuft_input");
const Keybinds = tuft_input.Keybinds;

const Registry = @import("../settings/Registry.zig");
const Settings = @import("../Settings.zig");

pub const Action = enum { window, undo, redo, freeze, focus, clean };

const Key = struct {
    setting: *Registry.Setting = undefined,
    pressed: Atomic(bool) = .init(false),

    fn fired(ctx: *anyopaque, phase: Keybinds.Phase) void {
        const self: *Key = @ptrCast(@alignCast(ctx));
        if (phase == .pressed) self.pressed.store(true, .release);
    }
};

registry: *Registry,
keys: std.EnumArray(Action, Key) = .initFill(.{}),
added: usize = 0,

/// Keep it where it is, since its keys point at it.
pub fn init(self: *SceneKeys, registry: *Registry) !void {
    self.* = .{ .registry = registry };
    errdefer self.deinit();
    for (std.enums.values(Action)) |action| {
        const key = self.keys.getPtr(action);
        // Photo mode's and posing's keep their old ids, so bindings carry over
        const id, const label, const chord: tuft_input.Chord, const section, const heading, const consume = switch (action) {
            .window => .{ "wraith.posing.window", "Open or close Photo Mode", .{ .key = .f7 }, "Photo Mode", "Window", true },
            .undo => .{ "wraith.undo", "Undo", .{ .key = .z, .mods = .{ .ctrl = true } }, "Controls", "Editing", false },
            .redo => .{ "wraith.redo", "Redo", .{ .key = .y, .mods = .{ .ctrl = true } }, "Controls", "Editing", false },
            .freeze => .{ "wraith.posing.freeze", "Freeze or unfreeze the character being posed", .{ .key = .f8 }, "Photo Mode", "Posing", true },
            // Only does anything while the scene window's focused, so the game keeps it otherwise
            .focus => .{ "wraith.posing.focus", "Orbit the camera round the picked bone", .{ .key = .keypad_decimal }, "Photo Mode", "Posing", false },
            .clean => .{ "wraith.clean_shot", "Hide or show the game's UI, for a clean shot", .{ .key = .f9 }, "Photo Mode", "Window", true },
        };
        key.setting = try registry.add(.{ .id = id, .name = label, .group = Settings.group, .section = section, .heading = heading, .kind = .{ .key = .{ .default = .one(chord), .consume = consume } } }, .{ .key = .{ .ctx = key, .call = Key.fired } });
        self.added += 1;
    }
}

pub fn deinit(self: *SceneKeys) void {
    for (std.enums.values(Action)[0..self.added]) |action| self.registry.remove(self.keys.getPtr(action).setting);
    self.added = 0;
}

/// Whether it's been pressed since it was last asked.
pub fn take(self: *SceneKeys, action: Action) bool {
    return self.keys.getPtr(action).pressed.swap(false, .acq_rel);
}

/// Like "Ctrl+Z", for tooltips.
pub fn name(self: *SceneKeys, action: Action, buf: []u8) []const u8 {
    const keys = self.registry.get(self.keys.getPtr(action).setting).key orelse return "No key";
    return ui.chordName(buf, keys.first());
}
