//! A popup for renaming something: `start` it with the name, then `draw` it each frame, in the same ID
//! scope, till it gives the new one.

const Rename = @This();

const std = @import("std");
const ui = @import("wraith_ui");

id: u64 = 0,
buf: [64]u8 = @splat(0),

pub fn start(self: *Rename, id: u64, name: []const u8) void {
    self.id = id;
    const n = @min(name.len, self.buf.len - 1);
    @memcpy(self.buf[0..n], name[0..n]);
    self.buf[n] = 0;
    ui.openPopup("##renaming");
}

/// The new name once it's entered, good till the next `start`.
pub fn draw(self: *Rename) ?struct { id: u64, name: []const u8 } {
    const pop = ui.popup("##renaming") orelse return null;
    defer pop.end();
    if (ui.isWindowAppearing()) ui.raw("ImGui_SetKeyboardFocusHere")();
    ui.setNextItemWidth(ui.scaled(220));
    const entered = ui.inputTextWith("##name", &self.buf, .{ .flags = .{ .enter_returns_true = true, .auto_select_all = true } });
    ui.sameLine();
    if (!entered and !ui.button("Rename")) return null;
    ui.raw("ImGui_CloseCurrentPopup")();
    const name = std.mem.sliceTo(&self.buf, 0);
    if (name.len == 0) return null;
    return .{ .id = self.id, .name = name };
}
