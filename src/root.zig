const std = @import("std");
pub const perf_trace = @import("core/perf_trace.zig");
pub const VERSION = @import("version").VERSION;
pub const RELEASE_NOTES = @embedFile("release_notes");
pub const sse = @import("sse");
pub const model = @import("model");
pub const openai = @import("openai");
pub const openai_responses = @import("openai_responses");
pub const anthropic = @import("anthropic");
pub const gemini = @import("gemini");
pub const extensions = @import("extensions");
pub const extension_tools = @import("extension_tools");
pub const native_runtime = @import("native_runtime");
pub const native_tools = @import("native_tools");
pub const agent = @import("agent");
pub const tools = @import("tools");
pub const web_search = @import("web_search");
pub const bg_tasks = @import("bg_tasks");
pub const session = @import("session");
pub const mcp = @import("mcp");
pub const mcp_tools = @import("mcp_tools");
pub const skill_tools = @import("skill_tools");
pub const context_budget = @import("context_budget");
pub const context_store = @import("context_store");
pub const code_mode = @import("code_mode");
pub const compaction = @import("compaction");
pub const security = @import("security");
pub const sandbox = @import("sandbox");
pub const audit = @import("audit");

pub const ProviderError = error{
    MissingApiKey,
    HttpRequestFailed,
    InvalidResponse,
    StreamClosed,
    UnsupportedProvider,
};

pub const ToolResult = struct {
    content: []const u8,
    is_error: bool = false,
};

pub const ToolHandler = *const fn (std.mem.Allocator, []const u8) anyerror!ToolResult;
pub const RegisteredTool = struct {
    name: []const u8,
    description: []const u8,
    handler: ToolHandler,
};

pub fn validateToolName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |char| {
        if (!(std.ascii.isAlphanumeric(char) or char == '_' or char == '-')) return false;
    }
    return true;
}

test "tool names accept safe identifiers only" {
    try std.testing.expect(validateToolName("read_file"));
    try std.testing.expect(validateToolName("tool-2"));
    try std.testing.expect(!validateToolName(""));
    try std.testing.expect(!validateToolName("../secret"));
    try std.testing.expect(!validateToolName("bad.name"));
    var long_name: [65]u8 = undefined;
    @memset(&long_name, 'a');
    try std.testing.expect(!validateToolName(&long_name));
}
