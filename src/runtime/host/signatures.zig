//! Signatures service. Plugin scans go into `Names` under the plugin's owner.

const std = @import("std");

const memory = @import("tuft_mem");
const Owner = @import("tuft_event").Owner;
const OnGone = @import("Owned.zig").OnGone;
const W = @import("wraith_api").wraith;

const Loaded = @import("../PluginLoader.zig").Loaded;
const Names = @import("../Names.zig");
const OriginalCode = @import("../OriginalCode.zig");

pub fn record(loaded: *Loaded, scan: W.Diagnostics.ScanRecord) void {
    const lease = cleanup.lease(&loaded.owner) orelse return;
    defer lease.end();
    Names.global.recordScan(&loaded.owner, &.{
        .name = scan.name,
        .pattern = scan.pattern,
        .start = scan.start,
        .len = scan.length,
        .source = sourceOf(scan.source),
        .first_match = scan.first_match,
        .outcome = switch (scan.outcome) {
            .found => .found,
            .not_unique => .not_unique,
            .not_found, _ => .not_found,
        },
        .address = scan.address,
        .ns = scan.ns,
    }) catch {};
}

/// Tuft's own, which can't know the API. Live for one from a newer API.
pub fn sourceOf(source: W.Addresses.Source) memory.AddressSource {
    return switch (source) {
        .snapshot => .snapshot,
        .disk => .disk,
        .live, _ => .live,
    };
}

var cleanup: OnGone(.released, released) = .{};

fn released(owner: *Owner) void {
    Names.global.removeOwner(owner);
}

/// `source`'s copy of the game's code from `start`.
pub fn codeCopy(start: usize, len: usize, source: memory.AddressSource) ?[*]const u8 {
    return OriginalCode.global.find(source, start, len);
}

test "scans listed until release" {
    const sdk = @import("wraith_sdk");
    const core = @import("wraith_core");
    const saved = core.log.mute(&.{.memory});
    defer core.log.setFilter(saved);
    Names.global = .init(std.testing.allocator);
    defer Names.global.deinit();

    var loaded: Loaded = undefined;
    loaded.initForTest(std.testing.allocator, "kai");
    sdk.Owner.attach(loaded.root());
    defer sdk.Owner.detach();
    sdk.signatures.attach();
    defer sdk.signatures.detach();

    const mem = [_]u8{ 0x90, 0xC3 };
    _ = memory.Range.fromSlice(&mem).scan("ret", "C3");
    var out: [2]Names.ScanInfo = undefined;
    const listed = Names.global.scanList(&out);
    defer Names.releaseScans(out[0..listed]);
    try std.testing.expectEqual(1, listed);
    try std.testing.expectEqual(&loaded.owner, out[0].owner.?);
    try std.testing.expectEqualStrings("kai", out[0].owner_name);
    try std.testing.expectEqualStrings("ret", out[0].name);
    try std.testing.expectEqual(@intFromPtr(&mem) + 1, out[0].scanned.address);
    try std.testing.expectEqual(@intFromPtr(&mem) + 1, try Names.global.get("kai.ret"));

    loaded.owner.release();
    try std.testing.expectEqual(0, Names.global.scanCount());
}
