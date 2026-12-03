//! The `World` area: engine plugins' views of the game's objects for the Workbench's World. A plugin
//! publishes its tree and the picked one's details from its game thread; the panel copies the newest,
//! and its actions go back through the plugin's `Act`. The gizmo's moved here too. Any thread.

const std = @import("std");
const core = @import("wraith_core");
const Atomic = @import("tuft_arch").atomic.Value;
const sync = @import("tuft_sys").sync;

const api = @import("wraith_api");

const host = @import("root.zig");
const wraith = @import("wraith.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;
const Gizmos = @import("../ui/Gizmos.zig");

const sal = api.salamander;
const W = api.wraith;
pub const Area = W.World;
pub const ViewHandle = W.World.View;

pub const Node = W.World.Node;
pub const Details = W.World.Details;
pub const Action = W.World.Action;
pub const Value = W.World.Value;
pub const Field = W.World.Field;
pub const Section = W.World.Section;
pub const Part = W.World.Part;
pub const Vec3 = W.Vec3;

const allocator = core.heap.main;

/// The panel's drawn it this recently, so it's watched.
const watched_ns = 500 * std.time.ns_per_ms;

/// A plugin's world. Kept till its owner's released.
pub const Source = struct {
    loaded: *Loaded,
    id: u64,
    act: W.World.Act,
    title: []u8,
    noun: []u8,
    hide_help: []u8,
    removed: Atomic(bool) = .init(false),
    /// One call into the plugin at a time, and none once it's stopped
    calling: sync.Mutex = .{},
    picked: Atomic(u64) = .init(0),
    /// When the panel last drew it
    watched_at: Atomic(u64) = .init(0),
    /// Which tool the gizmo's on, or null for none, and along the world's axes
    gizmo_tool: Atomic(u8) = .init(0),
    gizmo_world: Atomic(bool) = .init(false),

    // Under `lock`
    lock: sync.Mutex = .{},
    tree_arena: std.heap.ArenaAllocator = .init(allocator),
    tree: []const Node = &.{},
    cut: bool = false,
    tree_gen: u32 = 0,
    details_arena: std.heap.ArenaAllocator = .init(allocator),
    details: ?Details = null,
    details_gen: u32 = 0,
    copied_arena: std.heap.ArenaAllocator = .init(allocator),
    copied: []const []const u8 = &.{},
    copied_gen: u32 = 0,
    gizmo: ?*Gizmos.Gizmo = null,
    /// What the gizmo's been shown on, so a newly picked one comes in front
    gizmo_on: u64 = 0,

    pub fn going(self: *Source) bool {
        return !self.removed.load(.acquire);
    }

    /// Waits for a call under way.
    pub fn stop(self: *Source) void {
        if (self.removed.swap(true, .acq_rel)) return;
        {
            self.calling.lock();
            defer self.calling.unlock();
            self.act.release();
        }
        self.lock.lock();
        defer self.lock.unlock();
        if (self.gizmo) |g| Gizmos.destroy(g);
        self.gizmo = null;
    }

    pub fn free(self: *Source) void {
        self.stop();
        self.tree_arena.deinit();
        self.details_arena.deinit();
        self.copied_arena.deinit();
        allocator.free(self.title);
        allocator.free(self.noun);
        allocator.free(self.hide_help);
        allocator.destroy(self);
    }

    fn hasId(self: *Source, id: u64) bool {
        return self.id == id;
    }

    fn isWatched(self: *const Source) bool {
        const at = self.watched_at.load(.acquire);
        return at != 0 and core.timing.now() -| at < watched_ns;
    }

    /// Hands `action` to the plugin, unless it's going.
    fn send(self: *Source, action: Action) void {
        self.calling.lock();
        defer self.calling.unlock();
        if (!self.going()) return;
        // Nothing in it needs more than its strings' slices
        var buf: [64]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buf);
        self.act.invoke(.{sal.toWire(W.World.Action.salamander_raw, fixed.allocator(), action) catch return});
    }

    /// Under `lock`.
    fn hideGizmo(self: *Source) void {
        const g = self.gizmo orelse return;
        if (self.gizmo_on != 0) g.hide();
        self.gizmo_on = 0;
    }
};

var sources: host.Owned(Source) = .{};
var next_source: Atomic(u64) = .init(1);

// Copying what plugins hand over

/// `v` with every string and slice in it copied into `a`.
fn deepCopy(comptime T: type, a: std.mem.Allocator, v: T) error{OutOfMemory}!T {
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (p.size != .slice) return v;
            const out = try a.alloc(p.child, v.len);
            for (v, out) |x, *o| o.* = try deepCopy(p.child, a, x);
            return out;
        },
        .@"struct" => |s| {
            var out: T = v;
            inline for (s.field_names) |name| @field(out, name) = try deepCopy(@FieldType(T, name), a, @field(v, name));
            return out;
        },
        else => return v,
    }
}

// For the panel

/// A world as the panel sees it.
pub const Shelf = struct {
    id: u64,
    title: []const u8,
    noun: []const u8,
    hide_help: []const u8,
    plugin: []const u8,
};

/// A plugin's added a world, so the panel's worth showing.
pub fn any() bool {
    var found = false;
    sources.visitAll(&found, struct {
        fn f(got: *bool, s: *Source) void {
            if (s.going()) got.* = true;
        }
    }.f);
    return found;
}

/// Every world going now, copied into `a`.
pub fn shelves(a: std.mem.Allocator) ![]Shelf {
    var out: std.ArrayList(Shelf) = .empty;
    const Ctx = struct { a: std.mem.Allocator, out: *std.ArrayList(Shelf), failed: bool = false };
    var ctx: Ctx = .{ .a = a, .out = &out };
    sources.visitAll(&ctx, struct {
        fn f(c: *Ctx, s: *Source) void {
            if (!s.going()) return;
            const shelf: Shelf = .{
                .id = s.id,
                .title = c.a.dupe(u8, s.title) catch return fail(c),
                .noun = c.a.dupe(u8, s.noun) catch return fail(c),
                .hide_help = c.a.dupe(u8, s.hide_help) catch return fail(c),
                .plugin = c.a.dupe(u8, s.loaded.name) catch return fail(c),
            };
            c.out.append(c.a, shelf) catch fail(c);
        }

        fn fail(c: *Ctx) void {
            c.failed = true;
        }
    }.f);
    if (ctx.failed) return error.OutOfMemory;
    return out.toOwnedSlice(a);
}

/// Runs `f(s, args)` on world `id` while it's held, or gives null if it's gone.
fn with(id: u64, comptime f: anytype, args: anytype) ?@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const s, const held = sources.leaseWhere(id, Source.hasId) orelse return null;
    defer held.end();
    if (!s.going()) return null;
    return @call(.auto, f, .{s} ++ args);
}

/// The panel's showing it now. Each frame it's drawn.
pub fn watch(id: u64) void {
    _ = with(id, struct {
        fn f(s: *Source) void {
            s.watched_at.store(core.timing.now(), .release);
        }
    }.f, .{});
}

pub fn pick(id: u64, object: u64) void {
    _ = with(id, struct {
        fn f(s: *Source, o: u64) void {
            s.picked.store(o, .release);
        }
    }.f, .{object});
}

pub fn picked(id: u64) u64 {
    return with(id, struct {
        fn f(s: *Source) u64 {
            return s.picked.load(.acquire);
        }
    }.f, .{}) orelse 0;
}

pub const Tree = struct { nodes: []const Node, cut: bool };

/// The tree copied into `a`, if it's newer than `gen`, which it updates.
pub fn newerTree(a: std.mem.Allocator, id: u64, gen: *u32) ?Tree {
    return (with(id, struct {
        fn f(s: *Source, al: std.mem.Allocator, g: *u32) ?Tree {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.tree_gen == g.*) return null;
            const nodes = deepCopy([]const Node, al, s.tree) catch return null;
            g.* = s.tree_gen;
            return .{ .nodes = nodes, .cut = s.cut };
        }
    }.f, .{ a, gen }) orelse return null);
}

/// The picked one's details copied into `a`, if they're newer than `gen`, which it updates.
pub fn newerDetails(a: std.mem.Allocator, id: u64, gen: *u32) ?Details {
    return (with(id, struct {
        fn f(s: *Source, al: std.mem.Allocator, g: *u32) ?Details {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.details_gen == g.*) return null;
            const d = s.details orelse return null;
            const out = deepCopy(Details, al, d) catch return null;
            g.* = s.details_gen;
            return out;
        }
    }.f, .{ a, gen }) orelse return null);
}

/// The lines a copy asked for, into `a`, if they're newer than `gen`, which it updates.
pub fn newerCopy(a: std.mem.Allocator, id: u64, gen: *u32) ?[]const []const u8 {
    return (with(id, struct {
        fn f(s: *Source, al: std.mem.Allocator, g: *u32) ?[]const []const u8 {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.copied_gen == g.*) return null;
            const lines = deepCopy([]const []const u8, al, s.copied) catch return null;
            g.* = s.copied_gen;
            return lines;
        }
    }.f, .{ a, gen }) orelse return null);
}

/// Hands what the player did to the plugin.
pub fn act(id: u64, action: Action) void {
    _ = with(id, Source.send, .{action});
}

/// 0 for no gizmo, else 1 + the tool. Shown on the picked one while the panel's watching.
pub fn setGizmo(id: u64, tool: u8, world_axes: bool) void {
    _ = with(id, struct {
        fn f(s: *Source, t: u8, w: bool) void {
            s.gizmo_tool.store(t, .release);
            s.gizmo_world.store(w, .release);
            s.lock.lock();
            defer s.lock.unlock();
            const g = s.gizmo orelse return;
            if (t == 0) return s.hideGizmo();
            g.setTool(toolOf(t));
            g.setWorldAxes(w);
            // In front again, even over posing's
            if (s.gizmo_on != 0) g.show();
        }
    }.f, .{ tool, world_axes });
}

fn toolOf(t: u8) Gizmos.Tool {
    return switch (t) {
        2 => .rotate,
        3 => .scale,
        else => .move,
    };
}

fn partOf(t: u8) Part {
    return switch (t) {
        2 => .rotation,
        3 => .scale,
        else => .position,
    };
}

// The area

pub const Impl = struct {
    pub fn add(loaded: *Loaded, info: W.World.Info, act_: W.World.Act) sal.Plain(Area, "add") {
        const t = wraith.tablesOf(loaded) orelse {
            act_.release();
            return error.Failed;
        };
        const s = allocator.create(Source) catch {
            act_.release();
            return error.Failed;
        };
        s.* = .{
            .loaded = loaded,
            .id = next_source.fetchAdd(1, .monotonic),
            .act = act_,
            .title = allocator.dupe(u8, if (info.title.len > 0) info.title else loaded.name) catch &.{},
            .noun = allocator.dupe(u8, if (info.noun.len > 0) info.noun else "objects") catch &.{},
            .hide_help = allocator.dupe(u8, info.hide_help) catch &.{},
            // No gizmo without the overlay, but the panel's still fine
            .gizmo = Gizmos.create() catch null,
        };
        sources.add(s) catch {
            s.free();
            return error.Failed;
        };
        return .init(s, t.world_view);
    }
};

pub const ViewImpl = struct {
    /// Hides the gizmo too, once nobody's watching.
    pub fn watched(s: *Source) bool {
        const on = s.isWatched();
        if (!on) {
            s.lock.lock();
            defer s.lock.unlock();
            s.hideGizmo();
        }
        return on;
    }

    pub fn picked(s: *Source) u64 {
        return s.picked.load(.acquire);
    }

    pub fn pick(s: *Source, id: u64) void {
        s.picked.store(id, .release);
    }

    pub fn tree(s: *Source, nodes: []const Node, cut: bool) void {
        s.lock.lock();
        defer s.lock.unlock();
        _ = s.tree_arena.reset(.retain_capacity);
        s.tree = deepCopy([]const Node, s.tree_arena.allocator(), nodes) catch &.{};
        s.cut = cut;
        s.tree_gen +%= 1;
    }

    pub fn details(s: *Source, d: Details) void {
        s.lock.lock();
        defer s.lock.unlock();
        _ = s.details_arena.reset(.retain_capacity);
        s.details = deepCopy(Details, s.details_arena.allocator(), d) catch null;
        s.details_gen +%= 1;
    }

    /// Shows the gizmo there while it's wanted, and hands back where it's dragged.
    pub fn placed(s: *Source, id: u64, world: W.Mat4) void {
        const tool = s.gizmo_tool.load(.acquire);
        const moved = blk: {
            s.lock.lock();
            defer s.lock.unlock();
            const g = s.gizmo orelse return;
            if (tool == 0 or id == 0 or id != s.picked.load(.acquire) or !s.isWatched()) {
                s.hideGizmo();
                return;
            }
            if (s.gizmo_on != id) {
                g.setTool(toolOf(tool));
                g.setWorldAxes(s.gizmo_world.load(.acquire));
                g.show();
                s.gizmo_on = id;
            }
            const m = g.takeMoved();
            g.place(world);
            break :blk m;
        };
        if (moved) |m| s.send(.{ .kind = .move, .id = id, .world = m, .part = partOf(tool) });
    }

    pub fn copied(s: *Source, lines: []const []const u8) void {
        s.lock.lock();
        defer s.lock.unlock();
        _ = s.copied_arena.reset(.retain_capacity);
        s.copied = deepCopy([]const []const u8, s.copied_arena.allocator(), lines) catch &.{};
        s.copied_gen +%= 1;
    }

    pub fn remove(s: *Source) void {
        s.stop();
    }
};

const testing = std.testing;

test "a plugin's world is published, picked and acted on, till it's removed" {
    var game: Loaded = undefined;
    game.initForTest(testing.allocator, "unity");
    defer {
        game.deinitForTest();
        wraith.forget(&game);
    }
    const Plugin = struct {
        acts: std.ArrayList(Action) = .empty,
        names: [4][32]u8 = undefined,

        fn act(self: *@This(), a: Action) void {
            self.acts.append(testing.allocator, a) catch {};
        }
    };
    var plugin: Plugin = .{};
    defer plugin.acts.deinit(testing.allocator);
    const sdk = @import("wraith_sdk");
    sdk.Owner.attach(game.root());
    const view = try sdk.wraith.root().?.world().add(.{ .title = "Unity", .noun = "objects" }, .init(&plugin, Plugin.act));
    sdk.Owner.detach();

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try shelves(a);
    try testing.expectEqual(1, all.len);
    try testing.expectEqualStrings("Unity", all[0].title);
    const id = all[0].id;

    // Not watched till the panel draws it
    try testing.expect(!view.watched());
    watch(id);
    try testing.expect(view.watched());

    // The tree's copied as it's handed over, so the plugin's own can go
    var name = "Player".*;
    const nodes = [_]Node{ .{ .id = 1, .name = "World", .group = true }, .{ .id = 2, .parent = 1, .name = &name, .friendly = "Hero" } };
    view.tree(&nodes, false);
    name[0] = 'x';
    var gen: u32 = 0;
    const got = newerTree(a, id, &gen).?;
    try testing.expectEqualStrings("Player", got.nodes[1].name);
    try testing.expectEqualStrings("Hero", got.nodes[1].friendly);
    try testing.expectEqual(null, newerTree(a, id, &gen));

    // Picked in the panel, the plugin sees it and hands its details over
    pick(id, 2);
    try testing.expectEqual(2, view.picked());
    const fields = [_]Field{
        .{ .name = "speed", .type = "System.Single", .value = .{ .kind = .number, .number = 2.5 }, .editable = true, .key = 0x40 },
        .{ .name = "title", .type = "System.String", .label = "a label", .value = .{ .kind = .text, .text = "Hello" }, .key = 0x48 },
    };
    const sections = [_]Section{.{ .title = "Mover", .first = 0, .count = 2, .key = 9 }};
    view.details(.{ .id = 2, .name = "Player", .sections = &sections, .fields = &fields });
    var dgen: u32 = 0;
    const d = newerDetails(a, id, &dgen).?;
    try testing.expectEqual(2.5, d.fields[0].value.number);
    try testing.expectEqualStrings("speed", d.fields[0].name);
    try testing.expectEqualStrings("System.Single", d.fields[0].type);
    try testing.expectEqualStrings("title", d.fields[1].name);
    try testing.expectEqualStrings("a label", d.fields[1].label);
    try testing.expectEqualStrings("Hello", d.fields[1].value.text);
    try testing.expectEqualStrings("Mover", d.sections[0].title);

    // What the player does goes to the plugin
    act(id, .{ .kind = .set_field, .id = 2, .section = 9, .field = 0x40, .value = .{ .kind = .number, .number = 3 } });
    try testing.expectEqual(1, plugin.acts.items.len);
    try testing.expectEqual(3, plugin.acts.items[0].value.number);

    // Removed, it's gone, and nothing more goes to it
    sdk.Owner.attach(game.root());
    view.remove();
    sdk.Owner.detach();
    try testing.expectEqual(0, (try shelves(a)).len);
    act(id, .{ .kind = .refresh });
    try testing.expectEqual(1, plugin.acts.items.len);
}
