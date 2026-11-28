//! Where sigs matched before, saved per game so a launch checks one spot instead of scanning. Any thread.
//! Each hit is keyed by its module's build, so a game or DLL update misses instead of trusting stale spots,
//! and a spot is only used once the pattern's checked there again.

const SigCache = @This();

const std = @import("std");

const core = @import("wraith_core");
const tuft_sys = @import("tuft_sys");
const memory = @import("tuft_mem");
const Files = @import("Files.zig");
const Atomic = @import("tuft_arch").atomic.Value;
const Jobs = @import("Jobs.zig");

const log = core.log.scoped(.wraith_runtime);

pub var global: SigCache = .{};

/// What tuft's scans and plugins' go through.
pub const hooks: memory.scans.Cache = .{ .lookup = lookupGlobal, .remember = rememberGlobal };

const header = "wraith sig cache 1";
/// How long after the last change it's saved.
const quiet_ns = 2 * std.time.ns_per_s;

allocator: std.mem.Allocator = core.heap.main,
io: ?std.Io = null,
/// The file, owned. Null when it isn't kept.
path: ?[]u8 = null,
lock: tuft_sys.sync.RwLock = .{},
/// By key, owned, to the match's offset from its module.
hits: std.StringHashMapUnmanaged(Hit) = .empty,
dirty: bool = false,
changed_ns: u64 = 0,
saver: ?*Jobs.Thread = null,
/// This session's, for the Names panel.
found: Atomic(u32) = .init(0),
missed: Atomic(u32) = .init(0),
moved: Atomic(u32) = .init(0),

pub const Stats = struct {
    entries: usize,
    /// Looked up and still matching there.
    hits: u32,
    /// Not in it yet, so scanned.
    misses: u32,
    /// In it but no longer matching, so dropped and scanned.
    stale: u32,
};

pub fn stats(self: *SigCache) Stats {
    self.lock.lockShared();
    defer self.lock.unlockShared();
    const moved = self.moved.load(.monotonic);
    return .{ .entries = self.hits.count(), .hits = self.found.load(.monotonic) -| moved, .misses = self.missed.load(.monotonic), .stale = moved };
}

/// Where it's kept, or empty when it isn't. Fixed once started.
pub fn filePath(self: *const SigCache) []const u8 {
    return self.path orelse "";
}

/// Everything, so the next launch scans afresh. Saved soon after.
pub fn forgetAll(self: *SigCache) void {
    self.lock.lock();
    defer self.lock.unlock();
    var it = self.hits.keyIterator();
    while (it.next()) |k| self.allocator.free(k.*);
    self.hits.clearRetainingCapacity();
    self.touch();
}

const Hit = struct {
    offset: usize,
    /// Which copy of the code it was found in, since a hooked one won't match live.
    source: memory.AddressSource = .live,
};

/// Loads `folder`'s file for game `id`, then saves to it on a thread as hits come in.
pub fn start(self: *SigCache, allocator: std.mem.Allocator, io: std.Io, folder: []const u8, id: []const u8) void {
    self.* = .{ .allocator = allocator, .io = io };
    const file = std.fmt.allocPrint(allocator, "{s}.sigs", .{id}) catch return;
    defer allocator.free(file);
    self.path = std.fs.path.join(allocator, &.{ folder, "sigs", file }) catch return;
    self.load();
    self.saver = Jobs.global.thread(.{ .name = "sig cache" }, run, .{self}) catch null;
}

/// Saves what's new first. Before `Jobs` stops.
pub fn stop(self: *SigCache) void {
    if (self.saver) |t| t.stop();
    self.lock.lock();
    var it = self.hits.keyIterator();
    while (it.next()) |k| self.allocator.free(k.*);
    self.hits.deinit(self.allocator);
    if (self.path) |p| self.allocator.free(p);
    self.lock.unlock();
    self.* = .{};
}

fn run(t: *Jobs.Thread, self: *SigCache) void {
    while (t.sleep(250)) {
        if (self.due()) self.save();
    }
    if (self.isDirty()) self.save();
}

fn due(self: *SigCache) bool {
    self.lock.lockShared();
    defer self.lock.unlockShared();
    return self.dirty and core.timing.now() -| self.changed_ns >= quiet_ns;
}

fn isDirty(self: *SigCache) bool {
    self.lock.lockShared();
    defer self.lock.unlockShared();
    return self.dirty;
}

fn lookupGlobal(start_: usize, len: usize, pattern: []const u8, first_match: bool) ?memory.scans.Hit {
    return global.lookup(start_, len, pattern, first_match);
}

fn rememberGlobal(start_: usize, len: usize, pattern: []const u8, first_match: bool, hit: ?memory.scans.Hit) void {
    global.remember(start_, len, pattern, first_match, hit);
}

/// Where `pattern` matched in the range before, if this build of its module's the same.
pub fn lookup(self: *SigCache, start_: usize, len: usize, pattern: []const u8, first_match: bool) ?memory.scans.Hit {
    var key: std.Io.Writer.Allocating = .init(self.allocator);
    defer key.deinit();
    const base = writeKey(&key.writer, start_, len, pattern, first_match) orelse return null;
    self.lock.lockShared();
    defer self.lock.unlockShared();
    const hit = self.hits.get(key.written()) orelse {
        _ = self.missed.fetchAdd(1, .monotonic);
        return null;
    };
    _ = self.found.fetchAdd(1, .monotonic);
    return .{ .at = base + hit.offset, .source = hit.source };
}

/// Where it matched now, for next time. Null forgets it.
pub fn remember(self: *SigCache, start_: usize, len: usize, pattern: []const u8, first_match: bool, hit: ?memory.scans.Hit) void {
    var key: std.Io.Writer.Allocating = .init(self.allocator);
    defer key.deinit();
    const base = writeKey(&key.writer, start_, len, pattern, first_match) orelse return;
    self.lock.lock();
    defer self.lock.unlock();
    const h = hit orelse {
        const gone = self.hits.fetchRemove(key.written()) orelse return;
        _ = self.moved.fetchAdd(1, .monotonic);
        self.allocator.free(gone.key);
        self.touch();
        return;
    };
    if (h.at < base) return;
    const value: Hit = .{ .offset = h.at - base, .source = h.source };
    const gop = self.hits.getOrPut(self.allocator, key.written()) catch return;
    if (gop.found_existing) {
        if (std.meta.eql(gop.value_ptr.*, value)) return;
    } else {
        gop.key_ptr.* = self.allocator.dupe(u8, key.written()) catch {
            _ = self.hits.remove(key.written());
            return;
        };
    }
    gop.value_ptr.* = value;
    self.touch();
}

/// Needs `lock`.
fn touch(self: *SigCache) void {
    self.dirty = true;
    self.changed_ns = core.timing.now();
}

/// The range's module, its build, where the range sits in it, and the sig. Gives the module's base, or null outside any.
fn writeKey(w: *std.Io.Writer, start_: usize, len: usize, pattern: []const u8, first_match: bool) ?usize {
    const module = memory.Module.containing(start_) catch return null;
    const base = (module.range() catch return null).start;
    const build = buildOf(base) orelse return null;
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    const name = module.name(&name_buf) orelse return null;
    w.print("{s}\t{x}\t{x}\t{x}\t{x}\t{d}\t{s}", .{ name, build.stamp, build.size, start_ - base, len, @intFromBool(first_match), pattern }) catch return null;
    return base;
}

const Build = struct { stamp: u32, size: u32 };

/// The PE header's link time and image size, which change with each build.
fn buildOf(base: usize) ?Build {
    const local = memory.Memory.local;
    const nt = base + (local.load(u32, base + 0x3C) catch return null);
    if ((local.load(u32, nt) catch return null) != 0x4550) return null;
    return .{
        .stamp = local.load(u32, nt + 8) catch return null,
        // Optional header, at the same offset in PE32 and PE32+
        .size = local.load(u32, nt + 24 + 56) catch return null,
    };
}

/// A key for another build of a module that's loaded now, which can't match again.
fn stale(key: []const u8) bool {
    var fields = std.mem.splitScalar(u8, key, '\t');
    const name = fields.next() orelse return true;
    const stamp = std.fmt.parseInt(u32, fields.next() orelse return true, 16) catch return true;
    const size = std.fmt.parseInt(u32, fields.next() orelse return true, 16) catch return true;
    // One that isn't loaded yet may still be
    const module = memory.Module.find(name) catch return false;
    const build = buildOf((module.range() catch return false).start) orelse return false;
    return build.stamp != stamp or build.size != size;
}

// The file: a header line, then `offset source key` a line

fn load(self: *SigCache) void {
    const io = self.io orelse return;
    const path = self.path orelse return;
    const text = Files.read(io, self.allocator, path, Files.default_max) catch |err| {
        if (err != error.NotFound) log.warn("Couldn't read the sig cache: {t}", .{err});
        return;
    };
    defer self.allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.first(), "\r"), header)) return;
    var count: usize = 0;
    var dropped = false;
    self.lock.lock();
    defer self.lock.unlock();
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        const hit, const key = parseLine(line) orelse continue;
        if (stale(key)) {
            dropped = true;
            continue;
        }
        const gop = self.hits.getOrPut(self.allocator, key) catch return;
        // A hit found this run already wins
        if (gop.found_existing) continue;
        gop.key_ptr.* = self.allocator.dupe(u8, key) catch {
            _ = self.hits.remove(key);
            return;
        };
        gop.value_ptr.* = hit;
        count += 1;
    }
    // Saved again without the old builds' hits
    if (dropped) self.touch();
    log.debug("{d} sig(s) from the cache", .{count});
}

fn parseLine(line: []const u8) ?struct { Hit, []const u8 } {
    const space = std.mem.indexOfScalar(u8, line, ' ') orelse return null;
    const offset = std.fmt.parseInt(usize, line[0..space], 16) catch return null;
    const rest = line[space + 1 ..];
    const space2 = std.mem.indexOfScalar(u8, rest, ' ') orelse return null;
    const source = std.meta.stringToEnum(memory.AddressSource, rest[0..space2]) orelse return null;
    const key = rest[space2 + 1 ..];
    if (key.len == 0) return null;
    return .{ .{ .offset = offset, .source = source }, key };
}

fn save(self: *SigCache) void {
    const io = self.io orelse return;
    const path = self.path orelse return;
    var out: std.Io.Writer.Allocating = .init(self.allocator);
    defer out.deinit();
    {
        self.lock.lock();
        defer self.lock.unlock();
        self.dirty = false;
        out.writer.print("{s}\n", .{header}) catch return;
        var it = self.hits.iterator();
        while (it.next()) |e| out.writer.print("{x} {t} {s}\n", .{ e.value_ptr.offset, e.value_ptr.source, e.key_ptr.* }) catch return;
    }
    Files.writeHere(io, path, out.written()) catch |err| log.warn("Couldn't save the sig cache: {t}", .{err});
}

const testing = std.testing;

test "a line each, and lines it can't read are skipped" {
    const hit, const key = parseLine("1a2b live kai.exe\t5f\t9\t1000\t20\t0\t48 8B ??").?;
    try testing.expectEqual(0x1a2b, hit.offset);
    try testing.expectEqual(memory.AddressSource.live, hit.source);
    try testing.expectEqualStrings("kai.exe\t5f\t9\t1000\t20\t0\t48 8B ??", key);
    try testing.expectEqual(null, parseLine("zz live key"));
    try testing.expectEqual(null, parseLine("10 nowhere key"));
    try testing.expectEqual(null, parseLine("10 live "));
}

test "keyed by the module's build and where the range sits in it" {
    var cache: SigCache = .{ .allocator = testing.allocator };
    defer cache.stop();
    const text = try memory.Module.self().text();
    cache.remember(text.start, text.len, "48 8B ??", false, .{ .at = text.start + 0x40 });
    const back = cache.lookup(text.start, text.len, "48 8B ??", false).?;
    try testing.expectEqual(text.start + 0x40, back.at);
    // Another pattern, or taking the first match, is another sig
    try testing.expectEqual(null, cache.lookup(text.start, text.len, "48 8B", false));
    try testing.expectEqual(null, cache.lookup(text.start, text.len, "48 8B ??", true));
    cache.remember(text.start, text.len, "48 8B ??", false, null);
    try testing.expectEqual(null, cache.lookup(text.start, text.len, "48 8B ??", false));
    // One found then dropped as moved, and three not in it
    const s = cache.stats();
    try testing.expectEqual(0, s.hits);
    try testing.expectEqual(1, s.stale);
    try testing.expectEqual(3, s.misses);
    cache.remember(text.start, text.len, "C3", false, .{ .at = text.start });
    cache.forgetAll();
    try testing.expectEqual(0, cache.stats().entries);
}

test "only another build of a loaded module is stale" {
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    const module = memory.Module.self();
    const name = module.name(&name_buf).?;
    const build = buildOf((try module.range()).start).?;
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    try testing.expect(!stale(try std.fmt.bufPrint(&buf, "{s}\t{x}\t{x}\t0\t10\t0\t90", .{ name, build.stamp, build.size })));
    try testing.expect(stale(try std.fmt.bufPrint(&buf, "{s}\t{x}\t{x}\t0\t10\t0\t90", .{ name, build.stamp +% 1, build.size })));
    try testing.expect(!stale("not_loaded_here.dll\t1\t2\t0\t10\t0\t90"));
}

test "saved, and read back next time" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const folder = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    const text = try memory.Module.self().text();
    {
        var cache: SigCache = .{};
        cache.start(testing.allocator, testing.io, folder, "test-game");
        defer cache.stop();
        cache.remember(text.start, text.len, "C3", true, .{ .at = text.start + 8, .source = .disk });
    }
    var cache: SigCache = .{};
    cache.start(testing.allocator, testing.io, folder, "test-game");
    defer cache.stop();
    const back = cache.lookup(text.start, text.len, "C3", true).?;
    try testing.expectEqual(text.start + 8, back.at);
    try testing.expectEqual(memory.AddressSource.disk, back.source);
}
