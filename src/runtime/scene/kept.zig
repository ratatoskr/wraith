//! The player's components, of any type a schema describes: by entity, type and key, held as bytes
//! the schema walks. Each type's an undoable table, so adding, changing and removing one is an edit,
//! made a step by the scene's snapshots. Types are known by their full name's hash, so plugins can add
//! their own and the scene doesn't care what's in them. Any thread.

const std = @import("std");
const sync = @import("tuft_sys").sync;
const salamander_schema = @import("salamander_schema");
const values = @import("salamander_bind").values;
const api = @import("wraith_api");
const sal = @import("salamander_runtime");

const Table = @import("Table.zig").Table;
const Entity = @import("Table.zig").Entity;
const Scene = @import("Scene.zig");

const Schema = salamander_schema.Schema;
const Ref = Schema.Ref;

pub fn hashName(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, name);
}

/// A component type, from its schema.
pub const Type = struct {
    /// In full, like `Wraith.Posing.BoneEdit`
    name: []const u8,
    hash: u64,
    schema: *const Schema,
    size: usize,
    alignment: usize,
    owns: bool,
    /// Taken off by a reset, and kept in pose files.
    saved: bool = true,

    pub const Error = error{ UnknownType, NotInMemory };

    pub fn init(schema: *const Schema, name: []const u8) Error!Type {
        const t = schema.findType(name) orelse return error.UnknownType;
        const m = schema.memory(.{ .named = t.name }) orelse return error.NotInMemory;
        return .{ .name = t.name, .hash = hashName(t.name), .schema = schema, .size = m.size, .alignment = m.alignment, .owns = values.owns(schema.*, .{ .named = t.name }) };
    }

    pub fn ref(t: *const Type) Ref {
        return .{ .named = t.name };
    }

    /// After the last dot, like `BoneEdit`.
    pub fn shortName(t: *const Type) []const u8 {
        return t.name[if (std.mem.lastIndexOfScalar(u8, t.name, '.')) |i| i + 1 else 0..];
    }

    /// One as its schema's defaults have it, in `a`.
    pub fn make(t: *const Type, a: std.mem.Allocator) error{OutOfMemory}![*]u8 {
        const p = a.rawAlloc(@max(t.size, 1), .fromByteUnits(@max(t.alignment, 1)), @returnAddress()) orelse return error.OutOfMemory;
        values.init(t.schema.*, t.ref(), a, p) catch |err| {
            t.destroy(a, p);
            return err;
        };
        return p;
    }

    /// A copy of `v` in `a`, with its own of what it owns.
    pub fn dupe(t: *const Type, a: std.mem.Allocator, v: [*]const u8) error{OutOfMemory}![*]u8 {
        const p = a.rawAlloc(@max(t.size, 1), .fromByteUnits(@max(t.alignment, 1)), @returnAddress()) orelse return error.OutOfMemory;
        values.copy(t.schema.*, t.ref(), a, p, v) catch |err| {
            a.rawFree(p[0..@max(t.size, 1)], .fromByteUnits(@max(t.alignment, 1)), @returnAddress());
            return err;
        };
        return p;
    }

    /// One from `make` or `dupe`.
    pub fn destroy(t: *const Type, a: std.mem.Allocator, v: [*]u8) void {
        if (t.owns) values.free(t.schema.*, t.ref(), a, v);
        a.rawFree(v[0..@max(t.size, 1)], .fromByteUnits(@max(t.alignment, 1)), @returnAddress());
    }

    pub fn eql(t: *const Type, x: [*]const u8, y: [*]const u8) bool {
        return values.eql(t.schema.*, t.ref(), x, y);
    }
};

/// One of an entity's components of a type.
pub const Item = struct {
    /// What it's on, like a bone. Empty for one an entity only has one of
    key: []const u8,
    data: [*]const u8,

    pub fn as(i: Item, comptime T: type) *const T {
        return @ptrCast(@alignCast(i.data));
    }
};

/// An entity's components of one type, in the order they were added, which can count, like IK chains
/// solved in turn. What the type's table holds.
pub const Bag = struct {
    type: *const Type,
    items: []const Item,

    pub fn find(b: *const Bag, key: []const u8) ?Item {
        for (b.items) |i| if (std.mem.eql(u8, i.key, key)) return i;
        return null;
    }

    pub fn copy(b: Bag, a: std.mem.Allocator) error{OutOfMemory}!Bag {
        const out = try a.alloc(Item, b.items.len);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |i| freeItem(b.type, a, i);
            a.free(out);
        }
        for (b.items, out) |i, *o| {
            const key = try a.dupe(u8, i.key);
            errdefer a.free(key);
            o.* = .{ .key = key, .data = try b.type.dupe(a, i.data) };
            done += 1;
        }
        return .{ .type = b.type, .items = out };
    }

    pub fn free(b: Bag, a: std.mem.Allocator) void {
        for (b.items) |i| freeItem(b.type, a, i);
        a.free(b.items);
    }

    fn freeItem(t: *const Type, a: std.mem.Allocator, i: Item) void {
        a.free(i.key);
        t.destroy(a, @constCast(i.data));
    }

    pub fn eql(x: Bag, y: Bag) bool {
        if (x.type != y.type or x.items.len != y.items.len) return false;
        for (x.items, y.items) |a, b| {
            if (!std.mem.eql(u8, a.key, b.key) or !x.type.eql(a.data, b.data)) return false;
        }
        return true;
    }

    pub fn summary(b: *const Bag, buf: []u8) []const u8 {
        const name = b.type.shortName();
        if (b.items.len == 1 and b.items[0].key.len == 0) return std.fmt.bufPrint(buf, "{s}", .{name}) catch buf;
        return std.fmt.bufPrint(buf, "{d} {s}", .{ b.items.len, name }) catch buf;
    }
};

/// A type and its table. Stays put once the scene has it, since bags point at its type.
pub const Kept = struct {
    type: Type,
    table: Table(Bag),

    pub fn init(a: std.mem.Allocator, t: Type) Kept {
        var table: Table(Bag) = .init(a);
        table.undoable = true;
        return .{ .type = t, .table = table };
    }

    pub fn deinit(k: *Kept) void {
        k.table.deinit();
    }

    /// `e`'s, good till `v` ends.
    pub fn items(k: *Kept, v: Scene.View, e: Entity) []const Item {
        return (v.get(Bag, &k.table, e) orelse return &.{}).value.items;
    }

    pub fn get(k: *Kept, v: Scene.View, e: Entity, key: []const u8) ?Item {
        return (v.get(Bag, &k.table, e) orelse return null).value.find(key);
    }

    pub fn has(k: *Kept, s: *Scene, e: Entity) bool {
        const v = s.view();
        defer v.end();
        return v.get(Bag, &k.table, e) != null;
    }

    /// Gives `key` the value, in place of its old one, or takes it off for null.
    pub fn put(k: *Kept, s: *Scene, e: Entity, key: []const u8, value: ?[*]const u8) void {
        const Put = struct {
            key: []const u8,
            value: ?[*]const u8,
            fn f(p: @This(), a: std.mem.Allocator, list: *std.ArrayList(Item)) error{OutOfMemory}!void {
                const at = for (list.items, 0..) |i, n| {
                    if (std.mem.eql(u8, i.key, p.key)) break n;
                } else null;
                const got = p.value orelse {
                    if (at) |n| _ = list.orderedRemove(n);
                    return;
                };
                // Where it was, as order can count
                const item: Item = .{ .key = p.key, .data = got };
                if (at) |n| list.items[n] = item else try list.append(a, item);
            }
        };
        k.update(s, e, Put{ .key = key, .value = value }, Put.f);
    }

    /// Changes `e`'s list through `f`, which can leave what's in it pointing at anything that lasts the
    /// call, then keeps it. None left clears it.
    pub fn update(k: *Kept, s: *Scene, e: Entity, ctx: anytype, comptime f: fn (@TypeOf(ctx), std.mem.Allocator, *std.ArrayList(Item)) error{OutOfMemory}!void) void {
        var arena: std.heap.ArenaAllocator = .init(s.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // Open till it's set, since the list points into what's there now
        const v = s.view();
        defer v.end();
        var list: std.ArrayList(Item) = .empty;
        list.appendSlice(a, k.items(v, e)) catch return;
        f(ctx, a, &list) catch return;
        k.replace(s, e, list.items);
    }

    /// In place of all of `e`'s, or clears them for none.
    pub fn replace(k: *Kept, s: *Scene, e: Entity, list: []const Item) void {
        if (list.len == 0) return s.clear(Bag, &k.table, e);
        s.set(Bag, &k.table, e, .{ .type = &k.type, .items = list }) catch {};
    }

    /// Like `replace`, but not kept for undo, so a later change goes back to it.
    pub fn replaceQuiet(k: *Kept, s: *Scene, e: Entity, list: []const Item) void {
        if (list.len == 0) return s.clear(Bag, &k.table, e);
        s.setQuiet(Bag, &k.table, e, .{ .type = &k.type, .items = list }) catch {};
    }

    /// Goes up each time `e`'s change, or null for none.
    pub fn generation(k: *Kept, v: Scene.View, e: Entity) ?u64 {
        return (v.get(Bag, &k.table, e) orelse return null).generation;
    }

    pub fn clear(k: *Kept, s: *Scene, e: Entity) void {
        s.clear(Bag, &k.table, e);
    }

    /// `e`'s as a JSON object by key, or null for none.
    pub fn save(k: *Kept, s: *Scene, e: Entity, a: std.mem.Allocator) error{OutOfMemory}!?std.json.Value {
        const v = s.view();
        defer v.end();
        const list = k.items(v, e);
        if (list.len == 0) return null;
        var out: std.json.ObjectMap = .empty;
        for (list) |i| {
            const text = values.stringifyAlloc(k.type.schema.*, k.type.ref(), a, i.data, .{}) catch |err| switch (err) {
                // Something with no JSON in it, like a pointer, isn't saved
                error.Unsupported => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            const value = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .parse_numbers = false }) catch return error.OutOfMemory;
            try out.put(a, try a.dupe(u8, i.key), value);
        }
        return .{ .object = out };
    }

    /// `saved`, an object by key like `save`'s, in place of what `e` has. What doesn't fit is left out.
    pub fn load(k: *Kept, s: *Scene, e: Entity, saved: std.json.Value) error{OutOfMemory}!void {
        const object = switch (saved) {
            .object => |o| o,
            else => return k.clear(s, e),
        };
        var arena: std.heap.ArenaAllocator = .init(s.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var list: std.ArrayList(Item) = .empty;
        var it = object.iterator();
        while (it.next()) |kv| {
            const data = try k.type.make(a);
            values.read(k.type.schema.*, k.type.ref(), a, kv.value_ptr.*, data) catch |err| switch (err) {
                error.Mismatch => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            try list.append(a, .{ .key = kv.key_ptr.*, .data = data });
        }
        k.replace(s, e, list.items);
    }
};

/// A `Kept` for one of Wraith's own types, through its generated Zig: `T` is the plain one, and what's
/// kept is its `salamander_raw`, or `T` itself where they're the same.
pub fn Typed(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Raw = if (@hasDecl(T, "salamander_raw")) T.salamander_raw else T;

        kept: Kept,

        /// `name` is `T`'s in full, like `Wraith.Posing.BoneEdit`.
        pub fn init(a: std.mem.Allocator, name: []const u8) Self {
            const t = Type.init(wraithSchema(), name) catch |err| std.debug.panic("{s} isn't in Wraith's schema: {t}", .{ name, err });
            if (t.size != @sizeOf(Raw)) std.debug.panic("{s} isn't {s}", .{ name, @typeName(T) });
            return .{ .kept = .init(a, t) };
        }

        pub fn deinit(self: *Self) void {
            self.kept.deinit();
        }

        /// As kept, good till `v` ends.
        pub fn get(self: *Self, v: Scene.View, e: Entity, key: []const u8) ?*const Raw {
            return (self.kept.get(v, e, key) orelse return null).as(Raw);
        }

        /// `key`'s, with what it holds in `a`.
        pub fn copyOf(self: *Self, s: *Scene, e: Entity, key: []const u8, a: std.mem.Allocator) ?T {
            const v = s.view();
            defer v.end();
            const got = self.kept.get(v, e, key) orelse return null;
            return plainOf(&self.kept.type, a, got.data) catch null;
        }

        /// `key`'s, for a type that holds nothing, so needs no allocator.
        pub fn value(self: *Self, s: *Scene, e: Entity, key: []const u8) ?T {
            comptime std.debug.assert(Raw == T);
            const v = s.view();
            defer v.end();
            return (self.get(v, e, key) orelse return null).*;
        }

        pub fn items(self: *Self, v: Scene.View, e: Entity) []const Item {
            return self.kept.items(v, e);
        }

        /// One of `e`'s, by key.
        pub const Entry = struct { key: []const u8, value: T };

        /// `e`'s in order, with what they hold in `a`.
        pub fn list(self: *Self, s: *Scene, e: Entity, a: std.mem.Allocator) []const Entry {
            const v = s.view();
            defer v.end();
            const got = self.kept.items(v, e);
            const out = a.alloc(Entry, got.len) catch return &.{};
            for (got, out) |i, *o| o.* = .{
                .key = a.dupe(u8, i.key) catch return &.{},
                .value = plainOf(&self.kept.type, a, i.data) catch return &.{},
            };
            return out;
        }

        fn plainOf(t: *const Type, a: std.mem.Allocator, data: [*]const u8) error{OutOfMemory}!T {
            if (Raw == T) return @as(*const T, @ptrCast(@alignCast(data))).*;
            const owned = try t.dupe(a, data);
            return sal.fromWire(T, a, @as(*const Raw, @ptrCast(@alignCast(owned))).*);
        }

        /// Gives `key` the value, or takes it off for null. What it holds need only last the call.
        pub fn put(self: *Self, s: *Scene, e: Entity, key: []const u8, v: ?T) void {
            const x = v orelse return self.kept.put(s, e, key, null);
            var arena: std.heap.ArenaAllocator = .init(s.allocator);
            defer arena.deinit();
            const raw: Raw = if (Raw == T) x else sal.toWire(Raw, arena.allocator(), x) catch return;
            self.kept.put(s, e, key, @ptrCast(&raw));
        }

        /// An item of `v`, with what it holds, in `a`.
        pub fn itemOf(a: std.mem.Allocator, key: []const u8, v: T) error{OutOfMemory}!Item {
            const raw = try a.create(Raw);
            raw.* = if (Raw == T) v else try sal.toWire(Raw, a, v);
            return .{ .key = key, .data = @ptrCast(raw) };
        }

        /// In place of all of `e`'s, or clears them for none. What they hold need only last the call.
        pub fn replace(self: *Self, s: *Scene, e: Entity, entries: []const Entry) void {
            self.replaceWith(s, e, entries, false);
        }

        /// Like `replace`, but not kept for undo, so a later change goes back to it.
        pub fn replaceQuiet(self: *Self, s: *Scene, e: Entity, entries: []const Entry) void {
            self.replaceWith(s, e, entries, true);
        }

        fn replaceWith(self: *Self, s: *Scene, e: Entity, entries: []const Entry, quiet: bool) void {
            var arena: std.heap.ArenaAllocator = .init(s.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const out = a.alloc(Item, entries.len) catch return;
            for (entries, out) |x, *o| o.* = itemOf(a, x.key, x.value) catch return;
            if (quiet) self.kept.replaceQuiet(s, e, out) else self.kept.replace(s, e, out);
        }

        /// See `Kept.update`; `itemOf` makes new ones.
        pub fn update(self: *Self, s: *Scene, e: Entity, ctx: anytype, comptime f: fn (@TypeOf(ctx), std.mem.Allocator, *std.ArrayList(Item)) error{OutOfMemory}!void) void {
            self.kept.update(s, e, ctx, f);
        }

        pub fn has(self: *Self, s: *Scene, e: Entity) bool {
            return self.kept.has(s, e);
        }

        pub fn clear(self: *Self, s: *Scene, e: Entity) void {
            self.kept.clear(s, e);
        }

        /// Entities with any.
        pub fn count(self: *Self) usize {
            return self.kept.table.count();
        }
    };
}

var schema_lock: sync.Mutex = .{};
var schema_parsed: ?salamander_schema.Parsed = null;

/// Wraith's API schema, parsed the first time, for its own components' types. Kept for good.
pub fn wraithSchema() *const Schema {
    schema_lock.lock();
    defer schema_lock.unlock();
    if (schema_parsed == null) schema_parsed = salamander_schema.parse(std.heap.smp_allocator, api.wraith_sal, api.sal_options, null) catch |err|
        std.debug.panic("Wraith's schema doesn't parse: {t}", .{err});
    return &schema_parsed.?.schema;
}

const testing = std.testing;

test "kept components, by key, copy what they hold, save as JSON and load back" {
    var scene: Scene = undefined;
    try scene.init(testing.allocator);
    defer scene.deinit();
    var shapes: Typed(api.wraith.Posing.ShapeEdit) = .init(testing.allocator, "Wraith.Posing.ShapeEdit");
    defer shapes.deinit();
    try scene.keep(&shapes.kept);
    defer scene.drop(&shapes.kept.table);
    const kai: Entity = .{ .owner = 1, .kind = .character, .id = 7 };

    var name = "blink".*;
    shapes.put(&scene, kai, "Face/blink", .{ .mesh = "Face", .shape = &name, .weight = 0.5 });
    shapes.put(&scene, kai, "/brow", .{ .shape = "brow", .weight = 1 });
    name[0] = 'x';
    {
        const v = scene.view();
        defer v.end();
        try testing.expectEqualStrings("blink", shapes.get(v, kai, "Face/blink").?.shape.get());
        try testing.expectEqualStrings("Face/blink", shapes.items(v, kai)[0].key);
    }
    try testing.expect(scene.hasEdits(kai));

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = (try shapes.kept.save(&scene, kai, a)).?;
    shapes.clear(&scene, kai);
    try testing.expect(!scene.hasEdits(kai));
    try shapes.kept.load(&scene, kai, saved);
    try testing.expectEqual(0.5, shapes.copyOf(&scene, kai, "Face/blink", a).?.weight);
    try testing.expectEqualStrings("brow", shapes.list(&scene, kai, a)[1].value.shape);
}
