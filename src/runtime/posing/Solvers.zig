//! The IK solvers chains can pick: Wraith's own, then plugins', called under the lock. Any thread.

const Solvers = @This();

const std = @import("std");
const math = @import("tuft_math");
const sync = @import("tuft_sys").sync;
const ik = @import("ik.zig");
const W = @import("wraith_api").wraith;

const Mat4 = math.Mat4;

pub const Info = struct {
    ik: W.Ik.Info,
    /// How many a new chain has
    default_bones: u32 = 2,
    /// Its own settings drawn under Wraith's
    options: bool = false,
    /// Wraith's own
    builtin: bool = false,

    /// Whether a chain of `n` bones fits it.
    pub fn takes(i: Info, n: u32) bool {
        return n >= i.ik.min_bones and (i.ik.max_bones == 0 or n <= i.ik.max_bones);
    }
};

/// A plugin's solver, called through its host.
pub const Plugin = struct {
    ctx: *anyopaque,
    solve: *const fn (ctx: *anyopaque, req: *const ik.Request, chain: []Mat4) void,
    /// Its settings drawn, `options` in, as changed out, kept till the next call
    draw: ?*const fn (ctx: *anyopaque, options: []const u8) []const u8 = null,
    release: *const fn (ctx: *anyopaque) void,
};

const Entry = struct {
    owner: usize,
    arena: std.heap.ArenaAllocator,
    info: Info,
    plugin: Plugin,

    fn free(e: *Entry) void {
        e.plugin.release(e.plugin.ctx);
        e.arena.deinit();
    }
};

allocator: std.mem.Allocator,
lock: sync.Mutex = .{},
entries: std.ArrayList(Entry) = .empty,

pub fn init(allocator: std.mem.Allocator) Solvers {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Solvers) void {
    for (self.entries.items) |*e| e.free();
    self.entries.deinit(self.allocator);
}

fn builtinInfo(b: *const ik.Builtin) Info {
    return .{ .ik = b.info, .default_bones = b.default_bones, .options = std.mem.eql(u8, b.info.id, "wraith.look_at"), .builtin = true };
}

/// Letters, digits, `_`, `-` and `.`.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128) return false;
    for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    return true;
}

/// A plugin's, by its full id, replacing one by that id. `plugin` is released on error too.
pub fn add(self: *Solvers, owner: usize, given: Info, plugin: Plugin) error{OutOfMemory}!void {
    var e: Entry = .{ .owner = owner, .arena = .init(self.allocator), .info = undefined, .plugin = plugin };
    errdefer e.free();
    const a = e.arena.allocator();
    e.info = given;
    const g = given.ik;
    e.info.ik.id = try a.dupe(u8, g.id);
    e.info.ik.title = try a.dupe(u8, if (g.title.len > 0) g.title else g.id);
    e.info.ik.help = try a.dupe(u8, g.help);
    e.info.options = plugin.draw != null;
    e.info.builtin = false;
    if (e.info.default_bones < g.min_bones) e.info.default_bones = g.min_bones;
    if (g.max_bones != 0 and e.info.default_bones > g.max_bones) e.info.default_bones = g.max_bones;
    self.lock.lock();
    defer self.lock.unlock();
    if (self.find(g.id)) |old| {
        old.free();
        old.* = e;
        return;
    }
    try self.entries.append(self.allocator, e);
}

/// Under the lock.
fn find(self: *Solvers, id: []const u8) ?*Entry {
    for (self.entries.items) |*e| if (std.mem.eql(u8, e.info.ik.id, id)) return e;
    return null;
}

/// By full id, only if `owner`'s.
pub fn remove(self: *Solvers, owner: usize, id: []const u8) void {
    self.lock.lock();
    defer self.lock.unlock();
    for (self.entries.items, 0..) |*e, i| if (e.owner == owner and std.mem.eql(u8, e.info.ik.id, id)) {
        e.free();
        _ = self.entries.orderedRemove(i);
        return;
    };
}

/// Every one `owner` added, as it goes.
pub fn removeOwner(self: *Solvers, owner: usize) void {
    self.lock.lock();
    defer self.lock.unlock();
    var i: usize = 0;
    while (i < self.entries.items.len) {
        if (self.entries.items[i].owner != owner) {
            i += 1;
            continue;
        }
        self.entries.items[i].free();
        _ = self.entries.orderedRemove(i);
    }
}

/// Solves `chain` in place. False when there's no solver by that id.
pub fn solve(self: *Solvers, id: []const u8, req: *const ik.Request, chain: []Mat4) bool {
    if (ik.builtin(id)) |b| {
        b.solve(req, chain);
        return true;
    }
    self.lock.lock();
    defer self.lock.unlock();
    const e = self.find(id) orelse return false;
    e.plugin.solve(e.plugin.ctx, req, chain);
    return true;
}

/// Every solver, Wraith's first, with what they point at in `a`.
pub fn list(self: *Solvers, a: std.mem.Allocator) error{OutOfMemory}![]Info {
    var out: std.ArrayList(Info) = .empty;
    for (&ik.builtins) |*b| try out.append(a, builtinInfo(b));
    self.lock.lock();
    defer self.lock.unlock();
    for (self.entries.items) |*e| try out.append(a, try copyInfo(a, e.info));
    return out.items;
}

/// The one by `id`, in `a`, if it's there.
pub fn info(self: *Solvers, id: []const u8, a: std.mem.Allocator) error{OutOfMemory}!?Info {
    if (ik.builtin(id)) |b| return builtinInfo(b);
    self.lock.lock();
    defer self.lock.unlock();
    const e = self.find(id) orelse return null;
    return try copyInfo(a, e.info);
}

fn copyInfo(a: std.mem.Allocator, i: Info) error{OutOfMemory}!Info {
    var out = i;
    out.ik.id = try a.dupe(u8, i.ik.id);
    out.ik.title = try a.dupe(u8, i.ik.title);
    out.ik.help = try a.dupe(u8, i.ik.help);
    return out;
}

/// A plugin solver's own settings drawn, and what they are after, in `a`. Null when it has none.
pub fn drawOptions(self: *Solvers, id: []const u8, options: []const u8, a: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    self.lock.lock();
    defer self.lock.unlock();
    const e = self.find(id) orelse return null;
    const draw = e.plugin.draw orelse return null;
    return try a.dupe(u8, draw(e.plugin.ctx, options));
}

const testing = std.testing;

const Fake = struct {
    released: bool = false,
    calls: u32 = 0,

    fn solveFn(ctx: *anyopaque, req: *const ik.Request, chain: []Mat4) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.calls += 1;
        chain[chain.len - 1] = .translation(req.target);
    }

    fn releaseFn(ctx: *anyopaque) void {
        const f: *Fake = @ptrCast(@alignCast(ctx));
        f.released = true;
    }

    fn plugin(f: *Fake) Plugin {
        return .{ .ctx = f, .solve = solveFn, .release = releaseFn };
    }
};

test "a plugin's solver is used by id, replaced by the same id, and goes with its owner" {
    var s: Solvers = .init(testing.allocator);
    defer s.deinit();
    var first: Fake = .{};
    var second: Fake = .{};
    try s.add(1, .{ .ik = .{ .id = "game.foot", .title = "Foot", .min_bones = 2, .max_bones = 2 } }, first.plugin());
    var chain = [_]Mat4{ .identity, .identity };
    const req: ik.Request = .{ .target = .init(0, 2, 0) };
    try testing.expect(s.solve("game.foot", &req, &chain));
    try testing.expectEqual(1, first.calls);
    try testing.expect(chain[1].getTranslation().approxEql(.init(0, 2, 0), 1e-6));
    try testing.expect(!s.solve("game.hand", &req, &chain));

    try s.add(1, .{ .ik = .{ .id = "game.foot" } }, second.plugin());
    try testing.expect(first.released);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const all = try s.list(arena.allocator());
    try testing.expectEqual(ik.builtins.len + 1, all.len);
    try testing.expectEqualStrings("game.foot", all[all.len - 1].ik.title);
    try testing.expect((try s.info("wraith.two_bone", arena.allocator())).?.takes(3));
    try testing.expect(!(try s.info("wraith.two_bone", arena.allocator())).?.takes(4));

    // Only its owner removes it
    s.remove(2, "game.foot");
    try testing.expect(!second.released);
    s.removeOwner(1);
    try testing.expect(second.released);
    try testing.expect(!s.solve("game.foot", &req, &chain));
    // Wraith's own are always there
    try testing.expect(s.solve("wraith.ccd", &req, &chain));
}

test "solver ids are letters, digits, underscores, dashes and dots" {
    try testing.expect(validId("game.foot_ik-2"));
    try testing.expect(!validId(""));
    try testing.expect(!validId("foot ik"));
}
