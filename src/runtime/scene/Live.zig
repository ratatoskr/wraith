//! Live components: a buffer of `T` per entity, overwritten in place each frame under a small lock,
//! for what's replaced wholesale every frame and that nobody needs the history of, like a skeleton's
//! bones as posed. A writer holds the lock only to copy in, readers only to read what they need, so
//! unlike `Table` a reader can wait, briefly, on a writer. Never undoable. Each buffer only grows,
//! so writing doesn't allocate each frame. See docs/scene.md.

const std = @import("std");
const sync = @import("tuft_sys").sync;
const Atomic = @import("tuft_arch").atomic.Value;

const Table = @import("Table.zig");
const Entity = Table.Entity;
const Stats = Table.Stats;

pub fn Live(comptime T: type) type {
    return struct {
        const Self = @This();

        const Slot = struct {
            lock: sync.Mutex = .{},
            values: std.ArrayList(T) = .empty,
            generation: u64 = 0,
        };

        allocator: std.mem.Allocator,
        /// Held shared while a slot's used, so it's only taken out when nobody is.
        lock: sync.RwLock = .{},
        slots: std.AutoHashMapUnmanaged(Entity, *Slot) = .empty,
        /// Bumped by every write.
        generation: Atomic(u64) = .init(0),

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            var it = self.slots.valueIterator();
            while (it.next()) |s| self.destroy(s.*);
            self.slots.deinit(self.allocator);
        }

        fn destroy(self: *Self, s: *Slot) void {
            s.values.deinit(self.allocator);
            self.allocator.destroy(s);
        }

        /// Replaces `e`'s values with a copy of `values`.
        pub fn write(self: *Self, e: Entity, values: []const T) error{OutOfMemory}!void {
            self.lock.lockShared();
            const found = self.slots.get(e);
            if (found) |s| {
                defer self.lock.unlockShared();
                return self.fill(s, values);
            }
            self.lock.unlockShared();
            const made = try self.allocator.create(Slot);
            made.* = .{};
            self.lock.lock();
            defer self.lock.unlock();
            // Someone else may have put it in meanwhile
            const got = self.slots.getOrPut(self.allocator, e) catch |err| {
                self.allocator.destroy(made);
                return err;
            };
            if (got.found_existing) self.allocator.destroy(made) else got.value_ptr.* = made;
            return self.fill(got.value_ptr.*, values);
        }

        /// Under `lock`, shared or not.
        fn fill(self: *Self, s: *Slot, values: []const T) error{OutOfMemory}!void {
            s.lock.lock();
            defer s.lock.unlock();
            try s.values.resize(self.allocator, values.len);
            @memcpy(s.values.items, values);
            s.generation += 1;
            _ = self.generation.fetchAdd(1, .release);
        }

        /// Calls `f` with `e`'s values and their generation, held till it returns, so it should only
        /// copy out what it needs. False if it has none.
        pub fn read(self: *Self, e: Entity, ctx: anytype, comptime f: fn (@TypeOf(ctx), []const T, u64) void) bool {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            const s = self.slots.get(e) orelse return false;
            s.lock.lock();
            defer s.lock.unlock();
            f(ctx, s.values.items, s.generation);
            return true;
        }

        /// A copy of `e`'s value at `i`, if it has one.
        pub fn at(self: *Self, e: Entity, i: usize) ?T {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            const s = self.slots.get(e) orelse return null;
            s.lock.lock();
            defer s.lock.unlock();
            return if (i < s.values.items.len) s.values.items[i] else null;
        }

        /// Copies `e`'s values into `out`, resized to fit. False if it has none.
        pub fn copy(self: *Self, e: Entity, a: std.mem.Allocator, out: *std.ArrayList(T)) error{OutOfMemory}!bool {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            const s = self.slots.get(e) orelse return false;
            s.lock.lock();
            defer s.lock.unlock();
            try out.resize(a, s.values.items.len);
            @memcpy(out.items, s.values.items);
            return true;
        }

        pub fn remove(self: *Self, e: Entity) void {
            const s = blk: {
                self.lock.lock();
                defer self.lock.unlock();
                const kv = self.slots.fetchRemove(e) orelse return;
                break :blk kv.value;
            };
            _ = self.generation.fetchAdd(1, .release);
            self.destroy(s);
        }

        /// Every entity of the plugin with `owner`'s address.
        pub fn forget(self: *Self, owner: usize) void {
            self.lock.lock();
            defer self.lock.unlock();
            var it = self.slots.iterator();
            while (it.next()) |kv| {
                if (kv.key_ptr.owner != owner) continue;
                self.destroy(kv.value_ptr.*);
                self.slots.removeByPtr(kv.key_ptr);
            }
            _ = self.generation.fetchAdd(1, .release);
        }

        pub fn entities(self: *Self, a: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            try out.ensureUnusedCapacity(a, self.slots.count());
            var it = self.slots.keyIterator();
            while (it.next()) |k| out.appendAssumeCapacity(k.*);
        }

        pub fn stats(self: *Self) Stats {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            return .{ .entities = self.slots.count(), .changes = self.generation.load(.acquire) };
        }

        /// How many values `e` has, and its generation, for diagnostics.
        pub fn describe(self: *Self, e: Entity, buf: []u8) ?struct { generation: u64, text: []const u8 } {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            const s = self.slots.get(e) orelse return null;
            s.lock.lock();
            defer s.lock.unlock();
            return .{ .generation = s.generation, .text = std.fmt.bufPrint(buf, "{d} live", .{s.values.items.len}) catch buf };
        }
    };
}

const testing = std.testing;

test "a live component's overwritten in place, and goes with its entity" {
    var t: Live(u32) = .init(testing.allocator);
    defer t.deinit();
    const e: Entity = .{ .owner = 1, .kind = .object, .id = 2 };
    try t.write(e, &.{ 1, 2, 3 });
    try t.write(e, &.{ 4, 5 });
    try testing.expectEqual(5, t.at(e, 1).?);
    try testing.expectEqual(null, t.at(e, 2));
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(testing.allocator);
    try testing.expect(try t.copy(e, testing.allocator, &out));
    try testing.expectEqualSlices(u32, &.{ 4, 5 }, out.items);
    t.forget(1);
    try testing.expectEqual(null, t.at(e, 0));
}
