//! Finds plugin folders, installed and dev ones, and reads their manifests.

const std = @import("std");
const Files = @import("../Files.zig");

const core = @import("wraith_core");
const build_info = @import("build_info");
const registry = @import("wraith_registry");

const PluginLoader = @import("../PluginLoader.zig");
const Known = @import("Known.zig");
const Manifest = @import("../Manifest.zig");

const log = core.log.scoped(.wraith_runtime);

pub const Dev = struct { name: []u8, dir: []u8 };

pub fn sourceDir(loader: *PluginLoader, name: []const u8) ![]u8 {
    if (devDir(loader, name)) |dir| return loader.allocator.dupe(u8, dir);
    return std.fs.path.join(loader.allocator, &.{ loader.plugins_dir, name });
}

pub fn folderExists(loader: *PluginLoader, name: []const u8) bool {
    const path = sourceDir(loader, name) catch return false;
    defer loader.allocator.free(path);
    std.Io.Dir.accessAbsolute(loader.io, path, .{}) catch return false;
    return true;
}

pub fn isListed(names: []const []const u8, name: []const u8) bool {
    for (names) |n| {
        if (std.ascii.eqlIgnoreCase(n, name)) return true;
    }
    return false;
}

pub fn clearDev(loader: *PluginLoader) void {
    for (loader.dev.items) |d| {
        loader.allocator.free(d.name);
        loader.allocator.free(d.dir);
    }
    loader.dev.clearRetainingCapacity();
}

fn findDev(loader: *PluginLoader) !void {
    clearDev(loader);
    defer loader.dev_count.store(@intCast(loader.dev.items.len), .release);
    var arena: std.heap.ArenaAllocator = .init(loader.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dp = core.dev_plugins;
    _ = dp.migrate(a, loader.io, loader.dev_file) catch |err| log.warn("Couldn't move the switched off dev plugins over: {t}", .{err});
    const folders = dp.load(a, loader.io, loader.dev_file) catch |err| {
        log.err("Couldn't read the dev plugins in {s}: {t}", .{ loader.dev_file, err });
        return;
    };
    const choices = dp.loadChoices(a, loader.io, loader.dev_file) catch |err| blk: {
        log.err("Couldn't read which copies plugins use: {t}", .{err});
        break :blk &.{};
    };
    // Every build in them, searched for
    var copies: std.ArrayList(dp.Copy) = .empty;
    for (folders) |folder| {
        const found = dp.find(a, loader.io, &.{folder}) catch |err| {
            log.warn("Dev folder {s} skipped: {t}", .{ folder, err });
            continue;
        };
        for (found.problems) |p| log.warn("{s} skipped: {s}", .{ p.dir, dp.describe(p.err) });
        try copies.appendSlice(a, found.copies);
    }
    keepCopies(loader, copies.items, choices);
    const chosen = try dp.chosen(a, .{ .copies = copies.items }, choices);
    var dirs: std.ArrayList([]const u8) = .empty;
    for (chosen) |c| {
        try loader.dev.ensureUnusedCapacity(loader.allocator, 1);
        const owned_name = try loader.allocator.dupe(u8, c.id);
        errdefer loader.allocator.free(owned_name);
        loader.dev.appendAssumeCapacity(.{ .name = owned_name, .dir = try loader.allocator.dupe(u8, c.dir) });
        try dirs.append(a, c.dir);
    }
    // What they're built against with devDepends, so those don't need adding too
    const extra = dp.followed(a, loader.io, dirs.items) catch |err| {
        log.warn("Couldn't follow the dev plugins' devDepends: {t}", .{err});
        return;
    };
    for (extra) |f| {
        if (devDir(loader, f.name) != null) continue;
        log.info("Dev plugin {s} is {s}'s devDepends", .{ f.name, f.by });
        try loader.dev.ensureUnusedCapacity(loader.allocator, 1);
        const owned_name = try loader.allocator.dupe(u8, f.name);
        errdefer loader.allocator.free(owned_name);
        loader.dev.appendAssumeCapacity(.{ .name = owned_name, .dir = try loader.allocator.dupe(u8, f.dir) });
    }
}

/// For picking another copy, a copy of what was found, with which each plugin uses.
fn keepCopies(loader: *PluginLoader, copies: []const core.dev_plugins.Copy, choices: []const core.dev_plugins.Choice) void {
    var arena: std.heap.ArenaAllocator = .init(loader.allocator);
    const a = arena.allocator();
    const kept = a.alloc(core.dev_plugins.Copy, copies.len) catch return arena.deinit();
    for (copies, kept) |c, *k| k.* = .{
        .id = a.dupe(u8, c.id) catch return arena.deinit(),
        .dir = a.dupe(u8, c.dir) catch return arena.deinit(),
        .built_ms = c.built_ms,
        .folder = a.dupe(u8, c.folder) catch return arena.deinit(),
    };
    core.dev_plugins.markPicked(kept, choices);
    const kept_choices = a.alloc(core.dev_plugins.Choice, choices.len) catch return arena.deinit();
    for (choices, kept_choices) |c, *k| k.* = .{ .id = a.dupe(u8, c.id) catch return arena.deinit(), .use = a.dupe(u8, c.use) catch return arena.deinit() };
    loader.dev_lock.lock();
    defer loader.dev_lock.unlock();
    if (loader.dev_found) |*old| old.deinit();
    loader.dev_found = arena;
    loader.dev_copies = kept;
    loader.dev_choices = kept_choices;
}

fn devDir(loader: *const PluginLoader, name: []const u8) ?[]const u8 {
    for (loader.dev.items) |d| if (std.mem.eql(u8, d.name, name)) return d.dir;
    return null;
}

/// Needs `op_lock` held. Forgets folders that are gone unless loaded, and rereads idle manifests.
pub fn scan(loader: *PluginLoader) !void {
    var found: std.ArrayList([]u8) = .empty;
    defer {
        for (found.items) |n| loader.allocator.free(n);
        found.deinit(loader.allocator);
    }
    const plugins = &found;
    try findDev(loader);
    for (loader.dev.items) |d| {
        log.info("Dev plugin {s} from {s}", .{ d.name, d.dir });
        const name = try loader.allocator.dupe(u8, d.name);
        plugins.append(loader.allocator, name) catch |err| {
            loader.allocator.free(name);
            return err;
        };
    }
    {
        var names: std.ArrayList([]u8) = .empty;
        defer names.deinit(loader.allocator);
        try listFolders(loader, loader.plugins_dir, &names);
        for (names.items) |name| {
            // Projects go in the same folder, but there's nothing in them to load
            if (isProject(loader, name)) {
                loader.allocator.free(name);
                continue;
            }
            if (isListed(plugins.items, name)) {
                log.info("Installed plugin {s} is replaced by its dev one", .{name});
                loader.allocator.free(name);
                continue;
            }
            plugins.append(loader.allocator, name) catch |err| {
                loader.allocator.free(name);
                return err;
            };
        }
    }

    // A manifest may have been added or changed
    var idle: std.ArrayList(*Known) = .empty;
    defer idle.deinit(loader.allocator);
    {
        loader.known.lock.lock();
        defer loader.known.lock.unlock();
        var i: usize = 0;
        while (i < loader.known.items.items.len) {
            const k = loader.known.items.items[i];
            if (k.loaded == null and !isListed(found.items, k.name)) {
                _ = loader.known.items.orderedRemove(i);
                k.destroy(loader.allocator);
            } else {
                i += 1;
            }
        }
        for (found.items) |name| _ = try Known.findOrAdd(&loader.known, loader.allocator, name);
        for (loader.known.items.items) |k| {
            if (k.loaded == null) try idle.append(loader.allocator, k);
        }
    }
    for (idle.items) |k| {
        const support = readManifest(loader, k) catch |err| {
            log.err("Couldn't read the manifest of plugin {s}: {t}", .{ k.name, err });
            k.setState(&loader.known, .failed, err);
            continue;
        };
        loader.known.lock.lock();
        defer loader.known.lock.unlock();
        if (support.reason()) |reason| {
            k.state = .unsupported;
            k.last_error = reason;
        } else if (k.state == .unsupported) {
            k.state = .unloaded;
            k.last_error = null;
        }
    }
    markSuperseded(loader);
}

/// Its wraith.json says it's a project, which the Workbench opens rather than the loader.
fn isProject(loader: *PluginLoader, name: []const u8) bool {
    const dir = std.fs.path.join(loader.allocator, &.{ loader.plugins_dir, name }) catch return false;
    defer loader.allocator.free(dir);
    const manifest = (Manifest.read(loader.allocator, loader.io, dir) catch return false) orelse return false;
    defer manifest.deinit();
    return manifest.value.kind == .project;
}

fn listFolders(loader: *PluginLoader, dir_path: []const u8, out: *std.ArrayList([]u8)) !void {
    const entries = Files.list(loader.io, loader.allocator, dir_path) catch |err| switch (err) {
        error.NotFound => {
            log.info("No folder at {s}", .{dir_path});
            return;
        },
        else => return err,
    };
    defer Files.freeList(loader.allocator, entries);
    for (entries) |entry| {
        if (!entry.directory) continue;
        const owned = try loader.allocator.dupe(u8, entry.name);
        out.append(loader.allocator, owned) catch |err| {
            loader.allocator.free(owned);
            return err;
        };
    }
}

pub const Support = enum {
    yes,
    other_game,
    other_arch,
    newer_wraith,
    /// The hub pulled the copy that's installed.
    revoked,
    /// It doesn't say which `apiVersion` it's for, or it's for one this Wraith doesn't load any more.
    outdated_api,
    /// A plugin another game plugin stands in for here, see `supersedes`.
    superseded,

    pub fn reason(self: Support) ?anyerror {
        return switch (self) {
            .yes => null,
            .other_game => error.UnsupportedGame,
            .other_arch => error.UnsupportedArch,
            .newer_wraith => error.NeedsNewerWraith,
            .revoked => error.Revoked,
            .outdated_api => error.OutdatedApi,
            .superseded => error.Superseded,
        };
    }
};

/// Needs `op_lock` held so `known` stays put.
pub fn readManifest(loader: *PluginLoader, known: *Known) !Support {
    const source_dir = try sourceDir(loader, known.name);
    var keep_dir = false;
    defer if (!keep_dir) loader.allocator.free(source_dir);
    const manifest = (try Manifest.read(loader.allocator, loader.io, source_dir)) orelse {
        if (!Files.exists(loader.io, source_dir)) return error.FileNotFound;
        log.err("Plugin {s} has no {s} in {s}", .{ known.name, core.manifest.file_name, source_dir });
        return error.NoManifest;
    };
    defer manifest.deinit();
    if (!std.mem.eql(u8, manifest.value.id, known.name)) {
        log.warn("Plugin {s}'s {s} says its id is {s}, but it's in a folder called {s}", .{ known.name, core.manifest.file_name, manifest.value.id, known.name });
    }
    const provider = try loader.allocator.dupe(u8, manifest.providerName());
    errdefer loader.allocator.free(provider);

    // Its own, and what it needs in this game
    const depends = try manifest.value.dependsHere(loader.allocator, loader.here());
    defer loader.allocator.free(depends);

    loader.known.lock.lock();
    defer loader.known.lock.unlock();
    try known.setDepends(loader.allocator, depends);
    try known.setSupersedes(loader.allocator, manifest.value.supersedes);
    known.superseded_by = .{};
    known.about = .of(manifest);
    known.auto_load = manifest.value.autoLoad;
    known.clr_mode = manifest.value.clrMode;
    if (known.provider) |old| loader.allocator.free(old);
    known.provider = provider;
    if (known.dir) |old| loader.allocator.free(old);
    known.dir = source_dir;
    keep_dir = true;
    if (!manifest.value.isFor(loader.here()) and !loader.isForced(known.name)) return .other_game;
    if (otherArchOnly(loader.io, source_dir, known.name)) return .other_arch;
    if (!manifest.value.runsOn(build_info.version)) return .newer_wraith;
    switch (manifest.value.apiFit()) {
        .yes => {},
        .outdated => return .outdated_api,
        .newer => return .newer_wraith,
    }
    if (isRevoked(loader, source_dir)) return .revoked;
    if (supersederLocked(loader, known)) |by| {
        known.superseded_by.set(by.name);
        return .superseded;
    }
    return .yes;
}

/// The plugin standing in for `known`, if it's on or about to be. Needs the list's lock.
pub fn supersederLocked(loader: *PluginLoader, known: *const Known) ?*Known {
    for (loader.known.items.items) |k| {
        if (k == known or !lists(k.supersedes, known.name)) continue;
        // Built on it, so it can't stand in for it
        if (k.dependsOn(known.name)) continue;
        // Two that stand in for each other cancel out, rather than both going
        if (lists(known.supersedes, k.name)) continue;
        const on = switch (k.state) {
            .loaded, .loading, .waiting => true,
            // Its manifest says it's for this game, or it'd be unsupported
            .unloaded => loader.starting and k.auto_load and !isListed(loader.skipping, k.name),
            .unloading, .failed, .unsupported => false,
        };
        if (on) return k;
    }
    return null;
}

pub fn lists(names: []const []u8, name: []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
    return false;
}

/// After every manifest's read, since a game plugin can come after what it stands in for. Needs `op_lock`.
fn markSuperseded(loader: *PluginLoader) void {
    loader.known.lock.lock();
    defer loader.known.lock.unlock();
    for (loader.known.items.items) |k| {
        if (k.loaded != null or k.state != .unloaded) continue;
        const by = supersederLocked(loader, k) orelse continue;
        k.state = .unsupported;
        k.last_error = error.Superseded;
        k.superseded_by.set(by.name);
    }
}

/// What the cached revoked list has to be signed with. Tests swap it.
pub var revoked_key: []const u8 = registry.public_key;

/// The hub's revoked list from the last time it was fetched, so it works offline. Empty without one.
pub fn cachedRevoked(arena: std.mem.Allocator, io: std.Io, cache_dir: []const u8) []const []const u8 {
    const cache = std.fs.path.join(arena, &.{ cache_dir, registry.cache_folder }) catch return &.{};
    return registry.cachedRevoked(arena, io, .{ .cache_dir = cache, .key = revoked_key }) catch &.{};
}

/// The cached index's other ids for game `ident`.
pub fn cachedAlso(arena: std.mem.Allocator, io: std.Io, cache_dir: []const u8, ident: []const u8) []const []const u8 {
    const cache = std.fs.path.join(arena, &.{ cache_dir, registry.cache_folder }) catch return &.{};
    const index = registry.cached(arena, io, .{ .cache_dir = cache, .key = revoked_key }) catch return &.{};
    const game = index.game(ident) orelse return &.{};
    return game.idents;
}

/// Whether the copy in `mods_dir/name` is one the hub pulled. Only hub installs have a hash.
pub fn installedRevoked(arena: std.mem.Allocator, io: std.Io, revoked: []const []const u8, mods_dir: []const u8, name: []const u8) bool {
    if (revoked.len == 0) return false;
    const have = (registry.installed(arena, io, mods_dir, name) catch return false) orelse return false;
    return registry.isRevoked(revoked, have.sha256);
}

fn isRevoked(loader: *PluginLoader, source_dir: []const u8) bool {
    var arena_state: std.heap.ArenaAllocator = .init(loader.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parent = std.fs.path.dirname(source_dir) orelse return false;
    return installedRevoked(arena, loader.io, cachedRevoked(arena, loader.io, loader.cache_dir), parent, std.fs.path.basename(source_dir));
}

/// Its folder has the other arch's build and not this one's, like an x64-only plugin in a 32-bit game.
fn otherArchOnly(io: std.Io, dir: []const u8, name: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const other: core.arch.Arch = if (Manifest.native_arch == .x64) .x86 else .x64;
    return !hasDll(io, &buf, dir, name, Manifest.native_arch) and hasDll(io, &buf, dir, name, other);
}

fn hasDll(io: std.Io, buf: []u8, dir: []const u8, name: []const u8, arch: core.arch.Arch) bool {
    var file_buf: [256]u8 = undefined;
    const file = arch.dllName(&file_buf, name) catch return false;
    const path = std.fmt.bufPrint(buf, "{s}{c}{s}", .{ dir, std.fs.path.sep, file }) catch return false;
    return Files.exists(io, path);
}

const tests = struct {
    const testing = std.testing;

    const Install = @import("../testing/Install.zig");

    test "rescan finds and forgets folders" {
        const io = testing.io;
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try loader.start(&.{"fixture"});
        try testing.expectEqual(.unloaded, install.info("fixture").?.state);

        try install.addDll("plugins", "drawing", options.drawing_plugin);
        try install.tmp.dir.deleteTree(io, "plugins/fixture");
        try (try loader.rescan()).wait();
        try testing.expectEqual(.unloaded, install.info("drawing").?.state);
        try testing.expectEqual(null, install.info("fixture"));
    }

    test "start skips autoLoad off" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try install.pluginManifest("fixture", "\"autoLoad\": false");

        try loader.start(&.{});
        try testing.expectEqual(0, loader.count());
        try testing.expectEqual(.unloaded, install.info("fixture").?.state);
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(1, loader.count());
    }

    test "a game engine's plugin loads in its games" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        loader.executable.set("game.exe");
        loader.game_engine.set("unity");
        loader.game_engine_variant.set("Mono");
        try install.pluginManifest("fixture", "\"engine\": { \"id\": \"unity\", \"variants\": [\"IL2CPP\"] }");

        try loader.start(&.{});
        try testing.expectEqual(.unsupported, install.info("fixture").?.state);
        try testing.expectEqualStrings("Unity (IL2CPP) games", install.info("fixture").?.about.games.get());

        try install.pluginManifest("fixture", "\"engine\": \"unity\"");
        try (try loader.rescan()).wait();
        try testing.expectEqual(.unloaded, install.info("fixture").?.state);
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(1, loader.count());
    }

    test "other game's plugin is unsupported" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        loader.executable.set("game.exe");
        loader.game_id.set("steam-10");
        try install.pluginManifest("fixture", "\"games\": [{ \"ids\": [\"steam-20\"], \"exes\": [\"other.exe\"] }]");

        try loader.start(&.{});
        try testing.expectEqual(0, loader.count());
        const listed = install.info("fixture").?;
        try testing.expectEqual(.unsupported, listed.state);
        try testing.expectEqualStrings("steam-20, other.exe", listed.about.games.get());
        try testing.expectError(error.UnsupportedGame, (try loader.load("fixture")).wait());
        try testing.expectEqual(.unsupported, install.info("fixture").?.state);

        try install.pluginManifest("fixture", "\"games\": [{ \"exes\": [\"other.exe\", \"GAME.exe\"] }]");
        try (try loader.rescan()).wait();
        try testing.expectEqual(.unloaded, install.info("fixture").?.state);
        try install.pluginManifest("fixture", "\"games\": [{ \"ids\": [\"steam-20\", \"steam-10\"] }]");
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(1, loader.count());

        // Dev builds load anything, so only releases check this
        try (try loader.unload("fixture")).wait();
        try install.pluginManifest("fixture", "\"wraith\": \"999.0.0\"");
        if (core.manifest.compareVersions(build_info.version, core.manifest.dev_version) != .eq) {
            try testing.expectError(error.NeedsNewerWraith, (try loader.load("fixture")).wait());
            try testing.expectEqual(.unsupported, install.info("fixture").?.state);
        }

        try install.pluginManifest("fixture", "\"games\": 3");
        try testing.expectError(error.BadManifest, (try loader.load("fixture")).wait());
        try testing.expectEqual(.failed, install.info("fixture").?.state);
    }

    test "a version the hub pulled isn't loaded" {
        const io = testing.io;
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fixture/" ++ registry.installed_name, .data = ".{ .id = \"fixture\", .version = \"1.0.0\", .sha256 = \"abc\" }" });

        const pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(3));
        const key = std.fmt.bytesToHex(pair.public_key.toBytes(), .lower);
        const saved_key = revoked_key;
        revoked_key = &key;
        defer revoked_key = saved_key;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const signed = try registry.sign(arena.allocator(), "{ \"format\": 2, \"revoked\": [\"ABC\"] }", pair);
        try install.tmp.dir.createDirPath(io, "cache/registry/v2");
        try install.tmp.dir.writeFile(io, .{ .sub_path = "cache/registry/" ++ registry.index_path, .data = signed });

        const saved = core.log.mute(&.{.runtime});
        defer core.log.setFilter(saved);
        try loader.start(&.{});
        try testing.expectEqual(0, loader.count());
        try testing.expectEqual(.unsupported, install.info("fixture").?.state);
        try testing.expectError(error.Revoked, (try loader.load("fixture")).wait());

        // A different copy loads
        try install.tmp.dir.writeFile(io, .{ .sub_path = "plugins/fixture/" ++ registry.installed_name, .data = ".{ .id = \"fixture\", .version = \"1.0.1\", .sha256 = \"abd\" }" });
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(1, loader.count());
    }

    test "only plugins made for this API load" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        const saved = core.log.mute(&.{.runtime});
        defer core.log.setFilter(saved);

        // Without one, it's taken as made before there were API versions
        try install.pluginManifest("fixture", "\"apiVersion\": null");
        try loader.start(&.{});
        try testing.expectEqual(0, loader.count());
        try testing.expectEqual(.unsupported, install.info("fixture").?.state);
        try testing.expectError(error.OutdatedApi, (try loader.load("fixture")).wait());

        try install.pluginManifest("fixture", std.fmt.comptimePrint("\"apiVersion\": {d}", .{core.manifest.api_version + 1}));
        try testing.expectError(error.NeedsNewerWraith, (try loader.load("fixture")).wait());

        try install.pluginManifest("fixture", std.fmt.comptimePrint("\"apiVersion\": {d}", .{core.manifest.api_version}));
        try (try loader.load("fixture")).wait();
        try testing.expectEqual(1, loader.count());
    }

    test "no manifest, no load" {
        const io = testing.io;
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        try install.tmp.dir.deleteFile(io, "plugins/fixture/" ++ core.manifest.file_name);

        const saved = core.log.mute(&.{.runtime});
        defer core.log.setFilter(saved);
        try loader.start(&.{});
        try testing.expectEqual(0, loader.count());
        try testing.expectEqual(.failed, install.info("fixture").?.state);
        try testing.expectError(error.NoManifest, (try loader.load("fixture")).wait());
        try testing.expectEqual(error.NoManifest, install.info("fixture").?.last_error.?);
    }

    test "projects in the mods folder aren't plugins" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        try install.tmp.dir.createDirPath(testing.io, "plugins/tables");
        try install.writeManifest("plugins/tables", "tables", "\"kind\": \"project\"");

        try install.loader.start(&.{});
        try testing.expect(install.info("fixture") != null);
        try testing.expectEqual(null, install.info("tables"));
    }

    test "dev plugin replaces installed" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .dev_plugins = &.{ "build" ++ std.fs.path.sep_str ++ "out", "build" ++ std.fs.path.sep_str ++ "empty" } });
        defer install.deinit();
        try install.addDll("plugins", "fixture", options.fixture_plugin);
        try install.addDll("plugins", "drawing", options.drawing_plugin);
        try install.addDll("build", "fixture", options.fixture_plugin);
        try install.tmp.dir.rename("build/fixture", install.tmp.dir, "build/out", testing.io);
        try install.tmp.dir.createDirPath(testing.io, "build/empty");
        const loader = &install.loader;

        try loader.start(&.{});
        const fixture = install.info("fixture").?;
        try testing.expectEqual(.loaded, fixture.state);
        try testing.expect(std.mem.endsWith(u8, fixture.source_dir.get(), "build" ++ std.fs.path.sep_str ++ "out"));
        try testing.expect(std.mem.endsWith(u8, install.info("drawing").?.source_dir.get(), "plugins" ++ std.fs.path.sep_str ++ "drawing"));

        try install.addDll("build", "failing", options.failing_plugin);
        try install.tmp.dir.rename("build/failing", install.tmp.dir, "build/late", testing.io);
        const late = try std.fs.path.join(testing.allocator, &.{ install.root, "build", "late" });
        defer testing.allocator.free(late);
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try testing.expect(try core.dev_plugins.add(arena.allocator(), testing.io, loader.dev_file, late));
        try testing.expectEqual(null, install.info("failing"));
        try (try loader.rescan()).wait();
        try testing.expect(std.mem.endsWith(u8, install.info("failing").?.source_dir.get(), "build" ++ std.fs.path.sep_str ++ "late"));
        var out: [16]PluginLoader.Info = undefined;
        var fixtures: usize = 0;
        for (out[0..loader.list(&out)]) |i| {
            if (std.mem.eql(u8, i.name.get(), "fixture")) fixtures += 1;
        }
        try testing.expectEqual(1, fixtures);
    }

    test "a folder above builds is searched, and a plugin switches between its dev and installed copies" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }}, .dev_plugins = &.{"work"} });
        defer install.deinit();
        // A source folder with its build inside it, somewhere under the dev folder
        try install.addDll("work/src", "fixture", options.fixture_plugin);
        try install.writeManifest("work/src", "fixture", "");
        const loader = &install.loader;
        const dev_build = "work" ++ std.fs.path.sep_str ++ "src" ++ std.fs.path.sep_str ++ "fixture";
        const installed = "plugins" ++ std.fs.path.sep_str ++ "fixture";

        try loader.start(&.{});
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try testing.expect(std.mem.endsWith(u8, install.info("fixture").?.source_dir.get(), dev_build));
        var n: usize = 0;
        loader.visitDevCopies("fixture", &n, struct {
            fn count(c: *usize, copy: *const PluginLoader.DevCopy) void {
                c.* += 1;
                std.debug.assert(copy.picked);
            }
        }.count);
        try testing.expectEqual(1, n);

        // Switched while on, it comes back from the installed copy, and that's kept
        try (try loader.useCopy("fixture", .installed)).wait();
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try testing.expect(std.mem.endsWith(u8, install.info("fixture").?.source_dir.get(), installed));
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try testing.expectEqual(PluginLoader.Use.installed, loader.devUse("fixture", &buf));
        try (try loader.useCopy("fixture", .newest)).wait();
        try testing.expect(std.mem.endsWith(u8, install.info("fixture").?.source_dir.get(), dev_build));
    }

    test "a rebuilt dev plugin reloads, and a copy picked outside the game takes over" {
        const options = @import("test_options");
        const sleepMs = @import("tuft_sys").thread.sleepMs;
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }}, .dev_plugins = &.{"work"} });
        defer install.deinit();
        try install.addDll("work", "fixture", options.fixture_plugin);
        const loader = &install.loader;
        try loader.start(&.{});
        loader.watchDev();
        const started = install.info("fixture").?.start_ns;

        // A new build lands
        sleepMs(30);
        try install.writeManifest("work/fixture", "fixture", "\"version\": \"1.0.1\"");
        var waited: u32 = 0;
        while ((install.info("fixture").?.start_ns == started or install.info("fixture").?.state != .loaded) and waited < 5000) : (waited += 50) sleepMs(50);
        try testing.expect(install.info("fixture").?.start_ns != started);
        try testing.expectEqual(.loaded, install.info("fixture").?.state);

        // Picked from outside, like the launcher does
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        try core.dev_plugins.setUse(arena.allocator(), testing.io, loader.dev_file, "fixture", .installed);
        const installed = "plugins" ++ std.fs.path.sep_str ++ "fixture";
        waited = 0;
        while ((!std.mem.endsWith(u8, install.info("fixture").?.source_dir.get(), installed) or install.info("fixture").?.state != .loaded) and waited < 5000) : (waited += 50) sleepMs(50);
        try testing.expect(std.mem.endsWith(u8, install.info("fixture").?.source_dir.get(), installed));
        try testing.expectEqual(.loaded, install.info("fixture").?.state);

        // A plugin that appears in the dev folder is found, with no rescan asked for
        try install.tmp.dir.createDirPath(testing.io, "work/newer");
        try install.writeManifest("work/newer", "newer", "\"autoLoad\": false");
        waited = 0;
        while (install.info("newer") == null and waited < 5000) : (waited += 50) sleepMs(50);
        try testing.expect(install.info("newer") != null);
    }

    test "a plugin for another game loads anyway when asked" {
        const options = @import("test_options");
        var install: Install = undefined;
        try install.init(.{ .plugins = &.{.{ "fixture", options.fixture_plugin }} });
        defer install.deinit();
        const loader = &install.loader;
        loader.executable.set("game.exe");
        try install.pluginManifest("fixture", "\"games\": [{ \"exes\": [\"other.exe\"] }]");
        try loader.start(&.{});
        try testing.expectEqual(.unsupported, install.info("fixture").?.state);

        try (try loader.setForced("fixture", true)).wait();
        try testing.expect(loader.isForced("fixture"));
        try testing.expectEqual(.loaded, install.info("fixture").?.state);
        try (try loader.setForced("fixture", false)).wait();
        try testing.expectEqual(.unsupported, install.info("fixture").?.state);
    }

    test "missing directories fail cleanly" {
        var install: Install = undefined;
        try install.init(.{});
        defer install.deinit();
        const loader = &install.loader;

        try loader.start(&.{});
        try testing.expectEqual(0, loader.count());
        try testing.expectError(error.FileNotFound, (try loader.load("ghost")).wait());
        try testing.expectEqual(0, loader.count());
        try testing.expectEqual(.failed, install.info("ghost").?.state);
    }
};

test {
    _ = tests;
}
