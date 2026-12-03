//! A game texture from a Resources library, copied back from the GPU: the texture beside what it is.

const TextureViewer = @This();

const std = @import("std");
const core = @import("wraith_core");
const ui = @import("wraith_ui");

const Workbench = @import("../Workbench.zig");
const TextureView = @import("../../TextureView.zig");
const textures = @import("../../../host/textures.zig");
const texzel = @import("tuft_image").texzel;
const tuft_window = @import("tuft_window");
const Files = @import("../../../Files.zig");

const gpa = core.heap.main;
const working_color: ui.Color = .{ 1, 0.75, 0.3, 1 };

wb: *Workbench,
window: *ui.Window = undefined,
/// 0 and empty till found, when it's by `asked`
library: u64 = 0,
path: []u8 = &.{},
asked: ?textures.Asked = null,
name: []u8 = &.{},
type: []u8 = &.{},
mip: u32 = 0,
load: ?*textures.Load = null,
/// The last one that worked, kept while another mip loads.
loaded: ?*textures.Load = null,
view: TextureView = .{},
split: ui.Split = .{ .ratio = 0.75 },
/// All of an atlas, not just the sprite in it
whole: bool = false,
/// The sprite's part of the loaded mip, when it's shown alone
cropped: []textures.Texel = &.{},
/// What the last export said
exported: ?@import("tuft_devtools").Problem = null,

pub fn deinit(self: *TextureViewer) void {
    self.view.deinit();
    gpa.free(self.cropped);
    if (self.load) |l| l.release();
    if (self.loaded) |l| l.release();
    gpa.free(self.path);
    gpa.free(self.name);
    gpa.free(self.type);
}

/// The item at `path` in a library.
pub fn open(self: *TextureViewer, library: u64, path: []const u8, name: []const u8, type_: []const u8) !void {
    self.view.flip = self.wb.textureFlip();
    self.library = library;
    self.path = try gpa.dupe(u8, path);
    self.name = try gpa.dupe(u8, name);
    self.type = try gpa.dupe(u8, type_);
    self.read();
}

/// The item an id a plugin reported names, like a request's, found in its libraries.
pub fn openAsked(self: *TextureViewer, asked: textures.Asked, name: []const u8, type_: []const u8) !void {
    self.view.flip = self.wb.textureFlip();
    self.asked = asked;
    self.name = try gpa.dupe(u8, name);
    self.type = try gpa.dupe(u8, type_);
    self.read();
}

pub fn isOf(self: *const TextureViewer, library: u64, path: []const u8) bool {
    return self.library == library and std.mem.eql(u8, self.path, path);
}

pub fn isAsked(self: *const TextureViewer, asked: *const textures.Asked) bool {
    return if (self.asked) |*a| a.eql(asked) else false;
}

/// Its mip again, from the GPU.
fn read(self: *TextureViewer) void {
    if (self.load) |l| l.release();
    self.load = if (self.library == 0 and self.asked != null)
        textures.Load.startAsked(self.asked.?, self.mip) catch null
    else
        textures.Load.start(self.library, self.path, self.mip) catch null;
}

/// Types of the game's that may be textures, or that don't say.
pub fn mayShow(type_: []const u8) bool {
    return type_.len == 0 or std.mem.eql(u8, type_, "Object") or shows(type_);
}

/// Types that are textures or show one, like Unity's sprites, UI images and materials.
pub fn shows(type_: []const u8) bool {
    if (std.mem.indexOf(u8, type_, "Texture") != null) return true;
    const short = type_[if (std.mem.lastIndexOfScalar(u8, type_, '.')) |dot| dot + 1 else 0..];
    for ([_][]const u8{ "Sprite", "Image", "RawImage", "Material" }) |name| if (std.mem.eql(u8, short, name)) return true;
    return false;
}

test "crops follow mips and stay inside" {
    var info = std.mem.zeroes(@TypeOf(@as(textures.Load, undefined).info));
    try std.testing.expectEqual(null, cropAt(info, 0, 64, 64));
    info.crop_x = 10;
    info.crop_y = 20;
    info.crop_width = 13;
    info.crop_height = 8;
    try std.testing.expectEqual([4]u32{ 10, 20, 13, 8 }, cropAt(info, 0, 64, 64).?);
    // Halved, it keeps every texel it touches
    try std.testing.expectEqual([4]u32{ 5, 10, 7, 4 }, cropAt(info, 1, 32, 32).?);
    try std.testing.expectEqual([4]u32{ 10, 20, 4, 8 }, cropAt(info, 0, 14, 64).?);
    try std.testing.expect(shows("UnityEngine.UI.Image") and shows("Sprite") and shows("Texture2D") and !shows("GameObject"));
}

pub fn draw(self: *TextureViewer) void {
    self.poll();
    if (self.split.first("texture")) |part| {
        defer part.end();
        self.drawToolbar();
        if (self.loaded != null) {
            const flip = self.view.flip;
            self.view.draw();
            // The next ones opened flip the same
            if (self.view.flip != flip) self.wb.setTextureFlip(self.view.flip);
        } else if (self.load) |l| {
            if (l.poll() == .failed) ui.textWrapped("{s}", .{l.failure.text()}) else ui.textColored(working_color, "Copying it from the GPU...", .{});
        } else ui.textDisabled("Couldn't start reading it.", .{});
    }
    if (self.split.second("about")) |part| {
        defer part.end();
        self.drawAbout();
    }
}

/// Shows a load once it's decoded.
fn poll(self: *TextureViewer) void {
    const l = self.load orelse return;
    if (l.poll() != .done) return;
    if (self.loaded) |old| old.release();
    self.loaded = l;
    // Found, it's read straight from its library from now
    if (self.library == 0) if (gpa.dupe(u8, l.path)) |path| {
        gpa.free(self.path);
        self.path = path;
        self.library = l.library;
    } else |_| {};
    self.load = null;
    self.showLoaded();
}

/// The loaded mip, or the sprite's part of it.
fn showLoaded(self: *TextureViewer) void {
    const l = self.loaded orelse return;
    const full: TextureView.Image = .{ .width = l.width, .height = l.height, .pixels = l.pixels };
    const old = self.cropped;
    defer gpa.free(old);
    self.cropped = &.{};
    const r = (if (self.whole) null else cropAt(l.info, l.mip, l.width, l.height)) orelse return self.view.show(full);
    self.cropped = gpa.alloc(textures.Texel, @as(usize, r[2]) * r[3]) catch return self.view.show(full);
    for (0..r[3]) |row| @memcpy(self.cropped[row * r[2] ..][0..r[2]], l.pixels[(r[1] + row) * l.width + r[0] ..][0..r[2]]);
    self.view.show(.{ .width = r[2], .height = r[3], .pixels = self.cropped });
}

/// Its crop at `mip`, as x, y, width and height, within a mip that big. Null if it's all of it.
pub fn cropAt(info: @TypeOf(@as(textures.Load, undefined).info), mip: u32, width: u32, height: u32) ?[4]u32 {
    if (info.crop_width == 0 or info.crop_height == 0) return null;
    const shift: u5 = @intCast(@min(mip, 31));
    const step = @as(u64, 1) << shift;
    const x0: u32 = @intCast(@min(info.crop_x >> shift, width));
    const y0: u32 = @intCast(@min(info.crop_y >> shift, height));
    const x1: u32 = @intCast(@min((@as(u64, info.crop_x) + info.crop_width + step - 1) >> shift, width));
    const y1: u32 = @intCast(@min((@as(u64, info.crop_y) + info.crop_height + step - 1) >> shift, height));
    if (x1 <= x0 or y1 <= y0 or (x0 == 0 and y0 == 0 and x1 == width and y1 == height)) return null;
    return .{ x0, y0, x1 - x0, y1 - y0 };
}

/// Its mips, and exporting what's shown.
fn drawToolbar(self: *TextureViewer) void {
    const shown = self.loaded orelse self.load;
    const info = if (shown) |s| (if (s.poll() != .asking) s.info else null) else null;
    const mips = if (info) |i| @max(i.mips, 1) else 1;
    ui.setNextItemWidth(170);
    if (ui.comboBegin("##mip", ui.format("Mip {d}: {d} x {d}", .{ self.mip, mipSide(info, .width, self.mip), mipSide(info, .height, self.mip) }), .{})) |combo| {
        defer combo.end();
        for (0..mips) |m| {
            const mip: u32 = @intCast(m);
            if (ui.selectable(ui.format("Mip {d}: {d} x {d}###m{d}", .{ mip, mipSide(info, .width, mip), mipSide(info, .height, mip), mip }), mip == self.mip) and mip != self.mip) {
                self.mip = mip;
                self.read();
            }
        }
    }
    if (self.loaded) |l| if (l.info.crop_width > 0) {
        ui.sameLine();
        if (ui.checkbox("Whole atlas", &self.whole)) self.showLoaded();
        ui.tooltip("All of the texture the sprite's in, not just its part", .{});
    };
    ui.sameLine();
    {
        const off = ui.disabled(self.loaded == null);
        defer off.end();
        if (ui.smallButton("Export...")) ui.openPopup("export");
    }
    ui.tooltip("Saves the mip shown, flipped and with the channels shown, at full range", .{});
    if (ui.popup("export")) |popup| {
        defer popup.end();
        if (ui.menuItem("PNG", .{})) self.export_(.png);
        ui.tooltip("8 bits a channel, so HDR clamps", .{});
        if (ui.menuItem("EXR", .{})) self.export_(.exr);
        ui.tooltip("Half floats, so HDR survives", .{});
    }
    if (self.exported) |m| {
        ui.sameLine();
        ui.textDisabled("{s}", .{m.message()});
    }
}

fn mipSide(info: ?@TypeOf(@as(textures.Load, undefined).info), comptime side: enum { width, height }, mip: u32) u32 {
    const i = info orelse return 0;
    return @max(@field(i, @tagName(side)) >> @intCast(@min(mip, 31)), 1);
}

/// The loaded mip's texels as a file, where the user picks.
fn export_(self: *TextureViewer, comptime format: texzel.container.FileFormat) void {
    const l = self.loaded orelse return;
    const shown = self.view.image orelse return;
    const ext = "." ++ @tagName(format);
    const base = if (self.name.len > 0) self.name else std.fs.path.basenamePosix(self.path);
    const stem = base[0 .. base.len - std.fs.path.extension(base).len];
    var name_buf: [256]u8 = undefined;
    const mip_part = if (l.mip > 0) std.fmt.bufPrint(name_buf[128..], "_mip{d}", .{l.mip}) catch "" else "";
    const file_name = std.fmt.bufPrint(name_buf[0..128], "{s}{s}{s}", .{ stem[0..@min(stem.len, 100)], mip_part, ext }) catch ext;
    const picked = tuft_window.pickFile(gpa, .{
        .mode = .save,
        .owner = self.wb.dialogOwner(),
        .alive = self.wb.dialogAlive(),
        .title = "Export texture",
        .file_name = file_name,
        .kind = if (format == .png) "PNG image" else "OpenEXR image",
        .extension = ext,
    }) catch |err| return self.say("Couldn't show the file dialog: {t}", .{err});
    const path = picked orelse return;
    defer gpa.free(path);
    const texels = gpa.alloc(textures.Texel, shown.pixels.len) catch return self.say("Couldn't save it: out of memory", .{});
    defer gpa.free(texels);
    self.view.asShown(shown, texels);
    const image: texzel.core.RawImageData(textures.Texel) = .{ .allocator = gpa, .dimensions = .{ .width = shown.width, .height = shown.height }, .data = texels };
    const options: format.WriteOptions() = if (format == .exr) .{ .alpha = true } else .{};
    const bytes = texzel.container.write(gpa, format, textures.Texel, &image, options) catch |err| return self.say("Couldn't encode it: {t}", .{err});
    defer gpa.free(bytes);
    const io = self.wb.io orelse return self.say("Couldn't save it: no files", .{});
    Files.write(io, path, bytes) catch |err| return self.say("Couldn't save it: {t}", .{err});
    self.say("Saved {s}", .{std.fs.path.basename(path)});
}

fn say(self: *TextureViewer, comptime fmt: []const u8, args: anytype) void {
    self.exported = .init(fmt, args);
}

fn drawAbout(self: *TextureViewer) void {
    if (self.name.len > 0) ui.text("{s}", .{self.name});
    if (self.path.len > 0) ui.copyableText("path", "{s}", .{self.path}) else if (self.asked) |a| ui.copyableText("path", "{s}", .{a.id.text.message()});
    if (self.type.len > 0) ui.textDisabled("{s}", .{self.type});
    ui.separator();
    const shown = self.loaded orelse self.load orelse return;
    // The library's answer lands once it's past asking
    if (shown.poll() == .asking) return ui.textColored(working_color, "Asking its library...", .{});
    const info = shown.info;
    if (info.width > 0) ui.text("{d} x {d}", .{ info.width, info.height });
    ui.textDisabled("{t}", .{info.api});
    if (self.loaded) |l| {
        var buf: [64]u8 = undefined;
        ui.text("{s}", .{textures.formatName(l.format, &buf)});
        if (l.native_format != l.format) ui.textDisabled("{d} to its API", .{l.native_format});
        ui.textDisabled("Mip {d}: {d} x {d}", .{ l.mip, l.width, l.height });
    }
    if (self.load) |l| switch (l.poll()) {
        .failed => ui.textWrapped("{s}", .{l.failure.text()}),
        .done => {},
        else => ui.textColored(working_color, "Reading...", .{}),
    };
    if (ui.button("Read again")) self.read();
    ui.tooltip("Copies it from the GPU again, for one the game changes", .{});
}
