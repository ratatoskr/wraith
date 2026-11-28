//! The console, shown only on request or load failure. Lines buffer in a ring until then.

const std = @import("std");
const Atomic = @import("tuft_arch").atomic.Value;

const core = @import("wraith_core");
const terminal = @import("tuft_sys").terminal;

var lines: core.LogRing(64, 16 << 10) = .{};
var shown: Atomic(bool) = .init(false);

const sink: core.log.Sink = .{ .write = write };

/// Before anything's logged.
pub fn hold() void {
    core.log.setStderr(false);
    _ = core.log.setSink(&sink);
}

/// Opens it and writes what's been logged so far. Only the first call does anything.
pub fn show() void {
    if (shown.swap(true, .acq_rel)) return;
    // The runtime opens it itself if it fails to start
    const existed = terminal.isOpen();
    if (!terminal.open("Wraith Console")) return;
    core.log.setStderr(true);
    if (!existed) core.logo.print();
    replay();
}

fn write(record: *const core.log.Record) void {
    keep(record);
    core.log.default_sink.write(record);
}

fn keep(record: *const core.log.Record) void {
    lines.add(.{ .level = record.level, .subsystem = record.subsystem, .scope = record.scope }, record.message);
}

/// A line written after stderr's on but before this reads it shows twice, which beats missing.
fn replay() void {
    core.log_ring.replay(&lines);
}
