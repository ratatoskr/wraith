//! Clean shot: Photo Mode's button that hides the game's UI, through each plugin's own way of hiding
//! its part. Set from any thread; plugins hear on the render thread, once per change.

const std = @import("std");
const core = @import("wraith_core");
const Atomic = @import("tuft_arch").atomic.Value;
const sync = @import("tuft_sys").sync;

const api = @import("wraith_api");

const host = @import("root.zig");
const Loaded = @import("../PluginLoader.zig").Loaded;

const W = api.wraith;

const allocator = core.heap.main;

/// A plugin's way of hiding its part. Kept till its owner's released.
pub const Record = struct {
    loaded: *Loaded,
    clean: W.Display.Clean,
    removed: Atomic(bool) = .init(false),
    /// What it was last told, so it hears each change once
    told: Atomic(bool) = .init(false),
    /// One call into the plugin at a time, and none once it's removed
    calling: sync.Mutex = .{},

    pub fn going(self: *Record) bool {
        return !self.removed.load(.acquire);
    }

    /// Waits for a call under way, unless it's from inside it.
    pub fn stop(self: *Record) void {
        if (self.removed.swap(true, .acq_rel)) return;
        // `tell` lets go of it once the call's back
        if (inside == self) return;
        self.calling.lock();
        defer self.calling.unlock();
        self.clean.release();
    }

    pub fn free(self: *Record) void {
        self.stop();
        allocator.destroy(self);
    }

    fn tell(self: *Record, on_: bool) void {
        self.calling.lock();
        defer self.calling.unlock();
        if (!self.going()) return;
        self.told.store(on_, .release);
        inside = self;
        self.clean.invoke(.{on_});
        inside = null;
        if (!self.going()) self.clean.release();
    }

    fn needsTelling(self: *Record, want: bool) bool {
        return self.going() and self.told.load(.acquire) != want;
    }
};

/// The one being called on this thread, so removing it from inside doesn't wait on itself.
threadlocal var inside: ?*Record = null;

var records: host.Owned(Record) = .{};
var on: Atomic(bool) = .init(false);

/// Released if it fails.
pub fn add(loaded: *Loaded, clean: W.Display.Clean) error{ OutOfMemory, OwnerGone }!*Record {
    const r = allocator.create(Record) catch {
        clean.release();
        return error.OutOfMemory;
    };
    r.* = .{ .loaded = loaded, .clean = clean };
    records.add(r) catch |err| {
        r.free();
        return if (err == error.OutOfMemory) error.OutOfMemory else error.OwnerGone;
    };
    return r;
}

pub fn isOn() bool {
    return on.load(.acquire);
}

pub fn set(want: bool) void {
    on.store(want, .release);
}

/// A plugin can hide something, so the button's worth showing.
pub fn any() bool {
    var found = false;
    records.visitAll(&found, struct {
        fn f(got: *bool, r: *Record) void {
            if (r.going()) got.* = true;
        }
    }.f);
    return found;
}

/// Tells each plugin that hasn't heard yet. Render thread, each frame.
pub fn deliver() void {
    const want = isOn();
    // Each call can add or remove more, so a few rounds at most a frame
    var rounds: usize = 0;
    while (rounds < 64) : (rounds += 1) {
        const r, const held = records.leaseWhere(want, Record.needsTelling) orelse return;
        defer held.end();
        r.tell(want);
    }
}

const tests = struct {
    const testing = std.testing;
    const sdk = @import("wraith_sdk");

    const Plugin = struct {
        heard: std.ArrayList(bool) = .empty,
        handle: ?W.Display.CleanShot = null,
        remove_when_told: bool = false,

        fn clean(self: *Plugin, now: bool) void {
            self.heard.append(testing.allocator, now) catch {};
            if (self.remove_when_told) if (self.handle) |h| h.remove();
        }
    };

    test "each plugin hears each change once, on the next frame, and not once it's removed" {
        var loaded: Loaded = undefined;
        loaded.initForTest(testing.allocator, "a");
        sdk.Owner.attach(loaded.root());
        defer {
            loaded.deinitForTest();
            host.wraith.forget(&loaded);
            sdk.Owner.detach();
        }
        defer set(false);
        const display = sdk.wraith.root().?.display();
        var p: Plugin = .{};
        defer p.heard.deinit(testing.allocator);

        try testing.expect(!any());
        p.handle = try display.addCleanShot(W.Display.Clean.init(&p, Plugin.clean));
        try testing.expect(any());
        deliver();
        // Off already, so nothing to say
        try testing.expectEqual(0, p.heard.items.len);

        display.setCleanShot(true);
        try testing.expect(display.cleanShotOn());
        try testing.expectEqual(0, p.heard.items.len);
        deliver();
        deliver();
        try testing.expectEqualSlices(bool, &.{true}, p.heard.items);

        // Joining while it's on hears so straight away
        var late: Plugin = .{};
        defer late.heard.deinit(testing.allocator);
        late.handle = try display.addCleanShot(W.Display.Clean.init(&late, Plugin.clean));
        deliver();
        try testing.expectEqualSlices(bool, &.{true}, late.heard.items);

        p.handle.?.remove();
        p.handle.?.remove();
        set(false);
        deliver();
        try testing.expectEqualSlices(bool, &.{true}, p.heard.items);
        try testing.expectEqualSlices(bool, &.{ true, false }, late.heard.items);

        // Removing itself from inside doesn't wait on itself
        late.remove_when_told = true;
        set(true);
        deliver();
        try testing.expectEqualSlices(bool, &.{ true, false, true }, late.heard.items);
        try testing.expect(!any());
    }
};

test {
    _ = tests;
}
