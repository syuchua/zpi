//! A nonblocking write end makes trigger safe from a signal handler.
const std = @import("std");

pub const Wake = struct {
    read_fd: std.posix.fd_t,
    write_fd: std.posix.fd_t,
    canceled: std.atomic.Value(bool) = .init(false),

    pub fn init() !Wake {
        var fds: [2]std.posix.fd_t = undefined;
        switch (std.posix.errno(std.posix.system.pipe(&fds))) {
            .SUCCESS => {},
            .NFILE => return error.SystemFdQuotaExceeded,
            .MFILE => return error.ProcessFdQuotaExceeded,
            else => |err| return std.posix.unexpectedErrno(err),
        }
        errdefer {
            _ = std.posix.system.close(fds[0]);
            _ = std.posix.system.close(fds[1]);
        }
        for (fds) |fd| {
            switch (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFD, @as(u32, std.posix.FD_CLOEXEC)))) {
                .SUCCESS => {},
                else => |err| return std.posix.unexpectedErrno(err),
            }
        }
        const write_flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
        switch (std.posix.errno(std.posix.system.fcntl(fds[1], std.posix.F.SETFL, write_flags))) {
            .SUCCESS => {},
            else => |err| return std.posix.unexpectedErrno(err),
        }
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    pub fn deinit(self: *Wake, io: std.Io) void {
        (std.Io.File{ .handle = self.read_fd, .flags = .{ .nonblocking = false } }).close(io);
        (std.Io.File{ .handle = self.write_fd, .flags = .{ .nonblocking = false } }).close(io);
        self.* = undefined;
    }

    pub fn trigger(self: *Wake) void {
        self.canceled.store(true, .release);
        const byte: [1]u8 = .{1};
        _ = std.posix.system.write(self.write_fd, &byte, 1);
    }

    pub fn reset(self: *Wake) void {
        var pollfds = [_]std.posix.pollfd{.{ .fd = self.read_fd, .events = std.posix.POLL.IN, .revents = 0 }};
        var scratch: [256]u8 = undefined;
        while ((std.posix.poll(&pollfds, 0) catch 0) > 0 and (pollfds[0].revents & std.posix.POLL.IN) != 0) {
            const rc = std.posix.system.read(self.read_fd, &scratch, scratch.len);
            if (std.posix.errno(rc) != .SUCCESS or rc <= 0) break;
            pollfds[0].revents = 0;
        }
        self.canceled.store(false, .release);
    }

    pub fn isCanceled(self: *const Wake) bool {
        return self.canceled.load(.acquire);
    }

    pub fn handle(self: *const Wake) std.Io.File.Handle {
        return self.read_fd;
    }

    pub fn wait(self: *Wake, io: std.Io) std.Io.Cancelable!void {
        if (self.canceled.load(.acquire)) return;
        var buf: [1]u8 = undefined;
        const file: std.Io.File = .{ .handle = self.read_fd, .flags = .{ .nonblocking = false } };
        while (!self.canceled.load(.acquire)) {
            _ = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
        }
    }
};
