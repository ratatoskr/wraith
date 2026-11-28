//! The `Files`, `Vfs` and `Images` areas, from `files.sal`, `vfs.sal` and `images.sal`.

const std = @import("std");
const core = @import("wraith_core");

const api = @import("wraith_api");

const host = @import("root.zig");
const scratch = @import("scratch.zig");
const threads = @import("threads.zig");
const wraith = @import("wraith.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;
const c = @import("wraith_ui").c;

const sal = api.salamander;
const W = api.wraith;
pub const Files = W.Files;
pub const Vfs = W.Vfs;
pub const VfsWatch = W.Vfs.Watch;
pub const Images = W.Images;
pub const Image = W.Image;

const allocator = core.heap.main;

const Jobs = @import("../Jobs.zig");
const tuft_window = @import("tuft_window");
const Activity = @import("../Activity.zig");
const Owner = @import("tuft_event").Owner;
const GameInfo = @import("../GameInfo.zig");
const file_io = @import("../Files.zig");

// Files

const Access = enum { read, write };

/// Its folder for `root`, empty if it has none.
fn rootDir(loaded: *const Loaded, root: Files.Root) []const u8 {
    return switch (root) {
        .game_data => loaded.game_config_dir,
        .data => loaded.config_dir,
        .cache => loaded.cache_dir,
        .plugin => loaded.copy_dir,
        .game => std.fs.path.dirname(GameInfo.global.path()) orelse "",
        else => "",
    };
}

fn inside(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0 or !std.ascii.startsWithIgnoreCase(path, dir)) return false;
    return path.len == dir.len or std.fs.path.isSep(path[dir.len]);
}

/// `path` in `root`, or as it is if it's absolute, once it's allowed. Owned.
fn resolvePath(loaded: *Loaded, root: Files.Root, path: []const u8, access: Access) W.FileError![]u8 {
    if (path.len == 0) return sal.host().explain(error.InvalidPath, "the path is empty", .{});
    const absolute = std.fs.path.isAbsolute(path);
    const base = rootDir(loaded, root);
    if (!absolute and base.len == 0) return sal.host().explain(error.InvalidPath, "it has no {t} folder here", .{root});
    const joined = (if (absolute) allocator.dupe(u8, path) else std.fs.path.join(allocator, &.{ base, path })) catch return error.Failed;
    defer allocator.free(joined);
    const full = std.fs.path.resolve(allocator, &.{joined}) catch return error.Failed;
    errdefer allocator.free(full);
    if (!absolute and !inside(full, base)) return sal.host().explain(error.InvalidPath, "{s} leaves its {t} folder", .{ path, root });
    // Its own installed files are only to read, and the game's too without "files"
    const own = loaded.ownsPath(full) and !(access == .write and inside(full, loaded.copy_dir));
    const game = access == .read and inside(full, rootDir(loaded, .game));
    if (!own and !game and !granted(loaded, full, access) and !loaded.allows(.files)) {
        Activity.refused(.files, if (access == .write) "write" else "read", loaded.name, full);
        return wraith.undeclared(error.NotDeclared, "files");
    }
    return full;
}

/// What the player picked in a dialog, which the plugin may use till it unloads.
const Grant = struct {
    loaded: *Loaded,
    path: []u8,
    write: bool,
    /// Everything in it too.
    folder: bool,

    pub fn stop(_: *Grant) void {}

    pub fn free(g: *Grant) void {
        allocator.free(g.path);
        allocator.destroy(g);
    }
};

var grants: host.Owned(Grant) = .{};

/// What the player's picked for a plugin, for the Permissions panel.
pub const Picked = struct { path: []const u8, write: bool, folder: bool };

pub fn pickedCount(owner: *const Owner) u32 {
    return grants.count(owner);
}

/// Each of `owner`'s picks, under the list's lock.
pub fn eachPicked(owner: *const Owner, context: anytype, comptime f: fn (@TypeOf(context), Picked) void) void {
    const Visit = struct {
        fn one(ctx: @TypeOf(context), g: *Grant) void {
            f(ctx, .{ .path = g.path, .write = g.write, .folder = g.folder });
        }
    };
    grants.visit(owner, context, Visit.one);
}

fn grant(loaded: *Loaded, path: []const u8, write: bool, folder: bool) !void {
    const g = try allocator.create(Grant);
    errdefer allocator.destroy(g);
    g.* = .{ .loaded = loaded, .path = try allocator.dupe(u8, path), .write = write, .folder = folder };
    errdefer allocator.free(g.path);
    try grants.add(g);
}

fn granted(loaded: *Loaded, path: []const u8, access: Access) bool {
    const Key = struct { path: []const u8, access: Access };
    return grants.findWhere(&loaded.owner, Key{ .path = path, .access = access }, struct {
        fn match(g: *Grant, k: Key) bool {
            if (k.access == .write and !g.write) return false;
            return if (g.folder) inside(k.path, g.path) else std.ascii.eqlIgnoreCase(k.path, g.path);
        }
    }.match) != null;
}

fn fileError(err: file_io.Error) W.FileError {
    return switch (err) {
        error.OutOfMemory => error.Failed,
        inline else => |e| e,
    };
}

const ReadPromise = sal.Plain(Files, "read");
const WritePromise = sal.Plain(Files, "write");
const AppendPromise = sal.Plain(Files, "append");
const ListPromise = sal.Plain(Files, "list");
const StatPromise = sal.Plain(Files, "stat");
const RemovePromise = sal.Plain(Files, "remove");
const MovePromise = sal.Plain(Files, "move");
const MakeDirPromise = sal.Plain(Files, "makeDir");

fn Back(comptime P: type) type {
    return threads.Back(wraith.ResolverOf(P));
}

/// One call, run on a worker. Owns its paths and bytes.
const FileJob = struct {
    path: []u8,
    /// The plugin's name, for the Permissions panel, copied since it can go first.
    who: []u8 = &.{},
    to: []u8 = &.{},
    bytes: []u8 = &.{},
    max: usize = file_io.default_max,
    work: union(enum) {
        read: Back(ReadPromise),
        write: Back(WritePromise),
        append: Back(AppendPromise),
        list: Back(ListPromise),
        stat: Back(StatPromise),
        remove: Back(RemovePromise),
        move: Back(MovePromise),
        make_dir: Back(MakeDirPromise),
    },

    fn free(job: *FileJob) void {
        allocator.free(job.path);
        if (job.who.len > 0) allocator.free(job.who);
        if (job.to.len > 0) allocator.free(job.to);
        if (job.bytes.len > 0) allocator.free(job.bytes);
        allocator.destroy(job);
    }

    fn run(job: *FileJob) void {
        defer job.free();
        const before = Activity.actFor(job.who);
        defer Activity.done(before);
        const io = wraith.ioOf() orelse return switch (job.work) {
            inline else => |r| r.fail(error.Failed),
        };
        switch (job.work) {
            .read => |r| {
                const bytes = file_io.readHere(io, allocator, job.path, job.max) catch |err| return r.fail(fileError(err));
                defer allocator.free(bytes);
                const blob = sal.blobs.copy(bytes) catch return r.fail(error.Failed);
                r.settle(blob);
            },
            .write => |r| if (file_io.writeHere(io, job.path, job.bytes)) r.settle({}) else |err| r.fail(fileError(err)),
            .append => |r| if (file_io.appendHere(io, job.path, job.bytes)) r.settle({}) else |err| r.fail(fileError(err)),
            .list => |r| {
                const infos = file_io.listHere(io, allocator, job.path) catch |err| return r.fail(fileError(err));
                defer file_io.freeList(allocator, infos);
                const a = r.allocator();
                const out = a.alloc(api.wraith_raw.Wraith_Files_Info, infos.len) catch return r.fail(error.Failed);
                for (infos, out) |i, *o| o.* = rawInfo(i, r.hold(i.name) catch return r.fail(error.Failed));
                r.settle(out);
            },
            .stat => |r| {
                const info = file_io.statHere(io, job.path) catch |err| return r.fail(fileError(err));
                r.settle(rawInfo(info, r.hold(std.fs.path.basename(job.path)) catch return r.fail(error.Failed)));
            },
            .remove => |r| if (file_io.removeHere(io, job.path)) r.settle({}) else |err| r.fail(fileError(err)),
            .move => |r| if (file_io.moveHere(io, job.path, job.to)) r.settle({}) else |err| r.fail(fileError(err)),
            .make_dir => |r| if (file_io.makeDirHere(io, job.path)) r.settle({}) else |err| r.fail(fileError(err)),
        }
    }
};

fn rawInfo(i: file_io.Info, name: []const u8) api.wraith_raw.Wraith_Files_Info {
    return .{ .name = .init(name), .directory = i.directory, .size = i.size, .modified_ms = i.modified_ms };
}

/// Starts `work` on `path`, failing the promise now if it's not allowed.
fn startFile(comptime P: type, comptime field: []const u8, loaded: *Loaded, root: Files.Root, path: []const u8, access: Access, extra: anytype) P {
    // `to` is ours, freed with the job or here
    const to: []u8 = if (@hasField(@TypeOf(extra), "to")) extra.to else &.{};
    const pair = P.make() catch {
        if (to.len > 0) allocator.free(to);
        return .{};
    };
    const full = resolvePath(loaded, root, path, access) catch |err| {
        if (to.len > 0) allocator.free(to);
        pair.resolver.fail(err);
        return pair.promise;
    };
    const job = allocator.create(FileJob) catch {
        if (to.len > 0) allocator.free(to);
        allocator.free(full);
        pair.resolver.fail(error.Failed);
        return pair.promise;
    };
    job.* = .{ .path = full, .to = to, .work = @unionInit(@FieldType(FileJob, "work"), field, .of(pair.resolver, loaded)) };
    job.who = allocator.dupe(u8, loaded.name) catch &.{};
    if (@hasField(@TypeOf(extra), "bytes")) job.bytes = allocator.dupe(u8, extra.bytes) catch {
        job.free();
        pair.resolver.fail(error.Failed);
        return pair.promise;
    };
    if (@hasField(@TypeOf(extra), "max")) job.max = extra.max;
    Jobs.global.run(.{ .name = "file " ++ field, .group = loaded.name }, FileJob.run, .{job}) catch {
        const r = @field(job.work, field);
        job.free();
        r.fail(error.Failed);
    };
    return pair.promise;
}

const PickPromise = sal.Plain(Files, "pickFile");

/// A file or folder dialog on a job, since it blocks. Only enters the owner to hand back the path, so
/// unloading doesn't wait for it.
const Dialog = struct {
    arena: std.heap.ArenaAllocator,
    owner: *sal.Owner,
    loaded: *Loaded,
    what: union(enum) {
        file: struct { resolver: Back(PickPromise), options: tuft_window.FileDialog },
        folder: struct { resolver: Back(PickPromise), options: tuft_window.FolderDialog },
    },

    fn start(comptime kind: enum { file, folder }, loaded: *Loaded, options: anytype) PickPromise {
        const pair = PickPromise.make() catch return .{};
        const t = wraith.tablesOf(loaded) orelse {
            pair.resolver.drop();
            return pair.promise;
        };
        const d = allocator.create(Dialog) catch {
            pair.resolver.fail(error.Failed);
            return pair.promise;
        };
        d.* = .{ .arena = .init(allocator), .owner = t.owner, .loaded = loaded, .what = undefined };
        // The plugin's strings are only borrowed for the call
        const a = d.arena.allocator();
        const over = host.ui.dialogOver();
        const copied = copy: {
            const title = a.dupe(u8, options.title) catch break :copy false;
            const folder = a.dupe(u8, options.folder) catch break :copy false;
            if (kind == .file) {
                d.what = .{ .file = .{ .resolver = .of(pair.resolver, loaded), .options = .{
                    .mode = if (options.save) .save else .open,
                    .over = over,
                    .title = title,
                    .folder = folder,
                    .file_name = a.dupe(u8, options.file_name) catch break :copy false,
                    .kind = a.dupe(u8, options.kind) catch break :copy false,
                    .extension = a.dupe(u8, options.extension) catch break :copy false,
                } } };
            } else {
                d.what = .{ .folder = .{ .resolver = .of(pair.resolver, loaded), .options = .{ .over = over, .title = title, .folder = folder } } };
            }
            break :copy true;
        };
        const started = copied and if (Jobs.global.run(.{ .name = "file dialog", .group = loaded.name }, run, .{d})) |_| true else |_| false;
        if (!started) {
            d.arena.deinit();
            allocator.destroy(d);
            pair.resolver.fail(error.Failed);
        }
        return pair.promise;
    }

    fn run(d: *Dialog) void {
        defer {
            d.arena.deinit();
            allocator.destroy(d);
        }
        switch (d.what) {
            inline else => |w, tag| {
                const picked = switch (tag) {
                    .file => tuft_window.pickFile(allocator, w.options),
                    .folder => tuft_window.pickFolder(allocator, w.options),
                };
                const path = picked catch null;
                defer if (path) |p| allocator.free(p);
                if (!d.owner.enter()) return w.resolver.drop();
                defer d.owner.leave();
                _ = picked catch return w.resolver.fail(error.Failed);
                const got = path orelse return w.resolver.settle(null);
                // The player chose it, so the plugin may use it
                const write = tag == .folder or w.options.mode == .save;
                grant(d.loaded, got, write, tag == .folder) catch return w.resolver.fail(error.Failed);
                w.resolver.settle(w.resolver.hold(got) catch return w.resolver.fail(error.Failed));
            },
        }
    }
};

pub const FilesImpl = struct {
    pub fn pickFile(loaded: *Loaded, options: Files.FileDialog) PickPromise {
        return Dialog.start(.file, loaded, options);
    }

    pub fn pickFolder(loaded: *Loaded, options: Files.FolderDialog) sal.Plain(Files, "pickFolder") {
        return Dialog.start(.folder, loaded, options);
    }

    pub fn resolve(loaded: *Loaded, root: Files.Root, path: []const u8) sal.Plain(Files, "resolve") {
        const full = resolvePath(loaded, root, path, .read) catch |err| return err;
        defer allocator.free(full);
        return scratch.dupe(u8, full) catch error.Failed;
    }

    pub fn read(loaded: *Loaded, root: Files.Root, path: []const u8, max_bytes: u64) ReadPromise {
        const max: usize = if (max_bytes == 0) file_io.default_max else @intCast(@min(max_bytes, std.math.maxInt(usize)));
        return startFile(ReadPromise, "read", loaded, root, path, .read, .{ .max = max });
    }

    pub fn write(loaded: *Loaded, root: Files.Root, path: []const u8, bytes: []const u8) WritePromise {
        return startFile(WritePromise, "write", loaded, root, path, .write, .{ .bytes = bytes });
    }

    pub fn append(loaded: *Loaded, root: Files.Root, path: []const u8, bytes: []const u8) AppendPromise {
        return startFile(AppendPromise, "append", loaded, root, path, .write, .{ .bytes = bytes });
    }

    pub fn list(loaded: *Loaded, root: Files.Root, path: []const u8) ListPromise {
        return startFile(ListPromise, "list", loaded, root, path, .read, .{});
    }

    pub fn stat(loaded: *Loaded, root: Files.Root, path: []const u8) StatPromise {
        return startFile(StatPromise, "stat", loaded, root, path, .read, .{});
    }

    pub fn remove(loaded: *Loaded, root: Files.Root, path: []const u8) RemovePromise {
        return startFile(RemovePromise, "remove", loaded, root, path, .write, .{});
    }

    pub fn move(loaded: *Loaded, from_root: Files.Root, from: []const u8, to_root: Files.Root, to: []const u8) MovePromise {
        const dest = resolvePath(loaded, to_root, to, .write) catch |err| {
            const pair = MovePromise.make() catch return .{};
            pair.resolver.fail(err);
            return pair.promise;
        };
        return startFile(MovePromise, "move", loaded, from_root, from, .write, .{ .to = dest });
    }

    pub fn makeDir(loaded: *Loaded, root: Files.Root, path: []const u8) MakeDirPromise {
        return startFile(MakeDirPromise, "make_dir", loaded, root, path, .write, .{});
    }
};

// Vfs

fn vfsError(err: api.VfsError) error{ Unavailable, InvalidPath, WrongKind, NotFound, Failed } {
    return switch (err) {
        error.Unavailable => error.Unavailable,
        error.InvalidPath => error.InvalidPath,
        error.WrongKind => error.WrongKind,
        error.NotFound => error.NotFound,
        error.OutOfMemory, error.OwnerGone => error.Failed,
    };
}

pub const VfsImpl = struct {
    pub fn put(loaded: *Loaded, path: []const u8, bytes: []const u8) sal.Plain(Vfs, "put") {
        host.vfs.put(loaded, path, bytes) catch |err| return vfsError(err);
    }

    pub fn putDir(loaded: *Loaded, path: []const u8) sal.Plain(Vfs, "putDir") {
        host.vfs.putDir(loaded, path) catch |err| return vfsError(err);
    }

    pub fn remove(loaded: *Loaded, path: []const u8) bool {
        return host.vfs.remove(loaded, path);
    }

    pub fn read(loaded: *Loaded, path: []const u8) sal.Plain(Vfs, "read") {
        // Asked for its size first, and again if it changed in between
        var len = host.vfs.read(loaded, path, &.{}) catch |err| return vfsError(err);
        while (true) {
            const b = sal.blobs.make(len) catch return error.Failed;
            const got = host.vfs.read(loaded, path, sal.blobs.mutable(b)) catch |err| {
                b.release();
                return vfsError(err);
            };
            if (got == len) return b;
            b.release();
            len = got;
        }
    }

    pub fn addWatch(loaded: *Loaded, options: W.Vfs.WatchOptions, handler: host.vfs.Handler) sal.Plain(Vfs, "addWatch") {
        const t = wraith.tablesOf(loaded) orelse {
            handler.release();
            return error.Failed;
        };
        const k = options.kinds;
        const w = host.vfs.watch(loaded, .{
            .kinds = .{ .open = k.open, .opened = k.opened, .failed = k.failed, .read = k.read, .write = k.write, .closed = k.closed },
            .pattern = options.pattern,
            .loader = options.loader,
            .queries = options.queries,
        }, handler) catch |err| return vfsError(err);
        return .init(w, t.vfs_watch);
    }
};

pub const WatchImpl = struct {
    pub fn cancel(w: *host.vfs.Watch) void {
        w.stop();
    }
};

// Images

/// What an `Image` object points at. Kept till the plugin's freed, since the object can outlive it.
pub const Held = struct {
    loaded: *Loaded,
    image: *api.ImageHandle,

    pub fn stop(_: *Held) void {}

    pub fn free(self: *Held) void {
        allocator.destroy(self);
    }
};

var held: host.Owned(Held) = .{};

fn ownsResolved(loaded: *Loaded, path: []const u8) bool {
    const resolved = std.fs.path.resolve(allocator, &.{path}) catch return false;
    defer allocator.free(resolved);
    return loaded.ownsPath(resolved);
}

fn imageError(err: api.ImageError) error{ InvalidImage, TooBig, Failed } {
    return switch (err) {
        error.InvalidImage => error.InvalidImage,
        error.TooBig => error.TooBig,
        error.OutOfMemory, error.OwnerGone => error.Failed,
    };
}

fn hold(loaded: *Loaded, image: *api.ImageHandle) sal.Plain(Images, "create") {
    const t = wraith.tablesOf(loaded) orelse {
        host.images.destroy(loaded, image);
        return error.Failed;
    };
    const h = allocator.create(Held) catch {
        host.images.destroy(loaded, image);
        return error.Failed;
    };
    h.* = .{ .loaded = loaded, .image = image };
    held.add(h) catch {
        host.images.destroy(loaded, image);
        allocator.destroy(h);
        return error.Failed;
    };
    return .init(h, t.image);
}

pub const ImagesImpl = struct {
    pub fn create(loaded: *Loaded, width: u32, height: u32, rgba: []const u8) sal.Plain(Images, "create") {
        const image = host.images.create(loaded, width, height, rgba) catch |err| return imageError(err);
        return hold(loaded, image);
    }

    pub fn decode(loaded: *Loaded, bytes: []const u8) sal.Plain(Images, "decode") {
        const image = host.images.decode(loaded, bytes) catch |err| return imageError(err);
        return hold(loaded, image);
    }

    pub fn load(loaded: *Loaded, path: []const u8) LoadPromise {
        const pair = LoadPromise.make() catch return .{};
        const t = wraith.tablesOf(loaded) orelse {
            pair.resolver.drop();
            return pair.promise;
        };
        const resolver: LoadResolver = .of(pair.resolver, loaded);
        const full = if (std.fs.path.isAbsolute(path))
            allocator.dupe(u8, path)
        else
            std.fs.path.join(allocator, &.{ loaded.copy_dir, path });
        // Elsewhere, like with "..", it needs to say so
        if (full) |f| {
            if (!loaded.allows(.files) and !ownsResolved(loaded, f)) {
                Activity.refused(.files, "read", loaded.name, f);
                allocator.free(f);
                resolver.fail(wraith.undeclared(error.NotDeclared, "files"));
                return pair.promise;
            }
        } else |_| {}
        const job = allocator.create(Load) catch {
            resolver.fail(error.Failed);
            return pair.promise;
        };
        job.* = .{ .owner = t.owner, .loaded = loaded, .path = full catch {
            allocator.destroy(job);
            resolver.fail(error.Failed);
            return pair.promise;
        }, .resolver = resolver };
        threads.post(.worker, sal.Task.init(job, Load.run)) catch {
            job.free();
            resolver.fail(error.Failed);
        };
        return pair.promise;
    }

    pub fn draw(_: *Loaded, image: W.Image, size: W.ImVec2) void {
        if (!host.ui.inFrame() or image.table == null) return;
        const s = image.dimensions();
        const want: c.ImVec2 = if (size.x == 0 and size.y == 0)
            .{ .x = @floatFromInt(s.width), .y = @floatFromInt(s.height) }
        else
            .{ .x = size.x, .y = size.y };
        const ref = image.texture();
        // Not uploaded yet, so it keeps its space
        if (ref.data == 0) return c.ImGui_Dummy(want);
        c.ImGui_Image(.{ ._TexData = @ptrFromInt(ref.data), ._TexID = ref.id }, want);
    }
};

const LoadPromise = sal.Plain(Images, "load");
const LoadResolver = threads.Back(wraith.ResolverOf(LoadPromise));

/// Bigger files aren't images anyone would draw.
const max_file = 64 << 20;

/// Reads and decodes a file on a worker. Gives up once the plugin's gone.
const Load = struct {
    owner: *sal.Owner,
    loaded: *Loaded,
    path: []u8,
    resolver: LoadResolver,

    fn free(self: *Load) void {
        allocator.free(self.path);
        allocator.destroy(self);
    }

    fn run(self: *Load) void {
        defer self.free();
        if (!self.owner.enter()) return self.resolver.drop();
        defer self.owner.leave();
        const io = wraith.ioOf() orelse return self.resolver.fail(error.Failed);
        const before = Activity.actFor(self.loaded.name);
        defer Activity.done(before);
        const bytes = file_io.readHere(io, allocator, self.path, max_file) catch |err|
            return self.resolver.fail(if (err == error.NotFound) error.NotFound else error.Failed);
        defer allocator.free(bytes);
        const image = host.images.decode(self.loaded, bytes) catch |err| return self.resolver.fail(imageError(err));
        self.resolver.settle(hold(self.loaded, image) catch |err| return self.resolver.fail(err));
    }
};

pub const ImageImpl = struct {
    pub fn dimensions(h: *Held) W.Image.Size {
        const s = host.images.size(h.loaded, h.image);
        return .{ .width = s.width, .height = s.height };
    }

    pub fn texture(h: *Held) W.TextureRef {
        const ref = host.images.textureOf(h.loaded, h.image);
        return .{ .data = @intFromPtr(ref.tex_data), .id = ref.tex_id };
    }

    pub fn destroy(h: *Held) void {
        host.images.destroy(h.loaded, h.image);
    }
};

const tests = struct {
    const testing = std.testing;
    const sdk = @import("wraith_sdk");
    const tuft_image = @import("tuft_image");
    const ImagesStore = @import("../Images.zig");

    test "a plugin's own files, through its Wraith, kept to its folders without \"files\"" {
        const Manifest = @import("../Manifest.zig");
        wraith.setIo(testing.io);
        defer wraith.setIo(null);
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(root);
        const game_data = try std.fs.path.join(testing.allocator, &.{ root, "game" });
        defer testing.allocator.free(game_data);
        const cache = try std.fs.path.join(testing.allocator, &.{ root, "cache" });
        defer testing.allocator.free(cache);
        const elsewhere = try std.fs.path.join(testing.allocator, &.{ root, "elsewhere.txt" });
        defer testing.allocator.free(elsewhere);

        var loaded: Loaded = undefined;
        loaded.initForTest(testing.allocator, "kai");
        loaded.game_config_dir = game_data;
        loaded.cache_dir = cache;
        // A plugin with a wraith.json, which doesn't declare "files"
        loaded.manifest = try Manifest.parse(testing.allocator, "{ \"id\": \"kai\", \"provider\": \"native\" }", "wraith.json");
        sdk.Owner.attach(loaded.root());
        defer {
            loaded.manifest.deinit();
            loaded.manifest = .{};
            loaded.deinitForTest();
            wraith.forget(&loaded);
            sdk.Owner.detach();
        }
        const files = sdk.wraith.root().?.files();

        try files.write(.game_data, "saves/a.json", "one").wait();
        try files.append(.game_data, "saves/a.json", " two").wait();
        const blob = try files.read(.game_data, "saves/a.json", 0).wait();
        defer blob.release();
        try testing.expectEqualStrings("one two", blob.bytes());
        try testing.expectError(error.TooBig, files.read(.game_data, "saves/a.json", 3).wait());

        const listed = try files.list(.game_data, "saves").wait();
        try testing.expectEqual(1, listed.len);
        try testing.expectEqualStrings("a.json", listed[0].name.get());
        try testing.expectEqual(7, (try files.stat(.game_data, "saves/a.json").wait()).size);

        // Across its own folders, then away again
        try files.move(.game_data, "saves/a.json", .cache, "old/a.json").wait();
        try testing.expectError(error.NotFound, files.stat(.game_data, "saves/a.json").wait());
        try files.makeDir(.cache, "old").wait();
        try files.remove(.cache, "old/a.json").wait();
        try files.remove(.cache, "old").wait();

        // Not out of its folders, nor anywhere else without "files"
        try testing.expectError(error.InvalidPath, files.write(.game_data, "../escape.txt", "x").wait());
        try testing.expectError(error.InvalidPath, files.read(.game_data, "", 0).wait());
        try testing.expectError(error.NotDeclared, files.write(.game_data, elsewhere, "x").wait());
        try testing.expectError(error.NotDeclared, files.read(.data, elsewhere, 0).wait());
        // It has no data folder here
        try testing.expectError(error.InvalidPath, files.read(.data, "a.txt", 0).wait());

        // What the player picks is the plugin's to use: a file to open only to read
        try grant(&loaded, elsewhere, false, false);
        try testing.expectError(error.NotFound, files.read(.data, elsewhere, 0).wait());
        try testing.expectError(error.NotDeclared, files.write(.data, elsewhere, "x").wait());
        // Shown in the Permissions panel as refused, under the plugin's name
        const last = Activity.ring.get(Activity.ring.count() - 1).?;
        try testing.expectEqual(Activity.Result.refused, last.meta.result);
        try testing.expectEqualStrings(loaded.name, Activity.whoOf(&last));
        try testing.expectEqualStrings(elsewhere, Activity.onOf(&last));
        // A folder, everything in it
        const picked = try std.fs.path.join(testing.allocator, &.{ root, "picked" });
        defer testing.allocator.free(picked);
        const inside_it = try std.fs.path.join(testing.allocator, &.{ picked, "export.txt" });
        defer testing.allocator.free(inside_it);
        try testing.expectError(error.NotDeclared, files.write(.data, inside_it, "x").wait());
        try grant(&loaded, picked, true, true);
        try files.write(.data, inside_it, "x").wait();
        try testing.expectEqual(1, (try files.stat(.data, inside_it).wait()).size);
    }

    test "images through a plugin's Wraith" {
        ImagesStore.global = .init(testing.allocator);
        defer ImagesStore.global.deinit();
        var loaded: Loaded = undefined;
        loaded.initForTest(testing.allocator, "kai");
        sdk.Owner.attach(loaded.root());
        defer sdk.Owner.detach();
        const images = sdk.wraith.root().?.images();

        const pixels: [2 * 1 * 4]u8 = @splat(9);
        const one = try images.create(2, 1, &pixels);
        try testing.expectEqual(2, one.dimensions().width);
        try testing.expectError(error.InvalidImage, images.create(2, 2, &pixels));
        try testing.expectError(error.InvalidImage, images.decode("nope"));
        const png = try tuft_image.encodePng(testing.allocator, .{ .width = 2, .height = 1, .pixels = @constCast(&pixels) });
        defer testing.allocator.free(png);
        const two = try images.decode(png);
        try testing.expectEqual(1, two.dimensions().height);
        // No ImGui frame, so nothing to draw
        try testing.expectEqual(0, two.texture().data);

        one.destroy();
        one.destroy();
        try testing.expectEqual(0, one.dimensions().width);
        loaded.deinitForTest();
        wraith.forget(&loaded);
        try testing.expectEqual(0, ImagesStore.global.count());
        try testing.expectError(error.Gone, images.create(2, 1, &pixels));
    }

    test "load reads a file in the plugin's folder on a worker" {
        ImagesStore.global = .init(testing.allocator);
        defer ImagesStore.global.deinit();
        wraith.setIo(testing.io);
        defer wraith.setIo(null);
        defer threads.stop();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const pixels: [2 * 1 * 4]u8 = @splat(9);
        const png = try tuft_image.encodePng(testing.allocator, .{ .width = 2, .height = 1, .pixels = @constCast(&pixels) });
        defer testing.allocator.free(png);
        try tmp.dir.createDirPath(testing.io, "images");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "images/dot.png", .data = png });
        const dir = try std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
        defer testing.allocator.free(dir);

        var loaded: Loaded = undefined;
        loaded.initForTest(testing.allocator, "kai");
        loaded.copy_dir = dir;
        sdk.Owner.attach(loaded.root());
        defer sdk.Owner.detach();
        const images = sdk.wraith.root().?.images();
        const image = try images.load("images/dot.png").wait();
        try testing.expectEqual(2, image.dimensions().width);
        try testing.expectError(error.NotFound, images.load("images/none.png").wait());
        loaded.deinitForTest();
        wraith.forget(&loaded);
    }
};

test {
    _ = tests;
}
