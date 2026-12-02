//! Portable OS helpers for the test suite, imported as `test_os`.
//!
//! The tests used to sleep through `std.c.timespec` + `std.c.nanosleep`
//! and name SHM regions with `std.c.getpid()`. Neither works on Windows:
//! `std.c.timespec` is `void` there and `pid_t` is a handle. Same shim as
//! `src/sleep_helper.zig`, kept separate so a test can use it without the
//! engine exporting it.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.target.os.tag == .windows;

const kernel32 = struct {
    extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) u32;
};

/// Sleep for about `ns` nanoseconds. Windows sleeps in whole milliseconds,
/// so a positive wait rounds UP: `Sleep(0)` may return at once, and a frame
/// loop asking for 200 µs would spin through its budget without waiting.
pub fn sleepNs(ns: u64) void {
    if (is_windows) {
        const ms = std.math.divCeil(u64, ns, std.time.ns_per_ms) catch unreachable;
        kernel32.Sleep(@intCast(@min(ms, std.math.maxInt(u32))));
        return;
    }
    var req: std.c.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    var rem: std.c.timespec = undefined;
    // Retry only the remainder, and only on EINTR: counting an interrupted
    // sleep as a full one would let signals burn a test's deadline.
    while (std.c.nanosleep(&req, &rem) == -1 and std.posix.errno(@as(c_int, -1)) == .INTR) {
        req = rem;
    }
}

/// This process's id, as an integer on every OS.
pub fn pid() u32 {
    if (is_windows) return kernel32.GetCurrentProcessId();
    return @intCast(std.c.getpid());
}
