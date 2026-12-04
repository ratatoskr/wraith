//! What the game asks for by name, as plugins report it through `resources.sal`: the newest
//! requests, for `recent` and the Workbench's Resources tab. Back to back repeats add up in one.

const Resources = @This();

const std = @import("std");
const SpinLock = @import("tuft_arch").atomic.SpinLock;
const Atomic = @import("tuft_arch").atomic.Value;

const core = @import("wraith_core");
const Message = @import("tuft_text").Message;

pub const capacity = 2048;
/// Ids kept per request, the one asked with first.
pub const max_ids = 3;

const W = @import("wraith_api").wraith;

pub const Kind = W.Resources.Kind;
pub const Form = W.Resources.IdForm;
pub const Outcome = W.Resources.Outcome;
pub const Kinds = W.Resources.Kinds;
/// What the Workbench can show it as, as its plugin says.
pub const Previews = W.Resources.Previews;

pub fn hasKind(kinds: Kinds, k: Kind) bool {
    return switch (k) {
        inline else => |t| @field(kinds, @tagName(t)),
        _ => false,
    };
}

/// `W.Resources.Id` kept in place, its strings in fixed buffers, so the ring never allocates.
pub const Id = struct {
    form: Form = .path,
    value: u64 = 0,
    scope: Message(96) = .{},
    text: Message(192) = .{},

    pub fn init(form: Form, scope: []const u8, text: []const u8, value: u64) Id {
        var id: Id = .{ .form = form, .value = value };
        id.scope.set(scope);
        id.text.set(text);
        return id;
    }

    pub fn eql(a: *const Id, b: *const Id) bool {
        return a.form == b.form and a.value == b.value and
            std.mem.eql(u8, a.scope.message(), b.scope.message()) and
            std.mem.eql(u8, a.text.message(), b.text.message());
    }
};

/// `W.Resources.Request` kept in place, like `Id`.
pub const Entry = struct {
    seq: u64 = 0,
    /// Since the first request.
    time_ns: u64 = 0,
    kind: Kind = .other,
    outcome: Outcome = .asked,
    thread: u32 = 0,
    /// Back to back repeats, the same in every way but time.
    count: u32 = 1,
    ids: [max_ids]Id = @splat(.{}),
    id_count: u8 = 0,
    type: Message(64) = .{},
    previews: Previews = .{},
    /// The plugin that reported it.
    source: Message(32) = .{},

    pub fn idList(self: *const Entry) []const Id {
        return self.ids[0..self.id_count];
    }

    fn sameAs(a: *const Entry, b: *const Entry) bool {
        if (a.kind != b.kind or a.outcome != b.outcome or a.thread != b.thread or a.id_count != b.id_count or a.previews != b.previews) return false;
        if (!std.mem.eql(u8, a.type.message(), b.type.message()) or !std.mem.eql(u8, a.source.message(), b.source.message())) return false;
        for (a.idList(), b.idList()) |*x, *y| if (!x.eql(y)) return false;
        return true;
    }
};

lock: SpinLock = .{},
entries: [capacity]Entry = undefined,
next_seq: u64 = 0,
start_ns: u64 = 0,
/// Off stops new entries; watches still hear them.
recording: Atomic(bool) = .init(true),

pub var global: Resources = .{};

/// Keeps it, or adds it to the last if it's a repeat. `entry`'s seq and time are filled in.
pub fn record(self: *Resources, entry: *const Entry) void {
    if (!self.recording.load(.monotonic)) return;
    const time = core.timing.now();
    self.lock.lock();
    defer self.lock.unlock();
    if (self.next_seq == 0) self.start_ns = time;
    if (self.next_seq > 0) {
        const last = &self.entries[@intCast((self.next_seq - 1) % capacity)];
        if (last.sameAs(entry)) {
            last.count +|= 1;
            last.time_ns = time -| self.start_ns;
            return;
        }
    }
    const e = &self.entries[@intCast(self.next_seq % capacity)];
    e.* = entry.*;
    e.seq = self.next_seq;
    e.count = 1;
    e.time_ns = time -| self.start_ns;
    self.next_seq += 1;
}

/// Next time, read from the last `seq + 1`. A repeat grows the newest entry, so take it again.
pub fn readSince(self: *Resources, seq: u64, out: []Entry) []Entry {
    self.lock.lock();
    defer self.lock.unlock();
    const oldest = self.next_seq -| capacity;
    const start_at = @max(seq, oldest);
    const n: usize = @intCast(@min(self.next_seq -| start_at, out.len));
    for (out[0..n], 0..) |*dest, i| dest.* = self.entries[@intCast((start_at + i) % capacity)];
    return out[0..n];
}

/// The newest of `kinds`, oldest first, into `out`.
pub fn newest(self: *Resources, kinds: Kinds, out: []Entry) []Entry {
    self.lock.lock();
    defer self.lock.unlock();
    var n: usize = 0;
    var seq = self.next_seq;
    const oldest = self.next_seq -| capacity;
    while (seq > oldest and n < out.len) {
        seq -= 1;
        const e = &self.entries[@intCast(seq % capacity)];
        if (!hasKind(kinds, e.kind)) continue;
        out[n] = e.*;
        n += 1;
    }
    std.mem.reverse(Entry, out[0..n]);
    return out[0..n];
}

/// Forgets everything, for tests.
pub fn reset(self: *Resources) void {
    self.lock.lock();
    defer self.lock.unlock();
    self.next_seq = 0;
}

test "repeats add up, and the newest of a kind come back oldest first" {
    const testing = std.testing;
    var r: Resources = .{};
    var asset: Entry = .{ .kind = .asset, .outcome = .loaded, .id_count = 1 };
    asset.ids[0] = .init(.name, "chars.bundle", "Hero", 0);
    var bundle: Entry = .{ .kind = .bundle, .id_count = 1 };
    bundle.ids[0] = .init(.path, "", "aa/chars.bundle", 0);
    r.record(&bundle);
    r.record(&asset);
    r.record(&asset);
    var other = asset;
    other.ids[0] = .init(.name, "chars.bundle", "Villain", 0);
    r.record(&other);

    var out: [8]Entry = undefined;
    const all = r.readSince(0, &out);
    try testing.expectEqual(3, all.len);
    try testing.expectEqual(2, all[1].count);
    try testing.expectEqualStrings("Villain", all[2].ids[0].text.message());

    const assets = r.newest(.{ .asset = true }, &out);
    try testing.expectEqual(2, assets.len);
    try testing.expectEqualStrings("Hero", assets[0].ids[0].text.message());
    try testing.expectEqual(1, r.newest(.{ .asset = true }, out[0..1]).len);
    try testing.expectEqualStrings("Villain", r.newest(.{ .asset = true }, out[0..1])[0].ids[0].text.message());
}
