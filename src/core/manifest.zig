//! A package's `wraith.json` manifest. Schema: https://hub.wraith.io/schema/v1/wraith.json.

const std = @import("std");

const Arch = @import("arch.zig").Arch;

pub const file_name = "wraith.json";
/// What editors check it against, the hub's.
pub const schema_url = "https://hub.wraith.io/schema/v1/wraith.json";

/// A game a package is for. Any of its ids or exes will do.
pub const Game = struct {
    /// What the package calls it, like `cs3`. Needed to tell its games apart.
    name: ?[]const u8 = null,
    /// Its namespace in the package's schema family, like `Cs3`.
    schema: ?[]const u8 = null,
    /// Wraith's ids for it, like ffxiv or steam-1245620.
    ids: []const []const u8 = &.{},
    /// Exe names, like kai.exe, for copies Wraith has no id for.
    exes: []const []const u8 = &.{},
    /// Copies it was tested on: store builds like steam:18234455, or exes' SHA-512s like sha512:AB12...,
    /// which work for any store or a local copy.
    tested: []const []const u8 = &.{},
    /// Its own kind of code, like x86 for a 32-bit game.
    arch: ?Arch = null,
    /// What the package gives this game, instead of its `provides`.
    provides: ?[]const []const u8 = null,
    /// What it needs in this game only, as well as its `depends`, like `fdk` for one engine's games.
    depends: []const []const u8 = &.{},

    pub fn matches(self: Game, here: Here) bool {
        return self.matchesId(here) or self.matchesExe(here);
    }

    pub fn matchesId(self: Game, here: Here) bool {
        if (here.id) |have| for (self.ids) |want| if (std.mem.eql(u8, want, have)) return true;
        for (here.also) |have| for (self.ids) |want| if (std.mem.eql(u8, want, have)) return true;
        return false;
    }

    pub fn matchesExe(self: Game, here: Here) bool {
        if (here.exe) |have| for (self.exes) |want| if (std.ascii.eqlIgnoreCase(want, std.fs.path.basename(have))) return true;
        return false;
    }

    /// Whether it was tested on this copy. Null if it lists nothing to tell by.
    pub fn testedOn(self: Game, copy: Copy) ?bool {
        const hash_prefix = "sha512:";
        var any = false;
        const store = if (copy.build) |b| b[0 .. std.mem.indexOfScalar(u8, b, ':') orelse b.len] else null;
        for (self.tested) |t| {
            if (std.mem.startsWith(u8, t, hash_prefix)) {
                const have = copy.sha512 orelse continue;
                if (std.ascii.eqlIgnoreCase(t[hash_prefix.len..], have)) return true;
                any = true;
            } else if (copy.build) |build| {
                if (std.mem.eql(u8, t, build)) return true;
                if (t.len > store.?.len and t[store.?.len] == ':' and std.mem.startsWith(u8, t, store.?)) any = true;
            }
        }
        return if (any) false else null;
    }
};

/// The builds a package needs for `games`: the one arch they all say, else both. Null is both.
pub fn archesFor(games: []const Game) ?Arch {
    if (games.len == 0) return null;
    const first = games[0].arch orelse return null;
    for (games[1..]) |g| if (g.arch != first) return null;
    return first;
}

/// One copy of a game, to check against what a package was tested on.
pub const Copy = struct {
    /// Like steam:18234455.
    build: ?[]const u8 = null,
    /// The exe's SHA-512, in hex.
    sha512: ?[]const u8 = null,
};

/// The game Wraith's in.
pub const Here = struct {
    id: ?[]const u8 = null,
    /// Its other ids the hub knows, like its Steam one in an Epic copy.
    also: []const []const u8 = &.{},
    exe: ?[]const u8 = null,
    /// Like `unity`, from the files beside its exe.
    game_engine: ?[]const u8 = null,
    /// Like `IL2CPP`.
    game_engine_variant: ?[]const u8 = null,
};

/// Which of `games` Wraith's in: by id first, then by exe, since exes can be shared.
pub fn gameIn(games: []const Game, here: Here) ?*const Game {
    for (games) |*g| if (g.matchesId(here)) return g;
    for (games) |*g| if (g.matchesExe(here)) return g;
    return null;
}

/// Every game made with a game engine (not script or hook engines). Written as its id, like `"unity"`,
/// or with variants, like `{ "id": "unity", "variants": ["IL2CPP"] }`.
pub const Engine = struct {
    /// Like `unity`, the way Wraith names them.
    id: []const u8 = "",
    /// Like `IL2CPP`. Empty means any.
    variants: []const []const u8 = &.{},

    const Written = struct {
        id: []const u8,
        variants: []const []const u8 = &.{},
    };

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!Engine {
        const value = try std.json.innerParse(std.json.Value, a, source, options);
        return jsonParseFromValue(a, value, options);
    }

    pub fn jsonParseFromValue(a: std.mem.Allocator, value: std.json.Value, options: std.json.ParseOptions) std.json.ParseFromValueError!Engine {
        if (value == .string) return .{ .id = value.string };
        const w = try std.json.innerParseFromValue(Written, a, value, options);
        return .{ .id = w.id, .variants = w.variants };
    }

    pub fn jsonStringify(self: Engine, jw: anytype) !void {
        if (self.variants.len == 0) return jw.write(self.id);
        try jw.write(Written{ .id = self.id, .variants = self.variants });
    }

    /// By the engine Wraith found from the game's files.
    pub fn matches(self: Engine, here: Here) bool {
        const have = here.game_engine orelse return false;
        if (!std.ascii.eqlIgnoreCase(self.id, have)) return false;
        if (self.variants.len == 0) return true;
        const variant = here.game_engine_variant orelse return false;
        for (self.variants) |v| if (std.ascii.eqlIgnoreCase(v, variant)) return true;
        return false;
    }
};

pub const Kind = enum { plugin, project };

/// What a `cs` plugin does about .NET when no CoreCLR is running yet.
pub const ClrMode = enum {
    /// Joins the game's CoreCLR, else starts the installed .NET.
    load,
    /// Never starts one. It starts once one's running, like a mod loader's that comes later.
    wait,
    /// Only runs where one's running already as it loads, else it isn't loaded.
    provided,
};

/// Wraith's API version; bumped when packages need updating. Packages declare theirs in `apiVersion`.
pub const api_version: u32 = 1;
/// The oldest `apiVersion` this Wraith still loads.
pub const min_api_version: u32 = 1;

/// Whether this Wraith loads a package made for `apiVersion`.
pub const ApiFit = enum {
    yes,
    /// It doesn't say, or it's for an older API. It needs updating by its author.
    outdated,
    /// It's for a newer Wraith.
    newer,

    pub fn of(version: ?u32) ApiFit {
        const v = version orelse return .outdated;
        if (v < min_api_version) return .outdated;
        if (v > api_version) return .newer;
        return .yes;
    }
};

/// What a plugin does beyond the game, declared so whoever installs it can see. Wraith's own APIs refuse
/// what isn't declared. Native code could go around them, so the hub's review covers that.
pub const Permissions = struct {
    /// Hosts it talks to, like `example.com`, or `*` for any.
    net: []const []const u8 = &.{},
    /// Reads or writes files outside its own folder and the game's.
    files: bool = false,
    /// Starts programs, or loads native libraries.
    clipboard: bool = false,
    /// Takes screenshots or records the screen.
    capture: bool = false,

    /// Whether `host` is one it said, ignoring case. `*` is any.
    pub fn allowsHost(self: Permissions, host: []const u8) bool {
        for (self.net) |h| if (std.mem.eql(u8, h, "*") or std.ascii.eqlIgnoreCase(h, host)) return true;
        return false;
    }
};

pub const Manifest = struct {
    id: []const u8 = "",
    kind: Kind = .plugin,
    version: ?[]const u8 = null,
    /// The version of Wraith's API it's made for, see `api_version`. Without it, it won't load.
    apiVersion: ?u32 = null,
    title: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    description: ?[]const u8 = null,
    author: ?[]const u8 = null,
    license: ?[]const u8 = null,
    homepage: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    icon: ?[]const u8 = null,
    images: []const []const u8 = &.{},
    wraith: ?[]const u8 = null,
    /// The games it's for. With `engine`, games known to be made with it, for ones its files don't give away.
    games: []const Game = &.{},
    /// Every game made with it too, which Wraith tells from the game's files.
    engine: ?Engine = null,
    provider: ?[]const u8 = null,
    /// For `cs` plugins, see `ClrMode`.
    clrMode: ClrMode = .load,
    autoLoad: bool = true,
    library: bool = false,
    depends: []const []const u8 = &.{},
    /// Plugins it stands in for in its games, like `unity`, which aren't loaded there while it's on.
    supersedes: []const []const u8 = &.{},
    /// Features from the hub's list it gives the games it's for, like `posing`.
    provides: []const []const u8 = &.{},
    /// Local paths for `depends` entries you're working on. Stripped from packages.
    devDepends: std.json.ArrayHashMap([]const u8) = .{},
    /// Markdown file used as `description`; inlined when packaged.
    descriptionFile: ?[]const u8 = null,
    permissions: Permissions = .{},

    /// For any game at all.
    pub fn anyGame(self: Manifest) bool {
        return self.games.len == 0 and self.engine == null;
    }

    pub fn isFor(self: Manifest, here: Here) bool {
        if (self.anyGame()) return true;
        if (gameIn(self.games, here) != null) return true;
        return if (self.engine) |e| e.matches(here) else false;
    }

    /// The game it lists that Wraith's in.
    pub fn gameHere(self: Manifest, here: Here) ?*const Game {
        return gameIn(self.games, here);
    }

    /// What it needs in the game Wraith's in: its `depends`, then that game's. In `gpa`.
    pub fn dependsHere(self: Manifest, gpa: std.mem.Allocator, here: Here) error{OutOfMemory}![]const []const u8 {
        const game = self.gameHere(here) orelse return gpa.dupe([]const u8, self.depends);
        return joinDepends(gpa, self.depends, &.{game.*});
    }

    /// What it needs in any of its games, for installing and building. In `gpa`.
    pub fn allDepends(self: Manifest, gpa: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        return joinDepends(gpa, self.depends, self.games);
    }

    /// `top`, then each game's that's not there already by name.
    fn joinDepends(gpa: std.mem.Allocator, top: []const []const u8, games: []const Game) error{OutOfMemory}![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer out.deinit(gpa);
        try out.appendSlice(gpa, top);
        for (games) |g| for (g.depends) |d| {
            const name = Dependency.parse(d).name;
            const seen = for (out.items) |o| {
                if (std.mem.eql(u8, Dependency.parse(o).name, name)) break true;
            } else false;
            if (!seen) try out.append(gpa, d);
        };
        return out.toOwnedSlice(gpa);
    }

    /// What it gives the game Wraith's in: that game's own list, else its `provides`.
    pub fn providesHere(self: Manifest, here: Here) []const []const u8 {
        if (self.gameHere(here)) |g| if (g.provides) |p| return p;
        return self.provides;
    }

    /// The builds it needs, see `archesFor`. Null is both.
    pub fn arch(self: Manifest) ?Arch {
        return archesFor(self.games);
    }

    pub fn runsOn(self: Manifest, version: []const u8) bool {
        return satisfies(version, self.wraith orelse return true);
    }

    pub fn apiFit(self: Manifest) ApiFit {
        return .of(self.apiVersion);
    }

    /// As the file, with the schema first and what's empty or a default left out.
    pub fn write(self: Manifest, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const Out = struct {
            @"$schema": []const u8 = schema_url,
            id: []const u8,
            kind: Kind,
            version: ?[]const u8 = null,
            apiVersion: ?u32 = null,
            title: ?[]const u8 = null,
            summary: ?[]const u8 = null,
            description: ?[]const u8 = null,
            author: ?[]const u8 = null,
            license: ?[]const u8 = null,
            homepage: ?[]const u8 = null,
            repo: ?[]const u8 = null,
            tags: ?[]const []const u8 = null,
            icon: ?[]const u8 = null,
            images: ?[]const []const u8 = null,
            wraith: ?[]const u8 = null,
            games: ?[]const OutGame = null,
            engine: ?Engine = null,
            provider: ?[]const u8 = null,
            clrMode: ?ClrMode = null,
            autoLoad: ?bool = null,
            library: ?bool = null,
            depends: ?[]const []const u8 = null,
            supersedes: ?[]const []const u8 = null,
            provides: ?[]const []const u8 = null,
            devDepends: ?std.json.ArrayHashMap([]const u8) = null,
            descriptionFile: ?[]const u8 = null,
        };
        var games_buf: [max_games]OutGame = undefined;
        const out: Out = .{
            .id = self.id,
            .kind = self.kind,
            .version = text(self.version),
            .apiVersion = self.apiVersion,
            .title = text(self.title),
            .summary = text(self.summary),
            .description = text(self.description),
            .author = text(self.author),
            .license = text(self.license),
            .homepage = text(self.homepage),
            .repo = text(self.repo),
            .tags = list(self.tags),
            .icon = text(self.icon),
            .images = list(self.images),
            .wraith = text(self.wraith),
            .games = try outGames(&games_buf, self.games),
            .engine = self.engine,
            .provider = text(self.provider),
            .clrMode = if (self.clrMode == .load) null else self.clrMode,
            .autoLoad = if (self.autoLoad) null else false,
            .library = if (self.library) true else null,
            .depends = list(self.depends),
            .supersedes = list(self.supersedes),
            .provides = list(self.provides),
            .devDepends = if (self.devDepends.map.count() > 0) self.devDepends else null,
            .descriptionFile = text(self.descriptionFile),
        };
        try std.json.Stringify.value(out, .{ .whitespace = .indent_2, .emit_null_optional_fields = false }, w);
        try w.writeByte('\n');
    }

    /// A game as written, with what's empty left out.
    const OutGame = struct {
        name: ?[]const u8 = null,
        schema: ?[]const u8 = null,
        ids: ?[]const []const u8 = null,
        exes: ?[]const []const u8 = null,
        tested: ?[]const []const u8 = null,
        arch: ?Arch = null,
        provides: ?[]const []const u8 = null,
        depends: ?[]const []const u8 = null,
    };

    /// Most games a manifest writes.
    const max_games = 256;

    fn outGames(buf: *[max_games]OutGame, games: []const Game) std.Io.Writer.Error!?[]const OutGame {
        if (games.len == 0) return null;
        if (games.len > buf.len) return error.WriteFailed;
        for (games, buf[0..games.len]) |g, *o| o.* = .{
            .name = text(g.name),
            .schema = text(g.schema),
            .ids = list(g.ids),
            .exes = list(g.exes),
            .tested = list(g.tested),
            .arch = g.arch,
            .provides = g.provides,
            .depends = list(g.depends),
        };
        return buf[0..games.len];
    }

    /// `write`, in `gpa`.
    pub fn toJson(self: Manifest, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        self.write(&out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }

    fn text(s: ?[]const u8) ?[]const u8 {
        const t = s orelse return null;
        return if (t.len > 0) t else null;
    }

    fn list(l: []const []const u8) ?[]const []const u8 {
        return if (l.len > 0) l else null;
    }
};

/// Only releases get a real one.
pub const dev_version = "0.0.0";

/// Dev builds always are, so they load everything.
pub fn satisfies(have: []const u8, needs: []const u8) bool {
    return compareVersions(have, dev_version) == .eq or compareVersions(needs, have) != .gt;
}

/// One of `depends`, like `unity` or `unity@1.2`.
pub const Dependency = struct {
    name: []const u8,
    /// Null means any version.
    min: ?[]const u8 = null,

    pub fn parse(text: []const u8) Dependency {
        const at = std.mem.indexOfScalar(u8, text, '@') orelse return .{ .name = text };
        const min = text[at + 1 ..];
        return .{ .name = text[0..at], .min = if (min.len == 0) null else min };
    }

    /// Whether a plugin at `version` will do. No version counts as a dev build.
    pub fn fits(self: Dependency, version: []const u8) bool {
        return satisfies(if (version.len == 0) dev_version else version, self.min orelse return true);
    }
};

pub fn validId(id: []const u8) bool {
    if (id.len < 2 or id.len > 64) return false;
    if (!std.ascii.isLower(id[0]) and !std.ascii.isDigit(id[0])) return false;
    for (id) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    return true;
}

/// Room for any id's namespace, with the `_` a digit at the front gets.
pub const namespace_max = 65;

/// A plugin's schema namespace: its id in PascalCase, or `Plugin` if that's empty.
pub fn namespaceOf(buf: *[namespace_max]u8, id: []const u8) []const u8 {
    var n: usize = 0;
    var up = true;
    for (id) |c| {
        if (!std.ascii.isAlphanumeric(c)) {
            up = true;
            continue;
        }
        if (n == 0 and std.ascii.isDigit(c)) {
            buf[0] = '_';
            n = 1;
        }
        if (n == buf.len) break;
        buf[n] = if (up) std.ascii.toUpper(c) else c;
        n += 1;
        up = false;
    }
    if (n == 0) return "Plugin";
    return buf[0..n];
}

test "a plugin's namespace is its id in PascalCase" {
    var buf: [namespace_max]u8 = undefined;
    try std.testing.expectEqualStrings("TrailsHorizon", namespaceOf(&buf, "trails_horizon"));
    try std.testing.expectEqualStrings("QualityOfLife", namespaceOf(&buf, "quality-of-life"));
    try std.testing.expectEqualStrings("_7thDragon", namespaceOf(&buf, "7th_dragon"));
}

/// Like `camera` or `quality-of-life`: lowercase letters, digits and `-`, up to 24.
pub fn validTag(tag: []const u8) bool {
    if (tag.len == 0 or tag.len > 24 or tag[0] == '-') return false;
    for (tag) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '-') return false;
    return true;
}

/// A PNG, JPEG or WebP path in the package, `/`-separated with no `..`, as the hub requires.
pub fn validImage(path: []const u8) bool {
    if (path.len == 0 or path.len > 128 or path[0] == '/' or path[0] == '.') return false;
    if (std.mem.indexOf(u8, path, "..") != null) return false;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "_ ./-", c) == null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, "..")) return false;
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp" }) |ext| if (std.ascii.endsWithIgnoreCase(path, ext)) return true;
    return false;
}

/// What can run a plugin.
pub const providers = [_][]const u8{ "native", "clr", "js", "lua" };

fn validProvider(provider: []const u8) bool {
    for (providers) |p| if (std.mem.eql(u8, p, provider)) return true;
    return false;
}

pub const ParseError = error{ OutOfMemory, BadManifest, BadId };

pub const PackageError = error{ OutOfMemory, BadManifest, BothDescriptions, DescriptionFile };

/// Bytes of a description file. The hub takes up to 20000 characters.
const description_limit = 64 << 10;

/// The manifest as packaged: no `devDepends`, `descriptionFile` inlined, unknown fields kept.
/// Null if unchanged.
pub fn packaged(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, text: []const u8) PackageError!?[]u8 {
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, std.mem.trimStart(u8, text, "\xEF\xBB\xBF"), .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadManifest,
    };
    if (value != .object) return error.BadManifest;
    var changed = value.object.orderedRemove("devDepends");
    if (value.object.fetchOrderedRemove("descriptionFile")) |entry| {
        if (entry.value != .string) return error.BadManifest;
        if (value.object.contains("description")) return error.BothDescriptions;
        const markdown = dir.readFileAlloc(io, entry.value.string, arena, .limited(description_limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.DescriptionFile,
        };
        const trimmed = std.mem.trim(u8, std.mem.trimStart(u8, markdown, "\xEF\xBB\xBF"), " \t\r\n");
        try value.object.put(arena, "description", .{ .string = trimmed });
        changed = true;
    }
    if (!changed) return null;
    var out: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(value, .{ .whitespace = .indent_2 }, &out.writer) catch return error.OutOfMemory;
    out.writer.writeByte('\n') catch return error.OutOfMemory;
    return out.written();
}

/// Unknown fields are skipped, so newer manifests still load. The hub checks the rest.
pub fn parse(arena: std.mem.Allocator, text: []const u8, problem: ?*[]const u8) ParseError!Manifest {
    var diagnostics: std.json.Diagnostics = .{};
    var scanner: std.json.Scanner = .initCompleteInput(arena, std.mem.trimStart(u8, text, "\xEF\xBB\xBF"));
    scanner.enableDiagnostics(&diagnostics);
    const m = std.json.parseFromTokenSourceLeaky(Manifest, arena, &scanner, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (problem) |p| p.* = std.fmt.allocPrint(arena, "line {d}, column {d}: {t}", .{ diagnostics.getLine(), diagnostics.getColumn(), err }) catch "";
        return error.BadManifest;
    };
    if (!validId(m.id)) {
        if (problem) |p| p.* = std.fmt.allocPrint(arena, "its id \"{s}\" should be 2 to 64 lowercase letters, digits, _ or -", .{m.id}) catch "";
        return error.BadId;
    }
    for (m.games, 0..) |g, i| {
        if (g.ids.len == 0 and g.exes.len == 0) {
            if (problem) |p| p.* = "each of its games needs ids or exes. Leave games out for any game";
            return error.BadManifest;
        }
        const name = g.name orelse continue;
        for (m.games[0..i]) |o| if (o.name != null and std.mem.eql(u8, o.name.?, name)) {
            if (problem) |p| p.* = std.fmt.allocPrint(arena, "it has two games named {s}", .{name}) catch "";
            return error.BadManifest;
        };
    }

    if (m.kind == .plugin and !validProvider(m.provider orelse "")) {
        if (problem) |p| p.* = "its provider should be native for a DLL, like Zig or C# compiled with NativeAOT, or clr, js or lua";
        return error.BadManifest;
    }
    return m;
}

/// Like semver: numbers first, then a prerelease comes before its release. Junk parts count as 0.
pub fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    const ra = std.mem.indexOfScalar(u8, a, '-');
    const rb = std.mem.indexOfScalar(u8, b, '-');
    var ia = std.mem.splitScalar(u8, a[0 .. ra orelse a.len], '.');
    var ib = std.mem.splitScalar(u8, b[0 .. rb orelse b.len], '.');
    while (true) {
        const pa = ia.next();
        const pb = ib.next();
        if (pa == null and pb == null) break;
        const na = std.fmt.parseInt(u64, pa orelse "0", 10) catch 0;
        const nb = std.fmt.parseInt(u64, pb orelse "0", 10) catch 0;
        const order = std.math.order(na, nb);
        if (order != .eq) return order;
    }
    const pre_a = if (ra) |i| a[i + 1 ..] else return if (rb == null) .eq else .gt;
    const pre_b = if (rb) |i| b[i + 1 ..] else return .lt;
    var xa = std.mem.splitScalar(u8, pre_a, '.');
    var xb = std.mem.splitScalar(u8, pre_b, '.');
    while (true) {
        const pa = xa.next() orelse return if (xb.next() == null) .eq else .lt;
        const pb = xb.next() orelse return .gt;
        const na = std.fmt.parseInt(u64, pa, 10) catch null;
        const nb = std.fmt.parseInt(u64, pb, 10) catch null;
        const order: std.math.Order = if (na != null and nb != null)
            std.math.order(na.?, nb.?)
        else if (na != null)
            .lt
        else if (nb != null)
            .gt
        else
            std.mem.order(u8, pa, pb);
        if (order != .eq) return order;
    }
}

test "written as the file, read back the same" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made: Manifest = .{
        .id = "kai",
        .kind = .project,
        .version = "0.1.0",
        .apiVersion = api_version,
        .title = "Kai",
        .author = "",
        .games = &.{.{ .ids = &.{"steam-1"}, .exes = &.{"kai.exe"} }},
        .autoLoad = false,
    };
    const text = try made.toJson(a);
    try std.testing.expect(std.mem.startsWith(u8, text, "{\n  \"$schema\": \"" ++ schema_url ++ "\",\n  \"id\": \"kai\",\n  \"kind\": \"project\""));
    // Nothing empty or left as it is anyway
    for ([_][]const u8{ "author", "builds", "library", "tags" }) |left_out| try std.testing.expect(std.mem.indexOf(u8, text, left_out) == null);
    const back = try parse(a, text, null);
    try std.testing.expectEqual(.project, back.kind);
    try std.testing.expectEqual(api_version, back.apiVersion.?);
    try std.testing.expect(!back.autoLoad);
    try std.testing.expect(back.isFor(.{ .exe = "kai.exe" }));
}

test "manifest parsing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(),
        \\{
        \\    "id": "kai", "provider": "native", "kind": "plugin", "title": "Kai", "version": "1.0.0", "wraith": "0.2.0",
        \\    "games": [{ "ids": ["steam-3316940", "gog-1"], "exes": ["Kai.exe", "kai_dx12.exe"], "tested": ["steam:5"], "arch": "x64" }],
        \\    "autoLoad": false, "library": true, "from_the_future": 1
        \\}
    , null);
    try std.testing.expectEqualStrings("Kai", m.title.?);
    try std.testing.expect(!m.autoLoad);
    try std.testing.expect(m.library);
    try std.testing.expect(m.isFor(.{ .id = "steam-3316940" }));
    try std.testing.expect(m.isFor(.{ .id = "gog-1" }));
    try std.testing.expect(m.isFor(.{ .exe = "D:\\Games\\kai.EXE" }));
    try std.testing.expect(m.isFor(.{ .exe = "kai_dx12.exe" }));
    try std.testing.expect(!m.isFor(.{ .id = "steam-2", .exe = "other.exe" }));
    try std.testing.expectEqual(Arch.x64, m.arch().?);
    try std.testing.expect(m.runsOn("0.10.0"));
    try std.testing.expect(!m.runsOn("0.1.9"));

    const any: Manifest = .{};
    try std.testing.expect(any.isFor(.{}));
    try std.testing.expectEqual(null, any.arch());
    try std.testing.expect(any.runsOn("0.0.0"));
    try std.testing.expect(m.runsOn(dev_version));
}

test "only packages made for this API load" {
    try std.testing.expectEqual(.outdated, ApiFit.of(null));
    try std.testing.expectEqual(.outdated, ApiFit.of(min_api_version - 1));
    try std.testing.expectEqual(.yes, ApiFit.of(min_api_version));
    try std.testing.expectEqual(.yes, ApiFit.of(api_version));
    try std.testing.expectEqual(.newer, ApiFit.of(api_version + 1));
}

/// The hub's schema, kept in step by the hub's `npm run sync-schema`.
const schema_json = @embedFile("wraith.schema.json");

fn expectFieldsMatch(comptime T: type, properties: std.json.ObjectMap, comptime skip: []const []const u8) !void {
    const fields = @typeInfo(T).@"struct".field_names;
    inline for (fields) |name| {
        if (properties.get(name) == null) {
            std.debug.print("{s}.{s} isn't in wraith.schema.json\n", .{ @typeName(T), name });
            return error.NotInSchema;
        }
    }
    var it = properties.iterator();
    outer: while (it.next()) |entry| {
        inline for (fields) |name| if (std.mem.eql(u8, name, entry.key_ptr.*)) continue :outer;
        for (skip) |s| if (std.mem.eql(u8, s, entry.key_ptr.*)) continue :outer;
        std.debug.print("wraith.schema.json's {s} isn't in {s}\n", .{ entry.key_ptr.*, @typeName(T) });
        return error.NotInStruct;
    }
}

test "the manifest has every field the hub's schema has, and no others" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, schema_json, .{});
    defer parsed.deinit();
    const properties = parsed.value.object.get("properties").?.object;
    try expectFieldsMatch(Manifest, properties, &.{"$schema"});
    try expectFieldsMatch(Game, parsed.value.object.get("$defs").?.object.get("game").?.object.get("properties").?.object, &.{});
    const engine = properties.get("engine").?.object.get("oneOf").?.array.items[1].object.get("properties").?.object;
    try expectFieldsMatch(Engine, engine, &.{});
    try expectFieldsMatch(Permissions, properties.get("permissions").?.object.get("properties").?.object, &.{});
}

test "permissions say which hosts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(), "{ \"id\": \"kai\", \"provider\": \"native\", \"apiVersion\": 1, \"permissions\": { \"net\": [\"example.com\"], \"files\": true } }", null);
    try std.testing.expect(m.permissions.allowsHost("EXAMPLE.com"));
    try std.testing.expect(!m.permissions.allowsHost("example.org"));
    try std.testing.expect(m.permissions.files and !m.permissions.clipboard);
    try std.testing.expect((Permissions{ .net = &.{"*"} }).allowsHost("anything"));
}

test "bad manifests say why" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: []const u8 = "";
    try std.testing.expectError(error.BadManifest, parse(arena.allocator(), "{ \"id\": \"kai\", \"provider\": \"native\", \"games\": 3 }", &problem));
    try std.testing.expect(problem.len > 0);
    problem = "";
    try std.testing.expectError(error.BadManifest, parse(arena.allocator(), "{ \"id\": \"kai\", \"provider\": \"native\", \"games\": [{ \"tested\": [\"steam:1\"] }] }", &problem));
    try std.testing.expect(problem.len > 0);
    try std.testing.expectError(error.BadManifest, parse(arena.allocator(), "{ \"id\": \"kai\", \"provider\": \"native\", \"games\": [{ \"name\": \"a\", \"exes\": [\"a.exe\"] }, { \"name\": \"a\", \"exes\": [\"b.exe\"] }] }", &problem));
    try std.testing.expect(std.mem.indexOf(u8, problem, "two games named a") != null);
    try std.testing.expectError(error.BadId, parse(arena.allocator(), "{ \"id\": \"Kai Bones\" }", &problem));
    try std.testing.expectError(error.BadId, parse(arena.allocator(), "{}", null));
    // Plugins say what runs them
    try std.testing.expectError(error.BadManifest, parse(arena.allocator(), "{ \"id\": \"kai\" }", &problem));
    try std.testing.expect(std.mem.indexOf(u8, problem, "provider") != null);
    _ = try parse(arena.allocator(), "{ \"id\": \"kai\", \"kind\": \"project\" }", null);
    try std.testing.expectError(error.BadManifest, parse(arena.allocator(), "{ \"id\": \"kai\", \"provider\": \"cs\" }", null));
}

test "tags and pictures" {
    try std.testing.expect(validTag("camera"));
    try std.testing.expect(validTag("quality-of-life"));
    try std.testing.expect(!validTag("Camera"));
    try std.testing.expect(!validTag("-ui"));
    try std.testing.expect(!validTag("a much too long tag for the hub"));
    try std.testing.expect(validImage("icon.png"));
    try std.testing.expect(validImage("images/Main Menu.JPG"));
    try std.testing.expect(!validImage("icon.gif"));
    try std.testing.expect(!validImage("../icon.png"));
    try std.testing.expect(!validImage("images/../../icon.png"));
    try std.testing.expect(!validImage("/icon.png"));
    try std.testing.expect(!validImage("images\\icon.png"));
    try std.testing.expect(!validImage(".hidden.png"));
}

test "for every game of a game engine" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(),
        \\{ "id": "unity_tools", "provider": "native", "kind": "plugin", "engine": { "id": "unity", "variants": ["IL2CPP"] } }
    , null);
    try std.testing.expect(m.isFor(.{ .game_engine = "unity", .game_engine_variant = "il2cpp" }));
    try std.testing.expect(!m.isFor(.{ .game_engine = "unity", .game_engine_variant = "Mono" }));
    try std.testing.expect(!m.isFor(.{ .game_engine = "unreal" }));
    try std.testing.expect(!m.isFor(.{ .id = "steam-1" }));
    // Any variant without a list
    const any = try parse(arena.allocator(), "{ \"id\": \"unity\", \"provider\": \"native\", \"engine\": \"unity\" }", null);
    try std.testing.expect(any.isFor(.{ .game_engine = "unity" }));
    try std.testing.expect(!any.anyGame());
    // Written back the way it came
    try std.testing.expect(std.mem.indexOf(u8, try any.toJson(arena.allocator()), "\"engine\": \"unity\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, try m.toJson(arena.allocator()), "\"variants\": [") != null);
    // Games it lists, where their files don't say
    const listed = try parse(arena.allocator(),
        \\{ "id": "godot", "provider": "native", "kind": "plugin", "engine": "godot", "games": [{ "exes": ["kai.exe"] }, { "ids": ["steam-2"] }] }
    , null);
    try std.testing.expect(listed.isFor(.{ .exe = "C:\\Games\\Kai.exe" }));
    try std.testing.expect(listed.isFor(.{ .id = "steam-2" }));
    try std.testing.expect(listed.isFor(.{ .game_engine = "godot" }));
    try std.testing.expect(!listed.isFor(.{ .exe = "other.exe" }));
}

test "tested builds go by store" {
    const game: Game = .{ .ids = &.{"steam-1"}, .tested = &.{ "steam:5", "steam:6" } };
    try std.testing.expectEqual(true, game.testedOn(.{ .build = "steam:6" }));
    try std.testing.expectEqual(false, game.testedOn(.{ .build = "steam:7" }));
    try std.testing.expectEqual(null, game.testedOn(.{ .build = "gog:1" }));
    try std.testing.expectEqual(null, (Game{}).testedOn(.{ .build = "steam:5" }));
}

test "tested hashes work for any copy" {
    const game: Game = .{ .exes = &.{"kai.exe"}, .tested = &.{ "steam:5", "sha512:AB12" } };
    try std.testing.expectEqual(true, game.testedOn(.{ .sha512 = "ab12" }));
    try std.testing.expectEqual(true, game.testedOn(.{ .build = "gog:1", .sha512 = "ab12" }));
    try std.testing.expectEqual(false, game.testedOn(.{ .build = "gog:1", .sha512 = "cd34" }));
    try std.testing.expectEqual(true, game.testedOn(.{ .build = "steam:5", .sha512 = "cd34" }));
    try std.testing.expectEqual(null, (Game{ .tested = &.{"steam:5"} }).testedOn(.{ .sha512 = "cd34" }));
}

test "the builds a package needs, from its games" {
    try std.testing.expectEqual(null, archesFor(&.{}));
    try std.testing.expectEqual(Arch.x86, archesFor(&.{ .{ .arch = .x86 }, .{ .arch = .x86 } }).?);
    try std.testing.expectEqual(null, archesFor(&.{ .{ .arch = .x86 }, .{ .arch = .x64 } }));
    try std.testing.expectEqual(null, archesFor(&.{ .{ .arch = .x64 }, .{} }));
}

test "dependencies" {
    const any: Dependency = .parse("unity");
    try std.testing.expectEqualStrings("unity", any.name);
    try std.testing.expect(any.fits("0.1.0"));
    const min: Dependency = .parse("unity@1.2");
    try std.testing.expectEqualStrings("unity", min.name);
    try std.testing.expect(min.fits("1.2.0") and min.fits("1.10.0"));
    try std.testing.expect(!min.fits("1.1.9"));
    try std.testing.expect(min.fits(""));
}

test "a game's depends add to the plugin's, in that game only" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const m = try parse(a,
        \\{ "id": "trails", "provider": "native", "depends": ["base"], "games": [
        \\  { "name": "kai", "exes": ["kai.exe"], "depends": ["fdk@1.2"] },
        \\  { "name": "cs4", "exes": ["ed8_4.exe"], "depends": ["ed8", "base"] },
        \\  { "name": "other", "exes": ["other.exe"] }
        \\] }
    , null);
    const kai = try m.dependsHere(a, .{ .exe = "kai.exe" });
    try std.testing.expectEqual(2, kai.len);
    try std.testing.expectEqualStrings("base", kai[0]);
    try std.testing.expectEqualStrings("fdk@1.2", kai[1]);
    // Named again by a game, it's still the once
    try std.testing.expectEqual(2, (try m.dependsHere(a, .{ .exe = "ed8_4.exe" })).len);
    try std.testing.expectEqual(1, (try m.dependsHere(a, .{ .exe = "other.exe" })).len);
    try std.testing.expectEqual(1, (try m.dependsHere(a, .{ .exe = "elsewhere.exe" })).len);
    const all = try m.allDepends(a);
    try std.testing.expectEqual(3, all.len);
    try std.testing.expectEqualStrings("ed8", all[2]);
    // Written back out with its game
    const text = try m.toJson(a);
    try std.testing.expect(std.mem.indexOf(u8, text, "\"fdk@1.2\"") != null);
    try std.testing.expectEqualStrings("fdk@1.2", (try parse(a, text, null)).games[0].depends[0]);
}

test "devDepends is kept, but left out of packages" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{ "id": "kai", "provider": "native", "depends": ["freecam"], "devDepends": { "freecam": "../../libs/freecam" }, "from_the_future": [1] }
    ;
    const m = try parse(a, text, null);
    try std.testing.expectEqualStrings("../../libs/freecam", m.devDepends.map.get("freecam").?);
    try std.testing.expect(std.mem.indexOf(u8, try m.toJson(a), "\"devDepends\": {") != null);

    const here = std.Io.Dir.cwd();
    const packed_text = (try packaged(a, std.testing.io, here, text)).?;
    try std.testing.expect(std.mem.indexOf(u8, packed_text, "devDepends") == null);
    try std.testing.expect(std.mem.indexOf(u8, packed_text, "from_the_future") != null);
    try std.testing.expectEqualStrings("freecam", (try parse(a, packed_text, null)).depends[0]);
    try std.testing.expectEqual(null, try packaged(a, std.testing.io, here, packed_text));
}

test "a description file goes into packages as the description" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "about.md", .data = "\xEF\xBB\xBF# Camera\n\nFlies.\n\n" });

    const text =
        \\{ "id": "camera", "provider": "native", "descriptionFile": "about.md" }
    ;
    try std.testing.expectEqualStrings("about.md", (try parse(a, text, null)).descriptionFile.?);
    const m = try parse(a, (try packaged(a, io, tmp.dir, text)).?, null);
    try std.testing.expectEqualStrings("# Camera\n\nFlies.", m.description.?);
    try std.testing.expectEqual(null, m.descriptionFile);

    try std.testing.expectError(error.BothDescriptions, packaged(a, io, tmp.dir,
        \\{ "id": "camera", "provider": "native", "description": "Flies", "descriptionFile": "about.md" }
    ));
    try std.testing.expectError(error.DescriptionFile, packaged(a, io, tmp.dir,
        \\{ "id": "camera", "provider": "native", "descriptionFile": "gone.md" }
    ));
}

test "version comparing" {
    try std.testing.expectEqual(.gt, compareVersions("1.10.0", "1.9.9"));
    try std.testing.expectEqual(.eq, compareVersions("1.2", "1.2.0"));
    try std.testing.expectEqual(.lt, compareVersions("0.0.1", "0.1.0"));
    try std.testing.expectEqual(.lt, compareVersions("1.0.0-beta.2", "1.0.0"));
    try std.testing.expectEqual(.lt, compareVersions("1.0.0-beta.2", "1.0.0-beta.10"));
    try std.testing.expectEqual(.lt, compareVersions("1.0.0-alpha", "1.0.0-beta"));
    try std.testing.expectEqual(.gt, compareVersions("1.0.1-alpha", "1.0.0"));
}

test "each of a plugin's games by id first, then exe, with what it gives each" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const m = try parse(arena.allocator(),
        \\{ "id": "ed8", "provider": "native", "provides": ["camera", "posing"], "games": [
        \\  { "name": "cs1", "schema": "Cs1", "ids": ["steam-1"], "exes": ["ed8.exe"], "arch": "x86", "provides": ["camera"] },
        \\  { "name": "cs3", "schema": "Cs3", "ids": ["steam-3"], "exes": ["ed8.exe", "ed8_3_PC.exe"] }
        \\] }
    , null);
    try std.testing.expectEqualStrings("cs3", m.gameHere(.{ .id = "steam-3", .exe = "ed8.exe" }).?.name.?);
    try std.testing.expectEqualStrings("cs1", m.gameHere(.{ .exe = "ED8.EXE" }).?.name.?);
    try std.testing.expectEqual(Arch.x86, m.gameHere(.{ .id = "steam-1" }).?.arch.?);
    try std.testing.expectEqual(1, m.providesHere(.{ .id = "steam-1" }).len);
    try std.testing.expectEqual(2, m.providesHere(.{ .id = "steam-3" }).len);
    try std.testing.expect(!m.isFor(.{ .exe = "other.exe" }));
    const back = try parse(arena.allocator(), try m.toJson(arena.allocator()), null);
    try std.testing.expectEqualStrings("Cs1", back.games[0].schema.?);
    try std.testing.expectEqual(Arch.x86, back.games[0].arch.?);
}

test "a game's matched by its other ids the hub knows" {
    const game: Game = .{ .ids = &.{"steam-538680"} };
    try std.testing.expect(!game.matches(.{ .id = "epic-abc" }));
    try std.testing.expect(game.matches(.{ .id = "epic-abc", .also = &.{ "epic-abc", "steam-538680" } }));
}
