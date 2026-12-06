//! Self-contained Zig C ABI mirror of `include/zpi_plugin.h` and `include/zpi_plugin_runtime.h`.
//! Allows compiling standalone Zig native plugins outside the Zpi source tree.

pub const abi_major: u32 = 1;
pub const abi_minor: u32 = 0;

pub const cap_values: u64 = 1;
pub const cap_tools: u64 = 2;

pub const poll_pending: u32 = 0;
pub const poll_progress: u32 = 1;
pub const poll_complete: u32 = 2;
pub const poll_failed: u32 = 3;
pub const poll_canceled: u32 = 4;

pub const Tag = enum(u32) {
    null = 0,
    bool = 1,
    i64 = 2,
    u64 = 3,
    f64 = 4,
    number = 5,
    string = 6,
    bytes = 7,
    list = 8,
    object = 9,
};

pub const Span = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    pub fn fromSlice(s: []const u8) Span {
        return .{ .ptr = if (s.len == 0) null else s.ptr, .len = s.len };
    }

    pub fn asSlice(self: Span) ?[]const u8 {
        if (self.len == 0) return "";
        const p = self.ptr orelse return null;
        return p[0..self.len];
    }
};

pub const List = extern struct { ptr: ?[*]const Value, len: usize };
pub const Object = extern struct { ptr: ?[*]const Entry, len: usize };

pub const Payload = extern union {
    boolean: u8,
    signed_integer: i64,
    unsigned_integer: u64,
    float_number: f64,
    span: Span,
    list: List,
    object: Object,
};

pub const Value = extern struct {
    tag: u32,
    flags: u32 = 0,
    payload: Payload,
};

pub const Entry = extern struct {
    key: Span,
    value: Value,
};

pub const ReleaseFn = *const fn (?*anyopaque) callconv(.c) void;

pub const OwnedValue = extern struct {
    value: Value,
    context: ?*anyopaque,
    release: ?ReleaseFn,
};

pub const Header = extern struct {
    abi_major: u32,
    abi_minor: u32,
    struct_size: u32,
    reserved: u32,
    required_capabilities: u64,
};

pub const Host = extern struct {
    abi_major: u32,
    abi_minor: u32,
    struct_size: u32,
    reserved: u32,
    capabilities: u64,
};

pub const Tool = extern struct {
    name: Span,
    description: Span,
    parameters: Value,
};

pub const Call = extern struct {
    call_id: Span,
    cwd: Span,
    arguments: Value,
};

pub const Poll = extern struct {
    state: u32,
    reserved: u32,
    output: OwnedValue,
};

pub const PluginTable = extern struct {
    abi_major: u32,
    abi_minor: u32,
    struct_size: u32,
    reserved: u32,
    required_capabilities: u64,
    create: *const fn (*const Host, *?*anyopaque) callconv(.c) i32,
    shutdown: *const fn (?*anyopaque) callconv(.c) i32,
    tool_count: *const fn (?*anyopaque) callconv(.c) u32,
    tool_at: *const fn (?*anyopaque, u32, *Tool) callconv(.c) i32,
    start: *const fn (?*anyopaque, u32, *const Call, *?*anyopaque) callconv(.c) i32,
    poll: *const fn (?*anyopaque, ?*anyopaque, *Poll) callconv(.c) i32,
    cancel: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) i32,
    destroy: *const fn (?*anyopaque, ?*anyopaque) callconv(.c) void,
    name: Span,
};
