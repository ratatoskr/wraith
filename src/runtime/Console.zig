//! The console window, if the settings ask for it or the runtime fails to start.

const std = @import("std");

const core = @import("wraith_core");
const terminal = @import("tuft_sys").terminal;

const LogHistory = @import("LogHistory.zig");

/// First thing, before anything's logged. Leaves stderr alone unless there's a console already.
pub fn start() void {
    core.log.setStderr(terminal.isOpen());
}

/// Opens it if it isn't, then shows what's in the history.
pub fn show() void {
    if (terminal.isOpen()) {
        core.log.setStderr(true);
        return;
    }
    if (!terminal.open("Wraith Console")) return;
    core.log.setStderr(true);
    core.logo.print();
    // A line logged after stderr's on but before this reads it shows twice, which beats missing
    core.log_ring.replay(&LogHistory.global);
}
