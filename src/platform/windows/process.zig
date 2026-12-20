//! Win32 Job Object process trees and non-blocking anonymous pipe I/O.
const std = @import("std");
const Handle = std.os.windows.HANDLE;

const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x00002000;
const JobObjectBasicAccountingInformation: u32 = 1;
const JobObjectExtendedLimitInformation: u32 = 9;
const STILL_ACTIVE: u32 = 259;
const WAIT_OBJECT_0: u32 = 0;
const WAIT_TIMEOUT: u32 = 258;
const ERROR_INVALID_HANDLE: u32 = 6;
const ERROR_BROKEN_PIPE: u32 = 109;
const ERROR_PIPE_NOT_CONNECTED: u32 = 233;

const IO_COUNTERS = extern struct {
    ReadOperationCount: u64 = 0,
    WriteOperationCount: u64 = 0,
    OtherOperationCount: u64 = 0,
    ReadTransferCount: u64 = 0,
    WriteTransferCount: u64 = 0,
    OtherTransferCount: u64 = 0,
};

const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: i64 = 0,
    PerJobUserTimeLimit: i64 = 0,
    LimitFlags: u32 = 0,
    MinimumWorkingSetSize: usize = 0,
    MaximumWorkingSetSize: usize = 0,
    ActiveProcessLimit: u32 = 0,
    Affinity: usize = 0,
    PriorityClass: u32 = 0,
    SchedulingClass: u32 = 0,
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
    IoInfo: IO_COUNTERS = .{},
    ProcessMemoryLimit: usize = 0,
    JobMemoryLimit: usize = 0,
    PeakProcessMemoryUsed: usize = 0,
    PeakJobMemoryUsed: usize = 0,
};

const JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = extern struct {
    TotalUserTime: i64 = 0,
    TotalKernelTime: i64 = 0,
    ThisPeriodTotalUserTime: i64 = 0,
    ThisPeriodTotalKernelTime: i64 = 0,
    TotalPageFaultCount: u32 = 0,
    TotalProcesses: u32 = 0,
    ActiveProcesses: u32 = 0,
    TotalTerminatedProcesses: u32 = 0,
};

extern "kernel32" fn CreateJobObjectW(?*anyopaque, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn SetInformationJobObject(Handle, u32, *const anyopaque, u32) callconv(.winapi) i32;
extern "kernel32" fn QueryInformationJobObject(Handle, u32, *anyopaque, u32, ?*u32) callconv(.winapi) i32;
extern "kernel32" fn AssignProcessToJobObject(Handle, Handle) callconv(.winapi) i32;
extern "kernel32" fn TerminateJobObject(Handle, u32) callconv(.winapi) i32;
extern "kernel32" fn TerminateProcess(Handle, u32) callconv(.winapi) i32;
extern "kernel32" fn GetExitCodeProcess(Handle, *u32) callconv(.winapi) i32;
extern "kernel32" fn GetProcessId(Handle) callconv(.winapi) u32;
extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn PeekNamedPipe(Handle, ?*anyopaque, u32, ?*u32, ?*u32, ?*u32) callconv(.winapi) i32;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn WriteFile(Handle, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) i32;

const JobEntry = struct {
    pid: u32 = 0,
    job: ?Handle = null,
};

const max_jobs = 256;
var job_lock: std.atomic.Value(bool) = .init(false);
var jobs: [max_jobs]JobEntry = @splat(.{});

fn lockJobs() void {
    while (job_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
        std.atomic.spinLoopHint();
    }
}

fn unlockJobs() void {
    job_lock.store(false, .release);
}

fn sweepFinishedJobsLocked() void {
    for (&jobs) |*entry| {
        const job = entry.job orelse continue;
        var acct: JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = .{};
        if (QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &acct, @sizeOf(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION), null) != 0) {
            if (acct.ActiveProcesses == 0) {
                _ = CloseHandle(job);
                entry.* = .{};
            }
        }
    }
}

fn registerJob(pid: u32, job: Handle) bool {
    lockJobs();
    defer unlockJobs();
    sweepFinishedJobsLocked();
    for (&jobs) |*entry| {
        if (entry.job == null) {
            entry.* = .{ .pid = pid, .job = job };
            return true;
        }
    }
    return false;
}

fn takeJob(pid: u32) ?Handle {
    lockJobs();
    defer unlockJobs();
    for (&jobs) |*entry| {
        if (entry.job != null and entry.pid == pid) {
            const job = entry.job;
            entry.* = .{};
            return job;
        }
    }
    return null;
}

fn findJob(pid: u32) ?Handle {
    lockJobs();
    defer unlockJobs();
    for (&jobs) |*entry| {
        if (entry.job != null and entry.pid == pid) {
            return entry.job;
        }
    }
    return null;
}

pub fn spawnGroup(io: std.Io, options: std.process.SpawnOptions) (std.process.SpawnError || error{ProcessTreeUnavailable})!std.process.Child {
    const job = CreateJobObjectW(null, null) orelse return error.ProcessTreeUnavailable;
    var keep_job = false;
    defer if (!keep_job) {
        _ = CloseHandle(job);
    };

    var limit: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
    limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limit, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)) == 0) {
        return error.ProcessTreeUnavailable;
    }

    var child = try std.process.spawn(io, options);
    const proc_handle = child.id orelse return child;
    const child_pid = GetProcessId(proc_handle);

    if (AssignProcessToJobObject(job, proc_handle) == 0) {
        // A very fast child may already have exited before assignment; allow that cleanly.
        var exit_code: u32 = 0;
        if (GetExitCodeProcess(proc_handle, &exit_code) != 0 and exit_code != STILL_ACTIVE) {
            return child;
        }
        _ = TerminateProcess(proc_handle, 1);
        _ = child.wait(io) catch {};
        return error.ProcessTreeUnavailable;
    }

    if (child_pid != 0 and registerJob(child_pid, job)) {
        keep_job = true;
    }
    return child;
}

pub fn stopGroup(id: Handle) void {
    const child_pid = GetProcessId(id);
    if (child_pid != 0) {
        if (findJob(child_pid)) |job| {
            _ = TerminateJobObject(job, 1);
        }
    }
    _ = TerminateProcess(id, 1);
}

pub fn killAndReap(id: Handle, timeout_ms: i64) !void {
    const child_pid = GetProcessId(id);
    const maybe_job = if (child_pid != 0) takeJob(child_pid) else null;
    defer if (maybe_job) |job| {
        _ = CloseHandle(job);
    };

    if (maybe_job) |job| {
        _ = TerminateJobObject(job, 1);
    }
    _ = TerminateProcess(id, 1);

    const wait_ms: u32 = if (timeout_ms < 0) 0 else @intCast(@min(timeout_ms, std.math.maxInt(u32) - 1));
    const rc = WaitForSingleObject(id, wait_ms);
    if (rc == WAIT_OBJECT_0) return;
    if (rc == WAIT_TIMEOUT) return error.ReapTimeout;
    return error.ReapFailed;
}

pub fn waitPipe(fd: Handle, is_read: bool, timeout_ms: i32) !bool {
    if (!is_read) return true;
    const start = GetTickCount64();
    const limit_ms: u64 = if (timeout_ms < 0) std.math.maxInt(u64) else @intCast(timeout_ms);
    while (true) {
        var avail: u32 = 0;
        if (PeekNamedPipe(fd, null, 0, null, &avail, null) != 0) {
            if (avail > 0) return true;
        } else {
            const err = GetLastError();
            if (err == ERROR_BROKEN_PIPE or err == ERROR_PIPE_NOT_CONNECTED) return true;
            if (err == ERROR_INVALID_HANDLE) return error.InvalidHandle;
            // Non-pipe handle (e.g. regular file): treat as immediately readable.
            return true;
        }
        if (limit_ms == 0) return false;
        const elapsed = GetTickCount64() - start;
        if (elapsed >= limit_ms) return false;
        const rem = limit_ms - elapsed;
        Sleep(@intCast(@min(rem, 5)));
    }
}

pub fn readPipe(fd: Handle, buf: []u8) !?usize {
    if (buf.len == 0) return 0;
    var avail: u32 = 0;
    if (PeekNamedPipe(fd, null, 0, null, &avail, null) != 0) {
        if (avail == 0) return null;
    } else {
        const err = GetLastError();
        if (err == ERROR_BROKEN_PIPE or err == ERROR_PIPE_NOT_CONNECTED) return 0;
        if (err == ERROR_INVALID_HANDLE) return error.PipeIoFailed;
    }
    const want: u32 = @intCast(@min(buf.len, if (avail > 0) avail else buf.len));
    var got: u32 = 0;
    if (ReadFile(fd, buf.ptr, want, &got, null) != 0) {
        return @intCast(got);
    }
    const err = GetLastError();
    if (err == ERROR_BROKEN_PIPE or err == ERROR_PIPE_NOT_CONNECTED) return 0;
    return error.PipeIoFailed;
}

pub fn writePipe(fd: Handle, bytes: []const u8) !?usize {
    if (bytes.len == 0) return 0;
    var written: u32 = 0;
    const chunk: u32 = @intCast(@min(bytes.len, std.math.maxInt(u32)));
    if (WriteFile(fd, bytes.ptr, chunk, &written, null) != 0) {
        return @intCast(written);
    }
    return error.PipeIoFailed;
}
