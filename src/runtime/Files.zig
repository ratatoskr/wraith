//! All of Wraith's and plugins' own file I/O, whole files at a time, with the VFS bypassed so the game's I/O
//! watchers never see it. From the game or render thread a call runs as a job and waits, since std's file
//! calls need more stack than game threads have; anywhere else it runs right there. The `...Here` ones always
//! run right there, for code already on a worker, like the plugin area's jobs.
//!
//! Only the log writer and crash handling go around it, since they have to work when nothing else does.

const std = @import("std");
const core = @import("wraith_core");
const wraith_platform = @import("wraith_platform");

const Vfs = @import("Vfs.zig");
const Activity = @import("Activity.zig");
const Jobs = @import("Jobs.zig");
const frame = @import("host/frame.zig");

pub const Error = error{ NotFound, Exists, Denied, WrongKind, NotEmpty, TooBig, InvalidPath, Failed, OutOfMemory };

pub const Info = struct {
    /// In the caller's allocator for `list`. Empty for `stat`.
    name: []const u8 = "",
    directory: bool,
    size: u64,
    /// Milliseconds since 1970.
    modified_ms: i64,
};

/// What `read` keeps when the caller doesn't say.
pub const default_max = 64 << 20;

fn mapError(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.FileNotFound, error.NotDir => error.NotFound,
        error.PathAlreadyExists => error.Exists,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem, error.FileBusy, error.SharingViolation => error.Denied,
        error.IsDir => error.WrongKind,
        error.DirNotEmpty => error.NotEmpty,
        error.StreamTooLong, error.FileTooBig => error.TooBig,
        error.NameTooLong, error.BadPathName, error.InvalidUtf8, error.InvalidWtf8 => error.InvalidPath,
        else => error.Failed,
    };
}

// From any thread

/// Its whole contents, in `gpa`, up to `max` bytes.
pub fn read(io: std.Io, gpa: std.mem.Allocator, path: []const u8, max: usize) Error![]u8 {
    return hop("read file", readHere, .{ io, gpa, path, max });
}

/// Like `read`, zero-terminated for parsers that want it.
pub fn readZ(io: std.Io, gpa: std.mem.Allocator, path: []const u8, max: usize) Error![:0]u8 {
    return hop("read file", readZHere, .{ io, gpa, path, max });
}

/// Replaces it whole through a temporary file, so it's never left half written. Makes its folders.
pub fn write(io: std.Io, path: []const u8, bytes: []const u8) Error!void {
    return hop("write file", writeHere, .{ io, path, bytes });
}

/// Onto the end, making it and its folders if they aren't there.
pub fn append(io: std.Io, path: []const u8, bytes: []const u8) Error!void {
    return hop("append file", appendHere, .{ io, path, bytes });
}

/// What's in a folder, names in `gpa`. Free with `freeList`.
pub fn list(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Error![]Info {
    return hop("list folder", listHere, .{ io, gpa, path });
}

/// Every file and folder under a folder, each `name` its path from there with `/` between folders, folders
/// before what's in them. Free with `freeList`.
pub fn walk(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Error![]Info {
    return hop("walk folder", walkHere, .{ io, gpa, path });
}

pub fn stat(io: std.Io, path: []const u8) Error!Info {
    return hop("stat file", statHere, .{ io, path });
}

/// Whether there's a file or folder there.
pub fn exists(io: std.Io, path: []const u8) bool {
    _ = stat(io, path) catch return false;
    return true;
}

/// A file, or an empty folder.
pub fn remove(io: std.Io, path: []const u8) Error!void {
    return hop("remove file", removeHere, .{ io, path });
}

/// A folder and everything in it. Fine if it isn't there.
pub fn removeTree(io: std.Io, path: []const u8) Error!void {
    return hop("remove folder", removeTreeHere, .{ io, path });
}

/// Fails with `Exists` rather than replace what's at `to`. Makes `to`'s folders.
pub fn move(io: std.Io, from: []const u8, to: []const u8) Error!void {
    return hop("move file", moveHere, .{ io, from, to });
}

/// And the folders it's in. Fine if it's there already.
pub fn makeDir(io: std.Io, path: []const u8) Error!void {
    return hop("make folder", makeDirHere, .{ io, path });
}

/// Every file in `from` into `to`, making it.
pub fn copyTree(io: std.Io, gpa: std.mem.Allocator, from: []const u8, to: []const u8) Error!void {
    return hop("copy folder", copyTreeHere, .{ io, gpa, from, to });
}

/// Unpacks the zip at `path` into `dest`, which it makes.
pub fn extractZip(io: std.Io, path: []const u8, dest: []const u8) Error!void {
    return hop("unzip", extractZipHere, .{ io, path, dest });
}

/// Its full path with links followed, in `gpa`.
pub fn realPath(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Error![]u8 {
    return hop("resolve path", realPathHere, .{ io, gpa, path });
}

/// Runs `f` right here, or as a job it waits for on the game or render thread.
fn hop(comptime name: []const u8, comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const R = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
    if (!frame.onRenderThread() and !frame.onGameThread()) return @call(.auto, f, args);
    const Box = struct {
        args: std.meta.ArgsTuple(@TypeOf(f)),
        result: R = undefined,
        fn go(box: *@This()) void {
            box.result = @call(.auto, f, box.args);
        }
    };
    var box: Box = .{ .args = args };
    // Without the pool, as when shutting down, it still has to happen
    const pending = Jobs.global.spawn(.{ .name = name }, Box.go, .{&box}) catch return @call(.auto, f, args);
    pending.wait();
    return box.result;
}

// Right here

/// A call's bypass of the VFS, and its line in the Permissions panel once it ends.
const Note = struct {
    what: []const u8,
    on: []const u8,
    started: u64,
    size: ?u64 = null,
    err: ?Error = null,

    fn begin(comptime what: []const u8, on: []const u8) Note {
        Vfs.beginBypass();
        return .{ .what = what, .on = on, .started = core.timing.now() };
    }

    fn fail(n: *Note, err: anyerror) Error {
        const e = mapError(err);
        n.err = e;
        return e;
    }

    fn end(n: *Note) void {
        Vfs.endBypass();
        Activity.note(.{
            .area = .files,
            .what = n.what,
            .result = if (n.err != null) .failed else .ok,
            .err = n.err,
            .size = n.size,
            .ns = core.timing.now() -| n.started,
        }, Activity.who(), n.on);
    }
};

pub fn readHere(io: std.Io, gpa: std.mem.Allocator, path: []const u8, max: usize) Error![]u8 {
    var n: Note = .begin("read", path);
    defer n.end();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max)) catch |err| return n.fail(err);
    n.size = bytes.len;
    return bytes;
}

pub fn readZHere(io: std.Io, gpa: std.mem.Allocator, path: []const u8, max: usize) Error![:0]u8 {
    var n: Note = .begin("read", path);
    defer n.end();
    const bytes = std.Io.Dir.cwd().readFileAllocOptions(io, path, gpa, .limited(max), .of(u8), 0) catch |err| return n.fail(err);
    n.size = bytes.len;
    return bytes;
}

pub fn writeHere(io: std.Io, path: []const u8, bytes: []const u8) Error!void {
    var n: Note = .begin("write", path);
    defer n.end();
    n.size = bytes.len;
    core.files.writeHere(io, path, bytes, .{ .make_dir = true, .replace = true }) catch |err| return n.fail(err);
}

pub fn appendHere(io: std.Io, path: []const u8, bytes: []const u8) Error!void {
    var n: Note = .begin("append", path);
    defer n.end();
    n.size = bytes.len;
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| cwd.createDirPath(io, dir) catch |err| return n.fail(err);
    const file = cwd.createFile(io, path, .{ .truncate = false }) catch |err| return n.fail(err);
    defer file.close(io);
    const end = file.length(io) catch |err| return n.fail(err);
    file.writePositionalAll(io, bytes, end) catch |err| return n.fail(err);
}

pub fn listHere(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Error![]Info {
    var n: Note = .begin("list", path);
    defer n.end();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return n.fail(err);
    defer dir.close(io);
    var out: std.ArrayList(Info) = .empty;
    errdefer freeList(gpa, out.items);
    var it = dir.iterate();
    while (it.next(io) catch |err| return n.fail(err)) |entry| {
        const st = dir.statFile(io, entry.name, .{}) catch continue;
        const name = try gpa.dupe(u8, entry.name);
        out.append(gpa, infoOf(st, name)) catch |err| {
            gpa.free(name);
            return err;
        };
    }
    return out.toOwnedSlice(gpa);
}

pub fn walkHere(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Error![]Info {
    var n: Note = .begin("walk", path);
    defer n.end();
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| return n.fail(err);
    defer dir.close(io);
    var walker = dir.walk(gpa) catch |err| return n.fail(err);
    defer walker.deinit(io);
    var out: std.ArrayList(Info) = .empty;
    errdefer freeList(gpa, out.items);
    while (walker.next(io) catch |err| return n.fail(err)) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;
        const name = try gpa.dupe(u8, entry.path);
        for (name) |*c| if (c.* == '\\') {
            c.* = '/';
        };
        out.append(gpa, infoOf(st, name)) catch |err| {
            gpa.free(name);
            return err;
        };
    }
    return out.toOwnedSlice(gpa);
}

pub fn freeList(gpa: std.mem.Allocator, infos: []const Info) void {
    for (infos) |i| gpa.free(i.name);
    gpa.free(infos);
}

pub fn statHere(io: std.Io, path: []const u8) Error!Info {
    var n: Note = .begin("stat", path);
    defer n.end();
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return n.fail(err);
    return infoOf(st, "");
}

fn infoOf(st: std.Io.File.Stat, name: []const u8) Info {
    return .{ .name = name, .directory = st.kind == .directory, .size = st.size, .modified_ms = st.mtime.toMilliseconds() };
}

pub fn removeHere(io: std.Io, path: []const u8) Error!void {
    var n: Note = .begin("remove", path);
    defer n.end();
    const cwd = std.Io.Dir.cwd();
    cwd.deleteFile(io, path) catch |err| switch (err) {
        error.IsDir => cwd.deleteDir(io, path) catch |e| return n.fail(e),
        else => return n.fail(err),
    };
}

pub fn removeTreeHere(io: std.Io, path: []const u8) Error!void {
    var n: Note = .begin("remove tree", path);
    defer n.end();
    std.Io.Dir.cwd().deleteTree(io, path) catch |err| return n.fail(err);
}

pub fn moveHere(io: std.Io, from: []const u8, to: []const u8) Error!void {
    var n: Note = .begin("move", from);
    defer n.end();
    const cwd = std.Io.Dir.cwd();
    if (cwd.statFile(io, to, .{})) |_| return n.fail(error.PathAlreadyExists) else |_| {}
    if (std.fs.path.dirname(to)) |dir| cwd.createDirPath(io, dir) catch |err| return n.fail(err);
    cwd.rename(from, cwd, to, io) catch |err| return n.fail(err);
}

pub fn makeDirHere(io: std.Io, path: []const u8) Error!void {
    var n: Note = .begin("make folder", path);
    defer n.end();
    std.Io.Dir.cwd().createDirPath(io, path) catch |err| return n.fail(err);
}

pub fn copyTreeHere(io: std.Io, gpa: std.mem.Allocator, from: []const u8, to: []const u8) Error!void {
    var n: Note = .begin("copy tree", from);
    defer n.end();
    wraith_platform.fs.copyDirectory(gpa, io, from, to) catch |err| return n.fail(err);
}

pub fn extractZipHere(io: std.Io, path: []const u8, dest: []const u8) Error!void {
    var n: Note = .begin("unzip", path);
    defer n.end();
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dest) catch |err| return n.fail(err);
    var out = cwd.openDir(io, dest, .{}) catch |err| return n.fail(err);
    defer out.close(io);
    var file = cwd.openFile(io, path, .{}) catch |err| return n.fail(err);
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var reader = file.reader(io, &buf);
    std.zip.extract(out, &reader, .{ .allow_backslashes = true }) catch |err| return n.fail(err);
}

pub fn realPathHere(io: std.Io, gpa: std.mem.Allocator, path: []const u8) Error![]u8 {
    var n: Note = .begin("full path", path);
    defer n.end();
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, gpa) catch |err| n.fail(err);
}

/// Background saves of a file like settings, the latest winning. Callers never wait on the disk.
pub const Saver = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// On the job, when a save fails.
    failed: ?*const fn (path: []const u8, err: Error) void = null,
    lock: @import("tuft_sys").sync.Mutex = .{},
    /// Held while writing, only on jobs, so saves land in order.
    writing: @import("tuft_sys").sync.Mutex = .{},
    /// The newest asked for and the newest written, so an older one landing late is skipped.
    asked: u32 = 0,
    written: u32 = 0,
    pending: std.ArrayList(*Jobs.Pending) = .empty,
    last_error: ?Error = null,

    /// Copies `path` and `bytes`. Any thread.
    pub fn save(self: *Saver, path: []const u8, bytes: []const u8) error{ OutOfMemory, Failed }!void {
        const copy = try self.allocator.alloc(u8, path.len + bytes.len);
        @memcpy(copy[0..path.len], path);
        @memcpy(copy[path.len..], bytes);
        self.lock.lock();
        defer self.lock.unlock();
        self.reap();
        self.asked +%= 1;
        const p = Jobs.global.spawn(.{ .name = "save file" }, run, .{ self, copy, path.len, self.asked }) catch {
            self.allocator.free(copy);
            return error.Failed;
        };
        self.pending.append(self.allocator, p) catch {
            p.wait();
            return;
        };
    }

    /// Needs `lock`. Lets go of saves that are done.
    fn reap(self: *Saver) void {
        var i: usize = 0;
        while (i < self.pending.items.len) {
            if (self.pending.items[i].isDone()) {
                self.pending.swapRemove(i).wait();
            } else i += 1;
        }
    }

    /// Waits for saves still going, giving how the latest went. Before freeing it.
    pub fn wait(self: *Saver) Error!void {
        const all = blk: {
            self.lock.lock();
            defer self.lock.unlock();
            const list_ = self.pending;
            self.pending = .empty;
            break :blk list_;
        };
        for (all.items) |p| p.wait();
        var copy = all;
        copy.deinit(self.allocator);
        self.lock.lock();
        defer self.lock.unlock();
        defer self.last_error = null;
        if (self.last_error) |err| return err;
    }

    fn run(self: *Saver, copy: []u8, path_len: usize, number: u32) void {
        defer self.allocator.free(copy);
        const path = copy[0..path_len];
        self.writing.lock();
        defer self.writing.unlock();
        {
            self.lock.lock();
            defer self.lock.unlock();
            // A newer one already went out
            if (number -% self.written > std.math.maxInt(u32) / 2) return;
        }
        const result = writeHere(self.io, path, copy[path_len..]);
        self.lock.lock();
        defer self.lock.unlock();
        if (result) |_| {
            if (number -% self.written <= std.math.maxInt(u32) / 2) self.written = number;
            self.last_error = null;
        } else |err| {
            self.last_error = err;
            if (self.failed) |f| f(path, err);
        }
    }
};

const testing = std.testing;

test "whole files: write, append, read, list, stat, move and remove" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "sub", "a.txt" });
    defer testing.allocator.free(path);
    const moved = try std.fs.path.join(testing.allocator, &.{ root, "b.txt" });
    defer testing.allocator.free(moved);
    const sub = std.fs.path.dirname(path).?;

    try write(io, path, "one");
    try append(io, path, " two");
    const text = try read(io, testing.allocator, path, default_max);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("one two", text);
    try testing.expectError(error.TooBig, read(io, testing.allocator, path, 3));

    const infos = try list(io, testing.allocator, sub);
    defer freeList(testing.allocator, infos);
    try testing.expectEqual(1, infos.len);
    try testing.expectEqualStrings("a.txt", infos[0].name);
    try testing.expectEqual(7, (try stat(io, path)).size);
    try testing.expect((try stat(io, sub)).directory);

    try move(io, path, moved);
    try testing.expect(!exists(io, path));
    try write(io, path, "x");
    try testing.expectError(error.Exists, move(io, path, moved));
    try testing.expectError(error.NotEmpty, remove(io, sub));

    const copy = try std.fs.path.join(testing.allocator, &.{ root, "copy" });
    defer testing.allocator.free(copy);
    try copyTree(io, testing.allocator, sub, copy);
    const copied = try std.fs.path.join(testing.allocator, &.{ copy, "a.txt" });
    defer testing.allocator.free(copied);
    try testing.expect(exists(io, copied));
    try removeTree(io, copy);
    try removeTree(io, copy);
    try testing.expect(!exists(io, copy));

    try remove(io, path);
    try remove(io, sub);
    try remove(io, moved);
    try testing.expectError(error.NotFound, read(io, testing.allocator, moved, default_max));
}

test "the saver keeps the latest and says when one fails" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const path = try std.fs.path.join(testing.allocator, &.{ root, "b.txt" });
    defer testing.allocator.free(path);

    var saver: Saver = .{ .allocator = testing.allocator, .io = io };
    for (0..20) |i| {
        var buf: [8]u8 = undefined;
        try saver.save(path, try std.fmt.bufPrint(&buf, "{d}", .{i}));
    }
    try saver.wait();
    const text = try read(io, testing.allocator, path, default_max);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("19", text);
}
