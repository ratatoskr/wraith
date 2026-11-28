//! Recent entries with text in a fixed ring, like log messages. Never allocates, since anything can log:
//! the text sits in one ring that entries point into, so a long one just pushes older ones out sooner.

const std = @import("std");
const SpinLock = @import("tuft_arch").atomic.SpinLock;

const log = @import("log.zig");
const timing = @import("timing.zig");

/// A log message's details, besides its text.
pub const LogMeta = struct {
    level: std.log.Level,
    subsystem: log.Subsystem,
    /// Scopes are comptime names, so they last.
    scope: []const u8,
};

pub fn LogRing(comptime capacity: usize, comptime text_capacity: usize) type {
    return TextRing(LogMeta, capacity, text_capacity);
}

pub const Entry = TextEntry(LogMeta);

/// One kept in a `TextRing`, the same type whatever the ring's size.
pub fn TextEntry(comptime Meta: type) type {
    return struct {
        seq: u64,
        time_ns: u64,
        meta: Meta,
        /// Only valid in the `visit` call, or till the next add for `get`.
        text: []const u8,
    };
}

/// Writes each message kept in `ring` to stderr.
pub fn replay(ring: anytype) void {
    ring.visit(0, {}, struct {
        fn write(_: void, e: *const Entry) bool {
            log.writeStderr(&.{ .level = e.meta.level, .subsystem = e.meta.subsystem, .scope = e.meta.scope, .message = e.text });
            return true;
        }
    }.write);
}

/// `capacity` entries, each `Meta` and some text. `text_capacity` bytes of text across all of them, and so
/// the most one keeps.
pub fn TextRing(comptime Meta: type, comptime capacity: usize, comptime text_capacity: usize) type {
    return struct {
        const Self = @This();

        pub const entries = capacity;

        pub const Entry = TextEntry(Meta);

        const Slot = struct {
            seq: u64,
            time_ns: u64,
            meta: Meta,
            /// Where its text starts, counting every byte ever written.
            at: u64,
            len: u32,
        };

        lock: SpinLock = .{},
        slots: [capacity]Slot = undefined,
        text: [text_capacity]u8 = undefined,
        /// Bytes ever written, wasted ones at the end of the ring included.
        text_end: u64 = 0,
        next_seq: u64 = 0,
        /// Times are relative to this.
        start_ns: u64 = 0,

        pub fn add(self: *Self, meta: Meta, text: []const u8) void {
            const time = timing.now();
            self.lock.lock();
            defer self.lock.unlock();
            if (self.next_seq == 0) self.start_ns = time;
            self.put(meta, text, time -| self.start_ns);
        }

        /// `parts` one after another as its text, so callers needn't join them first.
        pub fn addParts(self: *Self, meta: Meta, parts: []const []const u8) void {
            const time = timing.now();
            self.lock.lock();
            defer self.lock.unlock();
            if (self.next_seq == 0) self.start_ns = time;
            self.putParts(meta, parts, time -| self.start_ns);
        }

        /// One from another ring, keeping its time.
        pub fn copy(self: *Self, e: *const Self.Entry) void {
            self.lock.lock();
            defer self.lock.unlock();
            self.put(e.meta, e.text, e.time_ns);
        }

        /// Needs `lock`.
        fn put(self: *Self, meta: Meta, text: []const u8, time_ns: u64) void {
            self.putParts(meta, &.{text}, time_ns);
        }

        /// Needs `lock`. What doesn't fit in the whole ring is left off the end.
        fn putParts(self: *Self, meta: Meta, parts: []const []const u8, time_ns: u64) void {
            var total: usize = 0;
            for (parts) |p| total += p.len;
            const len = @min(total, text_capacity);
            // In one piece, so readers get a slice: past the end of the ring, it starts over at the beginning
            const offset = self.text_end % text_capacity;
            if (offset + len > text_capacity) self.text_end += text_capacity - offset;
            const at = self.text_end;
            const out = self.text[@intCast(at % text_capacity)..][0..len];
            var n: usize = 0;
            for (parts) |p| {
                const take = @min(p.len, len - n);
                @memcpy(out[n..][0..take], p[0..take]);
                n += take;
            }
            self.text_end += len;
            self.slots[@intCast(self.next_seq % capacity)] = .{ .seq = self.next_seq, .time_ns = time_ns, .meta = meta, .at = at, .len = @intCast(len) };
            self.next_seq += 1;
        }

        /// How many have been added, ever. The next one's `seq`.
        pub fn count(self: *Self) u64 {
            self.lock.lock();
            defer self.lock.unlock();
            return self.next_seq;
        }

        /// `seq` if it's still kept. Its text lasts till the next add, so for a ring only one thread adds to.
        pub fn get(self: *Self, seq: u64) ?Self.Entry {
            self.lock.lock();
            defer self.lock.unlock();
            if (seq >= self.next_seq or self.next_seq - seq > capacity) return null;
            return self.entryOf(&self.slots[@intCast(seq % capacity)]);
        }

        /// Needs `lock`. Null once its text's been written over by newer ones.
        fn entryOf(self: *Self, slot: *const Slot) ?Self.Entry {
            if (self.text_end - slot.at > text_capacity) return null;
            return .{ .seq = slot.seq, .time_ns = slot.time_ns, .meta = slot.meta, .text = self.text[@intCast(slot.at % text_capacity)..][0..slot.len] };
        }

        /// Each kept from `seq` on, oldest first, till `f` returns false. Logging from `f` would wait forever.
        pub fn visit(self: *Self, seq: u64, context: anytype, comptime f: fn (@TypeOf(context), *const Self.Entry) bool) void {
            self.lock.lock();
            defer self.lock.unlock();
            var s = @max(seq, self.next_seq -| capacity);
            while (s < self.next_seq) : (s += 1) {
                const entry = self.entryOf(&self.slots[@intCast(s % capacity)]) orelse continue;
                if (!f(context, &entry)) return;
            }
        }
    };
}

const tests = struct {
    const Small = LogRing(16, 64);

    fn meta(level: std.log.Level) LogMeta {
        return .{ .level = level, .subsystem = .ui, .scope = "a" };
    }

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
        ring.add(meta(.info), "one");
        ring.add(meta(.warn), "two");
        var seen: Seen = .{};
        ring.visit(0, &seen, Seen.add);
        try std.testing.expectEqual(2, seen.n);
        try std.testing.expectEqualStrings("one", seen.texts[0]);
        try std.testing.expectEqualStrings("two", seen.texts[1]);
        seen = .{};
        ring.visit(2, &seen, Seen.add);
        try std.testing.expectEqual(0, seen.n);

        for (0..20) |_| ring.add(meta(.debug), "x");
        seen = .{};
        ring.visit(0, &seen, Seen.add);
        try std.testing.expectEqual(ring.next_seq - 16, seen.seqs[0]);
    }

    test "long text is kept whole, pushing out older entries" {
        var ring: Small = .{};
        ring.add(meta(.info), "short");
        const long: [62]u8 = @splat('x');
        ring.add(meta(.err), &long);
        var seen: Seen = .{};
        ring.visit(0, &seen, Seen.add);
        // Its text was written over
        try std.testing.expectEqual(1, seen.n);
        try std.testing.expectEqual(long.len, seen.texts[0].len);
        // One past the end of the ring starts at the beginning, whole
        ring.add(meta(.info), "after");
        seen = .{};
        ring.visit(2, &seen, Seen.add);
        try std.testing.expectEqualStrings("after", seen.texts[0]);
        // Longer than the whole ring keeps what fits
        const longer: [100]u8 = @splat('y');
        ring.add(meta(.info), &longer);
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
        from.add(meta(.warn), "hello");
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
