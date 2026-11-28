//! `wraith code`: finding things in a game's code on disk, for plugins' schemas, and naming Wraith's own.

const std = @import("std");
const coff = std.coff;

const core = @import("wraith_core");
const mem = @import("tuft_mem");

const ops = @import("ops.zig");
const cli = @import("args.zig");

const log = core.log.scoped(.wraith_cli);

pub const usage =
    \\  code sig <exe> <address>...          the shortest unique signature for each address, like
    \\                                       Ghidra's: there, or at code that points to it (Rip)
    \\  code str <exe> <text>...             the code that uses each text, the function it's in,
    \\                                       and whether it's the only one, for [Str("...")]
    \\  code sym <dll> <offset>...           the function and line at each offset, from the dll's
    \\                                       PDB, like the stacks the workbench copies
;

const Sub = enum { sig, str, sym };

pub fn run(ctx: ops.Context, args: *cli.Args) !u8 {
    const word = args.next() orelse return cli.usageError(usage);
    const sub = std.meta.stringToEnum(Sub, word) orelse return cli.unexpected(word, usage);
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
    };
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
        const made = mem.sig_maker.make(a, code.bytes, code.base, target, .{}) catch |err| {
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
    const all = try mem.refs.find(a, code.bytes, code.base, datas, text, 64);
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
        return .{ .bytes = bytes, .preferred = @intCast(c.getImageBase()), .sections = sections };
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
