//! `wraith dev`: plugins you're building.

const std = @import("std");

const core = @import("wraith_core");

const ops = @import("ops.zig");

const log = core.log.scoped(.wraith_cli);

pub const usage =
    \\  dev list                             plugins you're building: each dev folder and the builds
    \\                                       found in it, and those of what their devDepends name
    \\  dev add <folder>                     load plugins from <folder>: a build's output with its
    \\                                       wraith.json (zig-out\plugins\kai, dist), or any folder
    \\                                       above some, which is searched for them
    \\  dev remove <folder>                  stop loading plugins from there
;

const Sub = enum { list, add, remove };

pub fn run(ctx: ops.Context, args: anytype) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = ctx.io;
    const path = try core.dev_plugins.pathAlloc(arena, try ops.locations(arena));

    const sub = std.meta.stringToEnum(Sub, args.next() orelse "list") orelse return usageError();
    if (sub == .list) {
        const listed = core.dev_plugins.list(arena, io, path) catch return 1;
        if (listed.len == 0) log.printLn("No dev folders. Add one with: wraith dev add <folder>", .{});
        var dirs: std.ArrayList([]const u8) = .empty;
        for (listed) |l| {
            if (l.problem) |err| log.printLn("{s}  ({s})", .{ l.folder, core.dev_plugins.describe(err) }) else log.printLn("{s}", .{l.folder});
            for (l.copies) |c| {
                log.printLn("  {s}  {s}{s}", .{ c.id, c.dir, if (c.picked) "" else "  (not the one it loads)" });
                if (c.picked) try dirs.append(arena, c.dir);
            }
            for (l.problems) |p| log.printLn("  ?  {s}  ({s})", .{ p.dir, core.dev_plugins.describe(p.err) });
        }
        const followed = core.dev_plugins.followed(arena, io, dirs.items) catch &.{};
        for (followed) |f| log.printLn("{s}  {s}  (devDepends of {s})", .{ f.name, f.dir, f.by });
        return 0;
    }

    const given = args.next() orelse return usageError();
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", arena);
    const folder = try std.fs.path.resolve(arena, &.{ cwd, given });

    switch (sub) {
        .list => unreachable,
        .remove => {
            if (!(core.dev_plugins.remove(arena, io, path, folder) catch return 1)) {
                log.err("{s} isn't a dev plugin (see wraith dev list)", .{folder});
                return 1;
            }
            log.printLn("Removed {s}", .{folder});
            return 0;
        },
        .add => {},
    }

    // Fine before anything's built in it, as long as it's a folder
    const found = core.dev_plugins.find(arena, io, &.{folder}) catch |err| switch (err) {
        error.FileNotFound => {
            log.err("{s} isn't a folder", .{folder});
            return 1;
        },
        else => return err,
    };
    if (!(core.dev_plugins.add(arena, io, path, folder) catch return 1)) {
        log.printLn("{s} is already a dev folder", .{folder});
        return 0;
    }
    log.printLn("Added {s}", .{folder});
    if (found.copies.len == 0) log.printLn("  Nothing built in it yet. Its plugins load once they are", .{});
    for (found.copies) |c| log.printLn("  {s}  {s}", .{ c.id, c.dir });
    return 0;
}

fn usageError() u8 {
    log.err("Usage:\n{s}", .{usage});
    return 1;
}
