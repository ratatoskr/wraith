//! A texture to look at, in any window: zoom and pan, channels, exposure, and the texel under the mouse.
//! Its pixels are the caller's, kept till the next `show` or `deinit`. Zoomed in, texels are sharp squares;
//! zoomed out, they're averaged through mips, so it neither blurs nor shimmers.

const TextureView = @This();

const std = @import("std");
const core = @import("wraith_core");
const ui = @import("wraith_ui");
const Texture = @import("tuft_imgui").Texture;
const Texel = @import("../host/textures.zig").Texel;
const c = @import("imgui.zig").c;

const gpa = core.heap.main;
const min_zoom = 1.0 / 64.0;
const max_zoom = 64;
/// Texels per checkerboard square behind see-through ones
const checker = 8;
/// Down to 1 x 1 from the biggest side there is
const max_levels = std.math.log2_int(u32, Texture.max_side) + 2;

pub const Image = struct {
    width: u32,
    height: u32,
    pixels: []const Texel,
};

image: ?Image = null,
/// Each half the last, from level 1. Ours.
mips: [max_levels - 1][]Texel = @splat(&.{}),
levels: u8 = 1,
/// What's drawn at each level, made when first needed and again when how it's shown changes.
shown: [max_levels]?*Texture = @splat(null),
stale: bool = true,
/// Screen pixels per texel. 0 fits it in the view.
zoom: f32 = 0,
/// The image's center from the view's, in screen pixels.
pan: [2]f32 = .{ 0, 0 },
channels: [4]bool = @splat(true),
/// Stops brighter or darker, for HDR.
exposure: f32 = 0,
/// Bottom row first, as GL and Unity often keep them.
flip: bool = false,

pub fn deinit(self: *TextureView) void {
    self.dropShown();
    self.dropMips();
    self.* = .{};
}

/// Shows `image` from now, keeping how it's shown.
pub fn show(self: *TextureView, image: ?Image) void {
    self.dropMips();
    self.image = image;
    self.stale = true;
    if (image) |i| self.makeMips(i);
}

pub fn draw(self: *TextureView) void {
    const image = self.image orelse return ui.textDisabled("No texture.", .{});
    self.drawToolbar();
    if (self.stale) {
        self.stale = false;
        self.dropShown();
    }
    const line = c.ImGui_GetFrameHeightWithSpacing();
    var avail = c.ImGui_GetContentRegionAvail();
    avail.y -= line;
    if (avail.x < 8 or avail.y < 8) return;
    const hovered = self.drawCanvas(image, avail);
    if (hovered) |at| {
        const t = image.pixels[at[1] * image.width + at[0]];
        ui.textDisabled("{d}, {d}", .{ at[0], at[1] });
        ui.sameLine();
        ui.text("R {d:.3}  G {d:.3}  B {d:.3}  A {d:.3}", .{ @as(f32, t.r), @as(f32, t.g), @as(f32, t.b), @as(f32, t.a) });
    } else ui.textDisabled("{d} x {d}, {d:.0}%", .{ image.width, image.height, self.scaleFor(image, avail) * 100 });
}

fn drawToolbar(self: *TextureView) void {
    if (ui.smallButton("Fit")) {
        self.zoom = 0;
        self.pan = .{ 0, 0 };
    }
    ui.sameLine();
    if (ui.smallButton("1:1")) {
        self.zoom = 1;
        self.pan = .{ 0, 0 };
    }
    for ([_][:0]const u8{ "R", "G", "B", "A" }, &self.channels) |name, *on| {
        ui.sameLine();
        if (ui.checkbox(name, on)) self.stale = true;
    }
    ui.tooltip("One on its own shows as grey", .{});
    ui.sameLine();
    _ = ui.checkbox("Flip", &self.flip);
    ui.tooltip("Bottom row first, as GL and Unity often keep them", .{});
    ui.sameLine();
    c.ImGui_SetNextItemWidth(120);
    if (c.ImGui_SliderFloatEx("Exposure", &self.exposure, -8, 8, "%.1f", 0)) self.stale = true;
    if (c.ImGui_IsItemHovered(0) and c.ImGui_IsMouseDoubleClicked(0)) {
        self.exposure = 0;
        self.stale = true;
    }
}

fn scaleFor(self: *const TextureView, image: Image, avail: c.ImVec2) f32 {
    if (self.zoom > 0) return self.zoom;
    const w: f32 = @floatFromInt(image.width);
    const h: f32 = @floatFromInt(image.height);
    return @max(@min(avail.x / w, avail.y / h), min_zoom);
}

/// The texel under the mouse.
fn drawCanvas(self: *TextureView, image: Image, size: c.ImVec2) ?[2]u32 {
    const at = c.ImGui_GetCursorScreenPos();
    _ = c.ImGui_InvisibleButton("canvas", size, c.ImGuiButtonFlags_MouseButtonLeft | c.ImGuiButtonFlags_MouseButtonMiddle);
    const hovered = c.ImGui_IsItemHovered(0);
    const io = c.ImGui_GetIO();
    const w: f32 = @floatFromInt(image.width);
    const h: f32 = @floatFromInt(image.height);
    var scale = self.scaleFor(image, size);
    const center: [2]f32 = .{ at.x + size.x / 2 + self.pan[0], at.y + size.y / 2 + self.pan[1] };

    if (c.ImGui_IsItemActive()) {
        self.pan[0] += io.*.MouseDelta.x;
        self.pan[1] += io.*.MouseDelta.y;
    }
    if (hovered and io.*.MouseWheel != 0) {
        // Zooms about the mouse, so what's under it stays there
        const next = std.math.clamp(scale * std.math.pow(f32, 1.25, io.*.MouseWheel), min_zoom, max_zoom);
        const m: [2]f32 = .{ io.*.MousePos.x - center[0], io.*.MousePos.y - center[1] };
        self.pan[0] += m[0] - m[0] * next / scale;
        self.pan[1] += m[1] - m[1] * next / scale;
        self.zoom = next;
        scale = next;
    }

    const now: [2]f32 = .{ at.x + size.x / 2 + self.pan[0], at.y + size.y / 2 + self.pan[1] };
    const min: c.ImVec2 = .{ .x = now[0] - w * scale / 2, .y = now[1] - h * scale / 2 };
    const max: c.ImVec2 = .{ .x = min.x + w * scale, .y = min.y + h * scale };
    const list = c.ImGui_GetWindowDrawList();
    c.ImDrawList_PushClipRect(list, at, .{ .x = at.x + size.x, .y = at.y + size.y }, true);
    defer c.ImDrawList_PopClipRect(list);
    c.ImDrawList_AddRectFilled(list, at, .{ .x = at.x + size.x, .y = at.y + size.y }, 0xff202020);
    const level = self.levelFor(image, scale);
    if (self.shownAt(level)) |t| if (t.ref()) |ref| {
        const uv0: c.ImVec2 = if (self.flip) .{ .x = 0, .y = 1 } else .{ .x = 0, .y = 0 };
        const uv1: c.ImVec2 = if (self.flip) .{ .x = 1, .y = 0 } else .{ .x = 1, .y = 1 };
        // Magnified, each texel's a square; shrunk, the mip's already averaged it
        const sharp = scale * @as(f32, @floatFromInt(@as(u32, 1) << @intCast(level))) >= 1;
        const pio = c.ImGui_GetPlatformIO();
        if (sharp) if (pio.*.DrawCallback_SetSamplerNearest) |set| c.ImDrawList_AddCallbackEx(list, set, null, 0);
        c.ImDrawList_AddImageEx(list, ref, min, max, uv0, uv1, 0xffffffff);
        if (sharp) if (pio.*.DrawCallback_SetSamplerLinear) |set| c.ImDrawList_AddCallbackEx(list, set, null, 0);
    } else if (level >= self.levels) ui.textDisabled("Too big to show", .{});
    if (!hovered) return null;
    const tx = (io.*.MousePos.x - min.x) / scale;
    const ty = (io.*.MousePos.y - min.y) / scale;
    if (tx < 0 or ty < 0 or tx >= w or ty >= h) return null;
    const x: u32 = @intFromFloat(tx);
    const y: u32 = @intFromFloat(ty);
    return .{ x, if (self.flip) image.height - 1 - y else y };
}

/// The mip that shrinks by less than half when drawn at `scale`, or the first small enough to draw.
fn levelFor(self: *const TextureView, image: Image, scale: f32) u8 {
    var level: u8 = if (scale < 1) @intFromFloat(@min(@floor(-std.math.log2(scale)), max_levels)) else 0;
    level = @min(level, self.levels - 1);
    while (level < self.levels and (mipSide(image.width, level) > Texture.max_side or mipSide(image.height, level) > Texture.max_side)) level += 1;
    return level;
}

fn levelImage(self: *const TextureView, image: Image, level: u8) Image {
    if (level == 0) return image;
    return .{ .width = mipSide(image.width, level), .height = mipSide(image.height, level), .pixels = self.mips[level - 1] };
}

/// What's drawn at `level`, from its texels and how they're shown.
fn shownAt(self: *TextureView, level: u8) ?*Texture {
    if (level >= self.levels) return null;
    if (self.shown[level]) |t| return t;
    const image = self.levelImage(self.image.?, level);
    if (image.width == 0 or image.height == 0) return null;
    const rgba = gpa.alloc(u8, @as(usize, image.width) * image.height * 4) catch return null;
    shade(image, self.channels, self.exposure, rgba);
    self.shown[level] = Texture.adopt(gpa, image.width, image.height, rgba) catch null;
    return self.shown[level];
}

fn dropShown(self: *TextureView) void {
    for (&self.shown) |*t| if (t.*) |shown| {
        shown.destroy();
        t.* = null;
    };
}

/// Halves it down to 1 x 1, or as far as memory goes.
fn makeMips(self: *TextureView, image: Image) void {
    var last = image;
    while ((last.width > 1 or last.height > 1) and self.levels < max_levels) {
        const next = gpa.alloc(Texel, @as(usize, mipSide(last.width, 1)) * mipSide(last.height, 1)) catch return;
        halve(last, next);
        self.mips[self.levels - 1] = next;
        self.levels += 1;
        last = .{ .width = mipSide(last.width, 1), .height = mipSide(last.height, 1), .pixels = next };
    }
}

fn dropMips(self: *TextureView) void {
    for (self.mips[0 .. self.levels - 1]) |m| gpa.free(m);
    self.mips = @splat(&.{});
    self.levels = 1;
}

fn mipSide(side: u32, level: u8) u32 {
    return @max(side >> @intCast(level), 1);
}

/// Each texel of `out` the average of the 2 x 2 it covers, the last row or column repeated past odd sides.
pub fn halve(from: Image, out: []Texel) void {
    const w = mipSide(from.width, 1);
    const h = mipSide(from.height, 1);
    for (0..h) |y| for (0..w) |x| {
        var sum: @Vector(4, f32) = @splat(0);
        for (0..2) |dy| for (0..2) |dx| {
            const t = from.pixels[@min(2 * y + dy, from.height - 1) * from.width + @min(2 * x + dx, from.width - 1)];
            sum += .{ t.r, t.g, t.b, t.a };
        };
        const avg = sum / @as(@Vector(4, f32), @splat(4));
        out[y * w + x] = .{ .r = @floatCast(avg[0]), .g = @floatCast(avg[1]), .b = @floatCast(avg[2]), .a = @floatCast(avg[3]) };
    };
}

/// The texels as shown, at full range: flipped, and with only the channels shown. One on its own is grey,
/// and alpha that's hidden is solid.
pub fn asShown(self: *const TextureView, image: Image, out: []Texel) void {
    var count: u32 = 0;
    var only: usize = 0;
    for (self.channels, 0..) |on, i| if (on) {
        count += 1;
        only = i;
    };
    for (0..image.height) |y| {
        const from = if (self.flip) image.height - 1 - y else y;
        for (image.pixels[from * image.width ..][0..image.width], out[y * image.width ..][0..image.width]) |t, *o| {
            const v: [4]f16 = .{ t.r, t.g, t.b, t.a };
            if (count == 1) {
                o.* = .{ .r = v[only], .g = v[only], .b = v[only], .a = 1 };
                continue;
            }
            o.* = .{
                .r = if (self.channels[0]) v[0] else 0,
                .g = if (self.channels[1]) v[1] else 0,
                .b = if (self.channels[2]) v[2] else 0,
                .a = if (self.channels[3]) v[3] else 1,
            };
        }
    }
}

/// 8-bit RGBA from the texels: color times the exposure, see-through ones over a checkerboard,
/// and a channel on its own as grey.
pub fn shade(image: Image, channels: [4]bool, exposure: f32, out: []u8) void {
    const gain = std.math.exp2(exposure);
    var count: u32 = 0;
    var only: usize = 0;
    for (channels, 0..) |on, i| if (on) {
        count += 1;
        only = i;
    };
    for (0..image.height) |y| for (0..image.width) |x| {
        const t = image.pixels[y * image.width + x];
        const v: [4]f32 = .{ t.r, t.g, t.b, t.a };
        var rgb: [3]f32 = undefined;
        if (count == 1) {
            const g = if (only == 3) v[3] else v[only] * gain;
            rgb = .{ g, g, g };
        } else {
            for (&rgb, 0..) |*o, i| o.* = if (channels[i]) v[i] * gain else 0;
            if (channels[3]) {
                const a = std.math.clamp(v[3], 0, 1);
                const back: f32 = if (((x / checker) ^ (y / checker)) & 1 == 1) 0.45 else 0.3;
                for (&rgb) |*o| o.* = o.* * a + back * (1 - a);
            }
        }
        const px = out[(y * image.width + x) * 4 ..][0..4];
        for (rgb, px[0..3]) |f, *o| o.* = @intFromFloat(std.math.clamp(f, 0, 1) * 255 + 0.5);
        px[3] = 255;
    };
}

test "shading picks channels, brightens, and shows alpha over a checkerboard" {
    const t = std.testing;
    const texels = [_]Texel{ .{ .r = 0.25, .g = 0.5, .b = 1, .a = 0 }, .{ .r = 0.25, .g = 0.5, .b = 1, .a = 1 } };
    const image: Image = .{ .width = 2, .height = 1, .pixels = &texels };
    var out: [8]u8 = undefined;
    shade(image, .{ true, true, true, true }, 0, &out);
    // Clear shows the checkerboard, solid shows itself
    try t.expectEqualSlices(u8, &.{ 77, 77, 77, 255, 64, 128, 255, 255 }, &out);
    shade(image, .{ false, true, false, false }, 1, &out);
    try t.expectEqualSlices(u8, &.{ 255, 255, 255, 255 }, out[0..4]);
    shade(image, .{ false, false, false, true }, 0, &out);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 255, 255, 255, 255, 255 }, &out);
}

test "what's saved is what's shown, flipped and by channel" {
    const t = std.testing;
    const texels = [_]Texel{ .{ .r = 0.25, .g = 0.5, .b = 1, .a = 0 }, .{ .r = 1, .g = 0, .b = 0, .a = 0.5 } };
    const image: Image = .{ .width = 1, .height = 2, .pixels = &texels };
    var out: [2]Texel = undefined;
    var view: TextureView = .{ .flip = true, .channels = .{ true, false, true, false } };
    view.asShown(image, &out);
    try t.expectEqual(Texel{ .r = 1, .g = 0, .b = 0, .a = 1 }, out[0]);
    try t.expectEqual(Texel{ .r = 0.25, .g = 0, .b = 1, .a = 1 }, out[1]);
    view = .{ .channels = .{ false, true, false, false } };
    view.asShown(image, &out);
    try t.expectEqual(Texel{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 1 }, out[0]);
}

test "mips average texels down to one" {
    const t = std.testing;
    const texels = [_]Texel{ .{ .r = 0, .g = 1, .b = 0, .a = 1 }, .{ .r = 1, .g = 1, .b = 0, .a = 0 }, .{ .r = 0, .g = 0, .b = 1, .a = 1 }, .{ .r = 1, .g = 0, .b = 1, .a = 0 } };
    var view: TextureView = .{};
    defer view.deinit();
    view.show(.{ .width = 2, .height = 2, .pixels = &texels });
    try t.expectEqual(2, view.levels);
    try t.expectEqual(Texel{ .r = 0.5, .g = 0.5, .b = 0.5, .a = 0.5 }, view.mips[0][0]);
    // Shrunk by 4, the level that shrinks by less than half again; never past the last
    try t.expectEqual(0, view.levelFor(view.image.?, 1.5));
    try t.expectEqual(1, view.levelFor(view.image.?, 0.5));
    try t.expectEqual(1, view.levelFor(view.image.?, 0.01));
    // Odd sides repeat their last texel
    var out: [1]Texel = undefined;
    halve(.{ .width = 3, .height = 1, .pixels = texels[0..3] }, &out);
    try t.expectEqual(Texel{ .r = 0.5, .g = 1, .b = 0, .a = 0.5 }, out[0]);
}
