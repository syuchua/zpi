//! A manual-reset event stays signaled until the owner resets it. Limit each
//! kernel wait so cancelling a losing std.Io.Select branch can join its worker.
const std = @import("std");
const Handle = std.os.windows.HANDLE;

extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn ResetEvent(Handle) callconv(.winapi) i32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;

pub const Wake = struct {
    event: Handle,

    pub fn init() !Wake {
        return .{ .event = CreateEventW(null, 1, 0, null) orelse return error.CreateEventFailed };
    }

    pub fn deinit(self: *Wake, _: std.Io) void {
        _ = CloseHandle(self.event);
        self.* = undefined;
    }

    pub fn handle(self: *const Wake) Handle {
        return self.event;
    }

    pub fn trigger(self: *Wake) void {
        _ = SetEvent(self.event);
    }

    pub fn reset(self: *Wake) void {
        _ = ResetEvent(self.event);
    }

    pub fn isCanceled(self: *const Wake) bool {
        return WaitForSingleObject(self.event, 0) != 258; // WAIT_TIMEOUT
    }

    pub fn wait(self: *Wake, io: std.Io) std.Io.Cancelable!void {
        while (true) {
            try io.checkCancel();
            switch (WaitForSingleObject(self.event, 20)) {
                0 => return,
                258 => continue,
                else => return error.Canceled,
            }
        }
    }
};
