//! Recent log messages, for the console and crash reports.

const core = @import("wraith_core");

pub const Ring = core.LogRing(1024, 256 << 10);
pub const Entry = core.log_ring.Entry;

pub var global: Ring = .{};

pub const sink: core.log.Sink = .{ .write = record };

fn record(r: *const core.log.Record) void {
    global.add(.{ .level = r.level, .subsystem = r.subsystem, .scope = r.scope }, r.message);
    core.log.default_sink.write(r);
}
