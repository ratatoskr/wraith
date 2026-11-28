//! Recent log messages in a fixed ring. Never allocates, since anything can log: the text sits in one
//! ring that entries point into, so a long message just pushes older ones out sooner.

const std = @import("std");
const Atomic = @import("tuft_arch").atomic.Value;

const log = @import("log.zig");
const timing = @import("timing.zig");

pub const Entry = struct {
    seq: u64,
    time_ns: u64,
    level: std.log.Level,
    subsystem: log.Subsystem,
    /// Scopes are comptime names, so they last.
    scope: []const u8,
    /// Only valid in the `visit` call.
    text: []const u8,
};

/// `text_capacity` bytes of text across every entry, and so the most one message keeps.
pub fn LogRing(comptime capacity: usize, comptime text_capacity: usize) type {
    return struct {
        const Self = @This();

        pub const entries = capacity;

        const Slot = struct {
            seq: u64,
            time_ns: u64,
            level: std.log.Level,
            subsystem: log.Subsystem,
            scope: []const u8,
            /// Where its text starts, counting every byte ever written.
            at: u64,
            len: u32,
        };

        lock: Atomic(bool) = .init(false),
        slots: [capacity]Slot = undefined,
        text: [text_capacity]u8 = undefined,
        /// Bytes ever written, wasted ones at the end of the ring included.
        text_end: u64 = 0,
        next_seq: u64 = 0,
        /// Times are relative to this.
        start_ns: u64 = 0,

        pub fn add(self: *Self, level: std.log.Level, subsystem: log.Subsystem, scope: []const u8, message: []const u8) void {
            const time = timing.now();
            self.acquire();
            defer self.release();
            if (self.next_seq == 0) self.start_ns = time;
            self.put(level, subsystem, scope, message, time -| self.start_ns);
        }

        /// One from another ring, keeping its time.
        pub fn copy(self: *Self, e: *const Entry) void {
            self.acquire();
            defer self.release();
            self.put(e.level, e.subsystem, e.scope, e.text, e.time_ns);
        }

        /// Needs `lock`.
        fn put(self: *Self, level: std.log.Level, subsystem: log.Subsystem, scope: []const u8, message: []const u8, time_ns: u64) void {
            const text = message[0..@min(message.len, text_capacity)];
            // In one piece, so readers get a slice: past the end of the ring, it starts over at the beginning
            const offset = self.text_end % text_capacity;
            if (offset + text.len > text_capacity) self.text_end += text_capacity - offset;
            const at = self.text_end;
            @memcpy(self.text[@intCast(at % text_capacity)..][0..text.len], text);
            self.text_end += text.len;
            self.slots[@intCast(self.next_seq % capacity)] = .{
                .seq = self.next_seq,
                .time_ns = time_ns,
                .level = level,
                .subsystem = subsystem,
                .scope = scope,
                .at = at,
                .len = @intCast(text.len),
            };
            self.next_seq += 1;
        }

        /// How many have been added, ever. The next one's `seq`.
        pub fn count(self: *Self) u64 {
            self.acquire();
            defer self.release();
            return self.next_seq;
        }

        /// `seq` if it's still kept. Its text lasts till the next add, so for a ring only one thread adds to.
        pub fn get(self: *Self, seq: u64) ?Entry {
            self.acquire();
            defer self.release();
            if (seq >= self.next_seq or self.next_seq - seq > capacity) return null;
            return self.entryOf(&self.slots[@intCast(seq % capacity)]);
        }

        /// Needs `lock`. Null once its text's been written over by newer ones.
        fn entryOf(self: *Self, slot: *const Slot) ?Entry {
            if (self.text_end - slot.at > text_capacity) return null;
            return .{
                .seq = slot.seq,
                .time_ns = slot.time_ns,
                .level = slot.level,
                .subsystem = slot.subsystem,
                .scope = slot.scope,
                .text = self.text[@intCast(slot.at % text_capacity)..][0..slot.len],
            };
        }

        /// Each kept from `seq` on, oldest first, till `f` returns false. Logging from `f` would wait forever.
        pub fn visit(self: *Self, seq: u64, context: anytype, comptime f: fn (@TypeOf(context), *const Entry) bool) void {
            self.acquire();
            defer self.release();
            var s = @max(seq, self.next_seq -| capacity);
            while (s < self.next_seq) : (s += 1) {
                const entry = self.entryOf(&self.slots[@intCast(s % capacity)]) orelse continue;
                if (!f(context, &entry)) return;
            }
        }

        /// Writes each kept to stderr.
        pub fn replay(self: *Self) void {
            self.visit(0, {}, struct {
                fn write(_: void, e: *const Entry) bool {
                    log.writeStderr(&.{ .level = e.level, .subsystem = e.subsystem, .scope = e.scope, .message = e.text });
                    return true;
                }
            }.write);
        }

        fn acquire(self: *Self) void {
            while (self.lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
        }

        fn release(self: *Self) void {
            self.lock.store(false, .release);
        }
    };
}

const tests = struct {
    const Small = LogRing(16, 64);

    const Seen = struct {
        texts: [8][]const u8 = undefined,
        seqs: [8]u64 = undefined,
        n: usize = 0,

        fn add(self: *Seen, e: *const Entry) bool {
            if (self.n == self.texts.len) return false;
            self.texts[self.n] = e.text;
            self.seqs[self.n] = e.seq;
            self.n += 1;
            return true;
        }
    };

    test "visits what's new" {
        var ring: Small = .{};
        ring.add(.info, .runtime, "a", "one");
        ring.add(.warn, .plugin, "a", "two");
        var seen: Seen = .{};
        ring.visit(0, &seen, Seen.add);
        try std.testing.expectEqual(2, seen.n);
        try std.testing.expectEqualStrings("one", seen.texts[0]);
        try std.testing.expectEqualStrings("two", seen.texts[1]);
        seen = .{};
        ring.visit(2, &seen, Seen.add);
        try std.testing.expectEqual(0, seen.n);

        for (0..20) |_| ring.add(.debug, .core, "a", "x");
        seen = .{};
        ring.visit(0, &seen, Seen.add);
        try std.testing.expectEqual(ring.next_seq - 16, seen.seqs[0]);
    }

    test "long messages are kept whole, pushing out older ones" {
        var ring: Small = .{};
        ring.add(.info, .ui, "a", "short");
        const long: [62]u8 = @splat('x');
        ring.add(.err, .ui, "a", &long);
        var seen: Seen = .{};
        ring.visit(0, &seen, Seen.add);
        // Its text was written over
        try std.testing.expectEqual(1, seen.n);
        try std.testing.expectEqual(long.len, seen.texts[0].len);
        // One past the end of the ring starts at the beginning, whole
        ring.add(.info, .ui, "a", "after");
        seen = .{};
        ring.visit(2, &seen, Seen.add);
        try std.testing.expectEqualStrings("after", seen.texts[0]);
        // Longer than the whole ring keeps what fits
        const longer: [100]u8 = @splat('y');
        ring.add(.info, .ui, "a", &longer);
        seen = .{};
        ring.visit(3, &seen, Seen.add);
        try std.testing.expectEqual(64, seen.texts[0].len);
        try std.testing.expectEqual(64, ring.get(3).?.text.len);
        try std.testing.expectEqual(null, ring.get(2));
        try std.testing.expectEqual(null, ring.get(4));
    }

    test "copied with its time" {
        var from: Small = .{};
        var to: Small = .{};
        from.add(.warn, .ui, "a", "hello");
        var e = from.get(0).?;
        e.time_ns = 1234;
        to.copy(&e);
        try std.testing.expectEqual(1234, to.get(0).?.time_ns);
        try std.testing.expectEqualStrings("hello", to.get(0).?.text);
    }
};

test {
    _ = tests;
}
