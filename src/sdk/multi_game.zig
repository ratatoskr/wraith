//! A plugin for every game of a schema family, like `family Ed8 { Cs1 [X86], Cs3 }`. Wraith says which
//! game it's in by its wraith.json `games`' `schema`, and `Parts(G)` runs with that game's types `G`.
//!
//!     pub const Plugin = sdk.MultiGame(schema.Ed8, Parts);
//!     comptime { sdk.exportPlugin(Plugin); }

const std = @import("std");

const Context = @import("plugin.zig").Context;
const log = @import("log.zig").scoped(.wraith_sdk);

/// `F` is a generated family, `Parts(G)` a struct with defaults, `start(*Self, *sdk.Context) !void` and
/// `stop(*Self) void`. Games this build can't have, like a 32-bit one in the x64 build, say so instead.
pub fn MultiGame(comptime F: type, comptime Parts: fn (type) type) type {
    const games = std.enums.values(F.Game);
    comptime var size: usize = 0;
    comptime var alignment: usize = 1;
    inline for (games) |g| {
        const P = PartsOf(F, Parts, g);
        size = @max(size, @sizeOf(P));
        alignment = @max(alignment, @alignOf(P));
    }
    const storage_size = size;
    const storage_align = alignment;

    return struct {
        const Self = @This();

        storage: [storage_size]u8 align(storage_align) = undefined,
        /// The game it started for, if any.
        running: ?F.Game = null,

        pub fn start(self: *Self, ctx: *Context) !void {
            const game = pick(ctx.game_schema) orelse return;
            switch (game) {
                inline else => |g| {
                    const P = PartsOf(F, Parts, g);
                    if (P == void) return log.warn("{t} is {d}-bit, so it needs the {s} build", .{ g, @as(u8, F.pointer_sizes[@backingInt(g)].?) * 8, if (F.pointer_sizes[@backingInt(g)].? == 4) "x86" else "x64" });
                    const p = self.part(g);
                    p.* = .{};
                    self.running = g;
                    try p.start(ctx);
                },
            }
        }

        pub fn stop(self: *Self) void {
            const game = self.running orelse return;
            self.running = null;
            switch (game) {
                inline else => |g| if (PartsOf(F, Parts, g) != void) self.part(g).stop(),
            }
        }

        /// The game Wraith's in, or null after saying why there's none.
        fn pick(schema: []const u8) ?F.Game {
            if (schema.len == 0) {
                log.warn("Wraith's in none of wraith.json's games with a schema, so there's nothing to start", .{});
                return null;
            }
            return std.meta.stringToEnum(F.Game, schema) orelse {
                log.warn("wraith.json's schema {s} isn't one of this build's games", .{schema});
                return null;
            };
        }

        fn part(self: *Self, comptime g: F.Game) *PartsOf(F, Parts, g) {
            return @ptrCast(@alignCast(&self.storage));
        }
    };
}

fn PartsOf(comptime F: type, comptime Parts: fn (type) type, comptime g: F.Game) type {
    const G = F.Of(g);
    return if (G == void) void else Parts(G);
}

const testing = std.testing;

const Fake = struct {
    pub const Game = enum { Old, Kai, Kuro };
    pub const pointer_sizes = [_]?u8{ if (@sizeOf(usize) == 8) 4 else 8, null, null };

    pub fn Of(comptime game: Game) type {
        return switch (game) {
            .Old => void,
            .Kai => struct {
                pub const name = "kai";
            },
            .Kuro => struct {
                pub const name = "kuro";
            },
        };
    }
};

var started: []const u8 = "";
var stopped: usize = 0;

fn FakeParts(comptime G: type) type {
    return struct {
        big: [if (std.mem.eql(u8, G.name, "kuro")) 64 else 8]u8 = @splat(0),

        pub fn start(_: *@This(), _: *Context) !void {
            started = G.name;
        }

        pub fn stop(_: *@This()) void {
            stopped += 1;
        }
    };
}

test "starts the parts for the game Wraith's in, and none for others" {
    const saved = testing.log_level;
    testing.log_level = .err;
    defer testing.log_level = saved;
    const P = MultiGame(Fake, FakeParts);
    var ctx: Context = undefined;
    ctx.game_schema = "Kuro";
    var p: P = .{};
    try p.start(&ctx);
    try testing.expectEqualStrings("kuro", started);
    p.stop();
    try testing.expectEqual(1, stopped);
    p.stop();
    try testing.expectEqual(1, stopped);

    started = "";
    for ([_][]const u8{ "Old", "", "Nope" }) |schema| {
        ctx.game_schema = schema;
        var q: P = .{};
        try q.start(&ctx);
        q.stop();
        try testing.expectEqualStrings("", started);
    }
    try testing.expectEqual(1, stopped);
}
