//! Loads plugins, one folder each, each run by a `PluginKind`. The parts live in `plugins/`.

const PluginLoader = @This();

const std = @import("std");

const core = @import("wraith_core");
const tuft_sys = @import("tuft_sys");
const Atomic = @import("tuft_arch").atomic.Value;
const Text = @import("tuft_text").Text;
const memory = @import("tuft_mem");

const Known = @import("plugins/Known.zig");
const LoadQueue = @import("plugins/LoadQueue.zig");
const discovery = @import("plugins/discovery.zig");
const lifecycle = @import("plugins/lifecycle.zig");
const Managed = @import("Managed.zig");

const log = core.log.scoped(.wraith_runtime);

pub const Loaded = @import("plugins/Loaded.zig");
pub const State = Known.State;
pub const Info = Known.Info;
pub const About = Known.About;
pub const Op = LoadQueue.Op;
const DevWatch = @import("plugins/DevWatch.zig");
pub const DevCopy = core.dev_plugins.Copy;
pub const Use = core.dev_plugins.Use;
pub const Job = LoadQueue.Job;

allocator: std.mem.Allocator,
io: std.Io,
plugins_dir: []const u8,
/// Read on each scan. Its plugins win over installed ones.
dev_file: []const u8,
dev: std.ArrayList(discovery.Dev) = .empty,
/// How many dev plugins the last scan found. Any thread.
dev_count: Atomic(u32) = .init(0),
/// Every dev build the last scan found and which copy each plugin uses, for picking another. Under `dev_lock`.
dev_found: ?std.heap.ArenaAllocator = null,
dev_copies: []const DevCopy = &.{},
dev_choices: []const core.dev_plugins.Choice = &.{},
/// A copy chosen, which the `switched` job keeps. Under `dev_lock`.
pending_use: ?struct { id: []u8, use: []u8 } = null,
/// Loaded here though they're for another game, by name. Under `dev_lock`.
forced: std.ArrayList([]u8) = .empty,
dev_lock: tuft_sys.sync.RwLock = .{},
/// Reloads dev plugins when they're rebuilt, from `start` on.
dev_watch: DevWatch = .{},
copies_dir: []const u8,
cache_dir: []const u8,
config_dir: []const u8,
game_config_dir: []const u8,
executable: Text(260) = .{},
game_id: Text(64) = .{},
/// The game's other ids, set before `start`.
game_also: ?std.heap.ArenaAllocator = null,
also_ids: []const []const u8 = &.{},
/// Like `unity`, and its variant like `IL2CPP`. Empty if it's not one Wraith knows.
game_engine: Text(32) = .{},
game_engine_variant: Text(32) = .{},
known: Known.List = .{},
op_lock: tuft_sys.sync.RwLock = .{},
load_queue: LoadQueue = .{},
/// Turned off by the user, while `start` runs. A plugin that needs one fails instead of loading it.
skipping: []const []const u8 = &.{},
/// While `start` runs, when plugins that'll load haven't yet, for `supersedes`.
starting: bool = false,

/// The game, for which plugins and projects are for it.
pub fn here(self: *const PluginLoader) core.manifest.Here {
    const nonEmpty = struct {
        fn of(text: []const u8) ?[]const u8 {
            return if (text.len > 0) text else null;
        }
    }.of;
    return .{
        .id = nonEmpty(self.game_id.get()),
        .also = self.also_ids,
        .exe = self.executable.get(),
        .game_engine = nonEmpty(self.game_engine.get()),
        .game_engine_variant = nonEmpty(self.game_engine_variant.get()),
    };
}

pub const Paths = struct {
    plugins: []const u8,
    dev_plugins: []const u8,
    copies: []const u8,
    cache: []const u8,
    config: []const u8,
    game_config: []const u8,
};

/// Takes ownership of the paths.
pub fn init(allocator: std.mem.Allocator, io: std.Io, paths: Paths) PluginLoader {
    var self: PluginLoader = .{
        .allocator = allocator,
        .io = io,
        .plugins_dir = paths.plugins,
        .dev_file = paths.dev_plugins,
        .copies_dir = paths.copies,
        .cache_dir = paths.cache,
        .config_dir = paths.config,
        .game_config_dir = paths.game_config,
    };
    var buf: [260]u8 = undefined;
    if (memory.Module.main().name(&buf)) |exe| self.executable.set(exe);
    // Wraith's kinds, found through the registry. Only these run plugins
    @import("plugins/native.zig").provide();
    @import("plugins/scripts.zig").provide();
    @import("plugins/dotnet.zig").provide();
    return self;
}

/// Queues loading the plugins waiting for .NET. On whatever thread found it, so it only queues.
fn coreClrReady(ctx: *anyopaque) void {
    const self: *PluginLoader = @ptrCast(@alignCast(ctx));
    _ = self.job(.wake, "") catch {};
}

/// The game's other ids from the cached index. Before `start`.
pub fn learnAlso(self: *PluginLoader) void {
    var arena: std.heap.ArenaAllocator = .init(self.allocator);
    const id = self.game_id.get();
    self.also_ids = if (id.len > 0) discovery.cachedAlso(arena.allocator(), self.io, self.cache_dir, id) else &.{};
    if (self.game_also) |*old| old.deinit();
    self.game_also = arena;
}

pub fn deinit(self: *PluginLoader) void {
    if (self.game_also) |*a| a.deinit();
    self.game_also = null;
    self.dev_watch.stop();
    Managed.global.listen(self, null);
    self.load_queue.stop();
    self.op_lock.lock();
    defer self.op_lock.unlock();
    var i = self.known.items.items.len;
    while (i > 0) {
        i -= 1;
        if (self.known.items.items[i].loaded != null) lifecycle.unloadKnown(self, self.known.items.items[i]);
    }
    for (self.known.items.items) |k| k.destroy(self.allocator);
    self.known.items.deinit(self.allocator);
    discovery.clearDev(self);
    self.dev.deinit(self.allocator);
    if (self.dev_found) |*a| a.deinit();
    if (self.pending_use) |p| {
        self.allocator.free(p.id);
        self.allocator.free(p.use);
    }
    for (self.forced.items) |f| self.allocator.free(f);
    self.forced.deinit(self.allocator);
    self.allocator.free(self.dev_file);
    self.allocator.free(self.plugins_dir);
    self.allocator.free(self.copies_dir);
    self.allocator.free(self.cache_dir);
    self.allocator.free(self.config_dir);
    self.allocator.free(self.game_config_dir);
}

/// Reloads dev plugins when they're rebuilt, and rescans when the dev folders or copy choices change
/// outside the game. After `start`.
pub fn watchDev(self: *PluginLoader) void {
    self.dev_watch.start(self);
}

/// Finds and loads plugins, before anything else uses the loader.
pub fn start(self: *PluginLoader, skip: []const []const u8) !void {
    Managed.global.listen(self, coreClrReady);
    self.op_lock.lock();
    defer self.op_lock.unlock();
    self.skipping = skip;
    defer self.skipping = &.{};
    self.starting = true;
    defer self.starting = false;
    try discovery.scan(self);

    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(self.allocator);
    {
        self.known.lock.lockShared();
        defer self.known.lock.unlockShared();
        for (self.known.items.items) |k| {
            if (k.state != .unloaded) continue;
            if (!k.auto_load) {
                log.info("Not loading plugin {s}: its wraith.json turns off autoLoad", .{k.name});
                continue;
            }
            try names.append(self.allocator, k.name);
        }
    }
    for (names.items) |name| {
        if (discovery.isListed(skip, name)) {
            log.info("Skipping disabled plugin {s}", .{name});
            continue;
        }
        _ = lifecycle.loadNow(self, name) catch |err| switch (err) {
            // Something that needed it loaded it already
            error.AlreadyLoaded => {},
            // Already logged by `loadNow`
            error.UnsupportedGame, error.UnsupportedArch, error.NeedsNewerWraith, error.Revoked, error.OutdatedApi, error.Superseded, error.KindNotFound, error.WaitingForDotnet => {},
            error.MissingDependency, error.DependencyOff, error.DependencyFailed, error.DependencyTooOld, error.DependencyCycle, error.DependencySuperseded => {},
            else => log.err("Couldn't load plugin {s}: {t}", .{ name, err }),
        };
    }
}

pub fn load(self: *PluginLoader, name: []const u8) !Job {
    return self.job(.load, name);
}

pub fn unload(self: *PluginLoader, name: []const u8) !Job {
    return self.job(.unload, name);
}

pub fn reload(self: *PluginLoader, name: []const u8) !Job {
    return self.job(.reload, name);
}

pub fn devCount(self: *const PluginLoader) u32 {
    return self.dev_count.load(.acquire);
}

/// Each dev build of `id` the last scan found, or every one for an empty id, under the lock.
pub fn visitDevCopies(self: *PluginLoader, id: []const u8, context: anytype, comptime f: fn (@TypeOf(context), *const DevCopy) void) void {
    self.dev_lock.lockShared();
    defer self.dev_lock.unlockShared();
    for (self.dev_copies) |*c| if (id.len == 0 or std.mem.eql(u8, c.id, id)) f(context, c);
}

/// Which copy `id` uses, with a chosen folder copied into `buf`.
pub fn devUse(self: *PluginLoader, id: []const u8, buf: []u8) Use {
    self.dev_lock.lockShared();
    defer self.dev_lock.unlockShared();
    return switch (core.dev_plugins.useOf(self.dev_choices, id)) {
        .folder => |f| blk: {
            const n = @min(f.len, buf.len);
            @memcpy(buf[0..n], f[0..n]);
            break :blk .{ .folder = buf[0..n] };
        },
        else => |u| u,
    };
}

/// Has `id` use another copy, saved, then reloaded from it if it's on.
pub fn useCopy(self: *PluginLoader, id: []const u8, use: Use) !Job {
    const owned_id = try self.allocator.dupe(u8, id);
    errdefer self.allocator.free(owned_id);
    const owned_use = try self.allocator.dupe(u8, use.text());
    {
        self.dev_lock.lock();
        defer self.dev_lock.unlock();
        if (self.pending_use) |p| {
            self.allocator.free(p.id);
            self.allocator.free(p.use);
        }
        self.pending_use = .{ .id = owned_id, .use = owned_use };
    }
    return self.job(.switched, id);
}

/// The copy chosen for `id`, taken. Null if there's none for it.
pub fn takePendingUse(self: *PluginLoader, id: []const u8) ?struct { id: []u8, use: []u8 } {
    self.dev_lock.lock();
    defer self.dev_lock.unlock();
    const p = self.pending_use orelse return null;
    if (!std.mem.eql(u8, p.id, id)) return null;
    self.pending_use = null;
    return .{ .id = p.id, .use = p.use };
}

/// Loads `name` in this game anyway, though it's for another, or stops doing so. Then rescans and loads or unloads it.
pub fn setForced(self: *PluginLoader, name: []const u8, on: bool) !Job {
    {
        self.dev_lock.lock();
        defer self.dev_lock.unlock();
        const at = for (self.forced.items, 0..) |f, i| {
            if (std.mem.eql(u8, f, name)) break i;
        } else null;
        if (on and at == null) {
            const copy = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(copy);
            try self.forced.append(self.allocator, copy);
        } else if (!on) if (at) |i| self.allocator.free(self.forced.orderedRemove(i));
    }
    if (!on) _ = try self.job(.unload, name);
    const rescanned = try self.job(.rescan, "");
    return if (on) self.job(.load, name) else rescanned;
}

/// What a game's settings say loads there anyway, before `start`.
pub fn forceAtStart(self: *PluginLoader, names: []const []const u8) !void {
    self.dev_lock.lock();
    defer self.dev_lock.unlock();
    for (names) |n| {
        const copy = try self.allocator.dupe(u8, n);
        errdefer self.allocator.free(copy);
        try self.forced.append(self.allocator, copy);
    }
}

pub fn isForced(self: *PluginLoader, name: []const u8) bool {
    self.dev_lock.lockShared();
    defer self.dev_lock.unlockShared();
    for (self.forced.items) |f| if (std.mem.eql(u8, f, name)) return true;
    return false;
}

pub fn rescan(self: *PluginLoader) !Job {
    return self.job(.rescan, "");
}

/// Reloading a plugin reloads what depends on it, too.
pub fn job(self: *PluginLoader, op: Op, name: []const u8) !Job {
    return self.load_queue.add(op, name);
}

/// Returns how many were copied.
pub fn list(self: *PluginLoader, out: []Info) usize {
    return @min(self.known.snapshotAs(Info, out, Known.infoOf), out.len);
}

/// Every plugin it knows into `out`, grown to fit. Out of memory keeps what fit.
pub fn listInto(self: *PluginLoader, gpa: std.mem.Allocator, out: *std.ArrayList(Info)) void {
    while (true) {
        const total = self.known.snapshotAs(Info, out.allocatedSlice(), Known.infoOf);
        if (total <= out.capacity) {
            out.items.len = total;
            return;
        }
        out.ensureTotalCapacity(gpa, total) catch {
            out.items.len = out.capacity;
            return;
        };
    }
}

pub fn count(self: *PluginLoader) usize {
    self.known.lock.lockShared();
    defer self.known.lock.unlockShared();
    var n: usize = 0;
    for (self.known.items.items) |k| {
        if (k.loaded != null) n += 1;
    }
    return n;
}

pub fn busy(self: *PluginLoader) bool {
    return self.load_queue.busy();
}

/// Tests and startup only, a job could unload it right after.
pub fn find(self: *PluginLoader, name: []const u8) ?*Loaded {
    self.known.lock.lockShared();
    defer self.known.lock.unlockShared();
    const k = Known.find(&self.known, name) orelse return null;
    return k.loaded;
}

pub fn stateOf(self: *PluginLoader, name: []const u8) ?struct { state: State, last_error: ?anyerror } {
    self.known.lock.lockShared();
    defer self.known.lock.unlockShared();
    const k = Known.find(&self.known, name) orelse return null;
    return .{ .state = k.state, .last_error = k.last_error };
}

const tests = struct {
    const testing = std.testing;

    const Install = @import("testing/Install.zig");

    /// What each language's fixture's Notes tab gives, called the way the Workbench calls it.
    const Notes = struct {
        made: [2][4]u8 = undefined,
        made_len: [2]usize = .{ 0, 0 },
        title: [32]u8 = undefined,
        title_len: usize = 0,
        unsaved: bool = false,
        keeps_first: bool = false,
        keeps_second: bool = true,

        fn run(self: *Notes, tab: @import("wraith_api").wraith.WorkbenchTab) void {
            for (&self.made, &self.made_len) |*buf, *len| {
                const id = tab.create();
                len.* = @min(id.len, buf.len);
                @memcpy(buf[0..len.*], id[0..len.*]);
            }
            tab.draw("2");
            const state = tab.status("2");
            self.title_len = @min(state.title.len, self.title.len);
            @memcpy(self.title[0..self.title_len], state.title[0..self.title_len]);
            self.unsaved = state.unsaved;
            self.keeps_first = tab.keepOpen("1");
            self.keeps_second = tab.keepOpen("2");
        }
    };

    /// `plugin`'s Plain tab, which only has `describe` and `draw`, so the rest give what a missing one does.
    fn expectPlainTab(plugin: []const u8) !void {
        const slots = @import("host/slots.zig");
        var held = slots.take(.workbench);
        defer held.end();
        const e = for (held.items()) |x| {
            if (!x.own and std.mem.eql(u8, x.loaded.name, plugin) and std.mem.eql(u8, x.title, "Plain")) break x;
        } else return error.NoPlainTab;
        try testing.expect(!e.multi);
        const Asked = struct {
            title_len: usize = 99,
            unsaved: bool = true,
            made_len: usize = 99,
            keeps: bool = true,

            fn run(self: *@This(), tab: @import("wraith_api").wraith.WorkbenchTab) void {
                tab.draw("");
                const state = tab.status("");
                self.title_len = state.title.len;
                self.unsaved = state.unsaved;
                self.made_len = tab.create().len;
                self.keeps = tab.keepOpen("");
            }
        };
        var asked: Asked = .{};
        slots.callTab(e, &asked, Asked.run);
        try testing.expectEqual(0, asked.title_len);
        try testing.expect(!asked.unsaved);
        try testing.expectEqual(0, asked.made_len);
        try testing.expect(!asked.keeps);
    }

    /// `plugin`'s Notes tab: many, at the bottom, each made by New, drawn, labelled, and the first kept open.
    fn expectNotesTab(plugin: []const u8) !void {
        const slots = @import("host/slots.zig");
        var held = slots.take(.workbench);
        defer held.end();
        const e = for (held.items()) |x| {
            if (!x.own and std.mem.eql(u8, x.loaded.name, plugin)) break x;
        } else return error.NoNotesTab;
        try testing.expect(e.multi);
        try testing.expectEqualStrings("Notes", e.title);
        try testing.expectEqual(.bottom, e.place);
        var notes: Notes = .{};
        slots.callTab(e, &notes, Notes.run);
        try testing.expectEqualStrings("1", notes.made[0][0..notes.made_len[0]]);
        try testing.expectEqualStrings("2", notes.made[1][0..notes.made_len[1]]);
        try testing.expectEqualStrings("Note 2 drawn 1", notes.title[0..notes.title_len]);
        try testing.expect(notes.unsaved);
        try testing.expect(notes.keeps_first);
        try testing.expect(!notes.keeps_second);
    }

    test "list shows every plugin" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try loader.start(&.{});

        const loaded = install.info("fixture").?;
        try testing.expectEqual(.loaded, loaded.state);
        try testing.expectEqualStrings(loader.find("fixture").?.copy_dir, loaded.copy_dir.get());
        try testing.expect(std.mem.endsWith(u8, loaded.source_dir.get(), "fixture"));
        try testing.expect(loaded.library != 0);
        try expectNotesTab("fixture");

        // Jobs run in order, so waiting on the last waits for all
        _ = try loader.unload("fixture");
        const load_job = try loader.load("fixture");
        const unload_job = try loader.unload("fixture");
        try unload_job.wait();
        try load_job.wait();
        try testing.expect(!loader.busy());

        const unloaded = install.info("fixture").?;
        try testing.expectEqual(.unloaded, unloaded.state);
        try testing.expectEqual(0, unloaded.library);
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
    }

    test "a C plugin starts, its tweak runs and fails like any, and goes when it unloads" {
        const options = @import("test_options");
        const api = @import("wraith_api");
        const tweaks = @import("host/root.zig").tweaks;
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "c_fixture", options.c_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try (try loader.load("c_fixture")).wait();
        try testing.expectEqual(.loaded, install.info("c_fixture").?.state);
        const loaded = loader.find("c_fixture").?;
        const count_at = tuft_sys.module.findExport(loaded.library(), "wraith_c_count") orelse return error.ExportNotFound;
        const countNow: *const fn () callconv(.c) u32 = @ptrFromInt(count_at);

        var problem: api.TweakProblem = .{};
        try testing.expectEqual(.ok, tweaks.call("c_fixture:count", .{ .kind = .changed, .field = "step", .value = 3 }, &problem));
        try testing.expectEqual(.ok, tweaks.call("c_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
        try testing.expectEqual(3, countNow());
        // Its error code comes back as the error, which says why
        _ = tweaks.call("c_fixture:count", .{ .kind = .changed, .field = "step", .value = 0 }, &problem);
        try testing.expectEqual(.failed, tweaks.call("c_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
        try testing.expect(problem.message().len > 0);
        try testing.expectEqual(3, countNow());

        try expectNotesTab("c_fixture");

        try (try loader.unload("c_fixture")).wait();
        try testing.expectEqual(.gone, tweaks.call("c_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
    }

    test "a C plugin uses what a plugin it depends on offers, and offers its own" {
        const options = @import("test_options");
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        const Out = extern struct { n: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{ .plugins = &.{ .{ "fixture", options.fixture_plugin }, .{ "c_fixture", options.c_plugin } } });
        defer install.deinit();
        const io = testing.io;
        // The schemas they were built with, which Wraith reads as they load
        try install.tmp.dir.createDirPath(io, "plugins/fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fixture/schemas/fixture.sal", .data = @embedFile("testing/schemas/fixture.sal") });
        try install.tmp.dir.createDirPath(io, "plugins/c_fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/c_fixture/schemas/c.sal", .data = @embedFile("testing/c_schemas/c.sal") });
        try install.pluginManifest("c_fixture", "\"depends\": [\"fixture\"]");
        // And a Lua one using the C one's
        try install.tmp.dir.createDirPath(io, "plugins/user");
        try install.pluginManifest("user", "\"provider\": \"lua\", \"depends\": [\"c_fixture\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local C = require("wraith").CFixture
            \\C.Out.at({d}).n = C.cService():total()
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/user/main.lua", .data = lua });

        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("c_fixture").?.state);
        try testing.expectEqual(.loaded, install.info("user").?.state);
        // The fixture's second `next`, through C to Lua
        try testing.expectEqual(2, out.n);
        try testing.expectEqual(1, loader.find("c_fixture").?.services.items.len);
        // The C one's counter, in the fixture's slot, as the fixture sees it
        const counters = host.plugin_slots.byId("fixture.counters") orelse return error.NoSlot;
        const held = host.plugin_slots.contributions(counters);
        try testing.expectEqual(1, held.len);
        const Counter = @import("wraith_test_fixture").FixtureCounter;
        try testing.expectEqual(9, @import("salamander_runtime").host().adapt(Counter, held[0]).next());
        try (try loader.unload("c_fixture")).wait();
        try testing.expectEqual(0, host.plugin_slots.contributions(counters).len);
    }

    test "a C++ plugin starts, its kept tweak runs and fails like any, and goes when it unloads" {
        const options = @import("test_options");
        const api = @import("wraith_api");
        const tweaks = @import("host/root.zig").tweaks;
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "cpp_fixture", options.cpp_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try (try loader.load("cpp_fixture")).wait();
        try testing.expectEqual(.loaded, install.info("cpp_fixture").?.state);
        const loaded = loader.find("cpp_fixture").?;
        const count_at = tuft_sys.module.findExport(loaded.library(), "wraith_cpp_count") orelse return error.ExportNotFound;
        const countNow: *const fn () callconv(.c) u32 = @ptrFromInt(count_at);

        var problem: api.TweakProblem = .{};
        try testing.expectEqual(.ok, tweaks.call("cpp_fixture:count", .{ .kind = .changed, .field = "step", .value = 3 }, &problem));
        try testing.expectEqual(.ok, tweaks.call("cpp_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
        try testing.expectEqual(3, countNow());
        _ = tweaks.call("cpp_fixture:count", .{ .kind = .changed, .field = "step", .value = 0 }, &problem);
        try testing.expectEqual(.failed, tweaks.call("cpp_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
        try testing.expectEqual(3, countNow());

        try expectNotesTab("cpp_fixture");

        try (try loader.unload("cpp_fixture")).wait();
        try testing.expectEqual(.gone, tweaks.call("cpp_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
    }

    test "a C++ plugin uses what a plugin it depends on offers, and offers its own with a coroutine" {
        const options = @import("test_options");
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        const Out = extern struct { n: u32 = 0, later: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{ .plugins = &.{ .{ "fixture", options.fixture_plugin }, .{ "cpp_fixture", options.cpp_plugin } } });
        defer install.deinit();
        const io = testing.io;
        try install.tmp.dir.createDirPath(io, "plugins/fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fixture/schemas/fixture.sal", .data = @embedFile("testing/schemas/fixture.sal") });
        try install.tmp.dir.createDirPath(io, "plugins/cpp_fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/cpp_fixture/schemas/cpp.sal", .data = @embedFile("testing/cpp_schemas/cpp.sal") });
        try install.pluginManifest("cpp_fixture", "\"depends\": [\"fixture\"]");
        // And a Lua one using the C++ one's
        try install.tmp.dir.createDirPath(io, "plugins/user");
        try install.pluginManifest("user", "\"provider\": \"lua\", \"depends\": [\"cpp_fixture\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local C = require("wraith").CppFixture
            \\local out = C.Out.at({d})
            \\out.n = C.cppService():total()
            \\out.later = C.cppService():later():await()
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/user/main.lua", .data = lua });

        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("cpp_fixture").?.state);
        try testing.expectEqual(.loaded, install.info("user").?.state);
        // The fixture's second next, through C++ to Lua, then its third tripled by a coroutine
        try testing.expectEqual(2, out.n);
        // The script carries on a frame or a worker later
        var waited: u32 = 0;
        while (@atomicLoad(u32, &out.later, .acquire) == 0 and waited < 2000) : (waited += 1) {
            host.salamander.pollRender();
            @import("tuft_sys").thread.sleepMs(1);
        }
        try testing.expectEqual(9, out.later);
        try testing.expectEqual(1, loader.find("cpp_fixture").?.services.items.len);
    }

    test "a Rust plugin starts, its kept tweak runs and fails like any, and goes when it unloads" {
        const options = @import("test_options");
        if (options.rust_plugin.len == 0) return error.SkipZigTest;
        const api = @import("wraith_api");
        const tweaks = @import("host/root.zig").tweaks;
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "rust_fixture", options.rust_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try (try loader.load("rust_fixture")).wait();
        try testing.expectEqual(.loaded, install.info("rust_fixture").?.state);
        const loaded = loader.find("rust_fixture").?;
        const count_at = tuft_sys.module.findExport(loaded.library(), "wraith_rust_count") orelse return error.ExportNotFound;
        const countNow: *const fn () callconv(.c) u32 = @ptrFromInt(count_at);

        var problem: api.TweakProblem = .{};
        try testing.expectEqual(.ok, tweaks.call("rust_fixture:count", .{ .kind = .changed, .field = "step", .value = 3 }, &problem));
        try testing.expectEqual(.ok, tweaks.call("rust_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
        try testing.expectEqual(3, countNow());
        _ = tweaks.call("rust_fixture:count", .{ .kind = .changed, .field = "step", .value = 0 }, &problem);
        try testing.expectEqual(.failed, tweaks.call("rust_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
        try testing.expectEqual(3, countNow());

        try expectNotesTab("rust_fixture");

        try (try loader.unload("rust_fixture")).wait();
        try testing.expectEqual(.gone, tweaks.call("rust_fixture:count", .{ .kind = .on, .field = "", .value = 0 }, &problem));
    }

    test "a Rust plugin offers a service, with an async method settled by an async block" {
        const options = @import("test_options");
        if (options.rust_plugin.len == 0) return error.SkipZigTest;
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        const Out = extern struct { n: u32 = 0, later: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "rust_fixture", options.rust_plugin }} });
        defer install.deinit();
        const io = testing.io;
        try install.tmp.dir.createDirPath(io, "plugins/rust_fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/rust_fixture/schemas/rust.sal", .data = @embedFile("testing/rust_plugin/schemas/rust.sal") });
        // And a Lua one using the Rust one's
        try install.tmp.dir.createDirPath(io, "plugins/user");
        try install.pluginManifest("user", "\"provider\": \"lua\", \"depends\": [\"rust_fixture\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local R = require("wraith").RustFixture
            \\local out = R.Out.at({d})
            \\out.n = R.rustService():total()
            \\out.later = R.rustService():later():await()
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/user/main.lua", .data = lua });

        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("rust_fixture").?.state);
        try testing.expectEqual(.loaded, install.info("user").?.state);
        try testing.expectEqual(5, out.n);
        // The script carries on a frame or a worker later
        var waited: u32 = 0;
        while (@atomicLoad(u32, &out.later, .acquire) == 0 and waited < 2000) : (waited += 1) {
            host.salamander.pollRender();
            @import("tuft_sys").thread.sleepMs(1);
        }
        try testing.expectEqual(21, out.later);
        try testing.expectEqual(1, loader.find("rust_fixture").?.services.items.len);
    }

    test "plugins share Salamander objects, which stop when the plugin unloads" {
        const options = @import("test_options");
        const sal = @import("salamander_runtime");
        // The fixture's own schema, so both sides agree on it
        const Counter = @import("wraith_test_fixture").FixtureCounter;
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try loader.start(&.{});

        const counter = sal.host().get(Counter, "fixture.counter", 1).?;
        try testing.expectEqual(1, counter.next());
        try testing.expectEqual(2, counter.next());

        // Its code's gone, but the table's the host's, so calls give zero rather than crash
        try (try loader.unload("fixture")).wait();
        try testing.expectEqual(0, counter.next());
        try testing.expectEqual(null, sal.host().get(Counter, "fixture.counter", 1));

        // Loaded again, it can provide the name again
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(1, sal.host().get(Counter, "fixture.counter", 1).?.next());
    }

    test "only Wraith's own kinds run plugins, not ones plugins provide" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        try install.addScript("guest", "fixture");
        try install.pluginManifest("guest", "\"provider\": \"fixture\", \"depends\": [\"fixture\"]");
        const saved = @import("wraith_core").log.mute(&.{.plugin});
        defer @import("wraith_core").log.setFilter(saved);
        try install.loader.start(&.{});

        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try testing.expectEqual(.failed, install.info("guest").?.state);
    }

    test "script plugins add Workbench tabs of their own, many at once" {
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const files = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
            .{
                "notes_js", "js", "main.js",
                \\import { Wraith } from "wraith";
                \\let made = 0, drawn = 0;
                \\Wraith.ui().addWorkbenchTab({
                \\    describe() { return { title: "Notes", kind: "notes", place: "bottom", order: 0, multi: true }; },
                \\    draw(id) { drawn++; },
                \\    status(id) { return { title: `Note ${id} drawn ${drawn}`, unsaved: true }; },
                \\    create() { return String(++made); },
                \\    keepOpen(id) { return id === "1"; },
                \\});
            },
            .{
                "notes_lua", "lua", "main.lua",
                \\local Wraith = require("wraith").Wraith
                \\local made, drawn = 0, 0
                \\local Notes = {}
                \\function Notes:describe() return { title = "Notes", kind = "notes", place = "bottom", order = 0, multi = true } end
                \\function Notes:draw(id) drawn = drawn + 1 end
                \\function Notes:status(id) return { title = "Note " .. id .. " drawn " .. drawn, unsaved = true } end
                \\function Notes:create() made = made + 1 return tostring(made) end
                \\function Notes:keepOpen(id) return id == "1" end
                \\Wraith.ui():addWorkbenchTab(Notes)
            },
        };
        for (files) |f| {
            try install.addScript(f[0], f[1]);
            const path = try std.fmt.allocPrint(testing.allocator, "plugins/{s}/{s}", .{ f[0], f[2] });
            defer testing.allocator.free(path);
            try install.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = f[3] });
        }
        try install.loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("notes_js").?.state);
        try testing.expectEqual(.loaded, install.info("notes_lua").?.state);
        try expectNotesTab("notes_js");
        try expectNotesTab("notes_lua");
    }

    test "plugins define slots taking a trait of theirs, which others add to in any language" {
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        host.frame.setFrames(true);
        defer host.frame.setFrames(false);
        const Out = extern struct { count: u32 = 0, js: u32 = 0, lua: u32 = 0, wrong: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        try install.addScript("viewer_host", "lua");
        try install.tmp.dir.createDirPath(io, "plugins/viewer_host/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/viewer_host/schemas/viewer.sal", .data = "trait Viewer { string name(); }\nstruct Out { u32 count; u32 js; u32 lua; u32 wrong; }" });
        // Each frame, what's in its slot, as Viewers
        const owner = try std.fmt.allocPrint(testing.allocator,
            \\local wraith = require("wraith")
            \\local sal = require("salamander")
            \\local slot = wraith.Wraith.ui():defineSlot({{ id = "viewers", title = "Viewers", help = "Shows a sheet", trait = "ViewerHost.Viewer" }})
            \\local out = wraith.ViewerHost.Out.at({d})
            \\wraith.Wraith.threads():onDraw(function()
            \\  local n, js, lua = 0, 0, 0
            \\  for _, o in ipairs(slot:contributions()) do
            \\    local name = sal.as("ViewerHost.Viewer", o):name()
            \\    n = n + 1
            \\    if name == "js" then js = js + 1 end
            \\    if name == "lua" then lua = lua + 1 end
            \\  end
            \\  out.count, out.js, out.lua = n, js, lua
            \\end)
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(owner);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/viewer_host/main.lua", .data = owner });

        try install.tmp.dir.createDirPath(io, "plugins/viewer_js");
        try install.pluginManifest("viewer_js", "\"provider\": \"js\", \"depends\": [\"viewer_host\"]");
        // Another trait isn't taken
        const js = try std.fmt.allocPrint(testing.allocator,
            \\import {{ Wraith, ViewerHost }} from "wraith";
            \\import {{ implement }} from "salamander";
            \\Wraith.ui().contributeTo("viewer_host.viewers", implement("ViewerHost.Viewer", {{ name() {{ return "js"; }} }}));
            \\try {{ Wraith.ui().contributeTo("viewer_host.viewers", implement("Wraith.WorkbenchTab", {{}})); }}
            \\catch (e) {{ ViewerHost.Out.at({d}).wrong = 1; }}
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(js);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/viewer_js/main.js", .data = js });

        try install.tmp.dir.createDirPath(io, "plugins/viewer_lua");
        try install.pluginManifest("viewer_lua", "\"provider\": \"lua\", \"depends\": [\"viewer_host\"]");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/viewer_lua/main.lua", .data =
            \\local Wraith = require("wraith").Wraith
            \\local sal = require("salamander")
            \\Wraith.ui():contributeTo("viewer_host.viewers", sal.implement("ViewerHost.Viewer", { name = function(self) return "lua" end }))
        });

        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("viewer_host").?.state);
        try testing.expectEqual(.loaded, install.info("viewer_js").?.state);
        try testing.expectEqual(.loaded, install.info("viewer_lua").?.state);
        host.frame.run();
        try testing.expectEqual(Out{ .count = 2, .js = 1, .lua = 1, .wrong = 1 }, out);

        // It's listed with Wraith's own
        const listed = for (@import("host/ui_area.zig").UiImpl.slots(loader.find("viewer_lua").?)) |info| {
            if (std.mem.eql(u8, info.id, "viewer_host.viewers")) break true;
        } else false;
        try testing.expect(listed);

        // What a plugin added goes with it
        try (try loader.unload("viewer_js")).wait();
        host.frame.run();
        try testing.expectEqual(1, out.count);
        try testing.expectEqual(0, out.js);
    }

    test "script plugins add to Wraith's slots, like the scene window's, with objects of their traits" {
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        const Out = extern struct { js: u32 = 0, lua: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        try install.tmp.dir.createDirPath(io, "plugins/parts/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/parts/schemas/out.sal", .data = "struct Out { u32 js; u32 lua; }" });
        try install.pluginManifest("parts", "\"provider\": \"lua\"");
        // Counts the entity id each draw's for
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local wraith = require("wraith")
            \\local sal = require("salamander")
            \\local out = wraith.Parts.Out.at({d})
            \\wraith.Wraith.ui():contributeTo("scene.inspector", sal.implement("Wraith.ScenePart", {{
            \\  describe = function(self) return {{ id = "lua", kind = "skeleton", title = "From Lua" }} end,
            \\  draw = function(self, target) out.lua = out.lua + target.id end,
            \\}}))
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/parts/main.lua", .data = lua });

        try install.tmp.dir.createDirPath(io, "plugins/parts_js");
        try install.pluginManifest("parts_js", "\"provider\": \"js\", \"depends\": [\"parts\"]");
        const js = try std.fmt.allocPrint(testing.allocator,
            \\import {{ Wraith, Parts }} from "wraith";
            \\import {{ implement }} from "salamander";
            \\const out = Parts.Out.at({d});
            \\Wraith.ui().contributeTo("scene.inspector", implement("Wraith.ScenePart", {{
            \\  describe() {{ return {{ id: "js", kind: "skeleton", title: "From JS" }}; }},
            \\  draw(target) {{ out.js += Number(target.id); }},
            \\}}));
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(js);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/parts_js/main.js", .data = js });

        try install.loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("parts").?.state);
        try testing.expectEqual(.loaded, install.info("parts_js").?.state);

        // Both, described as they said, drawn for the character picked
        const slots = host.slots;
        var held = slots.take(.scene_inspector);
        defer held.end();
        var titled: usize = 0;
        for (held.items()) |e| {
            if (e.own) continue;
            if (std.mem.eql(u8, e.title, "From Lua") or std.mem.eql(u8, e.title, "From JS")) titled += 1;
            try testing.expectEqualStrings("skeleton", e.kind);
            slots.draw(e, .{ .kind = "skeleton", .id = 7 });
        }
        try testing.expectEqual(2, titled);
        try testing.expectEqual(Out{ .js = 7, .lua = 7 }, out);
    }

    test "script plugins run on Salamander, with Wraith's areas" {
        const host = @import("host/root.zig");
        const Registry = @import("settings/Registry.zig");
        const r = try Registry.create(testing.allocator, .{});
        defer r.destroy();
        host.settings.setRegistry(r);
        defer host.settings.setRegistry(null);
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        host.frame.setFrames(true);
        defer host.frame.setFrames(false);
        // Shared source that isn't in either plugin's folder, so require asks Wraith for it
        const Libraries = @import("Libraries.zig");
        Libraries.global = .init(testing.allocator);
        defer Libraries.global.deinit();
        try Libraries.global.add(.{ .name = "shared", .language = "js", .source = "export function double(x) { return x * 2; }" });
        try Libraries.global.add(.{ .name = "shared", .language = "lua", .source = "return { double = function(x) return x * 2 end }" });

        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const files = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
            .{
                "hello_js", "js", "main.js",
                \\import { Wraith } from "wraith";
                \\import { double } from "shared";
                \\const settings = Wraith.settings(), threads = Wraith.threads(), log = Wraith.log();
                \\const fov = settings.add({ id: "fov", kind: "number", min: 60, max: 120, has_default: true, default_value: { number: 90 } }, null);
                \\let ticks = 0;
                \\threads.onDraw(() => { ticks++; fov.set({ number: double(30) + ticks }); });
                \\threads.post(() => log.info("posted"));
            },
            .{
                "hello_lua", "lua", "main.lua",
                \\local Wraith = require("wraith").Wraith
                \\local settings = Wraith.settings()
                \\local shared = require("shared")
                \\settings:add({ id = "speed", kind = "toggle", has_default = true, default_value = { toggle = true } }, nil)
                \\local count = settings:add({ id = "count", kind = "number", min = 0, max = 100 }, nil)
                \\Wraith.threads():post(function() count:set({ number = shared.double(21) }) end)
            },
            .{ "broken", "js", "main.js", "throw new Error('nope');" },
        };
        for (files) |f| {
            try install.addScript(f[0], f[1]);
            const path = try std.fmt.allocPrint(testing.allocator, "plugins/{s}/{s}", .{ f[0], f[2] });
            defer testing.allocator.free(path);
            try install.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = f[3] });
        }
        const loader = &install.loader;
        try loader.start(&.{});

        try testing.expectEqual(.loaded, install.info("hello_js").?.state);
        try testing.expectEqual(90, r.get(r.find("hello_js.fov").?).number);
        try testing.expectEqual(.loaded, install.info("hello_lua").?.state);
        try testing.expect(r.get(r.find("hello_lua.speed").?).toggle);
        try testing.expectEqual(.failed, install.info("broken").?.state);

        // A frame runs what they posted and their ticks
        host.frame.run();
        try testing.expectEqual(61, r.get(r.find("hello_js.fov").?).number);
        try testing.expectEqual(42, r.get(r.find("hello_lua.count").?).number);
        host.frame.run();
        try testing.expectEqual(62, r.get(r.find("hello_js.fov").?).number);

        // Its settings go with it, and come back with it
        try (try loader.unload("hello_js")).wait();
        try testing.expectEqual(null, r.find("hello_js.fov"));
        try (try loader.load("hello_js")).wait();
        try testing.expect(r.find("hello_js.fov") != null);
    }

    noinline fn jsTarget(a: i32, b: i32) callconv(.c) i32 {
        var x = a;
        asm volatile (""
            : [x] "+r" (x),
        );
        return x + b;
    }

    noinline fn luaTarget(a: i32, b: i32) callconv(.c) i32 {
        var x = a;
        asm volatile (""
            : [x] "+r" (x),
        );
        return x * b;
    }

    test "script plugins detour native functions and call on" {
        const host = @import("host/root.zig");
        try @import("tuft_hook").init(testing.allocator);
        defer @import("tuft_hook").deinit();
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);

        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const js = try std.fmt.allocPrint(testing.allocator,
            \\import {{ Wraith }} from "wraith";
            \\import {{ fn, native }} from "salamander";
            \\const hooks = Wraith.hooks();
            \\const sig = "fn i32 (i32 a, i32 b)";
            \\let original;
            \\const h = hooks.detour({d}, sig, fn(sig, (a, b) => original(a, b) * 10 + hooks.context()), {{ context: 7 }});
            \\original = native(sig, h.original());
        , .{@intFromPtr(&jsTarget)});
        defer testing.allocator.free(js);
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local sal, Wraith = require("salamander"), require("wraith").Wraith
            \\local sig = "fn i32 (i32 a, i32 b)"
            \\local original
            \\local h = Wraith.hooks():detour({d}, sig, sal.fn(sig, function(a, b) return original(a, b) + 1 end), {{}})
            \\original = sal.native(sig, h:original())
        , .{@intFromPtr(&luaTarget)});
        defer testing.allocator.free(lua);
        const files = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
            .{ "hook_js", "js", "main.js", js },
            .{ "hook_lua", "lua", "main.lua", lua },
        };
        for (files) |f| {
            try install.addScript(f[0], f[1]);
            const path = try std.fmt.allocPrint(testing.allocator, "plugins/{s}/{s}", .{ f[0], f[2] });
            defer testing.allocator.free(path);
            try install.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = f[3] });
        }
        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("hook_js").?.state);
        try testing.expectEqual(.loaded, install.info("hook_lua").?.state);

        try testing.expectEqual(57, jsTarget(2, 3));
        try testing.expectEqual(7, luaTarget(2, 3));

        // Gone with their plugins
        try (try loader.unload("hook_js")).wait();
        try (try loader.unload("hook_lua")).wait();
        try testing.expectEqual(5, jsTarget(2, 3));
        try testing.expectEqual(6, luaTarget(2, 3));
    }

    /// x times `n`, found by its leading bytes. The nops leave room for a hook.
    fn Planted(comptime n: u8) type {
        const x64 = std.fmt.comptimePrint(
            \\.intel_syntax noprefix
            \\mov eax, 0x7E57F0{x:0>2}
            \\imul eax, ecx, {d}
            \\nop dword ptr [rax + rax * 1 + 0]
            \\nop dword ptr [rax + rax * 1 + 0]
            \\ret
            \\.att_syntax prefix
        , .{ n, n });
        const x86 = std.fmt.comptimePrint(
            \\.intel_syntax noprefix
            \\mov eax, 0x7E57F0{x:0>2}
            \\mov ecx, [esp + 4]
            \\imul eax, ecx, {d}
            \\nop dword ptr [eax + eax * 1 + 0]
            \\nop dword ptr [eax + eax * 1 + 0]
            \\ret
            \\.att_syntax prefix
        , .{ n, n });
        return struct {
            fn code() callconv(.naked) void {
                asm volatile (if (@sizeOf(usize) == 8) x64 else x86);
            }

            fn call(x: i32) i32 {
                const f: *const fn (i32) callconv(.c) i32 = @ptrCast(&code);
                return f(x);
            }
        };
    }

    /// Its code ends with 0x0BADC0DE, which the test's schema reads as a static.
    fn answerCode() callconv(.naked) void {
        asm volatile (
            \\.intel_syntax noprefix
            \\mov eax, 0x7E57F0AB
            \\ret
            \\.long 0x0BADC0DE
            \\.att_syntax prefix
        );
    }

    /// Laid out like the test schema's `Manager`.
    const Manager = extern struct {
        vt: *const [2]usize,
        health: f32 = 0,
        level: u32 = 0,

        fn bump(self: *Manager) callconv(.c) void {
            self.level += 1;
        }
    };

    test "script plugins use game code their schemas declare, live, and share them" {
        const host = @import("host/root.zig");
        const Names = @import("Names.zig");
        try @import("tuft_hook").init(testing.allocator);
        defer @import("tuft_hook").deinit();
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        const four = Planted(4);
        const five = Planted(5);
        const six = Planted(6);
        try testing.expectEqual(8, four.call(2));
        try testing.expectEqual(10, five.call(2));
        try testing.expectEqual(12, six.call(2));
        std.mem.doNotOptimizeAway(&answerCode);
        const vtable: [2]usize = .{ 0, @intFromPtr(&Manager.bump) };
        var js_manager: Manager = .{ .vt = &vtable };
        var lua_manager: Manager = .{ .vt = &vtable };

        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        try install.addScript("named_js", "js");
        try install.tmp.dir.createDirPath(io, "plugins/named_js/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/named_js/schemas/game.sal", .data =
            \\[Sig("B8 04 F0 57 7E")] i32 four(i32 x);
            \\[Sig("B8 05 F0 57 7E")] i32 five(i32 x);
            \\[Sig("B8 AB F0 57 7E C3", Offset(6))] static u32 answer;
            \\struct Entity { usize vt; [Virtual(1), Cdecl] void bump(); }
            \\struct Manager : Entity {
            \\    f32 health;
            \\    u32 level;
            \\    [Sig("B8 06 F0 57 7E")] static i32 six(i32 x);
            \\}
        });
        const js = try std.fmt.allocPrint(testing.allocator,
            \\import {{ native }} from "salamander";
            \\import {{ Wraith, NamedJs }} from "wraith";
            \\const hooks = Wraith.hooks(), declared = Wraith.schema();
            \\const Manager = NamedJs.Manager;
            \\hooks.hook(NamedJs.four, (hook, x) => hook.original()(x) + 1);
            \\if (native(NamedJs.five, declared.address("five"))(3) !== 15) throw new Error("five");
            \\const m = Manager.at({d});
            \\m.level = NamedJs.answer;
            \\m.bump();
            \\m.health = Manager.six(2) + m.six(1);
        , .{@intFromPtr(&js_manager)});
        defer testing.allocator.free(js);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/named_js/main.js", .data = js });
        // Its schemas come from the one it depends on
        try install.tmp.dir.createDirPath(io, "plugins/named_lua");
        try install.pluginManifest("named_lua", "\"provider\": \"lua\", \"depends\": [\"named_js\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local wraith = require("wraith")
            \\local game = wraith.NamedJs
            \\-- The hook comes by its name, wherever it is
            \\wraith.Wraith.hooks():hook(game.five, function(x, hook) return hook.original()(x) * 2 end)
            \\local m = game.Manager.at({d})
            \\m.level = game.answer
            \\m:bump()
            \\m.health = game.Manager.six(2) + m:six(1)
        , .{@intFromPtr(&lua_manager)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/named_lua/main.lua", .data = lua });
        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("named_js").?.state);
        try testing.expectEqual(.loaded, install.info("named_lua").?.state);
        // Its sigs are names, functions too, but not virtuals or another plugin's
        for ([_][]const u8{ "named_js.four", "named_js.answer", "named_js.Manager.six" }) |name| try testing.expect(Names.global.has(.schema, name));
        try testing.expect(!Names.global.has(.schema, "named_js.Manager.bump"));
        try testing.expect(!Names.global.has(.schema, "named_lua.four"));

        try testing.expectEqual(9, four.call(2));
        try testing.expectEqual(20, five.call(2));
        for ([_]*Manager{ &js_manager, &lua_manager }) |m| {
            try testing.expectEqual(0x0BADC0DF, m.level);
            try testing.expectEqual(18, m.health);
        }

        try (try loader.unload("named_lua")).wait();
        try (try loader.unload("named_js")).wait();
        try testing.expectEqual(8, four.call(2));
        try testing.expectEqual(10, five.call(2));
    }

    test "plugins offer [Service] traits to the plugins that depend on them" {
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        const Out = extern struct { total: u32 = 0, count: u32 = 0, later: u32 = 0, seen: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        try install.addScript("tally", "js");
        try install.tmp.dir.createDirPath(io, "plugins/tally/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/tally/schemas/tally.sal", .data =
            \\[Service] trait Tally { u32 add(u32 n); u32 count(); async u32 later(u32 n); void watch(keep Watcher w); }
            \\trait Watcher { void saw(u32 n); }
            \\struct Out { u32 total; u32 count; u32 later; u32 seen; }
        });
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/tally/main.js", .data =
            \\let total = 0, calls = 0, watcher = null;
            \\export const Tally = {
            \\    add(n) { calls++; total += n; if (watcher) watcher.saw(total); return total; },
            \\    count() { return calls; },
            \\    async later(n) { return n * 2; },
            \\    watch(w) { watcher = w; },
            \\};
        });
        try install.tmp.dir.createDirPath(io, "plugins/counter");
        try install.pluginManifest("counter", "\"provider\": \"lua\", \"depends\": [\"tally\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local Tally = require("wraith").Tally
            \\local tally = Tally.tally()
            \\local out = Tally.Out.at({d})
            \\tally:watch({{ saw = function(self, n) out.seen = n end }})
            \\out.total = tally:add(5) + tally:add(1)
            \\out.count = tally:count()
            \\out.later = tally:later(21):await()
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/counter/main.lua", .data = lua });
        // Says it offers one, but doesn't export it
        try install.addScript("liar", "js");
        try install.tmp.dir.createDirPath(io, "plugins/liar/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/liar/schemas/liar.sal", .data = "[Service] trait Liar { void say(); }" });
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/liar/main.js", .data = "export const Other = {};" });

        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("tally").?.state);
        try testing.expectEqual(.loaded, install.info("counter").?.state);
        try testing.expectEqual(.failed, install.info("liar").?.state);
        try testing.expectEqual(5 + 6, out.total);
        try testing.expectEqual(2, out.count);
        try testing.expectEqual(6, out.seen);
        // Settled by tally's pump, a few frames in. Without frames, counter carries on on a worker
        var waited: u32 = 0;
        while (@atomicLoad(u32, &out.later, .acquire) == 0 and waited < 2000) : (waited += 1) {
            host.salamander.pollRender();
            @import("tuft_sys").thread.sleepMs(1);
        }
        try testing.expectEqual(42, out.later);
        try testing.expectEqual(1, loader.find("tally").?.services.items.len);

        // What depends on it goes first
        try (try loader.unload("tally")).wait();
        try testing.expectEqual(.unloaded, install.info("counter").?.state);
    }

    test "native plugins offer [Service] traits too" {
        const options = @import("test_options");
        const host = @import("host/root.zig");
        const Service = @import("wraith_test_fixture").FixtureService;
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        const Out = extern struct { n: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const io = testing.io;
        try install.tmp.dir.createDirPath(io, "plugins/fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fixture/schemas/fixture.sal", .data =
            \\[Service] trait FixtureService { u32 next(); }
            \\struct Out { u32 n; }
        });
        try install.tmp.dir.createDirPath(io, "plugins/user");
        try install.pluginManifest("user", "\"provider\": \"lua\", \"depends\": [\"fixture\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local Fixture = require("wraith").Fixture
            \\local s = Fixture.fixtureService()
            \\s:next()
            \\Fixture.Out.at({d}).n = s:next()
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/user/main.lua", .data = lua });

        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("user").?.state);
        try testing.expectEqual(2, out.n);
        const offered = loader.find("fixture").?.services.items;
        try testing.expectEqual(1, offered.len);
        try testing.expectEqual(3, offered[0].obj.as(Service).next());
    }

    /// Which thread it's called on: 1 the render thread, 2 the game thread, 4 any other.
    fn whereAmI() callconv(.c) u32 {
        const frame = @import("host/root.zig").frame;
        if (frame.onRenderThread()) return 1;
        if (frame.onGameThread()) return 2;
        return 4;
    }

    test "script plugins fetch and download from hosts they declare" {
        const host = @import("host/root.zig");
        const sys = @import("tuft_sys");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        host.frame.setFrames(true);
        defer host.frame.setFrames(false);
        defer host.threads.stop();
        host.frame.run();
        var server: @import("testing/HttpServer.zig") = undefined;
        try server.start();
        defer server.end();

        const Out = extern struct { js_status: u32 = 0, js_length: u32 = 0, js_refused: u32 = 0, lua_status: u32 = 0, lua_length: u32 = 0, lua_size: u32 = 0, done: u32 = 0 };
        var out: Out = .{};
        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        try install.tmp.dir.createDirPath(io, "plugins/fetcher/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fetcher/schemas/out.sal", .data = "struct Out { u32 js_status; u32 js_length; u32 js_refused; u32 lua_status; u32 lua_length; u32 lua_size; u32 done; }" });
        try install.pluginManifest("fetcher", "\"provider\": \"lua\", \"permissions\": { \"net\": [\"127.0.0.1\"] }");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local wraith = require("wraith")
            \\local net = wraith.Wraith.net()
            \\local out = wraith.Fetcher.Out.at({d})
            \\task.spawn(function()
            \\    local got = net:fetch({{ url = "http://127.0.0.1:{d}/hello", method = "get" }}):await()
            \\    out.lua_status = got.status
            \\    out.lua_length = #got.body
            \\    out.lua_size = net:download({{ url = "http://127.0.0.1:{d}/file", method = "get" }}, "file.txt"):await()
            \\    out.done = out.done + 1
            \\end)
        , .{ @intFromPtr(&out), server.port, server.port });
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fetcher/main.lua", .data = lua });

        try install.tmp.dir.createDirPath(io, "plugins/fetcher_js");
        try install.pluginManifest("fetcher_js", "\"provider\": \"js\", \"depends\": [\"fetcher\"], \"permissions\": { \"net\": [\"127.0.0.1\"] }");
        const js = try std.fmt.allocPrint(testing.allocator,
            \\import {{ Wraith, Fetcher }} from "wraith";
            \\const net = Wraith.net(), out = Fetcher.Out.at({d});
            \\(async () => {{
            \\    const got = await net.fetch({{ url: "http://127.0.0.1:{d}/hello", method: "get" }});
            \\    out.js_status = got.status;
            \\    out.js_length = got.body.byteLength;
            \\    try {{ await net.fetch({{ url: "http://localhost:{d}/hello", method: "get" }}); }} catch (e) {{ out.js_refused = 1; }}
            \\    out.done += 1;
            \\}})();
        , .{ @intFromPtr(&out), server.port, server.port });
        defer testing.allocator.free(js);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fetcher_js/main.js", .data = js });

        try install.loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("fetcher").?.state);
        try testing.expectEqual(.loaded, install.info("fetcher_js").?.state);
        var waited: u32 = 0;
        while (@atomicLoad(u32, &out.done, .acquire) < 2 and waited < 5000) : (waited += 1) {
            host.frame.run();
            sys.thread.sleepMs(1);
        }
        try testing.expectEqual(Out{ .js_status = 200, .js_length = 2, .js_refused = 1, .lua_status = 200, .lua_length = 2, .lua_size = 1000, .done = 2 }, out);
    }

    test "script plugins hop between threads, and carry on where they hopped to" {
        const host = @import("host/root.zig");
        const sys = @import("tuft_sys");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        host.frame.setFrames(true);
        defer host.frame.setFrames(false);
        defer host.threads.stop();
        // This is the render thread, and ticks come from one of the test's own
        host.frame.run();
        var driving: Loaded = undefined;
        driving.initForTest(testing.allocator, "driver");
        defer driving.deinitForTest();
        const ticks = try host.leases.claim(&driving, .ticks, null, null);
        defer ticks.release();
        const Game = struct {
            fn tick(d: *Loaded, stopping: *std.atomic.Value(bool)) void {
                while (!stopping.load(.acquire)) {
                    host.frame.tickFrom(d);
                    sys.thread.sleepMs(1);
                }
            }
        };
        var stopping: std.atomic.Value(bool) = .init(false);
        const game = try std.Thread.spawn(.{}, Game.tick, .{ &driving, &stopping });
        defer {
            stopping.store(true, .release);
            game.join();
        }

        const Out = extern struct { worker: u32 = 0, game: u32 = 0, render: u32 = 0, later: u32 = 0, done: u32 = 0 };
        var js_out: Out = .{};
        var lua_out: Out = .{};
        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        const out_sal = "struct Out { u32 worker; u32 game; u32 render; u32 later; u32 done; }";
        try install.addScript("hop_js", "js");
        try install.tmp.dir.createDirPath(io, "plugins/hop_js/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/hop_js/schemas/out.sal", .data = out_sal });
        const js = try std.fmt.allocPrint(testing.allocator,
            \\import {{ native }} from "salamander";
            \\import {{ Wraith, HopJs }} from "wraith";
            \\const threads = Wraith.threads(), Out = HopJs.Out;
            \\const where = native("fn u32 ()", {d});
            \\const out = Out.at({d});
            \\(async () => {{
            \\    await threads.toWorker(); out.worker = where();
            \\    await threads.toGame(); out.game = where();
            \\    await threads.toRender(); out.render = where();
            \\    await threads.delay(1); out.later = where();
            \\    out.done = 1;
            \\}})();
        , .{ @intFromPtr(&whereAmI), @intFromPtr(&js_out) });
        defer testing.allocator.free(js);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/hop_js/main.js", .data = js });
        try install.tmp.dir.createDirPath(io, "plugins/hop_lua/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/hop_lua/schemas/out.sal", .data = out_sal });
        try install.pluginManifest("hop_lua", "\"provider\": \"lua\"");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local wraith = require("wraith")
            \\local threads = wraith.Wraith.threads()
            \\local where = require("salamander").native("fn u32 ()", {d})
            \\local out = wraith.HopLua.Out.at({d})
            \\task.spawn(function()
            \\    threads:toWorker():await(); out.worker = where()
            \\    threads:toGame():await(); out.game = where()
            \\    threads:toRender():await(); out.render = where()
            \\    threads:delay(1):await(); out.later = where()
            \\    out.done = 1
            \\end)
        , .{ @intFromPtr(&whereAmI), @intFromPtr(&lua_out) });
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/hop_lua/main.lua", .data = lua });

        try install.loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("hop_js").?.state);
        try testing.expectEqual(.loaded, install.info("hop_lua").?.state);
        var waited: u32 = 0;
        while ((@atomicLoad(u32, &js_out.done, .acquire) == 0 or @atomicLoad(u32, &lua_out.done, .acquire) == 0) and waited < 3000) : (waited += 1) {
            host.frame.run();
            sys.thread.sleepMs(1);
        }
        const want: Out = .{ .worker = 4, .game = 2, .render = 1, .later = 1, .done = 1 };
        try testing.expectEqual(want, js_out);
        try testing.expectEqual(want, lua_out);
    }

    // Starts a CoreCLR here, like a .NET game would. Skipped without .NET 10.
    test "script plugins call the C# their schemas declare" {
        const host = @import("host/root.zig");
        const tuft_managed = @import("tuft_managed");
        const sys = @import("tuft_sys");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        var clr = testing.tmpDir(.{});
        defer clr.cleanup();
        const dir = try clr.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        _ = tuft_managed.CoreClr.open(std.heap.smp_allocator, testing.io, .{ .dir = dir, .start = true }) catch |err| switch (err) {
            error.NoDotnet => return error.SkipZigTest,
            else => return err,
        };
        const m = &Managed.global;
        m.useCoreClr(testing.io, dir);
        m.startOn(.coreclr, sys.module.findBase(tuft_managed.coreclr_modules[0]) orelse return error.NoCoreClr);
        defer m.stop();
        var waited: u32 = 0;
        while (!m.running() and waited < 10_000) : (waited += 10) sys.thread.sleepMs(10);

        const Out = extern struct { js_length: u32 = 0, js_parsed: i32 = 0, lua_length: u32 = 0, lua_parsed: i32 = 0 };
        var out: Out = .{};
        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        try install.addScript("cs_js", "js");
        try install.tmp.dir.createDirPath(io, "plugins/cs_js/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/cs_js/schemas/cs.sal", .data =
            \\[Managed("System.String")]
            \\struct CsString { [Managed("Concat")] static string concat(string a, string b); }
            \\[Managed("System.Int32:Parse")] i32 parse(string s);
            \\struct Out { u32 js_length; i32 js_parsed; u32 lua_length; i32 lua_parsed; }
        });
        const js = try std.fmt.allocPrint(testing.allocator,
            \\import {{ CsJs }} from "wraith";
            \\const {{ CsString, parse, Out }} = CsJs;
            \\const out = Out.at({d});
            \\out.js_length = CsString.concat("Velvet ", "Crowe").length;
            \\out.js_parsed = parse("42");
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(js);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/cs_js/main.js", .data = js });
        // Its schemas come from the one it depends on
        try install.tmp.dir.createDirPath(io, "plugins/cs_lua");
        try install.pluginManifest("cs_lua", "\"provider\": \"lua\", \"depends\": [\"cs_js\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local game = require("wraith").CsJs
            \\local out = game.Out.at({d})
            \\out.lua_length = #game.CsString.concat("Velvet ", "Crowe!")
            \\out.lua_parsed = game.parse("-7")
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/cs_lua/main.lua", .data = lua });

        try install.loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("cs_js").?.state);
        try testing.expectEqual(.loaded, install.info("cs_lua").?.state);
        try testing.expectEqual(Out{ .js_length = 12, .js_parsed = 42, .lua_length = 13, .lua_parsed = -7 }, out);
    }

    test "NativeAOT builds, like of C#, stay loaded" {
        const options = @import("test_options");
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.aot_plugin }} });
        defer install.deinit();
        try install.addScript("base", "lua");
        try install.pluginManifest("fixture", "\"provider\": \"native\", \"depends\": [\"base\"]");
        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try testing.expect(install.info("fixture").?.library != 0);
        try testing.expect(install.info("fixture").?.pinned);

        // Its runtime's threads never leave its DLL, so loading it again would only load another copy
        try testing.expectError(error.StaysLoaded, (try loader.unload("fixture")).wait());
        try testing.expectError(error.StaysLoaded, (try loader.reload("fixture")).wait());
        try testing.expectError(error.StaysLoaded, (try loader.unload("base")).wait());
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try testing.expectEqual(.loaded, install.info("base").?.state);
    }

    // Starts a CoreCLR, the installed .NET's, unless another test did. Only with -Dcs-tests, which builds its plugin.
    test "C# plugins run by CoreCLR, in a context of their own each load" {
        const options = @import("test_options");
        if (options.cs_plugin.len == 0) return error.SkipZigTest;
        const host = @import("host/root.zig");
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);
        var clr = testing.tmpDir(.{});
        defer clr.cleanup();
        const clr_dir = try clr.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(clr_dir);
        Managed.global.useCoreClr(testing.io, clr_dir);
        try @import("tuft_hook").init(testing.allocator);
        defer @import("tuft_hook").deinit();
        const seven = Planted(7);
        const Out = extern struct { first: u32 = 0, second: u32 = 0 };
        var out: Out = .{};

        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const io = testing.io;
        try install.tmp.dir.createDirPath(io, "plugins/cs_fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/cs_fixture/schemas/cs.sal", .data = "[Service] trait CsService { u32 next(); }\n[Sig(\"B8 07 F0 57 7E\")] i32 seven(i32 x);" });
        try install.pluginManifest("cs_fixture", "\"provider\": \"clr\"");
        var built = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(options.cs_plugin).?, .{ .iterate = true });
        defer built.close(io);
        var files = built.iterate();
        while (try files.next(io)) |f| {
            if (f.kind != .file) continue;
            const sub = try std.fmt.allocPrint(testing.allocator, "plugins/cs_fixture/{s}", .{f.name});
            defer testing.allocator.free(sub);
            try built.copyFile(f.name, install.tmp.dir, sub, io, .{});
        }
        try install.tmp.dir.createDirPath(io, "plugins/user/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/user/schemas/out.sal", .data = "struct Out { u32 first; u32 second; }" });
        try install.pluginManifest("user", "\"provider\": \"lua\", \"depends\": [\"cs_fixture\"]");
        const lua = try std.fmt.allocPrint(testing.allocator,
            \\local wraith = require("wraith")
            \\local s = wraith.CsFixture.csService()
            \\local out = wraith.User.Out.at({d})
            \\out.first = s:next()
            \\out.second = s:next()
        , .{@intFromPtr(&out)});
        defer testing.allocator.free(lua);
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/user/main.lua", .data = lua });

        const loader = &install.loader;
        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("cs_fixture").?.state);
        try testing.expectEqual(.loaded, install.info("user").?.state);
        try testing.expectEqual(Out{ .first = 1, .second = 2 }, out);
        // Its typed hook, with the original from what the handler's given
        try testing.expectEqual(15, seven.call(2));
        try expectNotesTab("cs_fixture");
        try expectPlainTab("cs_fixture");

        // Its dependents reload with it, and its counter starts over
        out = .{};
        try (try loader.reload("cs_fixture")).wait();
        try testing.expectEqual(.loaded, install.info("user").?.state);
        try testing.expectEqual(Out{ .first = 1, .second = 2 }, out);

        try (try loader.unload("user")).wait();
        try (try loader.unload("cs_fixture")).wait();
        try testing.expectEqual(.unloaded, install.info("cs_fixture").?.state);
        try testing.expectEqual(14, seven.call(2));
    }

    test "script sessions get every loaded plugin's services, on the thread they ask for" {
        const options = @import("test_options");
        const host = @import("host/root.zig");
        const api = @import("wraith_api");
        const Sessions = @import("sessions/Sessions.zig");
        const Heard = @import("sessions/testing.zig").Heard;
        const protocol = api.script;
        host.wraith.setIo(testing.io);
        defer host.wraith.setIo(null);

        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const io = testing.io;
        try install.tmp.dir.createDirPath(io, "plugins/fixture/schemas");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fixture/schemas/fixture.sal", .data = "[Service] trait FixtureService { u32 next(); }" });
        const loader = &install.loader;
        try loader.start(&.{});

        host.messages.setFrames(true);
        defer host.messages.setFrames(false);
        host.frame.setFrames(true);
        defer host.frame.setFrames(false);
        var heard: Heard = .{};
        defer heard.deinit();
        const sub = try host.messages.subscribeRuntime(&heard, Heard.on);
        defer sub.unsubscribe();
        const sessions = try Sessions.create(testing.allocator, "", "", loader);
        defer sessions.destroy();

        const Send = struct {
            fn runIn(thread: protocol.Thread) !void {
                return runAs(1, "lua", "return Fixture.fixtureService():next()", thread);
            }

            fn runAs(session: u32, language: []const u8, code: []const u8, thread: protocol.Thread) !void {
                const json = try std.json.Stringify.valueAlloc(testing.allocator, protocol.Run{ .session = session, .language = language, .code = code, .thread = thread }, .{});
                defer testing.allocator.free(json);
                try host.messages.publishFromRuntime(protocol.topics.run, json);
                host.messages.deliver();
            }
        };
        const runIn = Send.runIn;

        // Game thread ones wait for a tick
        try runIn(.game);
        host.salamander.pollRender();
        host.messages.deliver();
        try testing.expectEqual(0, heard.lines.items.len);
        host.frame.tickForTests();
        host.messages.deliver();
        try testing.expectEqual(2, heard.lines.items.len);
        const first = try std.fmt.parseInt(u32, heard.line(1), 10);

        // And render thread ones for a frame, which starts it afresh
        try runIn(.render);
        host.frame.tickForTests();
        host.messages.deliver();
        try testing.expectEqual(2, heard.lines.items.len);
        host.salamander.pollRender();
        host.messages.deliver();
        try testing.expectEqual(4, heard.lines.items.len);
        try testing.expectEqual(first + 1, try std.fmt.parseInt(u32, heard.line(3), 10));

        // JS has them too
        try Send.runAs(2, "js", "Fixture.fixtureService().next()", .game);
        host.frame.tickForTests();
        host.messages.deliver();
        try testing.expectEqual(6, heard.lines.items.len);
        try testing.expectEqual(first + 2, try std.fmt.parseInt(u32, heard.line(5), 10));
    }

    test "start skips disabled plugins" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;

        try loader.start(&.{"FIXTURE"}); // case-insensitive, like Windows file names
        try testing.expectEqual(0, loader.count());
        try testing.expectEqual(.unloaded, install.info("fixture").?.state);
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(1, loader.count());
    }

    /// `fixture` as a Unity plugin, and `kai`, the game's, which stands in for it.
    fn standIn(install: *Install) !void {
        const options = @import("test_options");
        try install.init(.{ .plugins = &.{ .{ "fixture", options.fixture_plugin }, .{ "kai", options.c_plugin } } });
        try install.pluginManifest("fixture", "\"engine\": \"unity\"");
        // Read before `fixture`, or after, it still stands in for it
        try install.pluginManifest("kai", "\"games\": [{ \"ids\": [\"kai\"] }], \"supersedes\": [\"fixture\"]");
        install.loader.game_id.set("kai");
        install.loader.game_engine.set("unity");
    }

    test "a game's plugin stands in for the engine plugin it supersedes" {
        var install: Install = undefined;
        try standIn(&install);
        defer install.deinit();
        const loader = &install.loader;

        try loader.start(&.{});
        const info = install.info("fixture").?;
        try testing.expectEqual(.unsupported, info.state);
        try testing.expectEqual(error.Superseded, info.last_error.?);
        try testing.expectEqualStrings("kai", info.superseded_by.get());
        try testing.expectEqual(null, loader.find("fixture"));
    }

    test "any plugin can stand in for any other, and two that stand in for each other both load" {
        const options = @import("test_options");
        {
            var install: Install = undefined;
            try install.init(.{ .plugins = &.{ .{ "fixture", options.fixture_plugin }, .{ "kai", options.c_plugin } } });
            defer install.deinit();
            // Both just list the game, and the engine plugin's no different
            try install.pluginManifest("fixture", "\"games\": [{ \"ids\": [\"kai\"] }]");
            try install.pluginManifest("kai", "\"engine\": \"unity\", \"supersedes\": [\"fixture\"]");
            install.loader.game_id.set("kai");
            install.loader.game_engine.set("unity");
            try install.loader.start(&.{});
            try testing.expectEqualStrings("kai", install.info("fixture").?.superseded_by.get());
        }
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{ .{ "fixture", options.fixture_plugin }, .{ "kai", options.c_plugin } } });
        defer install.deinit();
        try install.pluginManifest("fixture", "\"games\": [{ \"ids\": [\"kai\"] }], \"supersedes\": [\"kai\"]");
        try install.pluginManifest("kai", "\"games\": [{ \"ids\": [\"kai\"] }], \"supersedes\": [\"fixture\"]");
        install.loader.game_id.set("kai");
        try install.loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try testing.expectEqual(.loaded, install.info("kai").?.state);
    }

    test "a game's plugin loaded later takes the engine plugin it stands in for off, till it goes" {
        var install: Install = undefined;
        try standIn(&install);
        defer install.deinit();
        const loader = &install.loader;
        try loader.start(&.{"kai"});
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try (try loader.load("kai")).wait();
        try testing.expectEqual(.loaded, install.info("kai").?.state);
        const off = install.info("fixture").?;
        try testing.expectEqual(.unsupported, off.state);
        try testing.expectEqual(error.Superseded, off.last_error.?);
        try testing.expectError(error.Superseded, (try loader.load("fixture")).wait());

        // Back to off, not on, since it was kept off for a reason
        try (try loader.unload("kai")).wait();
        try testing.expectEqual(.unloaded, install.info("fixture").?.state);
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
    }

    test "the engine plugin loads once the game's plugin that stands in for it is off" {
        var install: Install = undefined;
        try standIn(&install);
        defer install.deinit();
        const loader = &install.loader;

        try loader.start(&.{"kai"});
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
    }
};

test {
    _ = tests;
    _ = discovery;
    _ = lifecycle;
    _ = LoadQueue;
}
