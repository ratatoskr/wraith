//! Where plugin code runs: render thread, game thread or a worker. Async calls carry on on the thread
//! that made them, via the resolver's `carryOn` (see `Back`), on the render thread inside their frame.

const std = @import("std");
const core = @import("wraith_core");

const sal = @import("wraith_api").salamander;
const sync = @import("tuft_sys").sync;

const host = @import("root.zig");
const Jobs = @import("../Jobs.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;

const gpa = core.heap.main;

pub const Thread = enum {
    render,
    game,
    /// Any other, like Wraith's workers or a plugin's own
    worker,
};

/// The thread this is, as far as plugins are concerned.
pub fn here() Thread {
    if (host.frame.onRenderThread()) return .render;
    if (host.frame.onGameThread()) return .game;
    return .worker;
}

/// Whether `thread` is the one this is. Any worker counts as any other.
pub fn isHere(thread: Thread) bool {
    return here() == thread;
}

/// Whether something polls `thread`'s queue, which needs frames, or a driver for the game thread.
pub fn reachable(thread: Thread) bool {
    return switch (thread) {
        .render => host.frame.framesOn(),
        .game => host.frame.framesOn() or host.frame.driven(),
        .worker => true,
    };
}

/// Runs `task` at the next frame, the next tick, or on a worker now. On failure it's still the caller's.
pub fn post(thread: Thread, task: sal.Task) error{Failed}!void {
    queueOf(thread).postTask(task) catch return error.Failed;
}

/// What runs on `thread`, as a queue, for a resolver's `carryOn`.
pub fn queueOf(thread: Thread) sal.Queue {
    return switch (thread) {
        .render => host.salamander.renderQueueOf(),
        .game => host.salamander.gameQueueOf(),
        .worker => .{ .data = @intFromPtr(&workers), .table = sal.implement(sal.core.Queue, Workers) },
    };
}

/// Wraith's workers as a queue. Posting runs it on one now.
const Workers = struct {
    pub fn post(_: *Workers, task: sal.Task) bool {
        Jobs.global.run(.{ .name = "plugin task" }, runTask, .{task}) catch return false;
        return true;
    }

    pub fn poll(_: *Workers) u32 {
        return 0;
    }
};
var workers: Workers = .{};

fn runTask(task: sal.Task) void {
    task.invoke(.{});
}

/// Waits for the workers' jobs running now. For tests, between steps.
pub fn stop() void {
    Jobs.global.drain();
}

/// What runs on `thread` for `loaded`. The render thread's runs inside its frame, so it can draw.
pub fn queueFor(loaded: *Loaded, thread: Thread) sal.Queue {
    if (thread == .render) if (host.wraith.tablesOf(loaded)) |t| return .{ .data = @intFromPtr(loaded), .table = t.render_queue };
    return queueOf(thread);
}

/// Has `r`'s waiter carry on on `thread`, `loaded`'s way, unless nothing polls it.
pub fn carryOn(r: anytype, loaded: *Loaded, thread: Thread) void {
    if (reachable(thread)) r.carryOn(queueFor(loaded, thread));
}

/// What `delay` settles, soonest last.
var delays: std.ArrayList(Delay) = .empty;
var delays_lock: sync.Mutex = .{};

const Delay = struct {
    at: u64,
    task: sal.Task,
};

/// Runs `task` at the first frame or tick after `ns`. On failure it's still the caller's.
pub fn after(ns: u64, task: sal.Task) error{Failed}!void {
    const at = @import("wraith_core").timing.now() +| ns;
    delays_lock.lock();
    defer delays_lock.unlock();
    var i = delays.items.len;
    while (i > 0 and delays.items[i - 1].at < at) i -= 1;
    delays.insert(gpa, i, .{ .at = at, .task = task }) catch return error.Failed;
}

/// Runs what's due. Each frame and tick.
pub fn checkDelays() void {
    const now = @import("wraith_core").timing.now();
    while (true) {
        const due = blk: {
            delays_lock.lock();
            defer delays_lock.unlock();
            const last = delays.getLastOrNull() orelse return;
            if (last.at > now) return;
            break :blk delays.pop().?;
        };
        due.task.invoke(.{});
    }
}

/// An async call's resolver that carries on on the thread that made it. Made where the call's made.
pub fn Back(comptime R: type) type {
    return struct {
        const Self = @This();
        const Result = @typeInfo(@TypeOf(R.settle)).@"fn".param_types[1].?;

        r: R,

        pub fn of(r: R, loaded: *Loaded) Self {
            carryOn(r, loaded, here());
            return .{ .r = r };
        }

        pub fn settle(self: Self, result: Result) void {
            self.r.settle(result);
        }

        pub fn fail(self: Self, err: anyerror) void {
            self.r.fail(err);
        }

        pub fn drop(self: Self) void {
            self.r.drop();
        }

        pub fn cancelled(self: Self) bool {
            return self.r.cancelled();
        }

        /// See the resolver's.
        pub fn hold(self: *const Self, text: []const u8) error{OutOfMemory}![]const u8 {
            return self.r.hold(text);
        }

        pub fn allocator(self: *const Self) std.mem.Allocator {
            return self.r.allocator();
        }
    };
}
