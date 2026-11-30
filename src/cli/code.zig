//! `wraith code`: finding things in a game's code on disk, for plugins' schemas, and naming Wraith's own.

const std = @import("std");
const coff = std.coff;

const core = @import("wraith_core");
const mem = @import("tuft_mem");

const insn = @import("tuft_arch").insn;
const schema_sigs = @import("tuft_schema").sigs;
const salamander_schema = @import("salamander_schema");

const ops = @import("ops.zig");
const cli = @import("args.zig");
const Project = @import("sdk/project.zig");

const log = core.log.scoped(.wraith_cli);

pub const usage =
    \\  code sig <exe> <address>...          the shortest unique signature for each address, like
    \\                                       Ghidra's: there, or at code that points to it (Rip)
    \\  code str <exe> <text>...             the code that uses each text, the function it's in,
    \\                                       and whether it's the only one, for [Str("...")]
    \\  code sym <dll> <offset>...           the function and line at each offset, from the dll's
    \\                                       PDB, like the stacks the workbench copies
    \\  code check [--schemas <dir>] [<exe>...]
    \\                                       every [Sig], [Str] and [VirtualTable] in the plugin's
    \\                                       schemas, against each exe: found once, or not. With no
    \\                                       exes, its wraith.json games' installed ones
;

const Sub = enum { sig, str, sym, check };

pub fn run(ctx: ops.Context, args: *cli.Args) !u8 {
    const word = args.next() orelse return cli.usageError(usage);
    const sub = std.meta.stringToEnum(Sub, word) orelse return cli.unexpected(word, usage);
    if (sub == .check) return check(ctx, args);
    const path = args.next() orelse return cli.usageError(usage);
    if (cli.isFlag(path)) return cli.unexpected(path, usage);
    const rest = args.rest();
    if (rest.len == 0) return cli.usageError(usage);

    var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const data = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .unlimited) catch |err| {
        log.err("Couldn't read {s}: {t}", .{ path, err });
        return 1;
    };
    return switch (sub) {
        .sig => sigs(a, path, data, rest),
        .str => texts(a, path, data, rest),
        .sym => symbols(ctx, a, path, data, rest),
        .check => unreachable,
    };
}

// check

fn check(ctx: ops.Context, args: *cli.Args) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var dir: []const u8 = "schemas";
    var exes: std.ArrayList([]const u8) = .empty;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--schemas")) {
            dir = args.next() orelse return cli.usageError(usage);
        } else if (cli.isFlag(arg)) {
            return cli.unexpected(arg, usage);
        } else try exes.append(a, arg);
    }
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, core.manifest.file_name, a, .limited(1 << 20)) catch "";
    const manifest: ?core.manifest.Manifest = if (text.len > 0) core.manifest.parse(a, text, null) catch null else null;
    const games = if (manifest) |m| m.games else &.{};
    if (exes.items.len == 0) {
        try installedExes(ctx, a, games, &exes);
        if (exes.items.len == 0) {
            log.err("Give the exes to check, or run it beside a wraith.json whose games are installed", .{});
            return 2;
        }
    }
    var failed = false;
    for (exes.items) |path| {
        const ok = checkExe(ctx, a, path, games, dir) catch |err| blk: {
            log.err("{s}: {t}", .{ path, err });
            break :blk false;
        };
        if (!ok) failed = true;
    }
    return if (failed) 1 else 0;
}

/// The exes of each game in `games` that's installed, by the names it lists.
fn installedExes(ctx: ops.Context, a: std.mem.Allocator, games: []const core.manifest.Game, out: *std.ArrayList([]const u8)) !void {
    if (games.len == 0) return;
    const found = ops.discover(ctx, a) catch return;
    for (found) |installed| {
        const game = core.manifest.gameIn(games, .{ .id = installed.id }) orelse continue;
        for (ops.executables(ctx, a, installed.dir, installed.store_exe) catch continue) |e| {
            const listed = game.exes.len == 0 or for (game.exes) |name| {
                if (std.ascii.eqlIgnoreCase(name, std.fs.path.basename(e.path))) break true;
            } else false;
            if (listed) try out.append(a, e.path);
        }
    }
}

/// What's looked for: a declaration's `[Sig]`, `[Str]` or `[VirtualTable]`.
const Wanted = struct {
    name: []const u8,
    which: []const u8,
    annotations: []const salamander_schema.Schema.Annotation,
};

/// Each of `path`'s finds, or why not. False if any failed.
fn checkExe(ctx: ops.Context, a: std.mem.Allocator, path: []const u8, games: []const core.manifest.Game, dir: []const u8) !bool {
    const data = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .unlimited);
    const image = Image.map(a, data) catch return error.NotAnExe;
    const code = image.code() orelse return error.NoCode;
    const datas = try image.dataSections(a);
    const mode = image.mode();
    const id: ?[]const u8 = if (ops.identify(ctx, a, path)) |g| g.id else |_| null;
    const game = core.manifest.gameIn(games, .{ .exe = path, .id = id });
    const exe_name = std.fs.path.basename(path);
    log.printLn("{s}  {t}{s}{s}", .{ exe_name, mode, if (game != null) "  " else "", if (game) |g| g.name orelse g.schema orelse "" else "" });
    if (game) |g| if (g.arch) |want| if ((want == .x86) != image.x86) log.printLn("  wraith.json says it's {t}", .{want});

    var project = try Project.load(ctx, a, .{ .pointer_size = if (image.x86) 4 else 8, .offline = true, .schemas = dir });
    const parsed = try project.all();
    const s = parsed.schema;
    const own = try std.fmt.allocPrint(a, "{s}/", .{try Project.slashed(a, dir)});
    // A family's game's own namespace, else what's in no family
    var ns_buf: [256]u8 = undefined;
    const ns: ?[]const u8 = if (game) |g| if (g.schema) |schema| gameNamespace(s, &ns_buf, schema) else null else null;
    if (game != null and game.?.schema != null and ns == null) log.printLn("  its schema {s} isn't a game in any family, or it's for the other build", .{game.?.schema.?});
    if (game == null and s.families.len > 0) log.printLn("  it's none of wraith.json's games, so only what's in no family", .{});

    var wanted: std.ArrayList(Wanted) = .empty;
    const Add = struct {
        fn add(list: *std.ArrayList(Wanted), arena: std.mem.Allocator, name: []const u8, which: []const u8, anns: []const salamander_schema.Schema.Annotation) !void {
            const has = salamander_schema.Schema.findAnnotation(anns, "wraith", which) != null or
                (std.mem.eql(u8, which, "Sig") and salamander_schema.Schema.findAnnotation(anns, "wraith", "Str") != null);
            if (has) try list.append(arena, .{ .name = name, .which = which, .annotations = anns });
        }
    };
    for (s.types) |*t| {
        if (!mine(s, parsed.source, own, ns, t.name, t.at)) continue;
        try Add.add(&wanted, a, t.name, "VirtualTable", t.annotations);
        const st = switch (t.kind) {
            .@"struct" => |st| st,
            else => continue,
        };
        for (st.methods) |m| try Add.add(&wanted, a, try std.fmt.allocPrint(a, "{s}.{s}", .{ t.name, m.name }), "Sig", m.annotations);
        for (st.statics) |v| try Add.add(&wanted, a, try std.fmt.allocPrint(a, "{s}.{s}", .{ t.name, v.name }), "Sig", v.annotations);
    }
    for (s.functions) |f| if (mine(s, parsed.source, own, ns, f.name, f.at)) try Add.add(&wanted, a, f.name, "Sig", f.annotations);
    for (s.statics) |v| if (mine(s, parsed.source, own, ns, v.name, v.at)) try Add.add(&wanted, a, v.name, "Sig", v.annotations);

    var counts: [4]usize = @splat(0);
    for (wanted.items) |w| {
        const sig = (schema_sigs.alloc(a, w.annotations, "wraith", w.which) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            log.printLn("  bad        {s}: {s}", .{ w.name, schema_sigs.explain(@errorCast(err)) });
            counts[3] += 1;
            continue;
        }).?;
        if (sig.module) |m| if (!std.ascii.eqlIgnoreCase(m, exe_name)) {
            log.printLn("  skipped    {s}, in {s}", .{ w.name, m });
            continue;
        };
        const found = try scan(a, image, code, datas, sig, mode);
        const key = try mem.Sig.key(sig, a);
        if (found.count == 0) {
            log.printLn("  missing    {s}  {s}", .{ w.name, key });
            counts[1] += 1;
        } else if (found.count > 1 and !sig.first_match) {
            log.printLn("  {d: >2} found   {s}  {s}", .{ found.count, w.name, key });
            counts[2] += 1;
        } else if (found.at) |at| {
            log.printLn("  ok         {s}  {x}  {s}+0x{x}", .{ w.name, at, exe_name, at - image.preferred });
            counts[0] += 1;
        } else |err| {
            log.printLn("  found      {s}, but its steps fail: {t}", .{ w.name, err });
            counts[3] += 1;
        }
    }
    log.printLn("  {d} checked: {d} found, {d} missing, {d} not unique, {d} broken", .{ wanted.items.len, counts[0], counts[1], counts[2], counts[3] });
    return counts[1] + counts[2] + counts[3] == 0;
}

/// The namespace of the family game called `name`, if this build has it.
fn gameNamespace(s: salamander_schema.Schema, buf: []u8, name: []const u8) ?[]const u8 {
    for (s.families) |f| for (f.games) |g| {
        if (std.mem.eql(u8, g.name, name) and salamander_schema.Schema.Family.builds(g, s.pointer_size)) return f.namespaceOf(buf, g);
    };
    return null;
}

/// Whether it's in the plugin's own files, and the game's namespace or, without one, no family's.
fn mine(s: salamander_schema.Schema, source: []const u8, own: []const u8, ns: ?[]const u8, name: []const u8, at: u32) bool {
    if (!std.mem.startsWith(u8, salamander_schema.Schema.fileOf(source, at), own)) return false;
    if (ns) |n| return name.len > n.len and std.mem.startsWith(u8, name, n) and name[n.len] == '.';
    return s.gameOf(name) == null;
}

const Scanned = struct {
    count: usize,
    /// Where its steps lead, from the first match.
    at: anyerror!usize = error.NotFound,
};

/// How many times `sig` matches in the image, and where the first leads.
fn scan(a: std.mem.Allocator, image: Image, code: mem.refs.Data, datas: []const mem.refs.Data, sig: mem.Sig, mode: insn.Mode) !Scanned {
    var matches: std.ArrayList(usize) = .empty;
    if (sig.refers) |text| {
        try matches.appendSlice(a, try mem.refs.findIn(a, code.bytes, code.base, datas, text, 64, mode));
        // Uses all in one function are one, when it goes to that function
        if (matches.items.len > 1 and sig.resolve.len > 0 and sig.resolve[0] == .function) {
            const first = image.functionOf(matches.items[0]);
            const same = first != null and for (matches.items[1..]) |m| {
                if (image.functionOf(m) != first) break false;
            } else true;
            if (same) matches.shrinkRetainingCapacity(1);
        }
    } else {
        const region = if (sig.section.len == 0) Image.Region{ .bytes = image.bytes, .base = image.preferred } else image.section(sig.section) orelse return .{ .count = 0 };
        const p = try mem.pattern.parseAlloc(a, sig.pattern);
        var from: usize = 0;
        while (mem.pattern.find(region.bytes, p, from)) |i| : (from = i + 1) {
            try matches.append(a, region.base + i);
            if (matches.items.len >= 16) break;
        }
    }
    if (matches.items.len == 0) return .{ .count = 0 };
    return .{ .count = matches.items.len, .at = resolveIn(image, matches.items[0], sig.resolve, mode) };
}

/// `steps` run on the image from `start`, as `Address` would run them on the game.
fn resolveIn(image: Image, start: usize, steps: []const mem.Sig.Step, mode: insn.Mode) !usize {
    var at = start;
    for (steps) |step| at = switch (step) {
        .offset => |n| at +% @as(usize, @bitCast(n)),
        .rip => (try insn.toStaticAddressIn(try image.codeAt(at), at, mode)) orelse return error.NoAddressOperand,
        .follow => insn.resolveControlFlowTargetIn(try image.codeAt(at), at, mode),
        .rel32 => at +% 4 +% @as(usize, @bitCast(@as(isize, std.mem.readInt(i32, (try image.codeAt(at))[0..4], .little)))),
        .function => image.functionOf(at) orelse return error.NoFunction,
        .abs => (try insn.absoluteOf(try image.codeAt(at), at, mode)) orelse return error.NoAddressOperand,
    };
    return at;
}

// sig

fn sigs(a: std.mem.Allocator, path: []const u8, data: []const u8, addresses: []const []const u8) u8 {
    const image = Image.map(a, data) catch {
        log.err("{s} isn't an exe or DLL with code", .{path});
        return 1;
    };
    const code = image.code() orelse {
        log.err("{s} has no .text", .{path});
        return 1;
    };
    var failed = false;
    for (addresses) |text| {
        const target = parseHex(text) orelse {
            log.err("{s} isn't an address in hex", .{text});
            failed = true;
            continue;
        };
        const made = mem.sig_maker.make(a, code.bytes, code.base, target, .{ .mode = image.mode() }) catch |err| {
            log.err("{x}: {t}", .{ target, err });
            failed = true;
            continue;
        };
        const found = made orelse {
            log.printLn("{x}  nothing unique", .{target});
            failed = true;
            continue;
        };
        const rip = found.resolve.len > 0;
        const pattern = mem.scans.formatAlloc(a, found.pattern) catch return 1;
        log.printLn("{x}  \"{s}\"{s}", .{ target, pattern, if (rip) ", Rip" else "" });
        if (rip) log.printLn("{s: <10} at {x}, pointing to it", .{ "", found.at });
    }
    return if (failed) 1 else 0;
}

// str

fn texts(a: std.mem.Allocator, path: []const u8, data: []const u8, wanted: []const []const u8) u8 {
    const image = Image.map(a, data) catch {
        log.err("{s} isn't an exe or DLL with code", .{path});
        return 1;
    };
    const code = image.code() orelse {
        log.err("{s} has no .text", .{path});
        return 1;
    };
    const datas = image.dataSections(a) catch return 1;
    var failed = false;
    for (wanted) |text| {
        const found = findText(a, image, code, datas, text) catch return 1;
        log.printLn("\"{s}\"", .{text});
        for (found.refs) |r| log.printLn("  {x}  in {s}", .{ r.at, if (r.function) |f| (std.fmt.allocPrint(a, "{x}", .{f}) catch "?") else "?" });
        switch (found.verdict) {
            .none => {
                log.printLn("  no code uses it, or it isn't a string of its own", .{});
                failed = true;
            },
            .one => log.printLn("  str(\"{s}\") is the only one", .{text}),
            .one_function => log.printLn("  str(\"{s}\", Function) is the only one: {d} uses, all in one function", .{ text, found.refs.len }),
            .many => {
                log.printLn("  used in {d} functions, so it needs FirstMatch or other text", .{found.functions});
                failed = true;
            },
        }
    }
    return if (failed) 1 else 0;
}

const Ref = struct { at: usize, function: ?usize };

const Found = struct {
    refs: []const Ref,
    functions: usize,
    verdict: enum { none, one, one_function, many },
};

fn findText(a: std.mem.Allocator, image: Image, code: mem.refs.Data, datas: []const mem.refs.Data, text: []const u8) !Found {
    const all = try mem.refs.findIn(a, code.bytes, code.base, datas, text, 64, image.mode());
    const out = try a.alloc(Ref, all.len);
    var starts: std.ArrayList(usize) = .empty;
    for (all, out) |at, *r| {
        r.* = .{ .at = at, .function = image.functionOf(at) };
        if (r.function) |f| if (std.mem.indexOfScalar(usize, starts.items, f) == null) try starts.append(a, f);
    }
    return .{
        .refs = out,
        .functions = starts.items.len,
        .verdict = if (all.len == 0) .none else if (all.len == 1) .one else if (starts.items.len == 1 and out[0].function != null) .one_function else .many,
    };
}

/// An exe or DLL's sections where they'd be once loaded, so code and data are found as the game sees
/// them. Addresses are at its preferred base.
const Image = struct {
    bytes: []align(4096) u8,
    preferred: usize,
    sections: []coff.SectionHeader,
    /// A 32-bit exe, whose code reads as x86.
    x86: bool,

    const Region = struct { bytes: []const u8, base: usize };

    fn mode(self: Image) insn.Mode {
        return if (self.x86) .x86 else .x64;
    }

    /// The section named `name`.
    fn section(self: Image, name: []const u8) ?Region {
        for (self.sections) |*s| if (std.mem.eql(u8, s.getName() orelse "", name)) {
            const v = self.view(s.*);
            return .{ .bytes = v.bytes, .base = v.base };
        };
        return null;
    }

    /// An instruction's bytes at `addr`, at the preferred base.
    fn codeAt(self: Image, addr: usize) ![]const u8 {
        if (addr < self.preferred or addr - self.preferred >= self.bytes.len) return error.OutsideImage;
        const i = addr - self.preferred;
        return self.bytes[i..@min(self.bytes.len, i + insn.max_len)];
    }

    fn map(a: std.mem.Allocator, data: []const u8) !Image {
        var c = try coff.Coff.init(data, false);
        const sections = try c.getSectionHeadersAlloc(a);
        if (sections.len == 0) return error.NoSections;
        var size: usize = 0;
        for (sections) |s| size = @max(size, @as(usize, s.virtual_address) + @max(s.virtual_size, s.size_of_raw_data));
        const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), size);
        @memset(bytes, 0);
        // The headers, for the unwind table
        const headers = @min(data.len, size, sections[0].pointer_to_raw_data);
        @memcpy(bytes[0..headers], data[0..headers]);
        for (sections) |s| {
            const raw = @min(s.size_of_raw_data, s.virtual_size, data.len -| s.pointer_to_raw_data);
            if (raw == 0) continue;
            @memcpy(bytes[s.virtual_address..][0..raw], data[s.pointer_to_raw_data..][0..raw]);
        }
        return .{ .bytes = bytes, .preferred = @intCast(c.getImageBase()), .sections = sections, .x86 = c.getHeader().machine == .I386 };
    }

    fn view(self: Image, s: coff.SectionHeader) mem.refs.Data {
        return .{ .bytes = self.bytes[s.virtual_address..][0..s.virtual_size], .base = self.preferred + s.virtual_address };
    }

    fn code(self: Image) ?mem.refs.Data {
        for (self.sections) |*s| if (std.mem.eql(u8, s.getName() orelse "", ".text")) return self.view(s.*);
        return null;
    }

    fn dataSections(self: Image, a: std.mem.Allocator) ![]mem.refs.Data {
        var out: std.ArrayList(mem.refs.Data) = .empty;
        for (self.sections) |*s| {
            if (std.mem.eql(u8, s.getName() orelse "", ".text")) continue;
            try out.append(a, self.view(s.*));
        }
        return out.items;
    }

    /// The start of the function `at` is in, at the preferred base.
    fn functionOf(self: Image, at: usize) ?usize {
        const here = @intFromPtr(self.bytes.ptr);
        const start = mem.functions.startOf(.local, here, here + (at - self.preferred)) catch return null;
        return self.preferred + (start - here);
    }
};

// sym

fn symbols(ctx: ops.Context, a: std.mem.Allocator, path: []const u8, data: []const u8, offsets: []const []const u8) u8 {
    var image = coff.Coff.init(data, false) catch {
        log.err("{s} isn't an exe or DLL", .{path});
        return 1;
    };
    const sections = image.getSectionHeadersAlloc(a) catch return 1;
    var pdb = openPdb(ctx.io, a, path, &image) catch |err| {
        switch (err) {
            error.NoPdb => log.err("There's no PDB beside {s}, or where it was built", .{path}),
            error.NotThisBuild => log.err("The PDB for {s} is from another build of it", .{path}),
            else => log.err("Couldn't read the PDB for {s}: {t}", .{ path, err }),
        }
        return 1;
    };
    defer pdb.deinit();
    var failed = false;
    for (offsets) |text| {
        const rva = parseHex(afterPlus(std.mem.trim(u8, text, " \t"))) orelse {
            log.err("{s} isn't an offset in hex, like 0x14cff83 or wraith_runtime_x64.dll+0x14cff83", .{text});
            failed = true;
            continue;
        };
        const where = symbolAt(a, &pdb, sections, rva) catch null;
        if (where) |w| {
            log.printLn("{x}  {s}  {s}:{d}", .{ rva, w.name, w.file, w.line });
        } else {
            log.printLn("{x}  ?", .{rva});
            failed = true;
        }
    }
    return if (failed) 1 else 0;
}

/// The one beside the dll first, since where it was built may have moved on.
fn openPdb(io: std.Io, a: std.mem.Allocator, path: []const u8, image: *coff.Coff) !std.debug.Pdb {
    const ext = std.fs.path.extension(path);
    const beside = try std.fmt.allocPrint(a, "{s}.pdb", .{path[0 .. path.len - ext.len]});
    const built = image.getPdbPath() catch null;
    const file = std.Io.Dir.cwd().openFile(io, beside, .{}) catch blk: {
        const p = built orelse return error.NoPdb;
        break :blk std.Io.Dir.cwd().openFile(io, p, .{}) catch return error.NoPdb;
    };
    const reader = try a.create(std.Io.File.Reader);
    reader.* = file.reader(io, try a.alloc(u8, 4096));
    var pdb = try std.debug.Pdb.init(a, reader);
    errdefer pdb.deinit();
    try pdb.parseInfoStream();
    try pdb.parseDbiStream();
    pdb.parseIpiStream() catch {};
    if (!std.mem.eql(u8, &image.guid, &pdb.guid) or image.age != pdb.age) return error.NotThisBuild;
    return pdb;
}

const Where = struct { name: []const u8, file: []const u8, line: u64 };

fn symbolAt(a: std.mem.Allocator, pdb: *std.debug.Pdb, sections: []const coff.SectionHeader, rva: usize) !?Where {
    var section: coff.SectionHeader = undefined;
    const index = for (pdb.sect_contribs) |c| {
        // 1-based
        if (c.section == 0 or c.section > sections.len) continue;
        section = sections[c.section - 1];
        const start = section.virtual_address + c.offset;
        if (rva >= start and rva < start + c.size) break c.module_index;
    } else return null;
    const module = (try pdb.getModule(index)) orelse return null;
    const addr = rva - section.virtual_address;
    const proc = pdb.getProcSym(module, addr) orelse return null;
    const loc = pdb.getLineNumberInfo(a, module, addr) catch std.debug.SourceLocation.invalid;
    return .{ .name = pdb.getSymbolName(proc), .file = loc.file_name, .line = loc.line };
}

fn afterPlus(text: []const u8) []const u8 {
    const plus = std.mem.lastIndexOfScalar(u8, text, '+') orelse return text;
    return text[plus + 1 ..];
}

fn parseHex(text: []const u8) ?usize {
    const digits = if (std.mem.startsWith(u8, text, "0x")) text[2..] else text;
    return std.fmt.parseInt(usize, digits, 16) catch null;
}

const testing = std.testing;

/// Points at a string nothing else uses, to find in this test's own exe.
noinline fn anchored() usize {
    const text: [*:0]const u8 = "wraith code str anchor 91c2";
    std.mem.doNotOptimizeAway(text);
    return 1;
}

test "text found in an exe on disk, and the function using it" {
    std.mem.doNotOptimizeAway(anchored());
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = testing.io;
    const self_path = try std.process.executablePathAlloc(io, a);
    const data = try std.Io.Dir.cwd().readFileAlloc(io, self_path, a, .unlimited);
    const image = try Image.map(a, data);
    const code = image.code().?;
    // Made here, since the literal would be another use of it
    var text = "2c19 rohcna rts edoc htiarw".*;
    std.mem.reverse(u8, &text);
    const found = try findText(a, image, code, try image.dataSections(a), &text);
    try testing.expect(found.refs.len > 0);
    // Where it is in the running exe, moved from its preferred base
    const loaded = @import("tuft_sys").module.containingBase(@intFromPtr(&anchored)).?;
    const offset = @intFromPtr(&anchored) - loaded;
    if (@sizeOf(usize) == 8) {
        try testing.expect(found.verdict == .one or found.verdict == .one_function);
        try testing.expectEqual(offset, found.refs[0].function.? - image.preferred);
    } else {
        // x86 has no unwind table, so the function's start is only a guess. The use itself is exact
        const use = found.refs[0].at - image.preferred;
        try testing.expect(use > offset and use - offset < 256);
    }
}

test "offsets as the workbench copies them" {
    try testing.expectEqual(0x14cff83, parseHex(afterPlus("wraith_runtime_x64.dll+0x14cff83")).?);
    try testing.expectEqual(0x10, parseHex(afterPlus("10")).?);
}

test "check counts each sig's matches, and runs a unique one's steps" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bytes = try a.alignedAlloc(u8, .fromByteUnits(4096), 0x100);
    @memset(bytes, 0xCC);
    // call +0x10 at 0x10, the same 4 bytes twice at 0x40 and 0x60, mov dword ptr [esi], 0x401234 at 0x80
    @memcpy(bytes[0x10..][0..5], &[_]u8{ 0xE8, 0x10, 0x00, 0x00, 0x00 });
    @memcpy(bytes[0x40..][0..4], &[_]u8{ 0xF1, 0xE2, 0xD3, 0xC4 });
    @memcpy(bytes[0x60..][0..4], &[_]u8{ 0xF1, 0xE2, 0xD3, 0xC4 });
    @memcpy(bytes[0x80..][0..6], &[_]u8{ 0xC7, 0x06, 0x34, 0x12, 0x40, 0x00 });
    const image: Image = .{ .bytes = bytes, .preferred = 0x400000, .sections = &.{}, .x86 = true };
    const code: mem.refs.Data = .{ .bytes = bytes, .base = image.preferred };

    const call = try scan(a, image, code, &.{}, .{ .pattern = "E8 ?? ?? ?? ?? CC", .section = "", .resolve = &.{.rip} }, .x86);
    try testing.expectEqual(1, call.count);
    try testing.expectEqual(0x400025, try call.at);
    const vtable = try scan(a, image, code, &.{}, .{ .pattern = "C7 06 ?? ?? ?? ??", .section = "", .resolve = &.{.abs} }, .x86);
    try testing.expectEqual(0x401234, try vtable.at);
    try testing.expectEqual(0, (try scan(a, image, code, &.{}, .{ .pattern = "AB CD EF", .section = "" }, .x86)).count);
    try testing.expectEqual(2, (try scan(a, image, code, &.{}, .{ .pattern = "F1 E2 D3 C4", .section = "" }, .x86)).count);
    // Missing sections have nothing
    try testing.expectEqual(0, (try scan(a, image, code, &.{}, .{ .pattern = "E8", .section = ".text" }, .x86)).count);
    // Steps that lead nowhere say so
    const bad = try scan(a, image, code, &.{}, .{ .pattern = "F1 E2 D3 C4", .section = "", .first_match = true, .resolve = &.{.abs} }, .x86);
    try testing.expectError(error.NoAddressOperand, bad.at);
}
