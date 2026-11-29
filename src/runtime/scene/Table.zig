//! One component type's values, by entity. Each value is immutable once in: a change makes a new
//! one, swapped in with a new generation, and the old one's retired till no view could still hold
//! it, then reused. So readers never wait on writers, and a component that changes every frame
//! doesn't allocate every frame. The table's lock is only taken alone to add or take out an entity.

const std = @import("std");
const sync = @import("tuft_sys").sync;
const Atomic = @import("tuft_arch").atomic.Value;

/// What an entity is, so a plugin's ids of different kinds never clash.
pub const Kind = enum(u8) { camera, character, object };

pub const Entity = struct {
    /// The plugin it's from, by its owner's address
    owner: usize,
    kind: Kind,
    /// Its key there, unique among its kind
    id: u64,
};

/// What a table holds, for diagnostics.
pub const Stats = struct {
    entities: usize = 0,
    /// Bumped by every change since it started
    changes: u64 = 0,
    /// Replaced, kept till no view could still hold them
    retired: usize = 0,
    oldest_retired: ?u64 = null,
    newest_retired: ?u64 = null,
    /// Free to reuse
    free: usize = 0,
};

pub fn Table(comptime T: type) type {
    return struct {
        const Self = @This();

        const Box = struct {
            value: T,
            /// The epoch it was replaced in
            retired_at: u64 = 0,
        };

        /// Where an entity's value is. Stays put while the entity has one, so a lookup outlasts the lock.
        const Slot = struct {
            box: Atomic(*Box),
            generation: Atomic(u64),
        };

        allocator: std.mem.Allocator,
        /// Its writes go in the scene's undo, for a system's own edits. Set it before adding it.
        undoable: bool = false,
        lock: sync.RwLock = .{},
        slots: std.AutoHashMapUnmanaged(Entity, *Slot) = .empty,
        /// Bumped by every change, for a system that wants to know if anything has.
        generation: Atomic(u64) = .init(0),
        /// Retired boxes, and ones free to use again. Under `boxes_lock`.
        boxes_lock: sync.Mutex = .{},
        retired: std.ArrayList(*Box) = .empty,
        free: std.ArrayList(*Box) = .empty,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            var it = self.slots.valueIterator();
            while (it.next()) |s| {
                self.destroy(s.*.box.raw);
                self.allocator.destroy(s.*);
            }
            self.slots.deinit(self.allocator);
            for (self.retired.items) |b| self.destroy(b);
            for (self.free.items) |b| self.allocator.destroy(b);
            self.retired.deinit(self.allocator);
            self.free.deinit(self.allocator);
        }

        /// Gives `e` the value, or changes it. Keeps what's there if it's the same. `epoch` is now's.
        pub fn set(self: *Self, e: Entity, value: T, epoch: u64) error{OutOfMemory}!void {
            {
                self.lock.lockShared();
                defer self.lock.unlockShared();
                if (self.slots.get(e)) |slot| return self.change(slot, value, epoch);
            }
            const box = try self.boxOf(value);
            errdefer self.release(box);
            self.lock.lock();
            defer self.lock.unlock();
            // Someone else may have put it in meanwhile
            if (self.slots.get(e)) |slot| {
                self.release(box);
                return self.change(slot, value, epoch);
            }
            const slot = try self.allocator.create(Slot);
            errdefer self.allocator.destroy(slot);
            slot.* = .{ .box = .init(box), .generation = .init(1) };
            try self.slots.put(self.allocator, e, slot);
            _ = self.generation.fetchAdd(1, .release);
        }

        /// Under `lock`, shared or not.
        fn change(self: *Self, slot: *Slot, value: T, epoch: u64) error{OutOfMemory}!void {
            if (same(slot.box.load(.acquire).value, value)) return;
            const box = try self.boxOf(value);
            const old = slot.box.swap(box, .acq_rel);
            _ = slot.generation.fetchAdd(1, .release);
            _ = self.generation.fetchAdd(1, .release);
            self.retire(old, epoch);
        }

        /// Takes it off `e`, if it has it.
        pub fn remove(self: *Self, e: Entity, epoch: u64) void {
            const slot = blk: {
                self.lock.lock();
                defer self.lock.unlock();
                const kv = self.slots.fetchRemove(e) orelse return;
                break :blk kv.value;
            };
            _ = self.generation.fetchAdd(1, .release);
            self.retire(slot.box.raw, epoch);
            self.allocator.destroy(slot);
        }

        /// Every entity of the plugin with `owner`'s address.
        pub fn forget(self: *Self, owner: usize, epoch: u64) void {
            self.lock.lock();
            defer self.lock.unlock();
            var it = self.slots.iterator();
            while (it.next()) |kv| {
                if (kv.key_ptr.owner != owner) continue;
                self.retire(kv.value_ptr.*.box.raw, epoch);
                self.allocator.destroy(kv.value_ptr.*);
                // Taking one out doesn't move the rest, so it can carry on
                self.slots.removeByPtr(kv.key_ptr);
            }
            _ = self.generation.fetchAdd(1, .release);
        }

        /// Reuses what was retired before `oldest`, the epoch of the oldest view open.
        pub fn reclaim(self: *Self, oldest: u64) void {
            self.boxes_lock.lock();
            defer self.boxes_lock.unlock();
            var i: usize = 0;
            while (i < self.retired.items.len) {
                const b = self.retired.items[i];
                if (b.retired_at >= oldest) {
                    i += 1;
                    continue;
                }
                _ = self.retired.swapRemove(i);
                freeValue(self.allocator, b.value);
                self.free.append(self.allocator, b) catch self.allocator.destroy(b);
            }
        }

        /// Its value and generation, good while the view `get` was asked through is open.
        pub fn get(self: *Self, e: Entity) ?struct { value: *const T, generation: u64 } {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            const slot = self.slots.get(e) orelse return null;
            return .{ .value = &slot.box.load(.acquire).value, .generation = slot.generation.load(.acquire) };
        }

        /// Its entities, into `out`, for going through without holding the table.
        pub fn entities(self: *Self, a: std.mem.Allocator, out: *std.ArrayList(Entity)) error{OutOfMemory}!void {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            try out.ensureUnusedCapacity(a, self.slots.count());
            var it = self.slots.keyIterator();
            while (it.next()) |k| out.appendAssumeCapacity(k.*);
        }

        /// Values in it, and what's waiting on views: the oldest and newest epochs retired values
        /// were replaced in, kept till no view that old is open.
        pub fn stats(self: *Self) Stats {
            var s: Stats = .{ .entities = self.count(), .changes = self.generation.load(.acquire) };
            self.boxes_lock.lock();
            defer self.boxes_lock.unlock();
            s.retired = self.retired.items.len;
            s.free = self.free.items.len;
            for (self.retired.items) |b| {
                s.oldest_retired = @min(s.oldest_retired orelse b.retired_at, b.retired_at);
                s.newest_retired = @max(s.newest_retired orelse b.retired_at, b.retired_at);
            }
            return s;
        }

        pub fn count(self: *Self) usize {
            self.lock.lockShared();
            defer self.lock.unlockShared();
            return self.slots.count();
        }

        /// A box holding a copy of `value`, reused if there's one free.
        fn boxOf(self: *Self, value: T) error{OutOfMemory}!*Box {
            const copy = try copyValue(self.allocator, value);
            errdefer freeValue(self.allocator, copy);
            const reused = blk: {
                self.boxes_lock.lock();
                defer self.boxes_lock.unlock();
                break :blk self.free.pop();
            };
            const box = reused orelse try self.allocator.create(Box);
            box.* = .{ .value = copy };
            return box;
        }

        /// One that never went in.
        fn release(self: *Self, box: *Box) void {
            freeValue(self.allocator, box.value);
            self.allocator.destroy(box);
        }

        fn retire(self: *Self, box: *Box, epoch: u64) void {
            box.retired_at = epoch;
            self.boxes_lock.lock();
            defer self.boxes_lock.unlock();
            self.retired.append(self.allocator, box) catch {
                // Out of memory: it can't wait for its readers, so it's leaked rather than freed under them
            };
        }

        fn destroy(self: *Self, box: *Box) void {
            freeValue(self.allocator, box.value);
            self.allocator.destroy(box);
        }

        fn copyValue(a: std.mem.Allocator, v: T) error{OutOfMemory}!T {
            return if (comptime @hasDecl(T, "copy")) v.copy(a) else v;
        }

        fn freeValue(a: std.mem.Allocator, v: T) void {
            if (comptime @hasDecl(T, "free")) v.free(a);
        }

        fn same(x: T, y: T) bool {
            return if (comptime @hasDecl(T, "eql")) x.eql(y) else std.meta.eql(x, y);
        }
    };
}

const testing = std.testing;
const Name = @import("components.zig").Name;

test "changing a value keeps the old one for whoever holds it, then reuses its box" {
    var t: Table(Name) = .init(testing.allocator);
    defer t.deinit();
    const e: Entity = .{ .owner = 1, .kind = .object, .id = 1 };
    try t.set(e, .{ .text = "Van" }, 1);
    const before = t.get(e).?;
    try t.set(e, .{ .text = "Agnes" }, 2);
    const after = t.get(e).?;
    // Still there for whoever read it first, with the new one under a new generation
    try testing.expectEqualStrings("Van", before.value.text);
    try testing.expectEqualStrings("Agnes", after.value.text);
    try testing.expect(after.generation > before.generation);
    // A view from epoch 2 could still hold it, one from 3 can't
    t.reclaim(2);
    try testing.expectEqual(1, t.retired.items.len);
    t.reclaim(3);
    try testing.expectEqual(0, t.retired.items.len);
    try testing.expectEqual(1, t.free.items.len);
    try t.set(e, .{ .text = "Feri" }, 4);
    try testing.expectEqual(0, t.free.items.len);
}

test "setting the same value changes nothing" {
    var t: Table(Name) = .init(testing.allocator);
    defer t.deinit();
    const e: Entity = .{ .owner = 1, .kind = .object, .id = 1 };
    try t.set(e, .{ .text = "Van" }, 1);
    const g = t.get(e).?.generation;
    try t.set(e, .{ .text = "Van" }, 2);
    try testing.expectEqual(g, t.get(e).?.generation);
    try testing.expectEqual(0, t.retired.items.len);
}

test "a plugin's entities go with it, and another's stay" {
    var t: Table(Name) = .init(testing.allocator);
    defer t.deinit();
    try t.set(.{ .owner = 1, .kind = .object, .id = 7 }, .{ .text = "one" }, 1);
    try t.set(.{ .owner = 2, .kind = .object, .id = 7 }, .{ .text = "two" }, 1);
    t.forget(1, 2);
    try testing.expectEqual(null, t.get(.{ .owner = 1, .kind = .object, .id = 7 }));
    try testing.expectEqualStrings("two", t.get(.{ .owner = 2, .kind = .object, .id = 7 }).?.value.text);
}
