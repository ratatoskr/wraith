//! Plugins you're building. `settings\dev_plugins.zon` lists dev folders: a plugin's build, or any folder
//! above some, which is searched for them. Which copy each plugin uses, a dev build or the installed one,
//! is in `plugin_copies.zon` beside it. An older Wraith's `dev_plugins_off.zon` becomes "use installed".

const std = @import("std");

const Locations = @import("Locations.zig");
const core_files = @import("files.zig");
const manifest = @import("manifest.zig");
const deps = @import("deps.zig");

pub const file_name = "dev_plugins.zon";
pub const off_file_name = "dev_plugins_off.zon";
pub const copies_file_name = "plugin_copies.zon";

pub fn pathAlloc(allocator: std.mem.Allocator, locations: Locations) ![]u8 {
    return std.fs.path.join(allocator, &.{ locations.root, "settings", file_name });
}

pub fn load(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(1 << 20), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice([]const []const u8, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch {
        @import("log.zig").scoped(.wraith_core).err("{f}", .{diagnostics.fmt(path)});
        return error.InvalidDevPlugins;
    };
}

pub fn save(gpa: std.mem.Allocator, io: std.Io, path: []const u8, folders: []const []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try std.zon.stringify.serialize(folders, .{}, &out.writer);
    try out.writer.writeByte('\n');
    if (std.fs.path.dirname(path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = out.written() });
}

/// The switched off list beside `path`.
pub fn offPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(path) orelse return allocator.dupe(u8, off_file_name);
    return std.fs.path.join(allocator, &.{ dir, off_file_name });
}

/// The ones that are switched off.
pub fn loadOff(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    return load(arena, io, try offPathAlloc(arena, path));
}

/// On, even if it was switched off. False if it already was.
pub fn add(arena: std.mem.Allocator, io: std.Io, path: []const u8, folder: []const u8) !bool {
    _ = try dropFrom(arena, io, try offPathAlloc(arena, path), folder);
    return addTo(arena, io, path, folder);
}

/// Off both lists. False if it wasn't on either.
pub fn remove(arena: std.mem.Allocator, io: std.Io, path: []const u8, folder: []const u8) !bool {
    const was_off = try dropFrom(arena, io, try offPathAlloc(arena, path), folder);
    return try dropFrom(arena, io, path, folder) or was_off;
}

/// Has every plugin found in `folder` use its installed copy, or its newest dev build. False if it has none.
pub fn setOn(arena: std.mem.Allocator, io: std.Io, path: []const u8, folder: []const u8, on: bool) !bool {
    const found = try find(arena, io, &.{folder});
    var any = false;
    for (found.copies) |c| {
        try setUse(arena, io, path, c.id, if (on) .newest else .installed);
        any = true;
    }
    return any;
}

/// An older Wraith's switched off folders back on the list, their plugins using their installed copies.
/// True if there were any.
pub fn migrate(arena: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    const off_path = try offPathAlloc(arena, path);
    const off = try load(arena, io, off_path);
    if (off.len == 0) return false;
    for (off) |folder| {
        _ = try addTo(arena, io, path, folder);
        _ = try setOn(arena, io, path, folder, false);
    }
    std.Io.Dir.cwd().deleteFile(io, off_path) catch {};
    return true;
}

/// Takes folders that aren't there any more off both lists. True if any went.
pub fn prune(arena: std.mem.Allocator, io: std.Io, path: []const u8) !bool {
    var any = false;
    for ([_][]const u8{ path, try offPathAlloc(arena, path) }) |p| {
        const folders = try load(arena, io, p);
        var kept: std.ArrayList([]const u8) = .empty;
        for (folders) |f| if (isDir(io, f)) try kept.append(arena, f);
        if (kept.items.len == folders.len) continue;
        try save(arena, io, p, kept.items);
        any = true;
    }
    return any;
}

fn isDir(io: std.Io, folder: []const u8) bool {
    var dir = std.Io.Dir.openDirAbsolute(io, folder, .{}) catch return false;
    dir.close(io);
    return true;
}

fn addTo(arena: std.mem.Allocator, io: std.Io, path: []const u8, folder: []const u8) !bool {
    const folders = try load(arena, io, path);
    if (indexOf(folders, folder) != null) return false;
    try save(arena, io, path, try std.mem.concat(arena, []const u8, &.{ folders, &.{folder} }));
    return true;
}

fn dropFrom(arena: std.mem.Allocator, io: std.Io, path: []const u8, folder: []const u8) !bool {
    const folders = try load(arena, io, path);
    const i = indexOf(folders, folder) orelse return false;
    try save(arena, io, path, try std.mem.concat(arena, []const u8, &.{ folders[0..i], folders[i + 1 ..] }));
    return true;
}

/// A dev folder as the CLI, the launcher and Settings show it.
pub const Listed = struct {
    folder: []const u8,
    /// Its own plugin's id, when it's a plugin's folder rather than one above some. Null otherwise.
    name: ?[]const u8,
    /// Why nothing was found in it, when that's so.
    problem: ?anyerror,
    /// The builds found in it, `picked` saying which each plugin uses.
    copies: []const Copy = &.{},
    /// wraith.json files in it that couldn't be read.
    problems: []const Problem = &.{},
};

/// Each dev folder in order, with what's found in it.
pub fn list(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const Listed {
    _ = try migrate(arena, io, path);
    const choices = try loadChoices(arena, io, path);
    var out: std.ArrayList(Listed) = .empty;
    for (try load(arena, io, path)) |folder| {
        var l: Listed = .{ .folder = folder, .name = null, .problem = null };
        l.name = nameOf(arena, io, folder) catch null;
        const found = find(arena, io, &.{folder}) catch |err| blk: {
            l.problem = err;
            break :blk Found{};
        };
        const copies = try arena.dupe(Copy, found.copies);
        markPicked(copies, choices);
        l.copies = copies;
        l.problems = found.problems;
        if (l.problem == null and copies.len == 0) l.problem = if (isDir(io, folder)) error.NoManifest else error.FileNotFound;
        try out.append(arena, l);
    }
    return out.items;
}

/// A build of a plugin found in the dev folders.
pub const Copy = struct {
    id: []const u8,
    dir: []const u8,
    /// When the newest file in it changed, in milliseconds since 1970, so the newest build can win.
    built_ms: i64,
    /// The dev folder it was found in.
    folder: []const u8,
    /// The one its plugin uses, once `markPicked` says.
    picked: bool = false,
};

pub const Problem = struct { dir: []const u8, err: anyerror };

pub const Found = struct {
    copies: []const Copy = &.{},
    problems: []const Problem = &.{},
};

/// Folders a search doesn't go into, being packages, caches or a version control's.
const skipped = [_][]const u8{ ".git", ".hg", ".svn", "node_modules", ".zig-cache", "zig-pkg", "target", "obj", ".wraith", ".vs", ".vscode", ".idea" };

/// How far below a dev folder a search goes.
const max_depth = 8;

/// Every plugin build in `folders` and below. A plugin's source folder gives way to a build of it inside
/// it, like its `zig-out` or `dist`, since only a build loads. Projects aren't plugins, so they're left out.
pub fn find(arena: std.mem.Allocator, io: std.Io, folders: []const []const u8) !Found {
    if (core_files.around) |a| a.begin();
    defer if (core_files.around) |a| a.end();
    var copies: std.ArrayList(Copy) = .empty;
    var problems: std.ArrayList(Problem) = .empty;
    for (folders) |folder| {
        if (!isDir(io, folder)) return error.FileNotFound;
        try search(arena, io, folder, folder, 0, &copies, &problems);
    }
    // Inside a copy of the same plugin means it's that one's build
    var kept: std.ArrayList(Copy) = .empty;
    for (copies.items) |c| {
        const outer = for (copies.items) |other| {
            if (other.dir.ptr != c.dir.ptr and std.mem.eql(u8, other.id, c.id) and inside(other.dir, c.dir)) break true;
        } else false;
        if (!outer) try kept.append(arena, c);
    }
    return .{ .copies = kept.items, .problems = problems.items };
}

fn search(arena: std.mem.Allocator, io: std.Io, folder: []const u8, path: []const u8, depth: usize, copies: *std.ArrayList(Copy), problems: *std.ArrayList(Problem)) !void {
    if (readManifest(arena, io, path)) |m| {
        if (m.kind != .project) try copies.append(arena, .{ .id = m.id, .dir = path, .built_ms = builtAt(io, path), .folder = folder });
    } else |err| if (err != error.NoManifest) try problems.append(arena, .{ .dir = path, .err = err });
    if (depth == max_depth) return;
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory or isSkipped(e.name)) continue;
        try search(arena, io, folder, try std.fs.path.join(arena, &.{ path, e.name }), depth + 1, copies, problems);
    }
}

fn isSkipped(name: []const u8) bool {
    for (skipped) |s| if (std.ascii.eqlIgnoreCase(name, s)) return true;
    return false;
}

/// Whether a path below a dev folder goes through a folder searches skip, like a build cache.
pub fn isSkippedPath(path: []const u8) bool {
    var parts = std.mem.tokenizeAny(u8, path, "\\/");
    while (parts.next()) |part| if (isSkipped(part)) return true;
    return false;
}

/// Whether `child` is below `parent`.
fn inside(child: []const u8, parent: []const u8) bool {
    const p = trim(parent);
    return child.len > p.len and std.ascii.eqlIgnoreCase(child[0..p.len], p) and (child[p.len] == '\\' or child[p.len] == '/');
}

/// When the newest file in `path` changed, in milliseconds since 1970, like a build finishing. 0 if it can't be read.
pub fn builtAt(io: std.Io, path: []const u8) i64 {
    var dir = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch return 0;
    defer dir.close(io);
    var newest: i64 = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        const st = dir.statFile(io, e.name, .{}) catch continue;
        newest = @max(newest, st.mtime.toMilliseconds());
    }
    return newest;
}

const Read = struct { id: []const u8, kind: @FieldType(manifest.Manifest, "kind") };

fn readManifest(arena: std.mem.Allocator, io: std.Io, folder: []const u8) !Read {
    const path = try std.fs.path.join(arena, &.{ folder, manifest.file_name });
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 10)) catch |err| switch (err) {
        error.FileNotFound => return error.NoManifest,
        else => return err,
    };
    const m = manifest.parse(arena, text, null) catch return error.BadManifest;
    return .{ .id = m.id, .kind = m.kind };
}

// Which copy each plugin uses

/// Which of a plugin's copies loads.
pub const Use = union(enum) {
    installed,
    /// Its newest dev build, or the installed one without any. What's used when nothing's chosen.
    newest,
    /// That dev build, or its newest if that one's gone.
    folder: []const u8,

    pub fn parse(t: []const u8) Use {
        if (std.mem.eql(u8, t, "installed")) return .installed;
        if (t.len == 0 or std.mem.eql(u8, t, "dev")) return .newest;
        return .{ .folder = t };
    }

    pub fn text(u: Use) []const u8 {
        return switch (u) {
            .installed => "installed",
            .newest => "dev",
            .folder => |f| f,
        };
    }
};

pub const Choice = struct { id: []const u8, use: []const u8 };

pub fn choicesPathAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(path) orelse return allocator.dupe(u8, copies_file_name);
    return std.fs.path.join(allocator, &.{ dir, copies_file_name });
}

pub fn loadChoices(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const Choice {
    const choices_path = try choicesPathAlloc(arena, path);
    const source = std.Io.Dir.cwd().readFileAllocOptions(io, choices_path, arena, .limited(1 << 20), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice([]const Choice, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = &diagnostics }) catch {
        @import("log.zig").scoped(.wraith_core).err("{f}", .{diagnostics.fmt(choices_path)});
        return error.InvalidDevPlugins;
    };
}

pub fn useOf(choices: []const Choice, id: []const u8) Use {
    for (choices) |c| if (std.mem.eql(u8, c.id, id)) return .parse(c.use);
    return .newest;
}

/// Which copy `id` uses. `.newest` is the default, so it isn't kept.
pub fn setUse(arena: std.mem.Allocator, io: std.Io, path: []const u8, id: []const u8, use: Use) !void {
    const old = try loadChoices(arena, io, path);
    var out: std.ArrayList(Choice) = .empty;
    for (old) |c| if (!std.mem.eql(u8, c.id, id)) try out.append(arena, c);
    if (use != .newest) try out.append(arena, .{ .id = id, .use = use.text() });
    var text: std.Io.Writer.Allocating = .init(arena);
    try std.zon.stringify.serialize(out.items, .{}, &text.writer);
    try text.writer.writeByte('\n');
    const choices_path = try choicesPathAlloc(arena, path);
    if (std.fs.path.dirname(choices_path)) |dir| try std.Io.Dir.cwd().createDirPath(io, dir);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = choices_path, .data = text.written() });
}

/// The dev build of `id` that `use` loads, or null for the installed one.
pub fn pick(copies: []const Copy, id: []const u8, use: Use) ?*const Copy {
    if (use == .installed) return null;
    var newest: ?*const Copy = null;
    for (copies) |*c| {
        if (!std.mem.eql(u8, c.id, id)) continue;
        if (use == .folder and std.ascii.eqlIgnoreCase(trim(c.dir), trim(use.folder))) return c;
        if (newest == null or c.built_ms > newest.?.built_ms) newest = c;
    }
    return newest;
}

/// Sets `picked` on each plugin's copy that loads.
pub fn markPicked(copies: []Copy, choices: []const Choice) void {
    for (copies) |*c| {
        const used = pick(copies, c.id, useOf(choices, c.id)) orelse continue;
        c.picked = used == c;
    }
}

/// Every plugin found in `folders` once, with the dev build it loads, leaving out those using their
/// installed copy. What the loader loads from.
pub fn chosen(arena: std.mem.Allocator, found: Found, choices: []const Choice) ![]const Copy {
    var out: std.ArrayList(Copy) = .empty;
    for (found.copies) |c| {
        const already = for (out.items) |o| {
            if (std.mem.eql(u8, o.id, c.id)) break true;
        } else false;
        if (already) continue;
        const copy = pick(found.copies, c.id, useOf(choices, c.id)) orelse continue;
        try out.append(arena, copy.*);
    }
    return out.items;
}

/// Why `nameOf` failed, for people.
pub fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.NoManifest => "no wraith.json in it",
        error.BadManifest => "its wraith.json isn't right",
        error.BadId => "its wraith.json's id should be lowercase letters, digits, _ or -",
        error.FileNotFound => "it's not there",
        else => @errorName(err),
    };
}

/// Windows paths, so case and a trailing separator don't matter.
fn indexOf(folders: []const []const u8, folder: []const u8) ?usize {
    for (folders, 0..) |f, i| if (std.ascii.eqlIgnoreCase(trim(f), trim(folder))) return i;
    return null;
}

fn trim(p: []const u8) []const u8 {
    return std.mem.trimEnd(u8, p, "\\/");
}

/// A plugin a dev plugin's `devDepends` names, loaded from its build like a dev plugin.
pub const Followed = struct {
    name: []const u8,
    dir: []const u8,
    /// The plugin whose devDepends named it
    by: []const u8,
};

/// Where a build of a plugin's source folder is, by these names inside it, or the folder itself.
const build_folders = [_][]const u8{ "zig-out", "dist" };

/// Plugins reachable through `folders`' devDepends that aren't in `folders`, at their build folder if any.
pub fn followed(arena: std.mem.Allocator, io: std.Io, folders: []const []const u8) ![]const Followed {
    var names: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    for (folders) |f| {
        const name = nameOf(arena, io, f) catch continue;
        try names.append(arena, name);
        try dirs.append(arena, f);
    }
    var out: std.ArrayList(Followed) = .empty;
    var i: usize = 0;
    while (i < dirs.items.len) : (i += 1) {
        const by = names.items[i];
        const source = sourceOf(arena, io, dirs.items[i], by) orelse continue;
        const named = deps.listed(arena, io, source) catch continue;
        for (named.paths.map.keys(), named.paths.map.values()) |name, path| {
            if (isNamed(names.items, name)) continue;
            const folder = try deps.devFolder(arena, source, path);
            const dir = try builtIn(arena, io, folder, name) orelse continue;
            try names.append(arena, name);
            try dirs.append(arena, dir);
            try out.append(arena, .{ .name = name, .dir = dir, .by = by });
        }
    }
    return out.items;
}

/// `dir` if its wraith.json has devDepends, else the source folder it was built from.
fn sourceOf(arena: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ?[]const u8 {
    const own = deps.listed(arena, io, dir) catch return null;
    if (own.paths.map.count() > 0) return dir;
    const parent = std.fs.path.dirname(dir) orelse return null;
    const id = nameOf(arena, io, parent) catch return null;
    return if (std.mem.eql(u8, id, name)) parent else null;
}

/// `folder`'s build of `name`, or `folder` itself if it's not built elsewhere.
fn builtIn(arena: std.mem.Allocator, io: std.Io, folder: []const u8, name: []const u8) !?[]const u8 {
    for (build_folders) |sub| {
        const dir = try std.fs.path.join(arena, &.{ folder, sub });
        const id = nameOf(arena, io, dir) catch continue;
        if (std.mem.eql(u8, id, name)) return dir;
    }
    const id = nameOf(arena, io, folder) catch return null;
    return if (std.mem.eql(u8, id, name)) folder else null;
}

fn isNamed(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The id in the folder's `wraith.json`.
pub fn nameOf(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) ![]u8 {
    var dir = try std.Io.Dir.openDirAbsolute(io, folder, .{});
    dir.close(io);
    const path = try std.fs.path.join(allocator, &.{ folder, manifest.file_name });
    defer allocator.free(path);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 << 10)) catch |err| switch (err) {
        error.FileNotFound => return error.NoManifest,
        else => return err,
    };
    defer allocator.free(text);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const m = try manifest.parse(arena.allocator(), text, null);
    return allocator.dupe(u8, m.id);
}

const tests = struct {
    const testing = std.testing;

    test "devDepends of dev plugins are followed to their builds" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        const files = [_][2][]const u8{
            // The game plugin's source, and its build without devDepends, which is what's added
            .{
                "games/kai/wraith.json",
                \\{ "id": "kai", "provider": "native", "depends": ["posing"], "devDepends": { "posing": "../../libs/posing/wraith.json" } }
            },
            .{
                "games/kai/zig-out/wraith.json",
                \\{ "id": "kai", "provider": "native", "depends": ["posing"] }
            },
            // Posing's build, and its own devDepends on camera, built to dist
            .{
                "libs/posing/wraith.json",
                \\{ "id": "posing", "provider": "native", "depends": ["camera"], "devDepends": { "camera": "../camera" } }
            },
            .{
                "libs/posing/zig-out/wraith.json",
                \\{ "id": "posing", "provider": "native" }
            },
            .{
                "libs/camera/wraith.json",
                \\{ "id": "camera", "provider": "native" }
            },
            .{
                "libs/camera/dist/wraith.json",
                \\{ "id": "camera", "provider": "native" }
            },
        };
        for (files) |f| {
            try tmp.dir.createDirPath(io, std.fs.path.dirname(f[0]).?);
            try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        }
        const kai = try std.fs.path.join(a, &.{ root, "games", "kai", "zig-out" });
        const found = try followed(a, io, &.{kai});
        try testing.expectEqual(2, found.len);
        try testing.expectEqualStrings("posing", found[0].name);
        try testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "libs", "posing", "zig-out" }), found[0].dir);
        try testing.expectEqualStrings("kai", found[0].by);
        try testing.expectEqualStrings("camera", found[1].name);
        try testing.expectEqualStrings(try std.fs.path.join(a, &.{ root, "libs", "camera", "dist" }), found[1].dir);
        try testing.expectEqualStrings("posing", found[1].by);

        // One that's already a dev plugin isn't found again
        const posing = try std.fs.path.join(a, &.{ root, "libs", "posing", "zig-out" });
        const again = try followed(a, io, &.{ kai, posing });
        try testing.expectEqual(1, again.len);
        try testing.expectEqualStrings("camera", again[0].name);
    }

    test "add and remove folders" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
        const path = try std.fs.path.join(a, &.{ root, "settings", file_name });

        try testing.expectEqual(0, (try load(a, testing.io, path)).len);
        try testing.expect(try add(a, testing.io, path, "D:\\kai\\dist"));
        try testing.expect(try add(a, testing.io, path, "D:\\other"));
        try testing.expect(!try add(a, testing.io, path, "d:\\KAI\\dist\\"));
        try testing.expect(try remove(a, testing.io, path, "D:\\Kai\\Dist"));
        try testing.expect(!try remove(a, testing.io, path, "D:\\kai\\dist"));
        const left = try load(a, testing.io, path);
        try testing.expectEqual(1, left.len);
        try testing.expectEqualStrings("D:\\other", left[0]);
    }

    fn writePlugin(dir: std.Io.Dir, sub: []const u8, id: []const u8) !void {
        const io = testing.io;
        try dir.createDirPath(io, sub);
        var buf: [256]u8 = undefined;
        const at = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ sub, manifest.file_name });
        var text: [128]u8 = undefined;
        try dir.writeFile(io, .{ .sub_path = at, .data = try std.fmt.bufPrint(&text, "{{ \"id\": \"{s}\", \"provider\": \"native\" }}", .{id}) });
    }

    test "a folder's plugins switched to their installed copies and back, and an older Wraith's off list" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try writePlugin(tmp.dir, "kai", "kai");
        try tmp.dir.createDirPath(io, "other");
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        const path = try std.fs.path.join(a, &.{ root, "settings", file_name });
        const kai = try std.fs.path.join(a, &.{ root, "kai" });
        const other = try std.fs.path.join(a, &.{ root, "other" });
        const gone = try std.fs.path.join(a, &.{ root, "gone" });
        for ([_][]const u8{ kai, other, gone }) |f| _ = try add(a, io, path, f);

        // Off has its plugin use the installed copy, but the folder stays
        try testing.expect(try setOn(a, io, path, kai, false));
        try testing.expectEqual(Use.installed, useOf(try loadChoices(a, io, path), "kai"));
        try testing.expect(!try setOn(a, io, path, other, false));
        const listed = try list(a, io, path);
        try testing.expectEqual(3, listed.len);
        try testing.expectEqualStrings("kai", listed[0].name.?);
        try testing.expect(!listed[0].copies[0].picked);
        try testing.expectEqual(error.NoManifest, listed[1].problem.?);
        try testing.expectEqual(error.FileNotFound, listed[2].problem.?);
        try testing.expect(try setOn(a, io, path, kai, true));
        try testing.expect(useOf(try loadChoices(a, io, path), "kai") == .newest);

        // An older Wraith's switched off folder comes back on, using the installed copy
        _ = try remove(a, io, path, kai);
        try save(a, io, try offPathAlloc(a, path), &.{kai});
        try testing.expect(try migrate(a, io, path));
        try testing.expect(indexOf(try load(a, io, path), kai) != null);
        try testing.expectEqual(0, (try loadOff(a, io, path)).len);
        try testing.expectEqual(Use.installed, useOf(try loadChoices(a, io, path), "kai"));

        try testing.expect(try prune(a, io, path));
        try testing.expectEqual(2, (try list(a, io, path)).len);
    }

    test "searched for builds: a source folder gives way to its build, and the newest or chosen one loads" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        // A source folder with two builds, another plugin, and one in what's skipped
        try writePlugin(tmp.dir, "kai", "kai");
        try writePlugin(tmp.dir, "kai/zig-out/plugins/kai", "kai");
        try writePlugin(tmp.dir, "kai/dist", "kai");
        try writePlugin(tmp.dir, "games/mira", "mira");
        try writePlugin(tmp.dir, "games/mira/node_modules/dep", "dep");
        try tmp.dir.createDirPath(io, "broken");
        try tmp.dir.writeFile(io, .{ .sub_path = "broken/" ++ manifest.file_name, .data = "{ not json" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", a);
        const path = try std.fs.path.join(a, &.{ root, "settings", file_name });

        const found = try find(a, io, &.{root});
        try testing.expectEqual(3, found.copies.len);
        try testing.expectEqual(1, found.problems.len);
        for (found.copies) |c| try testing.expect(!std.mem.endsWith(u8, c.dir, "kai") or std.mem.indexOf(u8, c.dir, "zig-out") != null);

        // Newest by default, unless one's chosen, and none for the installed copy
        const copies = try a.dupe(Copy, found.copies);
        for (copies) |*c| if (std.mem.indexOf(u8, c.dir, "dist") != null) {
            c.built_ms = 2;
        } else {
            c.built_ms = 1;
        };
        try testing.expect(std.mem.indexOf(u8, pick(copies, "kai", .newest).?.dir, "dist") != null);
        const zig_out = try std.fs.path.join(a, &.{ root, "kai", "zig-out", "plugins", "kai" });
        try setUse(a, io, path, "kai", .{ .folder = zig_out });
        const choices = try loadChoices(a, io, path);
        try testing.expectEqualStrings(zig_out, pick(copies, "kai", useOf(choices, "kai")).?.dir);
        try testing.expectEqual(null, pick(copies, "kai", .installed));
        markPicked(copies, choices);
        var picked: usize = 0;
        for (copies) |c| picked += @intFromBool(c.picked);
        try testing.expectEqual(2, picked);
        try testing.expectEqual(2, (try chosen(a, .{ .copies = copies }, choices)).len);
    }

    test "folder plugin name" {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const a = testing.allocator;
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
        defer a.free(root);
        try testing.expectError(error.NoManifest, nameOf(a, testing.io, root));
        try tmp.dir.writeFile(testing.io, .{ .sub_path = manifest.file_name, .data = "{ \"id\": \"kai\", \"provider\": \"native\" }" });
        const name = try nameOf(a, testing.io, root);
        defer a.free(name);
        try testing.expectEqualStrings("kai", name);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = manifest.file_name, .data = "{ \"id\": \"Not OK\" }" });
        try testing.expectError(error.BadId, nameOf(a, testing.io, root));
    }
};

test {
    _ = tests;
}
