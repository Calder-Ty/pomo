//! A Linux Utility for keeping track of a pomodoro timer
//! This is more of a toy for me to play around with Unix Domain sockets
//! And Signal Handlers. I don't know if using a long running process is
//! really worth it.

pub fn main(init: std.process.Init) !void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = &handleInterrupt },
        .mask = @splat(0),
        .flags = 0,
    };
    posix.sigaction(posix.SIG.INT, &action, null);

    const config = readConfig();

    try becomeDaemon();
    try runServer(init.io, config);
}

export fn handleInterrupt(signal: linux.SIG) void {
    _ = signal;
    _ = linux.unlink(well_known_address);
    linux.exit(1);
}

pub fn becomeDaemon() error{InvalidFileNo}!void {
    // Become background process
    if (posix.errno(linux.fork()) != .SUCCESS) exit(0);
    _ = std.os.linux.setsid();

    // Not Session Leader
    if (posix.errno(linux.fork()) != .SUCCESS) exit(0);
    _ = umask(0);
    if (posix.errno(linux.chdir("/")) != .SUCCESS) exit(1);

    // Reroute STDOUT/STDERR to DEV NULL
    _ = linux.close(posix.STDIN_FILENO);
    const fd = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (posix.errno(fd) != .SUCCESS) exit(1);
    if (fd != posix.STDIN_FILENO) {
        return error.InvalidFileNo;
    }
    if (posix.errno(linux.dup2(posix.STDIN_FILENO, posix.STDOUT_FILENO)) != .SUCCESS) exit(1);
    if (posix.errno(linux.dup2(posix.STDIN_FILENO, posix.STDERR_FILENO)) != .SUCCESS) exit(1);
}

fn readConfig() Config {
    // TODO: Actually parse
    return .{ .alert = &.{ "powershell.exe", "[System.Console]::Beep(500, 300)" } };
}

// TODO: Handle if linked to libc
fn umask(mask: std.os.linux.mode_t) std.os.linux.mode_t {
    return @as(u32, @truncate(std.os.linux.syscall1(.umask, mask)));
}

fn runServer(io: Io, config: Config) !void {
    var err = linux.socket(AF.UNIX, SOCK.STREAM, 0);
    if (posix.errno(err) != .SUCCESS) return error.FailedToOpenSocket;
    const fd = @as(i32, @truncate(@as(isize, @bitCast(err))));
    var addr: linux.sockaddr.un = undefined;
    addr.family = AF.UNIX;
    @memset(&addr.path, 0);
    // TODO: Truncate well_known_address if it is longer
    @memcpy(addr.path[0..well_known_address.len], well_known_address[0..]);

    err = linux.bind(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr)));
    if (posix.errno(err) != .SUCCESS) return error.FailedToBindToSocket;
    defer {
        _ = linux.close(fd);
        _ = linux.unlink(well_known_address);
    }

    log.debug("Listening on {s}...", .{well_known_address});
    err = linux.listen(fd, backlog);
    if (posix.errno(err) != .SUCCESS) return error.FailedToListenOnSocket;

    var timer: ?pomo.PomoRecord = null;
    var fds: FDs = .{ .socket = -1 };

    while (true) {
        defer @memset(msg_bfr[0..], 0);
        err = linux.accept(fd, null, null);
        if (posix.errno(err) != .SUCCESS) return error.AcceptFailure;
        fds.socket = @truncate(@as(isize, @bitCast(err)));
        defer _ = linux.close(fds.socket);
        const stream: Io.File = .{ .handle = fds.socket, .flags = .{ .nonblocking = false } };
        var writer = stream.writer(io, &res_bfr);
        var w = &writer.interface;
        log.debug("Connection!", .{});

        var poll_fds = fds.forPolling();
        const poll_res = try posix.poll(&poll_fds, polling_timeout_ms);
        if (posix.errno(err) != .SUCCESS) return error.PollError;
        if (poll_res == 0) continue; // Nothing to read/write

        // Signal FD
        if (poll_fds[1].revents == linux.POLL.IN) alarm: {
            // Handle the signal
            var read_buff: [10]linux.signalfd_siginfo = undefined;
            const n = linux.read(
                @as(linux.fd_t, fds.sfd),
                @ptrCast(&read_buff),
                10 * @sizeOf(linux.signalfd_siginfo),
            );
            if (linux.errno(n) != .SUCCESS) {
                log.err("Could Not Read Signals: {t}", .{linux.errno(n)});
                return error.SignalHandlingError;
            }
            const siginfos = read_buff[0 .. n / @sizeOf(linux.signalfd_siginfo)];
            for (siginfos) |siginfo| {
                if (siginfo.signo != @backingInt(linux.SIG.ALRM)) continue;
                const alarm_cmd = config.alert orelse break :alarm;
                _ = try std.process.spawn(io, .{ .argv = alarm_cmd });
            }

            // Reset Timer
            const t = timer orelse unreachable;
            const now = Io.Timestamp.now(io, .real);
            const status = t.status(now);
            const secs: i64 = if (status.seconds_remaining > 0) secs: {
                break :secs status.seconds_remaining;
            } else secs: {
                if (status.state == .working and status.sessions_complete % 4 != 0) {
                    break :secs @truncate(@divFloor(t.short_nanoseconds, std.time.ns_per_s));
                }
                break :secs @truncate(@divFloor(t.long_nanoseconds, std.time.ns_per_s));
            };
            const itimerval: linux.itimerspec = .{
                .it_value = .{ .sec = secs, .nsec = status.nanosecond_part },
                .it_interval = .{ .sec = 0, .nsec = 0 },
            };
            const res = linux.setitimer(@backingInt(linux.ITIMER.REAL), &itimerval, null);
            if (linux.errno(res) != .SUCCESS) {
                log.warn("Unable to set Alarm: {t}", .{linux.errno(res)});
            }
        }

        if (poll_fds[0].revents == linux.POLL.IN) {
            const cfd = poll_fds[0].fd;
            const n = posix.read(cfd, &msg_bfr) catch {
                _ = linux.write(cfd, "-1", 2);
                continue;
            };

            // Handle the message
            var tokens = std.mem.splitScalar(u8, msg_bfr[0..n], ' ');
            const cmd = tokens.first();
            if (std.mem.eql(u8, "start", cmd)) {
                log.debug("Recieved Start Command", .{});
                if (timer != null) {
                    _ = linux.write(cfd, "5", 1);
                    continue;
                }
                const long_str = tokens.next() orelse {
                    _ = linux.write(cfd, "1", 1);
                    continue;
                };
                const short_str = tokens.next() orelse {
                    _ = linux.write(cfd, "2", 1);
                    continue;
                };
                const long = std.fmt.parseInt(i64, long_str, 10) catch {
                    _ = linux.write(cfd, "3", 1);
                    continue;
                };
                const short = std.fmt.parseInt(i64, short_str, 10) catch {
                    _ = linux.write(cfd, "4", 1);
                    continue;
                };
                timer = .init(io, long, short);

                // Start the timer if requested
                if (config.alert) |_| alert: {
                    var mask = linux.sigemptyset();
                    linux.sigaddset(&mask, linux.SIG.ALRM);
                    // Set the handler for sigalarm
                    err = linux.sigprocmask(linux.SIG.BLOCK, &mask, null);
                    if (linux.errno(err) != .SUCCESS) {
                        log.warn("Unable to set Alarm: {t}", .{linux.errno(err)});
                        break :alert;
                    }
                    const sfd = linux.signalfd(-1, &mask, linux.SFD.CLOEXEC);
                    fds.sfd = @bitCast(@as(u32, @truncate(sfd)));
                    // Create the Timer
                    const now = Io.Timestamp.now(io, .real);
                    const itimerval: linux.itimerspec = .{
                        .it_value = .{ .sec = timer.?.status(now).seconds_remaining, .nsec = 0 },
                        .it_interval = .{ .sec = 0, .nsec = 0 },
                    };
                    const res = linux.setitimer(@backingInt(linux.ITIMER.REAL), &itimerval, null);
                    if (linux.errno(res) != .SUCCESS) {
                        log.warn("Unable to set Alarm: {t}", .{linux.errno(res)});
                    }
                }
                _ = linux.write(cfd, "0", 1);
            } else if (std.mem.eql(u8, "status", cmd)) {
                log.debug("Recieved message {s}", .{msg_bfr});
                if (timer) |t| {
                    const status = t.status(Io.Timestamp.now(io, .real));
                    log.debug("{any}", .{status});
                    status.serialize(w) catch {
                        _ = w.write("-2") catch continue;
                        continue;
                    };
                    w.flush() catch continue;
                } else {
                    _ = w.write("-1") catch continue;
                    w.flush() catch continue;
                    continue;
                }
            } else if (std.mem.eql(u8, "stop", cmd)) {
                timer = null;
                // TODO: Clear existing timers in the Kernel
                _ = w.write("0") catch continue;
                w.flush() catch continue;
                continue;
            } else if (std.mem.eql(u8, "kill", cmd)) {
                break;
            }
        }
    }
}

const Config = struct {
    alert: ?Alert = null,
};

/// Struct for working with FD's
const FDs = struct {
    /// Socket for communication with the Daemon
    socket: i32 = -1,
    /// SignalFD used to lisen for Alarm
    sfd: i32 = -1,

    fn forPolling(self: *const FDs) [2]linux.pollfd {
        return [2]linux.pollfd{ .{
            .fd = self.socket,
            .events = linux.POLL.IN,
            .revents = 0,
        }, .{
            .fd = self.sfd,
            .events = linux.POLL.IN,
            .revents = 0,
        } };
    }
};

const Alert = []const []const u8;

const pomo = @import("pomo.zig");
const std = @import("std");

const posix = std.posix;
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const well_known_address = "/tmp/.pomo";

comptime {
    // TODO: Make 108 derived from comptime
    if (well_known_address.len > 108 - 1) @compileError("well_known_address is too long!");
}

const Io = std.Io;
const SOCK = posix.SOCK;
const AF = posix.AF;

const backlog = 5;
const message_limit = 100;
var msg_bfr: [100]u8 = @splat(0);
var res_bfr: [100]u8 = @splat(0);
const log = std.log.scoped(.main);
const polling_timeout_ms = 250;

const exit = std.process.exit;

test {
    _ = pomo.PomoRecord;
}
