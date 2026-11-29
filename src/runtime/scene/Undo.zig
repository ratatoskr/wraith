//! The scene's undo: changes to undoable tables, the ones Wraith's systems own, like the free
//! camera's placement. What plugins set is the game's, so never here. Each write is journaled as it
//! happens, keeping what the component was before its first change since the last `snapshot`, and
//! whatever ends an action, like a drag, calls `snapshot` to make that one step. Quiet writes, like
//! a system keeping its own component current or undo putting things back, aren't journaled. Only
//! `keep` steps are kept. Any thread. See docs/scene.md.

const Undo = @This();

const std = @import("std");
const sync = @import("tuft_sys").sync;
const Scene = @import("Scene.zig");
const Entity = Scene.Entity;
const Table = Scene.Table;

allocator: std.mem.Allocator,
lock: sync.Mutex = .{},
/// Steps kept, as the player has it.
keep: usize = 100,
/// Changed since the last snapshot, with what each was before.
pending: std.ArrayList(Change) = .empty,
undos: std.ArrayList(Step) = .empty,
redos: std.ArrayList(Step) = .empty,

const Step = struct {
    changes: std.ArrayList(Change) = .empty,

    fn free(s: *Step, a: std.mem.Allocator) void {
        for (s.changes.items) |c| c.free(a);
        s.changes.deinit(a);
    }
};

/// One component of one entity. Null for one it didn't have.
const Change = struct {
    entity: Entity,
    table: *anyopaque,
    ops: *const Ops,
    before: ?*anyopaque,
    /// Filled in by `snapshot`
    after: ?*anyopaque = null,

    fn free(c: Change, a: std.mem.Allocator) void {
        if (c.before) |v| c.ops.free(a, v);
        if (c.after) |v| c.ops.free(a, v);
    }
};

/// What a change needs of its component's type.
const Ops = struct {
    name: []const u8,
    /// A copy of what `e` has now, or null for nothing
    current: *const fn (scene: *Scene, table: *anyopaque, a: std.mem.Allocator, e: Entity) error{OutOfMemory}!?*anyopaque,
    /// Quietly, so it isn't journaled again
    put: *const fn (scene: *Scene, table: *anyopaque, e: Entity, value: ?*anyopaque) void,
    same: *const fn (x: ?*anyopaque, y: ?*anyopaque) bool,
    free: *const fn (a: std.mem.Allocator, value: *anyopaque) void,
    summarize: *const fn (value: *anyopaque, buf: []u8) []const u8,

    fn of(comptime T: type) *const Ops {
        return &struct {
            const ops: Ops = .{ .name = Scene.typeName(T), .current = current, .put = putValue, .same = same, .free = freeValue, .summarize = summarize };

            fn as(table: *anyopaque) *Table(T) {
                return @ptrCast(@alignCast(table));
            }

            fn current(scene: *Scene, table: *anyopaque, a: std.mem.Allocator, e: Entity) error{OutOfMemory}!?*anyopaque {
                const v = scene.view();
                defer v.end();
                const got = v.get(T, as(table), e) orelse return null;
                return try copy(T, a, got.value.*);
            }

            fn putValue(scene: *Scene, table: *anyopaque, e: Entity, value: ?*anyopaque) void {
                const p: *T = @ptrCast(@alignCast(value orelse return scene.clearQuiet(T, as(table), e)));
                scene.setQuiet(T, as(table), e, p.*) catch {};
            }

            fn same(x: ?*anyopaque, y: ?*anyopaque) bool {
                const a: *T = @ptrCast(@alignCast(x orelse return y == null));
                const b: *T = @ptrCast(@alignCast(y orelse return false));
                return if (comptime @hasDecl(T, "eql")) a.eql(b.*) else std.meta.eql(a.*, b.*);
            }

            fn freeValue(a: std.mem.Allocator, value: *anyopaque) void {
                const v: *T = @ptrCast(@alignCast(value));
                if (comptime @hasDecl(T, "free")) v.free(a);
                a.destroy(v);
            }

            fn summarize(value: *anyopaque, buf: []u8) []const u8 {
                return Scene.components.summarize(T, @ptrCast(@alignCast(value)), buf);
            }
        }.ops;
    }
};

fn copy(comptime T: type, a: std.mem.Allocator, v: T) error{OutOfMemory}!*anyopaque {
    const p = try a.create(T);
    errdefer a.destroy(p);
    p.* = if (comptime @hasDecl(T, "copy")) try v.copy(a) else v;
    return p;
}

pub fn init(allocator: std.mem.Allocator) Undo {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Undo) void {
    for (self.pending.items) |c| c.free(self.allocator);
    self.pending.deinit(self.allocator);
    freeAll(self.allocator, &self.undos);
    freeAll(self.allocator, &self.redos);
    self.undos.deinit(self.allocator);
    self.redos.deinit(self.allocator);
}

fn freeAll(a: std.mem.Allocator, steps: *std.ArrayList(Step)) void {
    for (steps.items) |*s| s.free(a);
    steps.clearRetainingCapacity();
}

/// Before `e`'s value in `table` changes: keeps what it was, if it's the first change since the
/// last snapshot. From the scene's journaled writes.
pub fn record(self: *Undo, scene: *Scene, comptime T: type, table: *Table(T), e: Entity) void {
    self.lock.lock();
    defer self.lock.unlock();
    for (self.pending.items) |c| if (c.table == @as(*anyopaque, table) and std.meta.eql(c.entity, e)) return;
    const ops = Ops.of(T);
    const before = ops.current(scene, table, self.allocator, e) catch return;
    self.pending.append(self.allocator, .{ .entity = e, .table = table, .ops = ops, .before = before }) catch {
        if (before) |b| ops.free(self.allocator, b);
    };
}

/// Ends an action, like a drag, making what's changed since the last one a step.
pub fn snapshot(self: *Undo, scene: *Scene) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.snapshotLocked(scene);
}

fn snapshotLocked(self: *Undo, scene: *Scene) void {
    if (self.pending.items.len == 0) return;
    var step: Step = .{ .changes = self.pending };
    self.pending = .empty;
    var i: usize = 0;
    while (i < step.changes.items.len) {
        const c = &step.changes.items[i];
        c.after = c.ops.current(scene, c.table, self.allocator, c.entity) catch null;
        // Changed and back again
        if (c.ops.same(c.before, c.after)) {
            c.free(self.allocator);
            _ = step.changes.swapRemove(i);
        } else i += 1;
    }
    if (step.changes.items.len == 0) return step.free(self.allocator);
    self.undos.append(self.allocator, step) catch return step.free(self.allocator);
    freeAll(self.allocator, &self.redos);
    if (self.undos.items.len > self.keep) {
        const n = self.undos.items.len - self.keep;
        for (self.undos.items[0..n]) |*s| s.free(self.allocator);
        self.undos.replaceRangeAssumeCapacity(0, n, &.{});
    }
}

pub fn canUndo(self: *Undo) bool {
    self.lock.lock();
    defer self.lock.unlock();
    return self.pending.items.len > 0 or self.undos.items.len > 0;
}

pub fn canRedo(self: *Undo) bool {
    self.lock.lock();
    defer self.lock.unlock();
    return self.redos.items.len > 0;
}

/// Puts the last step's befores back, finishing what's under way first. Entities that have gone
/// are left be.
pub fn undo(self: *Undo, scene: *Scene) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.snapshotLocked(scene);
    var step = self.undos.pop() orelse return;
    var i = step.changes.items.len;
    while (i > 0) {
        i -= 1;
        put(scene, step.changes.items[i], step.changes.items[i].before);
    }
    self.redos.append(self.allocator, step) catch step.free(self.allocator);
}

pub fn redo(self: *Undo, scene: *Scene) void {
    self.lock.lock();
    defer self.lock.unlock();
    var step = self.redos.pop() orelse return;
    for (step.changes.items) |c| put(scene, c, c.after);
    self.undos.append(self.allocator, step) catch step.free(self.allocator);
}

fn put(scene: *Scene, c: Change, value: ?*anyopaque) void {
    if (!scene.has(c.entity)) return;
    c.ops.put(scene, c.table, c.entity, value);
}

/// Everything about `table`, as it goes, so nothing's put back into it after.
pub fn forgetTable(self: *Undo, table: *anyopaque) void {
    self.lock.lock();
    defer self.lock.unlock();
    dropTable(self.allocator, &self.pending, table);
    for (self.undos.items) |*s| dropTable(self.allocator, &s.changes, table);
    for (self.redos.items) |*s| dropTable(self.allocator, &s.changes, table);
}

fn dropTable(a: std.mem.Allocator, changes: *std.ArrayList(Change), table: *anyopaque) void {
    var i: usize = 0;
    while (i < changes.items.len) {
        if (changes.items[i].table != table) {
            i += 1;
            continue;
        }
        changes.items[i].free(a);
        _ = changes.orderedRemove(i);
    }
}

/// Which list a change is in: not yet a step, to undo, or to redo.
pub const List = enum { pending, undo, redo };

/// A change in words, good only during the call.
pub const Described = struct {
    list: List,
    /// Its step's place in the list, the next to undo or redo first
    step: usize,
    entity: Entity,
    component: []const u8,
    /// Null for one it didn't have
    before: ?[]const u8,
    /// Null for one it doesn't have, or a pending one's, which isn't known till its snapshot
    after: ?[]const u8,
};

/// Calls `f` with every change: the pending ones, then each step to undo and to redo, the next
/// first.
pub fn inspect(self: *Undo, ctx: anytype, comptime f: fn (@TypeOf(ctx), Described) void) void {
    self.lock.lock();
    defer self.lock.unlock();
    describe(ctx, f, .pending, 0, self.pending.items);
    var i = self.undos.items.len;
    while (i > 0) {
        i -= 1;
        describe(ctx, f, .undo, self.undos.items.len - 1 - i, self.undos.items[i].changes.items);
    }
    i = self.redos.items.len;
    while (i > 0) {
        i -= 1;
        describe(ctx, f, .redo, self.redos.items.len - 1 - i, self.redos.items[i].changes.items);
    }
}

fn describe(ctx: anytype, comptime f: anytype, list: List, n: usize, changes: []const Change) void {
    for (changes) |c| {
        var before: [128]u8 = undefined;
        var after: [128]u8 = undefined;
        f(ctx, .{
            .list = list,
            .step = n,
            .entity = c.entity,
            .component = c.ops.name,
            .before = if (c.before) |v| c.ops.summarize(v, &before) else null,
            .after = if (c.after) |v| c.ops.summarize(v, &after) else null,
        });
    }
}

const testing = std.testing;

test "writes to an undoable table are one step per snapshot, undone and redone quietly" {
    var s: Scene = undefined;
    try s.init(testing.allocator);
    defer s.deinit();
    const Parent = Scene.components.Parent;
    var edits: Table(Parent) = .init(testing.allocator);
    edits.undoable = true;
    try s.add(Parent, &edits);
    defer {
        s.drop(&edits);
        edits.deinit();
    }
    const e: Entity = .{ .owner = 1, .kind = .object, .id = 2 };
    try s.setQuiet(Parent, &edits, e, .{ .kind = .object, .id = 1 });
    try testing.expect(!s.undo.canUndo());
    // A drag: several writes, one step
    for ([_]u64{ 5, 6, 7 }) |id| try s.set(Parent, &edits, e, .{ .kind = .object, .id = id });
    s.undo.snapshot(&s);
    try testing.expectEqual(1, s.undo.undos.items.len);
    s.undo.undo(&s);
    try testing.expectEqual(1, edits.get(e).?.value.id);
    try testing.expect(!s.undo.canUndo());
    s.undo.redo(&s);
    try testing.expectEqual(7, edits.get(e).?.value.id);

    // Changed and back again is no step
    try s.set(Parent, &edits, e, .{ .kind = .object, .id = 8 });
    try s.set(Parent, &edits, e, .{ .kind = .object, .id = 7 });
    s.undo.snapshot(&s);
    try testing.expectEqual(1, s.undo.undos.items.len);

    // Gone with its entity, so undoing leaves it be
    s.remove(e);
    s.undo.undo(&s);
    try testing.expectEqual(null, edits.get(e));

    // Only as many as are kept
    s.undo.keep = 1;
    for ([_]u64{ 8, 9 }) |id| {
        try s.set(Parent, &edits, e, .{ .kind = .object, .id = id });
        s.undo.snapshot(&s);
    }
    try testing.expectEqual(1, s.undo.undos.items.len);
}
