//! Edits: the player's changes to what the game hands over each frame, like a bone's turn or a shape's
//! weight. Each kind's an undoable component, by key, on top of the game's value or in place of it,
//! registered with the scene so resetting and saving cover every kind.

const std = @import("std");
const math = @import("tuft_math");
const transform = @import("transform.zig");
const Table = @import("Table.zig").Table;
const Entity = @import("Table.zig").Entity;

const Mat4 = math.Mat4;
const Local = transform.Local;

pub const Mode = enum(u8) {
    /// On top of the game's, which still moves under it
    relative,
    /// In place of the game's, whatever it does
    absolute,
};

/// A value as saved, whatever its kind.
pub const SavedValue = union(enum) { transform: Local, weight: f32 };

/// One edit as saved, by its kind's table name.
pub const Saved = struct {
    table: []const u8,
    scope: []const u8 = "",
    key: []const u8 = "",
    mode: Mode = .relative,
    value: SavedValue = .{ .weight = 0 },
};

/// A transform, like a bone's or a character's. Relative goes on first, in its own axes.
pub const Transform = struct {
    pub const Value = Local;
    pub const default_mode: Mode = .relative;
    pub const noun = "transforms";

    pub fn combine(game: Mat4, edit: Value, mode: Mode) Mat4 {
        return switch (mode) {
            .relative => edit.matrix().mul(game),
            .absolute => edit.matrix(),
        };
    }

    pub fn isNothing(edit: Value, mode: Mode) bool {
        const r = edit.rotation;
        return mode == .relative and r.x == 0 and r.y == 0 and r.z == 0 and
            std.meta.eql(edit.position, math.Vec3.zero) and std.meta.eql(edit.scale, math.Vec3.one);
    }

    pub fn save(v: Value) ?SavedValue {
        return .{ .transform = v };
    }

    pub fn load(v: SavedValue) ?Value {
        return switch (v) {
            .transform => |t| t,
            else => null,
        };
    }
};

/// A weight, like a blend shape's. Relative adds to the game's.
pub const Weight = struct {
    pub const Value = f32;
    pub const default_mode: Mode = .absolute;
    pub const noun = "weights";

    pub fn combine(game: f32, edit: Value, mode: Mode) f32 {
        return switch (mode) {
            .relative => game + edit,
            .absolute => edit,
        };
    }

    pub fn isNothing(edit: Value, mode: Mode) bool {
        return mode == .relative and edit == 0;
    }

    pub fn save(v: Value) ?SavedValue {
        return .{ .weight = v };
    }

    pub fn load(v: SavedValue) ?Value {
        return switch (v) {
            .weight => |w| w,
            else => null,
        };
    }
};

/// Where a camera is and how wide it sees, in radians, 0 for the game's. Relative follows the game's.
pub const View = struct {
    pub const Value = struct { world: Mat4, fov: f32 };
    pub const default_mode: Mode = .absolute;
    pub const noun = "views";

    pub fn combine(game: Value, edit: Value, mode: Mode) Value {
        return switch (mode) {
            .relative => .{ .world = edit.world.mul(game.world), .fov = game.fov + edit.fov },
            .absolute => edit,
        };
    }

    pub fn isNothing(edit: Value, mode: Mode) bool {
        return mode == .relative and std.meta.eql(edit.world, Mat4.identity) and edit.fov == 0;
    }

    /// Not kept in pose files.
    pub fn save(_: Value) ?SavedValue {
        return null;
    }

    pub fn load(_: SavedValue) ?Value {
        return null;
    }
};

/// One edit of `K`'s kind: what it's on, how, and to what.
pub fn Edit(comptime K: type) type {
    return struct {
        /// What it's within, like a shape's mesh. Empty for all of them
        scope: []const u8 = "",
        /// What it's on, like a bone. Empty for the entity itself
        key: []const u8 = "",
        mode: Mode = K.default_mode,
        value: K.Value,

        pub fn is(e: @This(), scope: []const u8, key: []const u8) bool {
            return std.mem.eql(u8, e.scope, scope) and std.mem.eql(u8, e.key, key);
        }

        /// Its value put on the game's.
        pub fn on(e: @This(), game: anytype) @TypeOf(game) {
            return K.combine(game, e.value, e.mode);
        }

        fn copy(e: @This(), a: std.mem.Allocator) error{OutOfMemory}!@This() {
            var out = e;
            out.scope = try a.dupe(u8, e.scope);
            errdefer a.free(out.scope);
            out.key = try a.dupe(u8, e.key);
            return out;
        }

        fn free(e: @This(), a: std.mem.Allocator) void {
            a.free(e.scope);
            a.free(e.key);
        }
    };
}

/// An entity's edits of `K`'s kind, a scene component.
pub fn Edits(comptime K: type) type {
    return struct {
        const Self = @This();
        pub const Kind = K;
        pub const One = Edit(K);

        edits: []const One,

        pub fn find(v: *const Self, scope: []const u8, key: []const u8) ?One {
            for (v.edits) |e| if (e.is(scope, key)) return e;
            return null;
        }

        pub fn copy(v: Self, a: std.mem.Allocator) error{OutOfMemory}!Self {
            const out = try a.alloc(One, v.edits.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |e| e.free(a);
                a.free(out);
            }
            for (v.edits, out) |e, *o| {
                o.* = try e.copy(a);
                done += 1;
            }
            return .{ .edits = out };
        }

        pub fn free(v: Self, a: std.mem.Allocator) void {
            for (v.edits) |e| e.free(a);
            a.free(v.edits);
        }

        pub fn eql(x: Self, y: Self) bool {
            if (x.edits.len != y.edits.len) return false;
            for (x.edits, y.edits) |a, b| {
                if (!a.is(b.scope, b.key) or a.mode != b.mode or !std.meta.eql(a.value, b.value)) return false;
            }
            return true;
        }

        pub fn summary(v: *const Self, buf: []u8) []const u8 {
            return std.fmt.bufPrint(buf, "{d} {s} edited", .{ v.edits.len, K.noun }) catch buf;
        }
    };
}

/// Every kind's table, through one shape, for what's the same whatever the kind.
pub const AnyEdits = struct {
    /// Like "bones", as saved
    name: []const u8,
    ctx: *anyopaque,
    has: *const fn (ctx: *anyopaque, scene: *Scene, e: Entity) bool,
    clear: *const fn (ctx: *anyopaque, scene: *Scene, e: Entity) void,
    count: *const fn (ctx: *anyopaque) usize,
    /// Its edits of `e`, with what they point at in `a`
    save: *const fn (ctx: *anyopaque, name: []const u8, scene: *Scene, e: Entity, a: std.mem.Allocator, out: *std.ArrayList(Saved)) error{OutOfMemory}!void,
    /// In place of what `e` has, the ones that are this table's
    load: *const fn (ctx: *anyopaque, name: []const u8, scene: *Scene, e: Entity, saved: []const Saved) error{OutOfMemory}!void,

    pub fn of(comptime K: type, name: []const u8, t: *Table(Edits(K))) AnyEdits {
        const Fns = struct {
            fn as(ctx: *anyopaque) *Table(Edits(K)) {
                return @ptrCast(@alignCast(ctx));
            }
            fn has(ctx: *anyopaque, s: *Scene, e: Entity) bool {
                const v = s.view();
                defer v.end();
                return v.get(Edits(K), as(ctx), e) != null;
            }
            fn clear(ctx: *anyopaque, s: *Scene, e: Entity) void {
                s.clear(Edits(K), as(ctx), e);
            }
            fn count(ctx: *anyopaque) usize {
                return as(ctx).count();
            }
            fn save(ctx: *anyopaque, table: []const u8, s: *Scene, e: Entity, a: std.mem.Allocator, out: *std.ArrayList(Saved)) error{OutOfMemory}!void {
                const v = s.view();
                defer v.end();
                const got = v.get(Edits(K), as(ctx), e) orelse return;
                for (got.value.edits) |ed| {
                    const value = K.save(ed.value) orelse continue;
                    try out.append(a, .{ .table = table, .scope = try a.dupe(u8, ed.scope), .key = try a.dupe(u8, ed.key), .mode = ed.mode, .value = value });
                }
            }
            fn load(ctx: *anyopaque, table: []const u8, s: *Scene, e: Entity, saved: []const Saved) error{OutOfMemory}!void {
                var arena: std.heap.ArenaAllocator = .init(s.allocator);
                defer arena.deinit();
                var made: std.ArrayList(Edit(K)) = .empty;
                for (saved) |sv| {
                    if (!std.mem.eql(u8, sv.table, table)) continue;
                    const value = K.load(sv.value) orelse continue;
                    try made.append(arena.allocator(), .{ .scope = sv.scope, .key = sv.key, .mode = sv.mode, .value = value });
                }
                if (made.items.len == 0) return s.clear(Edits(K), as(ctx), e);
                try s.set(Edits(K), as(ctx), e, .{ .edits = made.items });
            }
        };
        return .{ .name = name, .ctx = t, .has = Fns.has, .clear = Fns.clear, .count = Fns.count, .save = Fns.save, .load = Fns.load };
    }
};

const Scene = @import("Scene.zig");

/// `e`'s edit of `key` in `scope`, if it has one. Its strings aren't kept.
pub fn get(comptime K: type, s: *Scene, t: *Table(Edits(K)), e: Entity, scope: []const u8, key: []const u8) ?Edit(K) {
    const v = s.view();
    defer v.end();
    const got = v.get(Edits(K), t, e) orelse return null;
    var found = got.value.find(scope, key) orelse return null;
    found.scope = "";
    found.key = "";
    return found;
}

/// Changes `e`'s edits through `f` on a copy, then keeps what's left. Strings need only last the call.
pub fn update(comptime K: type, s: *Scene, t: *Table(Edits(K)), e: Entity, ctx: anytype, comptime f: fn (@TypeOf(ctx), std.mem.Allocator, *std.ArrayList(Edit(K))) error{OutOfMemory}!void) void {
    var arena: std.heap.ArenaAllocator = .init(s.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(Edit(K)) = .empty;
    {
        const v = s.view();
        defer v.end();
        if (v.get(Edits(K), t, e)) |got| for (got.value.edits) |ed| {
            list.append(a, ed.copy(a) catch return) catch return;
        };
    }
    f(ctx, a, &list) catch return;
    // Ones that do nothing go, so a reset leaves nothing behind
    var i: usize = 0;
    while (i < list.items.len) {
        const ed = list.items[i];
        if (K.isNothing(ed.value, ed.mode)) _ = list.orderedRemove(i) else i += 1;
    }
    if (list.items.len == 0) return s.clear(Edits(K), t, e);
    s.set(Edits(K), t, e, .{ .edits = list.items }) catch {};
}

/// The value and mode an edit's put with.
pub fn Change(comptime K: type) type {
    return struct { value: K.Value, mode: Mode = K.default_mode };
}

/// Gives `key` in `scope` the edit, or takes it off for null. One that does nothing comes off too.
pub fn put(comptime K: type, s: *Scene, t: *Table(Edits(K)), e: Entity, scope: []const u8, key: []const u8, edit: ?Change(K)) void {
    const Put = struct {
        scope: []const u8,
        key: []const u8,
        edit: ?Change(K),
        fn f(p: @This(), a: std.mem.Allocator, list: *std.ArrayList(Edit(K))) error{OutOfMemory}!void {
            for (list.items, 0..) |ed, i| if (ed.is(p.scope, p.key)) {
                _ = list.orderedRemove(i);
                break;
            };
            const got = p.edit orelse return;
            try list.append(a, .{ .scope = p.scope, .key = p.key, .mode = got.mode, .value = got.value });
        }
    };
    update(K, s, t, e, Put{ .scope = scope, .key = key, .edit = edit }, Put.f);
}

/// Replaces all of `e`'s, or clears them for none. Strings can be any that last the call.
pub fn replace(comptime K: type, s: *Scene, t: *Table(Edits(K)), e: Entity, edits: []const Edit(K)) void {
    if (edits.len == 0) return s.clear(Edits(K), t, e);
    s.set(Edits(K), t, e, .{ .edits = edits }) catch {};
}

const testing = std.testing;

test "edits go on relative or absolute, and ones that do nothing come off" {
    var scene: Scene = undefined;
    try scene.init(testing.allocator);
    defer scene.deinit();
    const Bones = Edits(Transform);
    var table: Table(Bones) = .init(testing.allocator);
    defer table.deinit();
    table.undoable = true;
    try scene.addEdits(Transform, "bones", &table);
    defer scene.drop(&table);
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };

    put(Transform, &scene, &table, kai, "", "arm", .{ .value = .{ .position = .init(0, 1, 0) } });
    const got = get(Transform, &scene, &table, kai, "", "arm").?;
    try testing.expect(got.on(Mat4.translation(.init(2, 0, 0))).getTranslation().approxEql(.init(2, 1, 0), 1e-6));
    var pinned = got;
    pinned.mode = .absolute;
    try testing.expect(pinned.on(Mat4.translation(.init(2, 0, 0))).getTranslation().approxEql(.init(0, 1, 0), 1e-6));
    try testing.expect(scene.hasEdits(kai));

    // Saved by table name, and loaded back in place of what's there
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var saved: std.ArrayList(Saved) = .empty;
    try scene.saveEdits(kai, arena.allocator(), &saved);
    try testing.expectEqual(1, saved.items.len);
    try testing.expectEqualStrings("bones", saved.items[0].table);
    put(Transform, &scene, &table, kai, "", "arm", .{ .value = .{} });
    try testing.expect(!scene.hasEdits(kai));
    try scene.loadEdits(kai, saved.items);
    try testing.expect(get(Transform, &scene, &table, kai, "", "arm") != null);

    // An absolute one stays, even as no change, since it holds it in place
    put(Transform, &scene, &table, kai, "", "arm", .{ .value = .{}, .mode = .absolute });
    try testing.expect(scene.hasEdits(kai));
    scene.clearEdits(kai);
    try testing.expect(!scene.hasEdits(kai));
}

test "a weight adds or replaces" {
    try testing.expectEqual(0.75, Weight.combine(0.5, 0.25, .relative));
    try testing.expectEqual(0.25, Weight.combine(0.5, 0.25, .absolute));
    try testing.expect(Weight.isNothing(0, .relative) and !Weight.isNothing(0, .absolute));
}
