//! Game textures for viewers: asked of their library, copied back from the GPU through the overlay, then
//! decoded on a job. Start one from any thread and poll it from the viewer's.

const std = @import("std");
const core = @import("wraith_core");
const com = @import("tuft_sys").com;
const readback = @import("tuft_imgui").readback;
const texzel = @import("tuft_image").texzel;
const W = @import("wraith_api").wraith;

const Jobs = @import("../Jobs.zig");
const Resources = @import("../Resources.zig");
const area = @import("resources_area.zig");
const ui = @import("ui.zig");

const gpa = core.heap.main;
const DxgiFormat = texzel.container.dds.Format;

pub const Texel = texzel.pixel_formats.RGBA16F;

pub const Stage = enum(u8) { asking, reading, decoding, done, failed };

pub const Failure = enum {
    none,
    /// The library has no texture for it
    not_texture,
    /// The library's gone, or failed
    no_library,
    /// No overlay drawing in the game to copy it with
    no_overlay,
    /// The API or format can't be read
    unsupported,
    /// The API wouldn't give it up
    unreadable,
    /// The overlay went first
    dropped,
    /// Too many reads waiting
    busy,
    /// texzel couldn't decode it
    undecodable,
    out_of_memory,

    pub fn text(self: Failure) []const u8 {
        return switch (self) {
            .none => "",
            .not_texture => "It isn't a texture its library can hand over.",
            .no_library => "Its library couldn't be asked.",
            .no_overlay => "Textures are copied through the overlay, which isn't drawing in the game.",
            .unsupported => "Its graphics API or format can't be read yet.",
            .unreadable => "The graphics API wouldn't give it up.",
            .dropped => "The overlay stopped before it was copied.",
            .busy => "Too many textures are being read. Try again.",
            .undecodable => "Its pixels couldn't be decoded.",
            .out_of_memory => "Out of memory.",
        };
    }
};

/// One mip of one texture. The viewer and the work each hold a ref.
pub const Load = struct {
    /// 0 and empty till found, when it's by `asked`
    library: u64,
    path: []u8,
    /// What a plugin reported the game asking for, found in its libraries first
    asked: ?Asked = null,
    mip: u32,
    refs: std.atomic.Value(u32) = .init(2),
    stage: std.atomic.Value(Stage) = .init(.asking),
    // Set before `stage` moves past them
    failure: Failure = .none,
    /// What the library said
    info: W.Resources.Texture = std.mem.zeroes(W.Resources.Texture),
    /// What the GPU had, as `DXGI_FORMAT` and its API's own
    format: u32 = 0,
    native_format: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pixels: []Texel = &.{},
    // Till decoded
    pitch: u32 = 0,
    bytes: []u8 = &.{},
    /// The library's ref on a D3D texture, till it's copied
    holding: bool = false,

    /// Asks for `mip` of the item at `path` in a library.
    pub fn start(library: u64, path: []const u8, mip: u32) error{ OutOfMemory, Stopped }!*Load {
        const self = try gpa.create(Load);
        errdefer gpa.destroy(self);
        self.* = .{ .library = library, .path = try gpa.dupe(u8, path), .mip = mip };
        errdefer gpa.free(self.path);
        Jobs.global.run(.{ .name = "read a game texture" }, ask, .{self}) catch return error.Stopped;
        return self;
    }

    /// Asks for `mip` of the item an id a plugin reported names, like a request's.
    pub fn startAsked(asked: Asked, mip: u32) error{ OutOfMemory, Stopped }!*Load {
        const self = try gpa.create(Load);
        errdefer gpa.destroy(self);
        self.* = .{ .library = 0, .path = &.{}, .asked = asked, .mip = mip };
        Jobs.global.run(.{ .name = "read a game texture" }, ask, .{self}) catch return error.Stopped;
        return self;
    }

    pub fn poll(self: *const Load) Stage {
        return self.stage.load(.acquire);
    }

    /// The viewer's, once. The rest goes with the work.
    pub fn release(self: *Load) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        gpa.free(self.path);
        gpa.free(self.pixels);
        gpa.free(self.bytes);
        gpa.destroy(self);
    }

    fn ask(self: *Load) void {
        if (self.asked) |*asked| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const found = area.itemOf(arena.allocator(), asked.plugin.message(), &asked.id) catch |err| return self.fail(if (err == error.NotFound) .not_texture else .no_library);
            self.path = gpa.dupe(u8, found.path) catch return self.fail(.out_of_memory);
            self.library = found.library;
        }
        self.info = area.textureOf(self.library, self.path) catch |err| return self.fail(if (err == error.NotFound) .not_texture else .no_library);
        self.holding = isD3d(self.info.api);
        if (self.info.mips > 0) self.mip = @min(self.mip, self.info.mips - 1);
        const source = sourceOf(self.info) orelse {
            self.letGo();
            return self.fail(.unsupported);
        };
        self.stage.store(.reading, .release);
        if (!ui.readTexture(.{ .source = source, .mip = self.mip, .sink = .of(Load, self, onResult) })) {
            self.letGo();
            self.fail(.no_overlay);
        }
    }

    /// Render thread. Copies the pixels out and decodes them on a job.
    fn onResult(self: *Load, result: readback.Result) void {
        self.letGo();
        const t = switch (result) {
            .done => |t| t,
            .failed => |why| return self.fail(switch (why) {
                .unsupported => .unsupported,
                .unreadable => .unreadable,
                .full => .busy,
                .dropped => .dropped,
            }),
        };
        self.bytes = gpa.dupe(u8, t.pixels) catch return self.fail(.out_of_memory);
        self.format = t.format;
        self.native_format = t.native_format;
        self.width = t.width;
        self.height = t.height;
        self.pitch = t.pitch;
        self.stage.store(.decoding, .release);
        Jobs.global.run(.{ .name = "decode a game texture" }, decode, .{self}) catch self.fail(.dropped);
    }

    fn decode(self: *Load) void {
        if (self.format == 0) return self.fail(.unsupported);
        const image = texzel.container.dds.decodeSurface(gpa, Texel, @fromBackingInt(@intCast(self.format)), .{ .width = self.width, .height = self.height }, self.pitch, self.bytes) catch |err| return self.fail(switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.UnsupportedFormat => .unsupported,
            else => .undecodable,
        });
        // Its pixels are kept, the rest freed
        self.pixels = image.data;
        gpa.destroy(image);
        gpa.free(self.bytes);
        self.bytes = &.{};
        self.stage.store(.done, .release);
        self.release();
    }

    fn fail(self: *Load, why: Failure) void {
        self.failure = why;
        self.stage.store(.failed, .release);
        self.release();
    }

    /// Drops the library's ref on a D3D texture.
    fn letGo(self: *Load) void {
        if (!self.holding) return;
        self.holding = false;
        if (self.info.handle != 0) com.release(@as(*anyopaque, @ptrFromInt(@as(usize, @intCast(self.info.handle)))));
    }
};

/// An id a plugin reported, like a request's first.
pub const Asked = struct {
    plugin: @import("tuft_text").Message(32),
    id: Resources.Id,

    pub fn eql(a: *const Asked, b: *const Asked) bool {
        return std.mem.eql(u8, a.plugin.message(), b.plugin.message()) and a.id.eql(&b.id);
    }
};

fn isD3d(api: W.GraphicsApi) bool {
    return api == .d3d9 or api == .d3d10 or api == .d3d11 or api == .d3d12;
}

/// What the overlay reads, from what the library said. 0 states and layouts mean shader read.
pub fn sourceOf(info: W.Resources.Texture) ?readback.Source {
    if (info.handle == 0) return null;
    const handle: usize = @intCast(info.handle);
    return switch (info.api) {
        .d3d11 => .{ .d3d11 = @ptrFromInt(handle) },
        .d3d10 => .{ .d3d10 = @ptrFromInt(handle) },
        .d3d9 => .{ .d3d9 = @ptrFromInt(handle) },
        .d3d12 => .{ .d3d12 = if (info.state == 0) .{ .resource = @ptrFromInt(handle) } else .{ .resource = @ptrFromInt(handle), .state = info.state } },
        .opengl => .{ .opengl = std.math.cast(u32, info.handle) orelse return null },
        .vulkan => .{ .vulkan = .{
            .image = info.handle,
            .format = info.format,
            .width = info.width,
            .height = info.height,
            .layout = if (info.state == 0) 5 else info.state,
        } },
        else => null,
    };
}

/// Like `BC7_UNORM_SRGB`, or the number for ones without a name.
pub fn formatName(format: u32, buf: []u8) []const u8 {
    if (std.enums.tagName(DxgiFormat, @fromBackingInt(@intCast(format)))) |name| {
        const n = @min(name.len, buf.len);
        for (buf[0..n], name[0..n]) |*o, ch| o.* = std.ascii.toUpper(ch);
        return buf[0..n];
    }
    return std.fmt.bufPrint(buf, "{d}", .{format}) catch "";
}

test "sources from what libraries say" {
    const t = std.testing;
    const gl = sourceOf(.{ .api = .opengl, .handle = 7, .state = 0, .format = 0, .width = 1, .height = 1, .mips = 1, .crop_x = 0, .crop_y = 0, .crop_width = 0, .crop_height = 0 }).?;
    try t.expectEqual(@as(u32, 7), gl.opengl);
    const vk = sourceOf(.{ .api = .vulkan, .handle = 9, .state = 0, .format = 37, .width = 4, .height = 2, .mips = 1, .crop_x = 0, .crop_y = 0, .crop_width = 0, .crop_height = 0 }).?;
    try t.expectEqual(@as(u32, 5), vk.vulkan.layout);
    const d12 = sourceOf(.{ .api = .d3d12, .handle = 16, .state = 0, .format = 0, .width = 1, .height = 1, .mips = 1, .crop_x = 0, .crop_y = 0, .crop_width = 0, .crop_height = 0 }).?;
    try t.expectEqual(@as(u32, 0xC0), d12.d3d12.state);
    try t.expectEqual(@as(?readback.Source, null), sourceOf(.{ .api = .unknown, .handle = 1, .state = 0, .format = 0, .width = 1, .height = 1, .mips = 1, .crop_x = 0, .crop_y = 0, .crop_width = 0, .crop_height = 0 }));
    var buf: [32]u8 = undefined;
    try t.expectEqualStrings("BC7_UNORM_SRGB", formatName(99, &buf));
}
