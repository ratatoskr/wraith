//! Every background job of Wraith's and plugins': named jobs on the shared pool, and named threads of their
//! own for loops. The workbench's Jobs panel lists them. Shutdown waits for all of them, so nothing runs
//! once Wraith's code is gone. Any thread.

const Jobs = @This();

const std = @import("std");
const builtin = @import("builtin");
const Atomic = @import("tuft_arch").atomic.Value;

const core = @import("wraith_core");
const tuft_sys = @import("tuft_sys");
const StringPool = @import("tuft_text").StringPool;

const log = core.log.scoped(.wraith_runtime);

pub var global: Jobs = .{};

/// How many finished ones the panel can show.
pub const recent_capacity = 64;

io: ?std.Io = null,
allocator: std.mem.Allocator = core.heap.main,
lock: tuft_sys.sync.Mutex = .{},
/// Jobs on the pool, awaited by `stop`.
group: std.Io.Group = .init,
stopped: bool = true,
next_id: u64 = 1,
/// What's running, jobs and threads.
running: std.ArrayList(*Entry) = .empty,
/// The last finished, oldest first.
recent: [recent_capacity]Info = undefined,
recent_len: usize = 0,
recent_start: usize = 0,
/// Names and groups, a small set like "net fetch" and plugins' names.
names: ?StringPool = null,

pub const Error = error{ Stopped, Failed };

pub const Kind = enum { job, thread };

/// What a job or thread is called. Kinds of work, like "read file", not each one's details.
pub const Name = struct {
    name: []const u8,
    /// Whose: "wraith", or a plugin's name.
    group: []const u8 = "wraith",
};

/// A job or thread, copied for the panel. Its strings live as long as the service.
pub const Info = struct {
    id: u64,
    kind: Kind,
    name: []const u8,
    group: []const u8,
    started_ns: u64,
    /// 0 while it's running.
    ended_ns: u64 = 0,
};

const Entry = struct {
    info: Info,
    /// For threads, so `stop` can ask them.
    thread: ?*Thread = null,
};

/// A no-op if it's already going.
pub fn start(self: *Jobs, allocator: std.mem.Allocator, io: std.Io) void {
    if (!self.stopped) return;
    self.* = .{ .allocator = allocator, .io = io, .stopped = false, .names = .init(allocator) };
}

/// Waits for the jobs running now, taking no more till they're done. Threads keep going.
pub fn drain(self: *Jobs) void {
    const io = self.io orelse return;
    self.lock.lock();
    self.stopped = true;
    self.lock.unlock();
    self.group.await(io) catch {};
    self.lock.lock();
    defer self.lock.unlock();
    self.group = .init;
    self.stopped = false;
}

/// Takes no more, asks threads to stop, then waits for jobs and threads. Before `io` goes.
pub fn stop(self: *Jobs) void {
    const io = self.io orelse return;
    var threads: std.ArrayList(*Thread) = .empty;
    {
        self.lock.lock();
        defer self.lock.unlock();
        self.stopped = true;
        for (self.running.items) |e| if (e.thread) |t| threads.append(self.allocator, t) catch {};
    }
    for (threads.items) |t| t.stopping.store(true, .release);
    self.group.await(io) catch {};
    for (threads.items) |t| t.handle.join();
    for (threads.items) |t| self.allocator.destroy(t);
    threads.deinit(self.allocator);
    for (self.running.items) |e| self.allocator.destroy(e);
    self.running.deinit(self.allocator);
    if (self.names) |*n| n.deinit();
    self.* = .{};
}

/// `f(args...)` once on the pool. A busy pool starts another thread rather than queue it, so it's fine to
/// block, like on a dialog or a download.
pub fn run(self: *Jobs, name: Name, comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) Error!void {
    self.startForTest();
    const io = self.io orelse return error.Stopped;
    self.lock.lock();
    defer self.lock.unlock();
    if (self.stopped) return error.Stopped;
    const entry = try self.add(.job, name);
    self.group.concurrent(io, Job(f).go, .{ self, entry, args }) catch {
        self.removeLocked(entry);
        return error.Failed;
    };
}

fn Job(comptime f: anytype) type {
    return struct {
        fn go(self: *Jobs, entry: *Entry, args: std.meta.ArgsTuple(@TypeOf(f))) void {
            defer self.finish(entry);
            @call(.auto, f, args);
        }
    };
}

/// A job someone waits for, like a save that has to land before the next.
pub const Pending = struct {
    jobs: *Jobs,
    done: std.Io.Event = .unset,

    /// Waits for it and frees it. Exactly once.
    pub fn wait(p: *Pending) void {
        const self = p.jobs;
        if (self.io) |io| p.done.waitUncancelable(io);
        self.allocator.destroy(p);
    }

    pub fn isDone(p: *const Pending) bool {
        return p.done.isSet();
    }
};

/// Like `run`, with something to `wait` on.
pub fn spawn(self: *Jobs, name: Name, comptime f: anytype, args: std.meta.ArgsTuple(@TypeOf(f))) Error!*Pending {
    const p = self.allocator.create(Pending) catch return error.Failed;
    p.* = .{ .jobs = self };
    self.run(name, Awaited(f).go, .{ p, args }) catch |err| {
        self.allocator.destroy(p);
        return err;
    };
    return p;
}

fn Awaited(comptime f: anytype) type {
    return struct {
        fn go(p: *Pending, args: std.meta.ArgsTuple(@TypeOf(f))) void {
            @call(.auto, f, args);
            if (p.jobs.io) |io| p.done.set(io);
        }
    };
}

/// A thread of its own, for a loop. Its function takes a `*Thread` first, to check `shouldStop` and to
/// `sleep`, and returns once asked to stop.
pub const Thread = struct {
    jobs: *Jobs,
    entry: *Entry,
    stopping: Atomic(bool) = .init(false),
    handle: std.Thread = undefined,

    pub fn shouldStop(t: *const Thread) bool {
        return t.stopping.load(.acquire);
    }

    /// Up to `ms`, in short naps so a stop isn't kept waiting. False once asked to stop.
    pub fn sleep(t: *const Thread, ms: u32) bool {
        var left = ms;
        while (left > 0) {
            if (t.shouldStop()) return false;
            const nap = @min(left, 50);
            tuft_sys.thread.sleepMs(nap);
            left -= nap;
        }
        return !t.shouldStop();
    }

    /// Asks it to stop and waits for it, for an owner going before Wraith does. Not from the thread itself.
    pub fn stop(t: *Thread) void {
        const self = t.jobs;
        {
            self.lock.lock();
            defer self.lock.unlock();
            // Already being stopped with the rest
            if (self.indexOf(t.entry) == null or self.stopped) return;
            t.entry.thread = null;
        }
        t.stopping.store(true, .release);
        t.handle.join();
        self.finish(t.entry);
        self.allocator.destroy(t);
    }
};

/// Starts `f(thread, args...)` on a thread of its own.
pub fn thread(self: *Jobs, name: Name, comptime f: anytype, args: anytype) Error!*Thread {
    self.startForTest();
    self.lock.lock();
    defer self.lock.unlock();
    if (self.stopped) return error.Stopped;
    const entry = try self.add(.thread, name);
    const t = self.allocator.create(Thread) catch {
        self.removeLocked(entry);
        return error.Failed;
    };
    t.* = .{ .jobs = self, .entry = entry };
    entry.thread = t;
    t.handle = std.Thread.spawn(.{}, ThreadMain(f).go, .{ t, args }) catch |err| {
        self.allocator.destroy(t);
        self.removeLocked(entry);
        log.warn("Couldn't start the {s} thread: {t}", .{ name.name, err });
        return error.Failed;
    };
    return t;
}

fn ThreadMain(comptime f: anytype) type {
    return struct {
        fn go(t: *Thread, args: anytype) void {
            @call(.auto, f, .{t} ++ args);
        }
    };
}

/// Tests use what runs jobs without a runtime, which starts the service first, so they start it on first use.
fn startForTest(self: *Jobs) void {
    if (!builtin.is_test or self != &global) return;
    self.lock.lock();
    const needed = self.io == null;
    self.lock.unlock();
    if (needed) self.start(std.heap.smp_allocator, std.testing.io);
}

/// Needs `lock`.
fn add(self: *Jobs, kind: Kind, name: Name) Error!*Entry {
    const names = &(self.names orelse return error.Failed);
    const entry = self.allocator.create(Entry) catch return error.Failed;
    entry.* = .{ .info = .{
        .id = self.next_id,
        .kind = kind,
        .name = names.keep(name.name) catch "",
        .group = names.keep(name.group) catch "",
        .started_ns = core.timing.now(),
    } };
    self.running.append(self.allocator, entry) catch {
        self.allocator.destroy(entry);
        return error.Failed;
    };
    self.next_id += 1;
    return entry;
}

/// Needs `lock`. Without keeping it as finished.
fn removeLocked(self: *Jobs, entry: *Entry) void {
    if (self.indexOf(entry)) |i| _ = self.running.swapRemove(i);
    self.allocator.destroy(entry);
}

fn indexOf(self: *const Jobs, entry: *const Entry) ?usize {
    for (self.running.items, 0..) |e, i| if (e == entry) return i;
    return null;
}

fn finish(self: *Jobs, entry: *Entry) void {
    self.lock.lock();
    defer self.lock.unlock();
    var info = entry.info;
    info.ended_ns = @max(core.timing.now(), info.started_ns + 1);
    if (self.indexOf(entry)) |i| _ = self.running.swapRemove(i);
    self.allocator.destroy(entry);
    const at = (self.recent_start + self.recent_len) % recent_capacity;
    self.recent[at] = info;
    if (self.recent_len < recent_capacity) self.recent_len += 1 else self.recent_start = (self.recent_start + 1) % recent_capacity;
}

/// What's running, then what finished last, newest first, as many as fit in `out`.
pub fn list(self: *Jobs, out: []Info) usize {
    self.lock.lock();
    defer self.lock.unlock();
    var n: usize = 0;
    for (self.running.items) |e| {
        if (n == out.len) return n;
        out[n] = e.info;
        n += 1;
    }
    var i = self.recent_len;
    while (i > 0 and n < out.len) {
        i -= 1;
        out[n] = self.recent[(self.recent_start + i) % recent_capacity];
        n += 1;
    }
    return n;
}

/// How many distinct job and owner names are kept, for the Memory panel.
pub fn namesKept(self: *Jobs) usize {
    self.lock.lock();
    defer self.lock.unlock();
    return if (self.names) |*n| n.count() else 0;
}

pub fn runningCount(self: *Jobs) usize {
    self.lock.lock();
    defer self.lock.unlock();
    return self.running.items.len;
}

const testing = std.testing;

test "named jobs and threads, waited for, and listed till they've finished" {
    var jobs: Jobs = .{};
    jobs.start(testing.allocator, testing.io);
    const Done = struct {
        var count: Atomic(u32) = .init(0);
        var looped: Atomic(u32) = .init(0);
        fn job(n: u32) void {
            tuft_sys.thread.sleepMs(10);
            _ = count.fetchAdd(n, .monotonic);
        }
        fn loop(t: *Thread, n: u32) void {
            while (t.sleep(5)) {}
            _ = looped.fetchAdd(n, .monotonic);
        }
    };
    for (0..4) |_| try jobs.run(.{ .name = "count" }, Done.job, .{1});
    const t = try jobs.thread(.{ .name = "loop", .group = "kai" }, Done.loop, .{@as(u32, 1)});
    var seen: [8]Info = undefined;
    const n = jobs.list(&seen);
    try testing.expect(n >= 1);
    t.stop();
    try testing.expectEqual(1, Done.looped.load(.monotonic));
    jobs.drain();
    try testing.expectEqual(4, Done.count.load(.monotonic));
    // All finished, newest first, the thread among them
    const done = jobs.list(&seen);
    try testing.expectEqual(5, done);
    for (seen[0..done]) |info| try testing.expect(info.ended_ns != 0);
    var threads: usize = 0;
    for (seen[0..done]) |info| if (info.kind == .thread) {
        threads += 1;
        try testing.expectEqualStrings("kai", info.group);
    };
    try testing.expectEqual(1, threads);
    jobs.stop();
    try testing.expectError(error.Stopped, jobs.run(.{ .name = "late" }, Done.job, .{1}));
}

test "threads still going are stopped with the rest" {
    var jobs: Jobs = .{};
    jobs.start(testing.allocator, testing.io);
    const Loop = struct {
        fn go(t: *Thread) void {
            while (t.sleep(5)) {}
        }
    };
    _ = try jobs.thread(.{ .name = "loop" }, Loop.go, .{});
    jobs.stop();
}
