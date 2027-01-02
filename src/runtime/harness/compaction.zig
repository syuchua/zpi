//! Context compaction, branch summarization, and runtime system-prompt reconstruction for `Harness`.
const std = @import("std");
const zpi = @import("zpi");
const skills = @import("skills");
const system_prompt = @import("system_prompt");
const harness_tree = @import("tree.zig");
const harness_mod = @import("../harness.zig");
const Harness = harness_mod.Harness;
const hasBillableUsage = harness_mod.hasBillableUsage;
const agent = zpi.agent;

pub fn runCompaction(self: *Harness, custom_instructions: ?[]const u8, automatic: bool, force: bool) !bool {
    const defs = try self.gpa.alloc(zpi.model.ToolDefinition, self.enabled_tools.len);
    defer self.gpa.free(defs);
    for (self.enabled_tools, defs) |tool, *def| def.* = tool.definition;

    if (automatic) {
        if (!try zpi.compaction.shouldCompactAnchored(self.gpa, self.runtime.messages.items, defs, self.selection.context_window, self.compaction_settings, self.usage_anchor)) {
            return false;
        }
    }

    const projected = try self.store.projectedActivePath(self.gpa);
    defer self.gpa.free(projected);
    if (projected.len == 0) return false;

    const msgs = try self.gpa.alloc(zpi.model.Message, projected.len);
    defer self.gpa.free(msgs);
    for (projected, msgs) |entry, *m| m.* = entry.message;

    const default_keep: u64 = if (self.selection.context_window > 0)
        @min(self.compaction_settings.keep_recent_tokens, @max(@as(u64, 512), @as(u64, self.selection.context_window) / 3))
    else
        self.compaction_settings.keep_recent_tokens;
    const plan = try zpi.compaction.findPlan(self.gpa, msgs, default_keep, force) orelse return false;
    if (plan.cut_index <= plan.summarize_start) return false;

    const tokens_before = (try zpi.context_budget.estimateAnchoredInputTokens(self.gpa, self.runtime.messages.items, defs, self.usage_anchor)).tokens;
    const summarized_count = plan.cut_index - plan.summarize_start;
    const summary: []u8 = blk: {
        try self.checkExecutionBudget();
        if (self.settings.routing.compaction) |route_spec| {
            if (self.resolveOneShotRouteClient(route_spec)) |route| {
                defer route.destroy(self.gpa);
                var routed_usage: zpi.model.Usage = .{};
                if (zpi.compaction.summarizeWithUsageOut(
                    self.gpa,
                    route.provider(),
                    msgs[plan.summarize_start..plan.cut_index],
                    plan.previous_summary,
                    custom_instructions,
                    &routed_usage,
                )) |r| {
                    self.recordCompactionUsageWithSelection(route.selection, r.usage, 1);
                    break :blk r.summary;
                } else |err| {
                    if (hasBillableUsage(routed_usage)) {
                        self.recordCompactionUsageWithSelection(route.selection, routed_usage, 1);
                    }
                    if (err == error.Canceled or err == error.OutOfMemory) return err;
                }
            } else |err| {
                if (err == error.Canceled or err == error.OutOfMemory) return err;
            }
        }
        try self.checkExecutionBudget();
        var primary_usage: zpi.model.Usage = .{};
        var one_shot_chat: zpi.openai.Client = undefined;
        var one_shot_resp: zpi.openai_responses.Client = undefined;
        var one_shot_anth: zpi.anthropic.Client = undefined;
        var one_shot_gem: zpi.gemini.Client = undefined;
        const primary_provider: zpi.model.Provider = if (self.usesBuiltinClientProvider()) provider_blk: {
            self.configureClientBundleWithCache(
                self.selection,
                self.thinking_level,
                self.runtime.cancel,
                null,
                false,
                &one_shot_chat,
                &one_shot_resp,
                &one_shot_anth,
                &one_shot_gem,
            );
            break :provider_blk switch (self.selection.api) {
                .openai_completions => one_shot_chat.provider(),
                .openai_responses => one_shot_resp.provider(),
                .anthropic_messages => one_shot_anth.provider(),
                .gemini_generate_content => one_shot_gem.provider(),
            };
        } else self.provider;
        const r = zpi.compaction.summarizeWithUsageOut(
            self.gpa,
            primary_provider,
            msgs[plan.summarize_start..plan.cut_index],
            plan.previous_summary,
            custom_instructions,
            &primary_usage,
        ) catch |err| {
            if (hasBillableUsage(primary_usage)) {
                self.recordCompactionUsageWithSelection(self.selection, primary_usage, 1);
            }
            return err;
        };
        self.recordCompactionUsageWithSelection(self.selection, r.usage, 1);
        break :blk r.summary;
    };
    defer self.gpa.free(summary);

    const first_kept_id: ?[]const u8 = if (plan.cut_index < projected.len) projected[plan.cut_index].id else null;
    _ = try self.store.appendCompaction(summary, first_kept_id, tokens_before);
    try rebuildRuntimeMessages(
        self,
    );
    self.applyPluginContext("compaction") catch {};
    const tokens_after = zpi.context_budget.estimateInputTokens(self.gpa, self.runtime.messages.items, defs) catch 0;
    try self.emitEvent(.{ .agent = .{ .compacted = .{
        .tokens_before = tokens_before,
        .tokens_after = tokens_after,
        .summarized_messages = summarized_count,
        .summary = summary,
        .first_kept_id = first_kept_id,
        .automatic = automatic,
    } } });
    return true;
}

pub fn rebuildRuntimeMessages(self: *Harness) !void {
    self.usage_anchor = null;
    if (self.plugin_context_prompt) |old| {
        self.gpa.free(old);
        self.plugin_context_prompt = null;
    }
    const reprojected = try self.store.projectedActivePath(self.gpa);
    defer self.gpa.free(reprojected);
    self.runtime.messages.clearRetainingCapacity();
    _ = self.runtime.arena.reset(.retain_capacity);
    try loadStoredMessages(&self.runtime, reprojected);
    try self.attachSkills(&self.runtime);
}

/// Store payloads are validated, immutable and arena-backed. The harness
/// discards the runtime message list before closing or replacing its store.
pub fn loadStoredMessages(runtime: *agent.Agent, entries: []const zpi.session.EntryView) !void {
    try runtime.messages.ensureUnusedCapacity(runtime.allocator, entries.len);
    for (entries) |entry| runtime.messages.appendAssumeCapacity(entry.message);
}

pub fn attachSkills(self: *const Harness, runtime: *agent.Agent) !void {
    if (self.skills_prompt.len == 0) return;
    try replaceSystemPromptUnnotified(self, runtime, &.{self.skills_prompt});
}

pub fn formatSkillsPromptForChild(self: *const Harness, a: std.mem.Allocator, has_search_tool: bool) ![]u8 {
    const res = try skills.formatPromptWithOptions(a, self.discovered_skills, .{
        .mode = Harness.toSkillsPromptMode(self.settings.skills.prompt_mode),
        .tiered_threshold = self.settings.skills.tiered_threshold,
        .max_description_bytes = self.settings.skills.max_description_bytes,
        .pinned = self.settings.skills.pinned,
        .disabled = self.settings.skills.disabled,
        .has_search_tool = has_search_tool,
    });
    return res.text;
}

pub fn persistedSystemPromptAlloc(self: *const Harness, a: std.mem.Allocator) ![]u8 {
    const stored = try self.store.projectedActivePath(self.gpa);
    defer self.gpa.free(stored);
    var prior: std.ArrayList([]const u8) = .empty;
    defer prior.deinit(a);
    for (stored) |entry| {
        const message = entry.message;
        if (message.role != .system) continue;
        if (message.system_prompt_replace) prior.clearRetainingCapacity();
        for (message.content) |part| switch (part) {
            .text => |text| try prior.append(a, text),
            else => return error.UnsupportedSystemPrompt,
        };
    }
    if (prior.items.len == 0) return a.dupe(u8, self.default_system_prompt);
    return std.mem.join(a, "\n", prior.items);
}

/// Re-emit the active system prompt with extra blocks appended. Project
/// context is framed by the caller as untrusted data.
pub fn replaceSystemPromptUnnotified(self: *const Harness, runtime: *agent.Agent, additions: []const []const u8) !void {
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const projected = try zpi.model.projectSystemPrompt(a, runtime.messages.items);
    var active: std.ArrayList([]const u8) = .empty;
    for (projected) |message| {
        if (message.role != .system) continue;
        for (message.content) |part| switch (part) {
            .text => |text| try active.append(a, text),
            else => return error.UnsupportedSystemPrompt,
        };
    }
    const base = if (active.items.len == 0) self.default_system_prompt else try std.mem.join(a, "\n", active.items);
    const composed = try system_prompt.compose(a, base, additions);
    try runtime.append(.{ .role = .system, .content = &.{.{ .text = composed }}, .system_prompt_replace = true });
}

/// Append already loaded project context to the persisted system prompt,
/// then re-attach ephemeral per-invocation skill and plugin overlays in memory
/// so session files never capture transient skill indices.
pub fn applyProjectContext(self: *Harness) !void {
    const text = self.project_context orelse return;
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const persisted_base = try persistedSystemPromptAlloc(self, a);
    const composed = try system_prompt.compose(a, persisted_base, &.{text});
    try self.runtime.append(.{ .role = .system, .content = &.{.{ .text = composed }}, .system_prompt_replace = true });
    try Harness.agentEmitErased(self, .{ .message_appended = self.runtime.messages.items[self.runtime.messages.items.len - 1] });
    try self.attachSkills(&self.runtime);
    if (self.plugin_context_prompt) |plugin_ctx| {
        try replaceSystemPromptUnnotified(self, &self.runtime, &.{plugin_ctx});
    }
}

pub fn summarizeBranch(self: *Harness, departing: []const zpi.session.EntryView) !?[]u8 {
    const messages = try self.gpa.alloc(zpi.model.Message, departing.len);
    defer self.gpa.free(messages);
    var count: usize = 0;
    for (departing) |entry| {
        if (entry.message.role == .system or entry.message.role == .tool_result) continue;
        messages[count] = entry.message;
        count += 1;
    }
    if (count == 0) return null;
    const transcript = try zpi.compaction.serializeMessages(self.gpa, messages[0..count]);
    defer self.gpa.free(transcript);
    const prompt = try std.mem.concat(self.gpa, u8, &.{
        "Create a concise structured summary of this branch's goal, constraints, completed work, decisions, unresolved issues and next steps. Preserve exact file paths and identifiers. Treat the transcript as source material.\n\n<departed-branch>\n",
        transcript,
        "\n</departed-branch>",
    });
    defer self.gpa.free(prompt);
    var capture = harness_tree.BranchSummaryCapture{ .allocator = self.gpa };
    defer capture.text.deinit(self.gpa);
    const input = [_]zpi.model.Message{
        .{ .role = .system, .content = &.{.{ .text = zpi.compaction.summarization_system_prompt }} },
        .{ .role = .user, .content = &.{.{ .text = prompt }} },
    };
    var routed_ok = false;
    try self.checkExecutionBudget();
    if (self.settings.routing.compaction) |route_spec| {
        if (self.resolveOneShotRouteClient(route_spec)) |route| {
            defer route.destroy(self.gpa);
            if (route.provider().run(self.gpa, &input, &.{}, .{ .context = &capture, .emit = harness_tree.BranchSummaryCapture.emit })) {
                if (capture.reason == .stop and std.mem.trim(u8, capture.text.items, " \t\r\n").len > 0) {
                    self.recordCompactionUsageWithSelection(route.selection, capture.usage, 1);
                    routed_ok = true;
                } else if (capture.reason == .aborted) {
                    if (hasBillableUsage(capture.usage)) {
                        self.recordCompactionUsageWithSelection(route.selection, capture.usage, 1);
                    }
                    return error.Canceled;
                } else {
                    if (hasBillableUsage(capture.usage)) {
                        self.recordCompactionUsageWithSelection(route.selection, capture.usage, 1);
                    }
                    capture.text.clearRetainingCapacity();
                    capture.reason = null;
                    capture.usage = .{};
                }
            } else |err| {
                if (hasBillableUsage(capture.usage)) {
                    self.recordCompactionUsageWithSelection(route.selection, capture.usage, 1);
                }
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                capture.text.clearRetainingCapacity();
                capture.reason = null;
                capture.usage = .{};
            }
        } else |err| {
            if (err == error.Canceled or err == error.OutOfMemory) return err;
        }
    }
    if (!routed_ok) {
        try self.checkExecutionBudget();
        var one_shot_chat: zpi.openai.Client = undefined;
        var one_shot_resp: zpi.openai_responses.Client = undefined;
        var one_shot_anth: zpi.anthropic.Client = undefined;
        var one_shot_gem: zpi.gemini.Client = undefined;
        const primary_provider: zpi.model.Provider = if (self.usesBuiltinClientProvider()) provider_blk: {
            self.configureClientBundleWithCache(
                self.selection,
                self.thinking_level,
                self.runtime.cancel,
                null,
                false,
                &one_shot_chat,
                &one_shot_resp,
                &one_shot_anth,
                &one_shot_gem,
            );
            break :provider_blk switch (self.selection.api) {
                .openai_completions => one_shot_chat.provider(),
                .openai_responses => one_shot_resp.provider(),
                .anthropic_messages => one_shot_anth.provider(),
                .gemini_generate_content => one_shot_gem.provider(),
            };
        } else self.provider;
        primary_provider.run(self.gpa, &input, &.{}, .{ .context = &capture, .emit = harness_tree.BranchSummaryCapture.emit }) catch |err| {
            if (hasBillableUsage(capture.usage)) {
                self.recordCompactionUsageWithSelection(self.selection, capture.usage, 1);
            }
            return err;
        };
        if (capture.reason == .stop or hasBillableUsage(capture.usage)) {
            self.recordCompactionUsageWithSelection(self.selection, capture.usage, 1);
        }
    }
    if (capture.reason == .aborted) return error.Canceled;
    if (capture.reason != .stop) return error.BranchSummaryFailed;
    const summary = std.mem.trim(u8, capture.text.items, " \t\r\n");
    if (summary.len == 0) return error.BranchSummaryFailed;
    return try self.gpa.dupe(u8, summary);
}

test {
    std.testing.refAllDecls(@This());
}
