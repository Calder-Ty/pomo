//! Source file that exposes the executable's API and test suite to users,
//! Autodoc, and the build system.

/// Key state of a PomoTimer, Used to calculate current status
pub const PomoRecord = struct {
    /// Length of the work time
    long_nanoseconds: i96,
    /// Length of Resting Time
    short_nanoseconds: i96,
    /// Current Status of the timer
    state: PomoState,
    /// Number of sessions
    session_count: u32 = 0,

    pub fn init(long: i64, short: i64) PomoRecord {
        // Start the timer
        return .{
            .state = .working,
            .long_nanoseconds = long * ns_per_s,
            .short_nanoseconds = short * ns_per_s,
        };
    }

    pub fn start(self: *PomoRecord) error{TimerUninitialized}!linux.fd_t {
        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, linux.SIG.ALRM);

        // Set the handler for sigalarm
        var err = linux.sigprocmask(linux.SIG.BLOCK, &mask, null);
        if (linux.errno(err) != .SUCCESS) {
            log.err("Unable to set Alarm: {t}", .{linux.errno(err)});
            return error.TimerUninitialized;
        }
        const sfd = linux.signalfd(-1, &mask, linux.SFD.CLOEXEC);
        // Create the Timer
        const itimerval: linux.itimerspec = .{
            .it_value = .{
                .sec = @truncate(@divFloor(self.long_nanoseconds, ns_per_s)),
                .nsec = 0,
            },
            .it_interval = .{ .sec = 0, .nsec = 0 },
        };
        err = linux.setitimer(@backingInt(linux.ITIMER.REAL), &itimerval, null);
        if (linux.errno(err) != .SUCCESS) {
            log.err("Unable to set Alarm: {t}", .{linux.errno(err)});
            return error.TimerUninitialized;
        }
        return @bitCast(@as(u32, @truncate(sfd)));
    }

    /// Moves the state of the timer and starts timer for it
    pub fn toggleState(self: *PomoRecord) error{TimerUninitialized}!void {
        self.session_count += if (self.state == .working) 1 else 0;
        self.state = if (self.state == .working) .resting else .working;

        const sec = if (self.state == .resting and self.session_count % 4 != 0) sec: {
            break :sec @divFloor(self.short_nanoseconds, ns_per_s);
        } else @divFloor(self.long_nanoseconds, ns_per_s);
        const itimerval: linux.itimerspec = .{
            .it_value = .{ .sec = @truncate(sec), .nsec = 0 },
            .it_interval = .{ .sec = 0, .nsec = 0 },
        };

        const err = linux.setitimer(@backingInt(linux.ITIMER.REAL), &itimerval, null);
        if (linux.errno(err) != .SUCCESS) {
            log.err("Unable to set Alarm: {t}", .{linux.errno(err)});
            return error.TimerUninitialized;
        }
    }

    pub fn status(self: PomoRecord) error{TimerUnavailable}!PomoStatus {
        var itimerval: linux.itimerspec = undefined;
        const err = linux.getitimer(@backingInt(linux.ITIMER.REAL), &itimerval);
        if (linux.errno(err) != .SUCCESS) {
            return error.TimerUnavailable;
        }
        return .{
            .state = self.state,
            .seconds_remaining = itimerval.it_value.sec,
            .sessions_complete = self.session_count,
        };
    }
};

/// Current Status of the Pomo Timer
pub const PomoStatus = struct {
    state: PomoState,
    seconds_remaining: i64,
    sessions_complete: u32,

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
const linux = std.os.linux;

const Io = std.Io;
const ns_per_s = std.time.ns_per_s;
const log = std.log.scoped(.pomo);

test {
    _ = PomoRecord;
}
