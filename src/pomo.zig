//! Source file that exposes the executable's API and test suite to users,
//! Autodoc, and the build system.

/// Key state of a PomoTimer, Used to calculate current status
pub const PomoRecord = struct {
    /// Start time of the PomoTimer
    start_time: Io.Timestamp,
    /// Length of the work time
    long_nanoseconds: i96,
    /// Length of Resting Time
    short_nanoseconds: i96,

    pub fn init(io: Io, long: i64, short: i64) PomoRecord {
        const start_time = Io.Timestamp.now(io, .real);
        return .{
            .start_time = start_time,
            .long_nanoseconds = long * ns_per_s,
            .short_nanoseconds = short * ns_per_s,
        };
    }

    pub fn status(self: @This(), current: Io.Timestamp) PomoStatus {
        // Calculate the current state based off current time
        var delta = self.start_time.durationTo(current).nanoseconds;

        // Identify # of sessions that have passed
        var work_sessions: u8 = 0;
        var session_state = PomoState.working;
        var time_limit = self.long_nanoseconds;
        while (delta > time_limit) {
            delta -|= time_limit;
            if (session_state == .working) {
                session_state = .resting;
                work_sessions +|= 1;
                // Every 4 work sessions take an extra long break
                if (work_sessions % 4 != 0) time_limit = self.short_nanoseconds;
            } else {
                session_state = .working;
                time_limit = self.long_nanoseconds;
            }
        }
        const seconds_remaining = @as(i64, @truncate(@divFloor(
            time_limit - delta,
            ns_per_s,
        )));
        const nanosecond_part_remaining = @as(
            i64,
            @truncate((time_limit - delta) - seconds_remaining * ns_per_s),
        );
        return .{
            .state = session_state,
            .seconds_remaining = seconds_remaining,
            .nanosecond_part = nanosecond_part_remaining,
            .sessions_complete = work_sessions,
        };
    }

    test status {
        const io = testing.io;
        var pomo = PomoRecord.init(io, 100, 10);
        // To make it work, set the start time direclty
        pomo.start_time = .zero;

        var now: Io.Timestamp = .{ .nanoseconds = 10 * ns_per_s };
        try std.testing.expectEqual(.working, pomo.status(now).state);
        try std.testing.expectEqual(90, pomo.status(now).seconds_remaining);
        try std.testing.expectEqual(0, pomo.status(now).sessions_complete);

        now = .{ .nanoseconds = 105 * ns_per_s };
        try std.testing.expectEqual(.resting, pomo.status(now).state);
        try std.testing.expectEqual(5, pomo.status(now).seconds_remaining);
        try std.testing.expectEqual(1, pomo.status(now).sessions_complete);

        now = .{ .nanoseconds = 435 * ns_per_s };
        try std.testing.expectEqual(.resting, pomo.status(now).state);
        try std.testing.expectEqual(95, pomo.status(now).seconds_remaining);
        try std.testing.expectEqual(4, pomo.status(now).sessions_complete);
    }
};

/// Current Status of the Pomo Timer
pub const PomoStatus = struct {
    state: PomoState,
    seconds_remaining: i64,
    nanosecond_part: i64,
    sessions_complete: u8,

    pub fn serialize(self: @This(), writer: *std.Io.Writer) !void {
        try writer.print("{d} {d} {d}", .{
            @backingInt(self.state),
            self.seconds_remaining,
            self.sessions_complete,
        });
    }
};

const PomoState = enum(u1) { working, resting };

const std = @import("std");
const testing = std.testing;

const Io = std.Io;
const ns_per_s = std.time.ns_per_s;

test {
    _ = PomoRecord;
}
