//! Small icon buttons for the scene window: tools along its top, and buttons at the end of rows.

const ui = @import("wraith_ui");

/// An icon button, lit while it's on.
pub fn toolButton(label: [:0]const u8, on: bool, comptime tip: []const u8, args: anytype) bool {
    const lit: ui.StyleColors = if (on) ui.withStyleColor(.button, .button_active) else ui.withColor(.button, @as(u32, 0));
    defer lit.end();
    const clicked = ui.iconButton(label, "");
    ui.tooltip(tip, args);
    return clicked;
}

/// A button on a row, flat till it's hovered, and lit while it's on.
pub fn rowIcon(label: [:0]const u8, on: bool, comptime tip: []const u8, args: anytype) bool {
    const lit: ui.StyleColors = if (on) ui.withStyleColor(.button, .button_active) else ui.withColor(.button, @as(u32, 0));
    defer lit.end();
    const flat = ui.styleVars(.{ .frame_padding = .{ 0, 0 } });
    defer flat.end();
    const clicked = ui.buttonSized(label, .{ iconWidth(), ui.getTextLineHeight() });
    ui.tooltip(tip, args);
    return clicked;
}

pub fn iconWidth() f32 {
    return ui.getTextLineHeight() + ui.scaled(4);
}
