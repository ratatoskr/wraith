//! Locks within a plugin. Tasks park rather than block, and can hold them across awaits and thread moves.
//! Not reentrant. For locks shared between plugins see the `sync` area.

const std = @import("std");

const atomic = @import("tuft_arch").atomic;
const sys = @import("tuft_sys");

const tasks = @import("tasks.zig");

const Inner = sys.sync.Mutex;
const Waiter = Inner.Waiter;

/// FIFO, handed to whoever's waited longest.
pub const Mutex = struct {
    inner: Inner = .{},

    /// In a task whose plugin's stopping, its thread waits instead.
    pub fn lock(self: *Mutex) void {
        self.lockCancelable() catch self.inner.lock();
    }

    /// Fails only in a task whose plugin's stopping, and then it isn't yours.
    pub fn lockCancelable(self: *Mutex) error{Canceled}!void {
        if (self.inner.tryLock()) return;
        const t = tasks.current() orelse return self.inner.lock();
        var w: TaskWaiter = .{ .task = t };
        // Before it's in line, so a wake straight after isn't missed
        t.prepareSignal();
        if (self.inner.lockOr(&w.waiter)) return;
        t.parkUntilWoken(t.where) catch |err| {
            if (self.inner.cancel(&w.waiter)) return err;
            // It was handed over as it gave up, so pass it on
            w.waitWoken();
            self.inner.unlock();
            return err;
        };
        w.waitWoken();
    }

    pub fn tryLock(self: *Mutex) bool {
        return self.inner.tryLock();
    }

    /// Hands it to whoever's waited longest. Any thread.
    pub fn unlock(self: *Mutex) void {
        self.inner.unlock();
    }
};

/// Many readers or one writer. A waiting writer holds back new readers.
pub const RwLock = struct {
    /// `writer`, plus `reader` for each reader
    state: atomic.Value(u32) = .init(0),
    writers_waiting: atomic.Value(u32) = .init(0),
    line: Line = .{},

    const writer: u32 = 1;
    const reader: u32 = 2;

    /// In a task whose plugin's stopping, its thread waits instead.
    pub fn lock(self: *RwLock) void {
        self.acquire(false, false) catch unreachable;
    }

    /// Fails only in a task whose plugin's stopping, and then it isn't yours.
    pub fn lockCancelable(self: *RwLock) error{Canceled}!void {
        return self.acquire(false, true);
    }

    /// Never waits. False if anyone has it.
    pub fn tryLock(self: *RwLock) bool {
        if (self.state.load(.seq_cst) != 0) return false;
        return self.state.cmpxchgStrong(0, writer, .seq_cst, .monotonic) == null;
    }

    /// Any thread.
    pub fn unlock(self: *RwLock) void {
        _ = self.state.fetchSub(writer, .seq_cst);
        self.line.wakeAll();
    }

    /// In a task whose plugin's stopping, its thread waits instead.
    pub fn lockShared(self: *RwLock) void {
        self.acquire(true, false) catch unreachable;
    }

    /// Fails only in a task whose plugin's stopping, and then it isn't yours.
    pub fn lockSharedCancelable(self: *RwLock) error{Canceled}!void {
        return self.acquire(true, true);
    }

    /// Never waits. False if someone has it exclusively or is waiting to.
    pub fn tryLockShared(self: *RwLock) bool {
        var s = self.state.load(.seq_cst);
        while (s & writer == 0 and self.writers_waiting.load(.seq_cst) == 0) {
            s = self.state.cmpxchgWeak(s, s + reader, .seq_cst, .seq_cst) orelse return true;
        }
        return false;
    }

    /// Any thread.
    pub fn unlockShared(self: *RwLock) void {
        // Only a writer waits on readers
        if (self.state.fetchSub(reader, .seq_cst) == reader) self.line.wakeAll();
    }

    fn tryFor(self: *RwLock, comptime shared: bool) bool {
        return if (shared) self.tryLockShared() else self.tryLock();
    }

    fn acquire(self: *RwLock, comptime shared: bool, comptime cancelable: bool) error{Canceled}!void {
        if (self.tryFor(shared)) return;
        if (!shared) _ = self.writers_waiting.fetchAdd(1, .seq_cst);
        // Readers it held back try again
        defer if (!shared and self.writers_waiting.fetchSub(1, .seq_cst) == 1) self.line.wakeAll();
        var task = tasks.current();
        while (true) {
            if (task) |t| {
                var w: TaskWaiter = .{ .task = t };
                t.prepareSignal();
                self.line.push(&w.waiter);
                // Let go of before it joined
                if (self.tryFor(shared)) return self.line.leave(&w);
                t.parkUntilWoken(t.where) catch |err| {
                    self.line.leave(&w);
                    if (cancelable) return err;
                    task = null;
                    continue;
                };
                w.waitWoken();
            } else {
                var w: Inner.ThreadWaiter = .{};
                self.line.push(&w.waiter);
                if (self.tryFor(shared)) return self.line.leave(&w);
                w.wait();
            }
            if (self.tryFor(shared)) return;
        }
    }
};

/// Waiters that each try again once woken, all of them at once.
const Line = struct {
    guard: sys.sync.SpinLock = .{},
    head: ?*Waiter = null,
    count: atomic.Value(u32) = .init(0),

    fn push(self: *Line, w: *Waiter) void {
        self.guard.lock();
        defer self.guard.unlock();
        w.next = self.head;
        self.head = w;
        // Before its next try, so an unlock after it sees this
        _ = self.count.fetchAdd(1, .seq_cst);
    }

    /// Out of line, or if a wake's already taken it, once that's done with it.
    fn leave(self: *Line, w: anytype) void {
        if (self.remove(&w.waiter)) return;
        switch (@TypeOf(w.*)) {
            TaskWaiter => w.waitWoken(),
            else => w.wait(),
        }
    }

    fn remove(self: *Line, w: *Waiter) bool {
        self.guard.lock();
        defer self.guard.unlock();
        var at = &self.head;
        while (at.*) |cur| : (at = &cur.next) {
            if (cur != w) continue;
            at.* = cur.next;
            _ = self.count.fetchSub(1, .seq_cst);
            return true;
        }
        return false;
    }

    fn wakeAll(self: *Line) void {
        if (self.count.load(.seq_cst) == 0) return;
        var at = blk: {
            self.guard.lock();
            defer self.guard.unlock();
            const all = self.head;
            self.head = null;
            self.count.store(0, .seq_cst);
            break :blk all;
        };
        while (at) |w| {
            // It can be gone once woken
            at = w.next;
            w.wake(w);
        }
    }
};

const TaskWaiter = struct {
    waiter: Waiter = .{ .wake = wake },
    task: *tasks.Task,
    woken: atomic.Value(bool) = .init(false),

    fn wake(w: *Waiter) void {
        const self: *TaskWaiter = @alignCast(@fieldParentPtr("waiter", w));
        self.task.wake();
        // Last, since it's off the waiter's stack once this is seen
        self.woken.store(true, .release);
    }

    /// The task's resumed or giving up, so `wake` is running or about to.
    fn waitWoken(self: *TaskWaiter) void {
        while (!self.woken.load(.acquire)) std.atomic.spinLoopHint();
    }
};

const tests = struct {
    const testing = std.testing;
    const Owner = @import("Owner.zig");
    const Fake = @import("testing.zig").Fake;

    test "threads take turns" {
        var m: Mutex = .{};
        var count: u32 = 0;
        const Adder = struct {
            fn run(lock: *Mutex, n: *u32) void {
                for (0..10_000) |_| {
                    lock.lock();
                    n.* += 1;
                    lock.unlock();
                }
            }
        };
        var workers: [4]std.Thread = undefined;
        for (&workers) |*t| t.* = try std.Thread.spawn(.{}, Adder.run, .{ &m, &count });
        for (workers) |t| t.join();
        try testing.expectEqual(40_000, count);
        try testing.expect(m.tryLock());
        try testing.expect(!m.tryLock());
        m.unlock();
    }

    test "readers share and writers take turns" {
        var l: RwLock = .{};
        var count: u32 = 0;
        var seen: atomic.Value(u32) = .init(0);
        const Worker = struct {
            fn write(lock: *RwLock, n: *u32) void {
                for (0..10_000) |_| {
                    lock.lock();
                    n.* += 1;
                    lock.unlock();
                }
            }
            fn read(lock: *RwLock, n: *u32, got: *atomic.Value(u32)) void {
                for (0..10_000) |_| {
                    lock.lockShared();
                    _ = got.fetchMax(n.*, .monotonic);
                    lock.unlockShared();
                }
            }
        };
        var workers: [4]std.Thread = undefined;
        for (workers[0..2]) |*t| t.* = try std.Thread.spawn(.{}, Worker.write, .{ &l, &count });
        for (workers[2..]) |*t| t.* = try std.Thread.spawn(.{}, Worker.read, .{ &l, &count, &seen });
        for (workers) |t| t.join();
        try testing.expectEqual(20_000, count);
        try testing.expect(seen.load(.monotonic) <= 20_000);
        try testing.expectEqual(0, l.state.load(.monotonic));
        try testing.expect(l.tryLockShared());
        try testing.expect(l.tryLockShared());
        try testing.expect(!l.tryLock());
        l.unlockShared();
        l.unlockShared();
        try testing.expect(l.tryLock());
        try testing.expect(!l.tryLockShared());
        l.unlock();
    }

    fn Parked(comptime Lock: type, comptime lockIt: fn (*Lock) anyerror!void) type {
        return struct {
            got: atomic.Value(bool) = .init(false),
            err: ?anyerror = null,

            fn run(self: *@This(), lock: *Lock) !void {
                lockIt(lock) catch |err| {
                    self.err = err;
                    return err;
                };
                self.got.store(true, .release);
                lock.unlock();
            }
        };
    }

    fn mutexCancelable(m: *Mutex) anyerror!void {
        return m.lockCancelable();
    }

    fn rwCancelable(l: *RwLock) anyerror!void {
        return l.lockCancelable();
    }

    fn rwLock(l: *RwLock) anyerror!void {
        l.lock();
    }

    /// A task parks for `lock`, which the test holds, without holding up frames, then gets it.
    fn expectParks(comptime Lock: type, comptime lockIt: fn (*Lock) anyerror!void, lock: *Lock) !void {
        var fake: Fake = .{};
        fake.attach();
        defer fake.detach();
        var group: std.Io.Group = .init;
        var scheduler: tasks.Scheduler = .init(testing.allocator, testing.io, Owner.own().?, &group);
        defer {
            scheduler.cancel();
            scheduler.deinit();
        }
        var waiter: Parked(Lock, lockIt) = .{};
        try scheduler.spawn(Parked(Lock, lockIt).run, .{ &waiter, lock });
        for (0..5) |_| fake.runFrame();
        try testing.expect(!waiter.got.load(.acquire));
        lock.unlock();
        for (0..200) |_| {
            if (waiter.got.load(.acquire)) break;
            fake.runFrame();
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        try testing.expect(waiter.got.load(.acquire));
    }

    /// A task's cancelable wait for `lock` ends when its plugin stops.
    fn expectCanceled(comptime Lock: type, comptime lockIt: fn (*Lock) anyerror!void, lock: *Lock) !void {
        var fake: Fake = .{};
        fake.attach();
        defer fake.detach();
        var group: std.Io.Group = .init;
        var scheduler: tasks.Scheduler = .init(testing.allocator, testing.io, Owner.own().?, &group);
        defer scheduler.deinit();
        var waiter: Parked(Lock, lockIt) = .{};
        try scheduler.spawn(Parked(Lock, lockIt).run, .{ &waiter, lock });
        for (0..3) |_| fake.runFrame();
        scheduler.cancel();
        try testing.expectEqual(error.Canceled, waiter.err.?);
        lock.unlock();
    }

    test "a task waits for a Mutex without holding up the render thread" {
        var m: Mutex = .{};
        try testing.expect(m.tryLock());
        try expectParks(Mutex, mutexCancelable, &m);
    }

    test "a task waits for a RwLock without holding up the render thread" {
        var l: RwLock = .{};
        try testing.expect(l.tryLock());
        try expectParks(RwLock, rwLock, &l);
    }

    test "a waiting task's cancelable wait ends when its plugin stops" {
        var m: Mutex = .{};
        try testing.expect(m.tryLock());
        try expectCanceled(Mutex, mutexCancelable, &m);
        var l: RwLock = .{};
        try testing.expect(l.tryLock());
        try expectCanceled(RwLock, rwCancelable, &l);
        // Nobody's left waiting
        try testing.expect(l.tryLockShared());
        try testing.expectEqual(0, l.writers_waiting.load(.monotonic));
        l.unlockShared();
    }
};

test {
    _ = tests;
}
