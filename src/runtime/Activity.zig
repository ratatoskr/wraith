//! What Wraith and plugins do that permissions cover, for the workbench's Permissions panel: files, the
//! network, the screen and the clipboard, and what was refused. Any thread, and never allocates.

const std = @import("std");

const core = @import("wraith_core");

pub const Area = enum { files, net, capture, clipboard };

pub const Result = enum { ok, failed, refused };

pub const Meta = struct {
    area: Area,
    /// Like "read" or "fetch". Comptime, so it lasts.
    what: []const u8,
    result: Result = .ok,
    /// Why, when it failed.
    err: ?anyerror = null,
    /// Bytes, when there's a count.
    size: ?u64 = null,
    ns: u64 = 0,
    /// The text is who, then what it was on, like a path or URL.
    who_len: u16 = 0,
};

pub const Entry = core.log_ring.TextEntry(Meta);

pub const Ring = core.TextRing(Meta, 1024, 128 << 10);

pub var ring: Ring = .{};

/// Who's asking on this thread: a plugin's name while the plugin area works for it, else Wraith.
threadlocal var acting: []const u8 = "wraith";

/// On behalf of `by` till `done` gives back what it returns.
pub fn actFor(by: []const u8) []const u8 {
    const before = acting;
    acting = by;
    return before;
}

pub fn done(before: []const u8) void {
    acting = before;
}

pub fn who() []const u8 {
    return acting;
}

/// Something done, or tried.
pub fn note(meta: Meta, by: []const u8, on: []const u8) void {
    var m = meta;
    m.who_len = std.math.cast(u16, by.len) orelse std.math.maxInt(u16);
    ring.addParts(m, &.{ by[0..m.who_len], on });
}

/// Refused, since its wraith.json doesn't allow it. `what` is a literal, like "read".
pub fn refused(area: Area, what: []const u8, by: []const u8, on: []const u8) void {
    note(.{ .area = area, .what = what, .result = .refused }, by, on);
}

/// Who did it, from an entry's text.
pub fn whoOf(e: *const Entry) []const u8 {
    return e.text[0..@min(e.meta.who_len, e.text.len)];
}

/// What it was on, from an entry's text.
pub fn onOf(e: *const Entry) []const u8 {
    return e.text[@min(e.meta.who_len, e.text.len)..];
}

test "who and what it was on, and refusals" {
    var r: core.TextRing(Meta, 4, 64) = .{};
    r.addParts(.{ .area = .files, .what = "read", .who_len = 3 }, &.{ "kai", "C:/x.txt" });
    const e = r.get(0).?;
    try std.testing.expectEqualStrings("kai", whoOf(&e));
    try std.testing.expectEqualStrings("C:/x.txt", onOf(&e));
    const before = actFor("kai");
    try std.testing.expectEqualStrings("kai", who());
    done(before);
    try std.testing.expectEqualStrings("wraith", who());
}
