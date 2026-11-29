//! Reloads a dev plugin once it's rebuilt, and rescans when the dev folders or which copies plugins use
//! change outside the game, like from the launcher or `wraith dev add`. A thread of its own, checking
//! every half second.

const DevWatch = @This();

const std = @import("std");
const Atomic = @import("tuft_arch").atomic.Value;

const core = @import("wraith_core");

const Files = @import("../Files.zig");
const Jobs = @import("../Jobs.zig");
const PluginLoader = @import("../PluginLoader.zig");

const log = core.log.scoped(.wraith_runtime);

/// Wraith's "Reload dev plugins when rebuilt" setting. Any thread.
pub var reload_on_rebuild: Atomic(bool) = .init(true);

thread: ?*Jobs.Thread = null,

const every_ms = 500;

pub fn start(self: *DevWatch, loader: *PluginLoader) void {
    self.thread = Jobs.global.thread(.{ .name = "dev plugin watch" }, run, .{loader}) catch null;
}

/// Before the loader goes, since it queues jobs on it.
pub fn stop(self: *DevWatch) void {
    if (self.thread) |t| t.stop();
    self.thread = null;
}

const Seen = struct {
    built: i64,
    /// A newer build, reloaded once it's stayed the same for a check, so it isn't half written.
    pending: ?i64 = null,
};

fn run(t: *Jobs.Thread, loader: *PluginLoader) void {
    const gpa = loader.allocator;
    var seen: std.StringHashMapUnmanaged(Seen) = .empty;
    defer {
        var it = seen.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        seen.deinit(gpa);
    }
    var settings = settingsStamp(loader);
    // Where each build is as watching starts, so one landing before the first check still counts
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (devPlugins(loader, arena.allocator())) |d| {
            const key = gpa.dupe(u8, d.name) catch continue;
            seen.put(gpa, key, .{ .built = core.dev_plugins.builtAt(loader.io, d.dir) }) catch gpa.free(key);
        }
    }
    while (t.sleep(every_ms)) {
        const now = settingsStamp(loader);
        if (now != settings) {
            settings = now;
            rescanned(loader);
            continue;
        }
        if (!reload_on_rebuild.load(.acquire)) continue;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (devPlugins(loader, arena.allocator())) |d| {
            if (loader.find(d.name) == null) continue;
            const built = core.dev_plugins.builtAt(loader.io, d.dir);
            const gop = seen.getOrPut(gpa, d.name) catch continue;
            if (!gop.found_existing) {
                gop.key_ptr.* = gpa.dupe(u8, d.name) catch {
                    _ = seen.remove(d.name);
                    continue;
                };
                gop.value_ptr.* = .{ .built = built };
                continue;
            }
            const s = gop.value_ptr;
            if (built == s.built) {
                s.pending = null;
                continue;
            }
            if (s.pending != built) {
                s.pending = built;
                continue;
            }
            s.* = .{ .built = built };
            log.info("Reloading dev plugin {s}, since it was rebuilt", .{d.name});
            if (loader.reload(d.name)) |job| job.wait() catch |err| log.warn("Couldn't reload {s}: {t}", .{ d.name, err }) else |_| {}
        }
    }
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
        if (dirOf(before, d.name) != null and dirOf(after, d.name) != null and std.ascii.eqlIgnoreCase(dirOf(before, d.name).?, dirOf(after, d.name).?)) continue;
        if (!contains(names.items, d.name)) names.append(arena.allocator(), d.name) catch return;
    };
    for (names.items) |name| {
        if (loader.find(name) == null) continue;
        log.info("Reloading {s} from the copy it uses now", .{name});
        if (loader.reload(name)) |job| job.wait() catch |err| log.warn("Couldn't reload {s}: {t}", .{ name, err }) else |_| {}
    }
}

fn dirOf(list: []const Dev, name: []const u8) ?[]const u8 {
    for (list) |d| if (std.mem.eql(u8, d.name, name)) return d.dir;
    return null;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const Dev = struct { name: []const u8, dir: []const u8 };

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
