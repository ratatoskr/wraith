//! Reloads a dev plugin once it's rebuilt, and rescans when a plugin appears in the dev folders or the
//! folders or which copies plugins use change outside the game, like from the launcher or `wraith dev add`.
//! Told by the system when files change, gathered till nothing's changed for half a second, so a build
//! that's still being written isn't loaded. A folder that can't be watched, like on some network shares,
//! is checked every few seconds instead. A thread of its own.

const DevWatch = @This();

const std = @import("std");
const Atomic = @import("tuft_arch").atomic.Value;
const DirWatcher = @import("tuft_sys").DirWatcher;

const core = @import("wraith_core");

const Files = @import("../Files.zig");
const Jobs = @import("../Jobs.zig");
const PluginLoader = @import("../PluginLoader.zig");

const log = core.log.scoped(.wraith_runtime);

/// Wraith's "Reload dev plugins when rebuilt" setting. Any thread.
pub var reload_on_rebuild: Atomic(bool) = .init(true);

thread: ?*Jobs.Thread = null,

/// How long nothing has to change before acting on a change.
const settle_ns = 500 * std.time.ns_per_ms;
/// How often folders that can't be watched are checked.
const poll_ns = 5 * std.time.ns_per_s;

pub fn start(self: *DevWatch, loader: *PluginLoader) void {
    self.thread = Jobs.global.thread(.{ .name = "dev plugin watch" }, run, .{loader}) catch null;
}

/// Before the loader goes, since it queues jobs on it.
pub fn stop(self: *DevWatch) void {
    if (self.thread) |t| t.stop();
    self.thread = null;
}

const Dev = struct { name: []const u8, dir: []const u8 };

/// A dev folder, watched if it can be.
const Folder = struct {
    path: []u8,
    dir: ?*DirWatcher.Dir,
};

const State = struct {
    gpa: std.mem.Allocator,
    loader: *PluginLoader,
    watcher: ?DirWatcher,
    settings: ?*DirWatcher.Dir = null,
    folders: std.ArrayList(Folder) = .empty,
    /// Plugins with a change, by name, to when the last one came.
    changed: std.StringHashMapUnmanaged(u64) = .empty,
    /// When a change that needs a rescan last came.
    rescan_at: ?u64 = null,
    /// For what isn't watched: each loaded dev plugin's newest build, and the settings files'.
    polled: std.StringHashMapUnmanaged(i64) = .empty,
    settings_stamp: i64 = 0,
    polled_at: u64 = 0,

    fn deinit(s: *State) void {
        for (s.folders.items) |f| s.gpa.free(f.path);
        s.folders.deinit(s.gpa);
        freeKeys(s.gpa, &s.changed);
        freeKeys(s.gpa, &s.polled);
        if (s.watcher) |*w| w.deinit();
    }

    fn mark(s: *State, name: []const u8, now: u64) void {
        const gop = s.changed.getOrPut(s.gpa, name) catch return;
        if (!gop.found_existing) gop.key_ptr.* = s.gpa.dupe(u8, name) catch {
            _ = s.changed.remove(name);
            return;
        };
        gop.value_ptr.* = now;
    }

    /// Watches the dev folders the list has now, and stops watching the ones it doesn't.
    fn syncFolders(s: *State) void {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const listed = core.dev_plugins.load(arena.allocator(), s.loader.io, s.loader.dev_file) catch return;
        var i: usize = 0;
        while (i < s.folders.items.len) {
            const f = s.folders.items[i];
            if (indexOf(listed, f.path) != null) {
                i += 1;
                continue;
            }
            if (f.dir) |d| if (s.watcher) |*w| w.remove(d);
            s.gpa.free(f.path);
            _ = s.folders.swapRemove(i);
        }
        for (listed) |path| {
            if (s.find(path) != null) continue;
            const owned = s.gpa.dupe(u8, path) catch continue;
            const dir = if (s.watcher) |*w| w.add(path, true) catch null else null;
            if (dir == null) log.info("Checking dev folder {s} every few seconds, since it can't be watched", .{path});
            s.folders.append(s.gpa, .{ .path = owned, .dir = dir }) catch s.gpa.free(owned);
        }
    }

    fn find(s: *State, path: []const u8) ?*Folder {
        for (s.folders.items) |*f| if (std.ascii.eqlIgnoreCase(f.path, path)) return f;
        return null;
    }

    fn handle(s: *State, event: *DirWatcher.Event, now: u64) void {
        if (s.settings != null and event.dir == s.settings.?) {
            switch (event.what) {
                .changes => |*changes| while (changes.next()) |c| {
                    const name = std.fs.path.basename(c.path);
                    if (std.ascii.eqlIgnoreCase(name, core.dev_plugins.file_name) or std.ascii.eqlIgnoreCase(name, core.dev_plugins.copies_file_name)) s.rescan_at = now;
                },
                .overflow => s.rescan_at = now,
                .gone => {
                    if (s.watcher) |*w| w.remove(event.dir);
                    s.settings = null;
                    s.rescan_at = now;
                },
            }
            return;
        }
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const devs = devPlugins(s.loader, a);
        const base = event.dir.path;
        switch (event.what) {
            .changes => |*changes| while (changes.next()) |c| {
                if (core.dev_plugins.isSkippedPath(c.path)) continue;
                const full = std.fs.path.join(a, &.{ base, c.path }) catch continue;
                if (pluginAt(devs, full)) |name| {
                    s.mark(name, now);
                } else if (std.ascii.eqlIgnoreCase(std.fs.path.basename(c.path), core.manifest.file_name)) {
                    // A plugin that's new, or no longer one
                    s.rescan_at = now;
                }
            },
            // Lost track, so anything in it may have changed
            .overflow => {
                for (devs) |d| if (inside(d.dir, base) or std.ascii.eqlIgnoreCase(d.dir, base)) s.mark(d.name, now);
                s.rescan_at = now;
            },
            .gone => {
                for (s.folders.items) |*f| if (f.dir == event.dir) {
                    f.dir = null;
                };
                if (s.watcher) |*w| w.remove(event.dir);
                s.rescan_at = now;
            },
        }
    }

    /// Acts on what's been quiet for long enough.
    fn settle(s: *State, now: u64) void {
        if (s.rescan_at) |at| if (now -| at >= settle_ns) {
            s.rescan_at = null;
            rescanned(s.loader);
            s.syncFolders();
        };
        var due: std.ArrayList([]const u8) = .empty;
        defer due.deinit(s.gpa);
        var it = s.changed.iterator();
        while (it.next()) |e| if (now -| e.value_ptr.* >= settle_ns) due.append(s.gpa, e.key_ptr.*) catch break;
        for (due.items) |name| {
            if (reload_on_rebuild.load(.acquire) and s.loader.find(name) != null) {
                log.info("Reloading dev plugin {s}, since it was rebuilt", .{name});
                reload(s.loader, name);
            }
            const gone = s.changed.fetchRemove(name).?;
            s.gpa.free(gone.key);
        }
    }

    /// What can't be watched, checked the old way.
    fn poll(s: *State, now: u64) void {
        if (now -| s.polled_at < poll_ns) return;
        s.polled_at = now;
        if (s.settings == null) {
            const stamp = settingsStamp(s.loader);
            if (stamp != s.settings_stamp) {
                s.settings_stamp = stamp;
                s.rescan_at = now;
            }
        }
        // Usually every folder's watched, so there's nothing to copy
        for (s.folders.items) |f| {
            if (f.dir == null) break;
        } else return;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        for (devPlugins(s.loader, arena.allocator())) |d| {
            const unwatched = for (s.folders.items) |f| {
                if (f.dir == null and (inside(d.dir, f.path) or std.ascii.eqlIgnoreCase(d.dir, f.path))) break true;
            } else false;
            if (!unwatched) continue;
            const built = core.dev_plugins.builtAt(s.loader.io, d.dir);
            const gop = s.polled.getOrPut(s.gpa, d.name) catch continue;
            if (!gop.found_existing) {
                gop.key_ptr.* = s.gpa.dupe(u8, d.name) catch {
                    _ = s.polled.remove(d.name);
                    continue;
                };
            } else if (gop.value_ptr.* != built) s.mark(d.name, now);
            gop.value_ptr.* = built;
        }
    }
};

fn run(t: *Jobs.Thread, loader: *PluginLoader) void {
    const gpa = loader.allocator;
    var s: State = .{ .gpa = gpa, .loader = loader, .watcher = DirWatcher.init(gpa) catch null };
    defer s.deinit();
    if (s.watcher) |*w| if (std.fs.path.dirname(loader.dev_file)) |settings_dir| {
        Files.makeDir(loader.io, settings_dir) catch {};
        s.settings = w.add(settings_dir, false) catch null;
    };
    s.settings_stamp = settingsStamp(loader);
    {
        const timed = core.timing.scope("dev plugin watch");
        defer timed.end();
        s.syncFolders();
        // What the unwatched folders' builds are as watching starts
        s.poll(poll_ns);
    }
    while (!t.shouldStop()) {
        const now = core.timing.now();
        const event = if (s.watcher) |*w| w.wait(100) else blk: {
            if (!t.sleep(100)) return;
            break :blk null;
        };
        // What it does once awake, so its allocations count against something, unlike the wait
        const timed = core.timing.scope("dev plugin watch");
        defer timed.end();
        if (event) |ev| {
            var e = ev;
            s.handle(&e, now);
        }
        const after = core.timing.now();
        s.settle(after);
        s.poll(after);
    }
}

fn reload(loader: *PluginLoader, name: []const u8) void {
    const job = loader.reload(name) catch |err| return log.warn("Couldn't reload {s}: {t}", .{ name, err });
    job.wait() catch |err| log.warn("Couldn't reload {s}: {t}", .{ name, err });
}

/// Rescans, then reloads what's on and now loads from another copy, like one picked in the launcher.
fn rescanned(loader: *PluginLoader) void {
    var arena: std.heap.ArenaAllocator = .init(loader.allocator);
    defer arena.deinit();
    const before = devPlugins(loader, arena.allocator());
    if (loader.rescan()) |job| job.wait() catch return else |_| return;
    const after = devPlugins(loader, arena.allocator());
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const Dev{ before, after }) |list| for (list) |d| {
        const was = dirOf(before, d.name);
        const is = dirOf(after, d.name);
        if (was != null and is != null and std.ascii.eqlIgnoreCase(was.?, is.?)) continue;
        if (!contains(names.items, d.name)) names.append(arena.allocator(), d.name) catch return;
    };
    for (names.items) |name| {
        if (loader.find(name) == null) continue;
        log.info("Reloading {s} from the copy it uses now", .{name});
        reload(loader, name);
    }
}

/// The loaded-from dev build `path` is in, by its plugin's name.
fn pluginAt(devs: []const Dev, path: []const u8) ?[]const u8 {
    for (devs) |d| if (inside(path, d.dir)) return d.name;
    return null;
}

fn inside(child: []const u8, parent: []const u8) bool {
    const p = std.mem.trimEnd(u8, parent, "\\/");
    return child.len > p.len and std.ascii.eqlIgnoreCase(child[0..p.len], p) and (child[p.len] == '\\' or child[p.len] == '/');
}

fn indexOf(paths: []const []const u8, path: []const u8) ?usize {
    for (paths, 0..) |p, i| if (std.ascii.eqlIgnoreCase(std.mem.trimEnd(u8, p, "\\/"), std.mem.trimEnd(u8, path, "\\/"))) return i;
    return null;
}

fn dirOf(list: []const Dev, name: []const u8) ?[]const u8 {
    for (list) |d| if (std.mem.eql(u8, d.name, name)) return d.dir;
    return null;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn freeKeys(gpa: std.mem.Allocator, map: anytype) void {
    var it = map.keyIterator();
    while (it.next()) |k| gpa.free(k.*);
    map.deinit(gpa);
}

/// The dev plugins the last scan loads from, copied.
fn devPlugins(loader: *PluginLoader, a: std.mem.Allocator) []const Dev {
    loader.op_lock.lockShared();
    defer loader.op_lock.unlockShared();
    const out = a.alloc(Dev, loader.dev.items.len) catch return &.{};
    for (loader.dev.items, out) |d, *o| o.* = .{ .name = a.dupe(u8, d.name) catch return &.{}, .dir = a.dupe(u8, d.dir) catch return &.{} };
    return out;
}

/// When the dev folder list and the copy choices last changed, together.
fn settingsStamp(loader: *PluginLoader) i64 {
    var buf: [2]i64 = .{ 0, 0 };
    if (Files.stat(loader.io, loader.dev_file)) |info| buf[0] = info.modified_ms else |_| {}
    var arena: std.heap.ArenaAllocator = .init(loader.allocator);
    defer arena.deinit();
    const choices = core.dev_plugins.choicesPathAlloc(arena.allocator(), loader.dev_file) catch return buf[0];
    if (Files.stat(loader.io, choices)) |info| buf[1] = info.modified_ms else |_| {}
    return buf[0] *% 31 +% buf[1];
}
