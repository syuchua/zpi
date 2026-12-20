//! Win32 owner-only DACL enforcement and verification for private files and
//! directories. Operates on open kernel handles via `ReOpenFile` to avoid
//! path-substitution TOCTOU races.
const std = @import("std");
const Handle = std.os.windows.HANDLE;
const invalid_handle: Handle = @ptrFromInt(std.math.maxInt(usize));

const TOKEN_QUERY: u32 = 0x0008;
const TokenUser: u32 = 1;
const TokenOwner: u32 = 4;

const SE_FILE_OBJECT: u32 = 1;
const OWNER_SECURITY_INFORMATION: u32 = 0x00000001;
const DACL_SECURITY_INFORMATION: u32 = 0x00000004;
const PROTECTED_DACL_SECURITY_INFORMATION: u32 = 0x80000000;

const READ_CONTROL: u32 = 0x00020000;
const WRITE_DAC: u32 = 0x00040000;
const FILE_ALL_ACCESS: u32 = 0x001F01FF;
const FILE_GENERIC_READ: u32 = 0x00120089;
const FILE_SHARE_ALL: u32 = 0x00000007;
const OPEN_EXISTING: u32 = 3;
const FILE_FLAG_OPEN_REPARSE_POINT: u32 = 0x00200000;
const FILE_FLAG_BACKUP_SEMANTICS: u32 = 0x02000000;

const BY_HANDLE_FILE_INFORMATION = extern struct {
    dwFileAttributes: u32,
    ftCreationTime: extern struct { dwLowDateTime: u32, dwHighDateTime: u32 },
    ftLastAccessTime: extern struct { dwLowDateTime: u32, dwHighDateTime: u32 },
    ftLastWriteTime: extern struct { dwLowDateTime: u32, dwHighDateTime: u32 },
    dwVolumeSerialNumber: u32,
    nFileSizeHigh: u32,
    nFileSizeLow: u32,
    nNumberOfLinks: u32,
    nFileIndexHigh: u32,
    nFileIndexLow: u32,
};

const ACL_REVISION: u32 = 2;
const AclSizeInformation: u32 = 2;
const ACCESS_ALLOWED_ACE_TYPE: u8 = 0;
const ACCESS_DENIED_ACE_TYPE: u8 = 1;
const OBJECT_INHERIT_ACE: u32 = 0x01;
const CONTAINER_INHERIT_ACE: u32 = 0x02;

const WinWorldSid: u32 = 1;
const WinLocalSystemSid: u32 = 22;

const SID_AND_ATTRIBUTES = extern struct {
    Sid: ?*anyopaque,
    Attributes: u32,
};

const TOKEN_USER = extern struct {
    User: SID_AND_ATTRIBUTES,
};

const TOKEN_OWNER = extern struct {
    Owner: ?*anyopaque,
};

const ACL_SIZE_INFORMATION = extern struct {
    AceCount: u32,
    AclBytesInUse: u32,
    AclBytesFree: u32,
};

const ACE_HEADER = extern struct {
    AceType: u8,
    AceFlags: u8,
    AceSize: u16,
};

const ACCESS_ALLOWED_ACE = extern struct {
    Header: ACE_HEADER,
    Mask: u32,
    SidStart: u32,
};

const LOCKFILE_FAIL_IMMEDIATELY: u32 = 0x00000001;
const LOCKFILE_EXCLUSIVE_LOCK: u32 = 0x00000002;
const ERROR_LOCK_VIOLATION: u32 = 33;
const ERROR_HANDLE_EOF: u32 = 38;
const ERROR_BROKEN_PIPE: u32 = 109;
const ERROR_IO_PENDING: u32 = 997;

const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?Handle = null,
};

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn CloseHandle(Handle) callconv(.winapi) i32;
extern "kernel32" fn LocalFree(?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn ReOpenFile(Handle, u32, u32, u32) callconv(.winapi) Handle;
extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, ?*anyopaque, u32, u32, ?Handle) callconv(.winapi) Handle;
extern "kernel32" fn GetFinalPathNameByHandleW(Handle, [*]u16, u32, u32) callconv(.winapi) u32;
extern "kernel32" fn GetFileInformationByHandle(Handle, *BY_HANDLE_FILE_INFORMATION) callconv(.winapi) i32;
extern "kernel32" fn LockFileEx(Handle, u32, u32, u32, u32, *OVERLAPPED) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?[*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn ReadFile(Handle, [*]u8, u32, *u32, ?*OVERLAPPED) callconv(.winapi) i32;
extern "kernel32" fn GetOverlappedResult(Handle, *OVERLAPPED, *u32, i32) callconv(.winapi) i32;

extern "advapi32" fn OpenProcessToken(Handle, u32, *Handle) callconv(.winapi) i32;
extern "advapi32" fn GetTokenInformation(Handle, u32, ?*anyopaque, u32, *u32) callconv(.winapi) i32;
extern "advapi32" fn EqualSid(*const anyopaque, *const anyopaque) callconv(.winapi) i32;
extern "advapi32" fn IsWellKnownSid(*const anyopaque, u32) callconv(.winapi) i32;
extern "advapi32" fn CreateWellKnownSid(u32, ?*anyopaque, ?*anyopaque, *u32) callconv(.winapi) i32;
extern "advapi32" fn InitializeAcl(*anyopaque, u32, u32) callconv(.winapi) i32;
extern "advapi32" fn AddAccessAllowedAce(*anyopaque, u32, u32, *const anyopaque) callconv(.winapi) i32;
extern "advapi32" fn AddAccessAllowedAceEx(*anyopaque, u32, u32, u32, *const anyopaque) callconv(.winapi) i32;
extern "advapi32" fn SetSecurityInfo(Handle, u32, u32, ?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn GetSecurityInfo(Handle, u32, u32, ?*?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, ?*?*anyopaque, ?*?*anyopaque) callconv(.winapi) u32;
extern "advapi32" fn GetAclInformation(*anyopaque, *anyopaque, u32, u32) callconv(.winapi) i32;
extern "advapi32" fn GetAce(*anyopaque, u32, *?*anyopaque) callconv(.winapi) i32;

const ProcessSids = struct {
    user_buf: [256]u8 align(8) = undefined,
    owner_buf: [256]u8 align(8) = undefined,
    user_sid: *const anyopaque,
    owner_sid: *const anyopaque,

    fn query(out: *ProcessSids) !void {
        var token: Handle = undefined;
        if (OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token) == 0) {
            return error.PrivateFilePermissionsUnavailable;
        }
        defer _ = CloseHandle(token);

        var needed: u32 = 0;
        if (GetTokenInformation(token, TokenUser, &out.user_buf, out.user_buf.len, &needed) == 0) {
            return error.PrivateFilePermissionsUnavailable;
        }
        const tu: *const TOKEN_USER = @ptrCast(@alignCast(&out.user_buf));
        out.user_sid = tu.User.Sid orelse return error.PrivateFilePermissionsUnavailable;

        needed = 0;
        if (GetTokenInformation(token, TokenOwner, &out.owner_buf, out.owner_buf.len, &needed) == 0) {
            out.owner_sid = out.user_sid;
        } else {
            const to: *const TOKEN_OWNER = @ptrCast(@alignCast(&out.owner_buf));
            out.owner_sid = to.Owner orelse out.user_sid;
        }
    }
};

fn reopenHandleForAccess(handle: Handle, desired_access: u32) ?Handle {
    const direct = ReOpenFile(handle, desired_access, FILE_SHARE_ALL, FILE_FLAG_BACKUP_SEMANTICS);
    if (direct != invalid_handle) return direct;

    // Windows rejects ReOpenFile access escalation on read-only directory handles
    // with ERROR_ACCESS_DENIED. Re-open the kernel-resolved NT path without
    // following reparse points and verify the NTFS volume+index identity matches.
    var orig_info: BY_HANDLE_FILE_INFORMATION = undefined;
    if (GetFileInformationByHandle(handle, &orig_info) == 0) return null;

    var wpath: [1024]u16 = undefined;
    const len = GetFinalPathNameByHandleW(handle, &wpath, wpath.len - 1, 0);
    if (len == 0 or len >= wpath.len) return null;
    wpath[len] = 0;

    const reopened = CreateFileW(
        @ptrCast(wpath[0..len :0].ptr),
        desired_access,
        FILE_SHARE_ALL,
        null,
        OPEN_EXISTING,
        FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
        null,
    );
    if (reopened == invalid_handle) return null;

    var new_info: BY_HANDLE_FILE_INFORMATION = undefined;
    if (GetFileInformationByHandle(reopened, &new_info) == 0 or
        new_info.dwVolumeSerialNumber != orig_info.dwVolumeSerialNumber or
        new_info.nFileIndexHigh != orig_info.nFileIndexHigh or
        new_info.nFileIndexLow != orig_info.nFileIndexLow)
    {
        _ = CloseHandle(reopened);
        return null;
    }
    return reopened;
}

/// Replace the handle's DACL with a protected owner-only ACL granting full
/// access exclusively to the current process user SID.
pub fn restrictHandleToOwner(handle: Handle) !void {
    return restrictHandleToOwnerImpl(handle, false);
}

/// Same as `restrictHandleToOwner`, additionally marking the ACE inheritable
/// for files and subdirectories created inside a private directory.
pub fn restrictDirHandleToOwner(handle: Handle) !void {
    return restrictHandleToOwnerImpl(handle, true);
}

fn restrictHandleToOwnerImpl(handle: Handle, inherit_children: bool) !void {
    var sids: ProcessSids = undefined;
    try ProcessSids.query(&sids);

    var acl_buf: [512]u8 align(8) = undefined;
    if (InitializeAcl(&acl_buf, acl_buf.len, ACL_REVISION) == 0) {
        return error.PrivateFilePermissionsUnavailable;
    }
    const ace_flags: u32 = if (inherit_children) (OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE) else 0;
    if (AddAccessAllowedAceEx(&acl_buf, ACL_REVISION, ace_flags, FILE_ALL_ACCESS, sids.user_sid) == 0) {
        return error.PrivateFilePermissionsUnavailable;
    }

    const sec_flags = DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION;
    if (SetSecurityInfo(handle, SE_FILE_OBJECT, sec_flags, null, null, &acl_buf, null) == 0) {
        return;
    }
    const dac_handle = reopenHandleForAccess(handle, WRITE_DAC | READ_CONTROL) orelse {
        return error.PrivateFilePermissionsUnavailable;
    };
    defer _ = CloseHandle(dac_handle);
    if (SetSecurityInfo(dac_handle, SE_FILE_OBJECT, sec_flags, null, null, &acl_buf, null) != 0) {
        return error.PrivateFilePermissionsUnavailable;
    }
}

/// Verify that `handle` is owned by the current user (or the process's default
/// owner SID, e.g. Administrators when elevated) and has a non-null DACL whose
/// allow ACEs grant access exclusively to the current user (or LocalSystem).
pub fn isHandlePrivate(handle: Handle) bool {
    var sids: ProcessSids = undefined;
    ProcessSids.query(&sids) catch return false;

    var owner_sid: ?*anyopaque = null;
    var dacl: ?*anyopaque = null;
    var sd: ?*anyopaque = null;

    var rc = GetSecurityInfo(
        handle,
        SE_FILE_OBJECT,
        OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
        &owner_sid,
        null,
        &dacl,
        null,
        &sd,
    );
    if (rc != 0) {
        const read_ctrl = reopenHandleForAccess(handle, READ_CONTROL) orelse return false;
        defer _ = CloseHandle(read_ctrl);
        rc = GetSecurityInfo(
            read_ctrl,
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &owner_sid,
            null,
            &dacl,
            null,
            &sd,
        );
        if (rc != 0) return false;
    }
    defer if (sd) |ptr| {
        _ = LocalFree(ptr);
    };

    const actual_owner = owner_sid orelse return false;
    const owner_ok = (EqualSid(actual_owner, sids.user_sid) != 0) or (EqualSid(actual_owner, sids.owner_sid) != 0);
    if (!owner_ok) return false;

    // A null DACL grants Everyone full access; reject explicitly.
    const acl = dacl orelse return false;
    var size_info: ACL_SIZE_INFORMATION = undefined;
    if (GetAclInformation(acl, &size_info, @sizeOf(ACL_SIZE_INFORMATION), AclSizeInformation) == 0) {
        return false;
    }
    if (size_info.AceCount == 0) return false;

    var saw_user_allow = false;
    for (0..size_info.AceCount) |i| {
        var ace_ptr: ?*anyopaque = null;
        if (GetAce(acl, @intCast(i), &ace_ptr) == 0) return false;
        const header: *const ACE_HEADER = @ptrCast(@alignCast(ace_ptr orelse return false));
        switch (header.AceType) {
            ACCESS_DENIED_ACE_TYPE => continue,
            ACCESS_ALLOWED_ACE_TYPE => {
                const ace: *const ACCESS_ALLOWED_ACE = @ptrCast(@alignCast(ace_ptr.?));
                const ace_sid: *const anyopaque = @ptrCast(&ace.SidStart);
                if (EqualSid(ace_sid, sids.user_sid) != 0) {
                    saw_user_allow = true;
                } else if (IsWellKnownSid(ace_sid, WinLocalSystemSid) != 0) {
                    continue;
                } else {
                    return false;
                }
            },
            else => return false,
        }
    }
    return saw_user_allow;
}

/// Acquire a non-blocking exclusive byte-range lock on a high sentinel byte
/// beyond any valid file content (SQLite/Git pattern). Mutual exclusion works
/// identically to POSIX advisory `flock`, while live readers (e.g. session
/// `forkSnapshot` or audit log inspection) never hit Windows mandatory
/// `ERROR_LOCK_VIOLATION` on content bytes.
pub fn tryLockSentinel(handle: Handle) !bool {
    var ov: OVERLAPPED = .{
        .Offset = 0xFFFF_FFFE,
        .OffsetHigh = 0x7FFF_FFFF,
    };
    if (LockFileEx(handle, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, 1, 0, &ov) != 0) {
        return true;
    }
    if (GetLastError() == ERROR_LOCK_VIOLATION) return false;
    return error.Unexpected;
}

/// Read all bytes from a Windows handle (supporting both synchronous files/pipes
/// and overlapped pipes such as OpenSSH or ConPTY stdin without hitting Zig's
/// synchronous `NtReadFile` `STATUS_PENDING` unreachable).
pub fn readAllHandle(handle: Handle, a: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const ev = CreateEventW(null, 1, 0, null) orelse return error.Unexpected;
    defer _ = CloseHandle(ev);

    var buf: [8192]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        var ov: OVERLAPPED = .{
            .Offset = @truncate(offset),
            .OffsetHigh = @truncate(offset >> 32),
            .hEvent = ev,
        };
        var got: u32 = 0;
        if (ReadFile(handle, &buf, buf.len, &got, &ov) == 0) {
            const err = GetLastError();
            if (err == ERROR_IO_PENDING) {
                if (GetOverlappedResult(handle, &ov, &got, 1) == 0) {
                    const ov_err = GetLastError();
                    if (ov_err == ERROR_BROKEN_PIPE or ov_err == ERROR_HANDLE_EOF) break;
                    return error.Unexpected;
                }
            } else if (err == ERROR_BROKEN_PIPE or err == ERROR_HANDLE_EOF) {
                break;
            } else {
                return error.Unexpected;
            }
        }
        if (got == 0) break;
        if (out.items.len + got > max_bytes) return error.StreamTooLong;
        try out.appendSlice(a, buf[0..got]);
        offset += got;
    }
    return out.toOwnedSlice(a);
}

/// Test-only helper: add Everyone (World) read access to verify negative DACL checks.
pub fn grantWorldReadForTest(handle: Handle) !void {
    var sids: ProcessSids = undefined;
    try ProcessSids.query(&sids);

    var world_sid: [68]u8 align(8) = undefined;
    var world_len: u32 = world_sid.len;
    if (CreateWellKnownSid(WinWorldSid, null, &world_sid, &world_len) == 0) {
        return error.PrivateFilePermissionsUnavailable;
    }

    var acl_buf: [512]u8 align(8) = undefined;
    if (InitializeAcl(&acl_buf, acl_buf.len, ACL_REVISION) == 0) return error.PrivateFilePermissionsUnavailable;
    if (AddAccessAllowedAce(&acl_buf, ACL_REVISION, FILE_ALL_ACCESS, sids.user_sid) == 0) return error.PrivateFilePermissionsUnavailable;
    if (AddAccessAllowedAce(&acl_buf, ACL_REVISION, FILE_GENERIC_READ, &world_sid) == 0) return error.PrivateFilePermissionsUnavailable;

    const sec_flags = DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION;
    if (SetSecurityInfo(handle, SE_FILE_OBJECT, sec_flags, null, null, &acl_buf, null) == 0) return;
    const dac_handle = reopenHandleForAccess(handle, WRITE_DAC | READ_CONTROL) orelse return error.PrivateFilePermissionsUnavailable;
    defer _ = CloseHandle(dac_handle);
    if (SetSecurityInfo(dac_handle, SE_FILE_OBJECT, sec_flags, null, null, &acl_buf, null) != 0) {
        return error.PrivateFilePermissionsUnavailable;
    }
}
