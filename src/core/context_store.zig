//! Session-scoped off-context index and BM25 search engine for Context Mode.
//!
//! Large tool outputs (`bash`, `read`, `grep`, `find`, `web_fetch`, `code_exec`,
//! MCP tools, etc.) are indexed in memory with an O(1) line-offset table so the
//! conversation receives a compact structured digest + handle (`ctx_N`) instead
//! of flooding the context window or discarding details via truncation.
//! The model can retrieve exact snippets on demand via `context_search` and
//! `context_read`.
const std = @import("std");
const builtin = @import("builtin");
const is_wasm = builtin.target.cpu.arch.isWasm();
const agent = if (is_wasm) struct {} else @import("agent");
const context_budget = @import("context_budget");

const StoreIo = if (is_wasm) void else std.Io;
const StoreMutex = if (is_wasm) struct {
    pub const init: @This() = .{};
    pub fn lockUncancelable(_: *@This(), _: void) void {}
    pub fn unlock(_: *@This(), _: void) void {}
} else std.Io.Mutex;

pub const Mode = enum {
    off,
    auto,
    on,

    pub fn parse(value: []const u8) ?Mode {
        if (std.mem.eql(u8, value, "off")) return .off;
        if (std.mem.eql(u8, value, "auto")) return .auto;
        if (std.mem.eql(u8, value, "on")) return .on;
        return null;
    }

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .off => "off",
            .auto => "auto",
            .on => "on",
        };
    }
};

pub const Policy = struct {
    mode: Mode = .auto,
    /// Minimum output bytes to trigger indexing in `auto` mode (16 KiB ≈ 4.5k tokens).
    threshold_bytes: usize = 16 * 1024,
    /// Minimum output bytes to trigger indexing in aggressive `on` mode (4 KiB ≈ 1.1k tokens).
    on_threshold_bytes: usize = 4 * 1024,
    /// UTF-8 safe leading bytes kept verbatim in the digest.
    preview_head_bytes: usize = 1200,
    /// UTF-8 safe trailing bytes kept verbatim in the digest.
    preview_tail_bytes: usize = 600,
    /// Maximum stored entries per session before FIFO eviction.
    max_entries: usize = 128,
    /// Maximum aggregate raw bytes stored per session (32 MiB).
    max_total_bytes: usize = 32 * 1024 * 1024,

    pub fn effectiveThreshold(self: Policy) ?usize {
        return switch (self.mode) {
            .off => null,
            .auto => @max(@as(usize, 1024), self.threshold_bytes),
            .on => @max(@as(usize, 1024), @min(self.on_threshold_bytes, self.threshold_bytes)),
        };
    }
};

pub const Stats = struct {
    mode: Mode = .auto,
    threshold_bytes: usize = 16 * 1024,
    indexed_count: usize = 0,
    active_entries: usize = 0,
    active_raw_bytes: usize = 0,
    raw_bytes_total: u64 = 0,
    digest_bytes_total: u64 = 0,
    bytes_saved_total: u64 = 0,
    tokens_saved_estimate: u64 = 0,
    search_calls: u64 = 0,
    read_calls: u64 = 0,
};

pub const EntrySummary = struct {
    id: []u8,
    tool_name: []u8,
    hint: []u8,
    raw_bytes: usize,
    digest_bytes: usize,
    line_count: usize,
    is_error: bool,
};

const Entry = struct {
    id: []u8,
    tool_name: []u8,
    hint: []u8,
    content: []u8,
    line_offsets: []usize,
    raw_bytes: usize,
    digest_bytes: usize,
    is_error: bool,

    fn deinit(self: *Entry, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.tool_name);
        allocator.free(self.hint);
        allocator.free(self.content);
        allocator.free(self.line_offsets);
    }

    fn lineCount(self: *const Entry) usize {
        return self.line_offsets.len;
    }

    /// 0-indexed line slice without trailing '\r' or '\n'.
    fn lineText(self: *const Entry, idx: usize) []const u8 {
        if (idx >= self.line_offsets.len) return "";
        const start = self.line_offsets[idx];
        var end = if (idx + 1 < self.line_offsets.len) self.line_offsets[idx + 1] else self.content.len;
        if (end > start and self.content[end - 1] == '\n') end -= 1;
        if (end > start and self.content[end - 1] == '\r') end -= 1;
        return self.content[start..end];
    }
};

pub const ContextStore = struct {
    allocator: std.mem.Allocator,
    io: StoreIo,
    mutex: StoreMutex = .init,
    policy: Policy = .{},
    entries: std.ArrayList(Entry) = .empty,
    next_id: u64 = 1,
    active_raw_bytes: usize = 0,
    indexed_count: usize = 0,
    raw_bytes_total: u64 = 0,
    digest_bytes_total: u64 = 0,
    bytes_saved_total: u64 = 0,
    tokens_saved_estimate: u64 = 0,
    search_calls: u64 = 0,
    read_calls: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: StoreIo, policy: Policy) ContextStore {
        return .{
            .allocator = allocator,
            .io = io,
            .policy = policy,
        };
    }

    pub fn deinit(self: *ContextStore) void {
        self.clear();
        self.entries.deinit(self.allocator);
    }

    pub fn clear(self: *ContextStore) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.entries.items) |*entry| entry.deinit(self.allocator);
        self.entries.clearRetainingCapacity();
        self.active_raw_bytes = 0;
        self.next_id = 1;
        self.indexed_count = 0;
        self.raw_bytes_total = 0;
        self.digest_bytes_total = 0;
        self.bytes_saved_total = 0;
        self.tokens_saved_estimate = 0;
        self.search_calls = 0;
        self.read_calls = 0;
    }

    pub fn setPolicy(self: *ContextStore, policy: Policy) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.policy = policy;
    }

    pub fn setMode(self: *ContextStore, mode: Mode) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.policy.mode = mode;
    }

    pub fn stats(self: *ContextStore) Stats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .mode = self.policy.mode,
            .threshold_bytes = self.policy.effectiveThreshold() orelse self.policy.threshold_bytes,
            .indexed_count = self.indexed_count,
            .active_entries = self.entries.items.len,
            .active_raw_bytes = self.active_raw_bytes,
            .raw_bytes_total = self.raw_bytes_total,
            .digest_bytes_total = self.digest_bytes_total,
            .bytes_saved_total = self.bytes_saved_total,
            .tokens_saved_estimate = self.tokens_saved_estimate,
            .search_calls = self.search_calls,
            .read_calls = self.read_calls,
        };
    }

    /// Returns a caller-owned snapshot of all indexed entry summaries.
    /// Acquires `self.mutex` internally; safe to call concurrently with indexing
    /// or search. The caller must release the returned slice and its strings
    /// using `freeSummaries(allocator, items)`.
    pub fn listSummariesAlloc(self: *ContextStore, allocator: std.mem.Allocator) ![]EntrySummary {
        return self.cloneEntriesAlloc(EntrySummary, allocator, cloneSummaryEntry, freeSummaryFields);
    }

    /// Releases a slice previously returned by `listSummariesAlloc` using the
    /// same `allocator`.
    pub fn freeSummaries(allocator: std.mem.Allocator, items: []EntrySummary) void {
        for (items) |item| freeSummaryFields(allocator, item);
        allocator.free(items);
    }

    pub const SerializedEntry = struct {
        id: []u8,
        tool_name: []u8,
        hint: []u8,
        content: []u8,
        raw_bytes: usize,
        digest_bytes: usize,
        is_error: bool,
    };

    /// Returns a caller-owned deep copy of all indexed entries (including full
    /// raw content) for persistence across sessions. Acquires `self.mutex`
    /// internally; the caller must release the returned slice using
    /// `freeSerializedEntries(allocator, items)`.
    pub fn exportEntriesAlloc(self: *ContextStore, allocator: std.mem.Allocator) ![]SerializedEntry {
        return self.cloneEntriesAlloc(SerializedEntry, allocator, cloneSerializedEntry, freeSerializedFields);
    }

    /// Releases a slice previously returned by `exportEntriesAlloc` using the
    /// same `allocator`.
    pub fn freeSerializedEntries(allocator: std.mem.Allocator, items: []SerializedEntry) void {
        for (items) |item| freeSerializedFields(allocator, item);
        allocator.free(items);
    }

    fn cloneEntriesAlloc(
        self: *ContextStore,
        comptime T: type,
        allocator: std.mem.Allocator,
        comptime cloneOne: fn (std.mem.Allocator, Entry) std.mem.Allocator.Error!T,
        comptime freeOne: fn (std.mem.Allocator, T) void,
    ) ![]T {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var list = try allocator.alloc(T, self.entries.items.len);
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |item| freeOne(allocator, item);
            allocator.free(list);
        }
        for (self.entries.items, 0..) |entry, i| {
            list[i] = try cloneOne(allocator, entry);
            filled += 1;
        }
        return list;
    }

    fn cloneSummaryEntry(allocator: std.mem.Allocator, entry: Entry) std.mem.Allocator.Error!EntrySummary {
        const id = try allocator.dupe(u8, entry.id);
        errdefer allocator.free(id);
        const tool_name = try allocator.dupe(u8, entry.tool_name);
        errdefer allocator.free(tool_name);
        const hint = try allocator.dupe(u8, entry.hint);
        errdefer allocator.free(hint);
        return .{
            .id = id,
            .tool_name = tool_name,
            .hint = hint,
            .raw_bytes = entry.raw_bytes,
            .digest_bytes = entry.digest_bytes,
            .line_count = entry.lineCount(),
            .is_error = entry.is_error,
        };
    }

    fn freeSummaryFields(allocator: std.mem.Allocator, item: EntrySummary) void {
        allocator.free(item.id);
        allocator.free(item.tool_name);
        allocator.free(item.hint);
    }

    fn cloneSerializedEntry(allocator: std.mem.Allocator, entry: Entry) std.mem.Allocator.Error!SerializedEntry {
        const id = try allocator.dupe(u8, entry.id);
        errdefer allocator.free(id);
        const tool_name = try allocator.dupe(u8, entry.tool_name);
        errdefer allocator.free(tool_name);
        const hint = try allocator.dupe(u8, entry.hint);
        errdefer allocator.free(hint);
        const content = try allocator.dupe(u8, entry.content);
        errdefer allocator.free(content);
        return .{
            .id = id,
            .tool_name = tool_name,
            .hint = hint,
            .content = content,
            .raw_bytes = entry.raw_bytes,
            .digest_bytes = entry.digest_bytes,
            .is_error = entry.is_error,
        };
    }

    fn freeSerializedFields(allocator: std.mem.Allocator, item: SerializedEntry) void {
        allocator.free(item.id);
        allocator.free(item.tool_name);
        allocator.free(item.hint);
        allocator.free(item.content);
    }

    /// Restores a previously exported entry (preserving its `ctx_N` ID and line
    /// index). Copies all input slices into `self.allocator` under `self.mutex`
    /// and advances `next_id` past `id` if numeric. Does not enforce FIFO caps.
    pub fn restoreEntry(
        self: *ContextStore,
        id: []const u8,
        tool_name: []const u8,
        hint: []const u8,
        content: []const u8,
        digest_bytes: usize,
        is_error: bool,
    ) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const id_dup = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_dup);
        const tn_dup = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(tn_dup);
        const hint_dup = try self.allocator.dupe(u8, hint);
        errdefer self.allocator.free(hint_dup);
        const content_dup = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(content_dup);
        const line_offsets = try buildLineOffsets(self.allocator, content_dup);
        errdefer self.allocator.free(line_offsets);

        try self.entries.append(self.allocator, .{
            .id = id_dup,
            .tool_name = tn_dup,
            .hint = hint_dup,
            .content = content_dup,
            .line_offsets = line_offsets,
            .raw_bytes = content_dup.len,
            .digest_bytes = digest_bytes,
            .is_error = is_error,
        });
        self.active_raw_bytes += content_dup.len;
        self.indexed_count += 1;
        self.raw_bytes_total += content_dup.len;
        self.digest_bytes_total += digest_bytes;
        self.bytes_saved_total += content_dup.len -| digest_bytes;
        self.tokens_saved_estimate += (content_dup.len -| digest_bytes) * 2 / 7;

        if (std.mem.startsWith(u8, id, "ctx_")) {
            if (std.fmt.parseInt(u64, id["ctx_".len..], 10)) |num| {
                if (num >= self.next_id) self.next_id = num + 1;
            } else |_| {}
        }
    }

    pub fn isExcludedTool(tool_name: []const u8) bool {
        inline for (.{ "context_search", "context_read", "todo", "ask_user" }) |excluded| {
            if (std.mem.eql(u8, tool_name, excluded)) return true;
        }
        return false;
    }

    /// Indexes `text` if policy applies and returns a compact digest owned by
    /// `out_allocator`. Returns `null` when the output stays verbatim.
    /// Acquires `self.mutex` internally; stores deep copies in `self.allocator`
    /// and may evict older entries FIFO to stay within `policy` bounds.
    /// Does not retain references to `tool_name`, `hint`, or `text`.
    pub fn maybeIndexAlloc(
        self: *ContextStore,
        out_allocator: std.mem.Allocator,
        tool_name: []const u8,
        hint: []const u8,
        text: []const u8,
        is_error: bool,
    ) !?[]u8 {
        if (isExcludedTool(tool_name)) return null;
        if (text.len == 0) return null;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const threshold = self.policy.effectiveThreshold() orelse return null;
        // Keep moderate errors verbatim so the model immediately sees full stack traces,
        // while still indexing genuinely huge error dumps (>= 2x threshold).
        const eff_threshold = if (is_error) threshold *| 2 else threshold;
        if (text.len < eff_threshold) return null;
        // Skip already-indexed digests.
        if (std.mem.startsWith(u8, text, "[Context Mode:")) return null;

        const id_num = self.next_id;
        const id_str = try self.allocator.print("ctx_{d}", .{id_num});
        errdefer self.allocator.free(id_str);

        const line_offsets = try buildLineOffsets(self.allocator, text);
        errdefer self.allocator.free(line_offsets);

        const digest = try buildDigestAlloc(
            out_allocator,
            id_str,
            tool_name,
            hint,
            text,
            line_offsets,
            self.policy,
            is_error,
        );
        errdefer out_allocator.free(digest);
        if (digest.len + 256 >= text.len) {
            out_allocator.free(digest);
            self.allocator.free(line_offsets);
            self.allocator.free(id_str);
            return null;
        }

        const owned_tool = try self.allocator.dupe(u8, tool_name);
        errdefer self.allocator.free(owned_tool);
        const clipped_hint = clipUtf8(std.mem.trim(u8, hint, " \t\r\n"), 120);
        const owned_hint = try self.allocator.dupe(u8, clipped_hint);
        errdefer self.allocator.free(owned_hint);
        const owned_content = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned_content);

        // Reserve slot capacity before FIFO eviction so allocation failure
        // cannot both evict live entries and fail to insert the new one.
        try self.entries.ensureUnusedCapacity(self.allocator, 1);

        // Enforce entry & memory caps via FIFO eviction.
        while (self.entries.items.len > 0 and
            (self.entries.items.len >= self.policy.max_entries or
                self.active_raw_bytes +| owned_content.len > self.policy.max_total_bytes))
        {
            var oldest = self.entries.orderedRemove(0);
            self.active_raw_bytes -|= oldest.raw_bytes;
            oldest.deinit(self.allocator);
        }

        self.entries.appendAssumeCapacity(.{
            .id = id_str,
            .tool_name = owned_tool,
            .hint = owned_hint,
            .content = owned_content,
            .line_offsets = line_offsets,
            .raw_bytes = text.len,
            .digest_bytes = digest.len,
            .is_error = is_error,
        });
        self.next_id += 1;
        self.active_raw_bytes += text.len;
        self.indexed_count += 1;
        self.raw_bytes_total +|= text.len;
        self.digest_bytes_total +|= digest.len;
        const saved_bytes = text.len -| digest.len;
        self.bytes_saved_total +|= saved_bytes;
        const raw_tok = context_budget.estimateTextTokens(text) catch (text.len / 4);
        const digest_tok = context_budget.estimateTextTokens(digest) catch (digest.len / 4);
        self.tokens_saved_estimate +|= raw_tok -| digest_tok;

        return digest;
    }

    pub fn searchAlloc(
        self: *ContextStore,
        allocator: std.mem.Allocator,
        query: []const u8,
        entry_id: ?[]const u8,
        limit: usize,
        context_lines: usize,
    ) ![]u8 {
        const trimmed_query = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed_query.len == 0) return error.EmptyQuery;

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.search_calls += 1;

        if (self.entries.items.len == 0) {
            return try allocator.dupe(u8, "No indexed outputs in Context Mode yet.");
        }

        const clamped_limit = @min(@max(limit, 1), 20);
        const clamped_ctx = @min(context_lines, 10);

        var scratch_arena = std.heap.ArenaAllocator.init(allocator);
        defer scratch_arena.deinit();
        const scratch = scratch_arena.allocator();

        const query_terms = try tokenizeLower(scratch, trimmed_query);
        const query_lower = try lowerAsciiAlloc(scratch, trimmed_query);

        const ChunkRef = struct {
            entry_idx: usize,
            start_line: usize, // 0-indexed
            end_line: usize, // exclusive
            text: []const u8,
            term_count: usize,
        };

        var chunks: std.ArrayList(ChunkRef) = .empty;
        const chunk_lines: usize = 16;
        var matched_entry_found = false;

        for (self.entries.items, 0..) |*entry, ei| {
            if (entry_id) |want_id| {
                if (!std.mem.eql(u8, entry.id, want_id)) continue;
                matched_entry_found = true;
            }
            const total_lines = entry.lineCount();
            if (total_lines == 0) continue;
            var start: usize = 0;
            while (start < total_lines) : (start += chunk_lines) {
                const end = @min(total_lines, start + chunk_lines);
                const byte_start = entry.line_offsets[start];
                const byte_end = if (end < total_lines) entry.line_offsets[end] else entry.content.len;
                const slice = entry.content[byte_start..byte_end];
                try chunks.append(scratch, .{
                    .entry_idx = ei,
                    .start_line = start,
                    .end_line = end,
                    .text = slice,
                    .term_count = countTermsFast(slice),
                });
            }
        }

        if (entry_id != null and !matched_entry_found) {
            return try std.fmt.allocPrint(allocator, "Indexed entry '{s}' not found. Call context_read without an id to list available entries.", .{entry_id.?});
        }
        if (chunks.items.len == 0) {
            return try allocator.dupe(u8, "No searchable content found.");
        }

        // Compute document frequency per query term and average chunk length for BM25.
        var total_terms: f64 = 0;
        for (chunks.items) |c| total_terms += @floatFromInt(@max(@as(usize, 1), c.term_count));
        const avg_dl = total_terms / @as(f64, @floatFromInt(chunks.items.len));
        const n_docs: f64 = @floatFromInt(chunks.items.len);

        const df = try scratch.alloc(usize, query_terms.len);
        @memset(df, 0);
        for (chunks.items) |c| {
            for (query_terms, 0..) |qt, ti| {
                if (containsIgnoreCaseAscii(c.text, qt)) df[ti] += 1;
            }
        }

        const Scored = struct {
            chunk_idx: usize,
            score: f64,
        };
        var scored: std.ArrayList(Scored) = .empty;
        const k1: f64 = 1.2;
        const b: f64 = 0.75;

        for (chunks.items, 0..) |c, ci| {
            var score: f64 = 0;
            const dl: f64 = @floatFromInt(@max(@as(usize, 1), c.term_count));
            for (query_terms, 0..) |qt, ti| {
                const tf_u = countOccurrencesIgnoreCaseAscii(c.text, qt);
                if (tf_u == 0) continue;
                const tf: f64 = @floatFromInt(tf_u);
                const df_f: f64 = @floatFromInt(df[ti]);
                const idf = @log((n_docs - df_f + 0.5) / (df_f + 0.5) + 1.0);
                score += idf * ((tf * (k1 + 1.0)) / (tf + k1 * (1.0 - b + b * dl / avg_dl)));
            }
            // Exact phrase / CJK / symbol substring boost.
            if (containsIgnoreCaseAscii(c.text, query_lower)) {
                score += 4.0;
            }
            if (score > 0) {
                try scored.append(scratch, .{ .chunk_idx = ci, .score = score });
            }
        }

        if (scored.items.len == 0) {
            return try std.fmt.allocPrint(
                allocator,
                "No matches for \"{s}\" across {d} indexed entry(s). Try broader terms or call context_read to browse lines.",
                .{ trimmed_query, if (entry_id != null) @as(usize, 1) else self.entries.items.len },
            );
        }

        std.mem.sort(Scored, scored.items, {}, struct {
            fn greater(_: void, lhs: Scored, rhs: Scored) bool {
                if (lhs.score != rhs.score) return lhs.score > rhs.score;
                return lhs.chunk_idx < rhs.chunk_idx;
            }
        }.greater);

        const max_out_bytes: usize = 16 * 1024;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const take = @min(clamped_limit, scored.items.len);
        try out.print(allocator, "Found {d} matching snippet(s) for \"{s}\" (showing top {d}):\n", .{ scored.items.len, trimmed_query, take });

        for (scored.items[0..take], 0..) |hit, rank| {
            const c = chunks.items[hit.chunk_idx];
            const entry = &self.entries.items[c.entry_idx];
            // Find tightest matching line window inside chunk + context_lines.
            var first_match: ?usize = null;
            var last_match: usize = c.start_line;
            var li = c.start_line;
            while (li < c.end_line) : (li += 1) {
                const line = entry.lineText(li);
                var line_hit = containsIgnoreCaseAscii(line, query_lower);
                if (!line_hit) {
                    for (query_terms) |qt| {
                        if (containsIgnoreCaseAscii(line, qt)) {
                            line_hit = true;
                            break;
                        }
                    }
                }
                if (line_hit) {
                    if (first_match == null) first_match = li;
                    last_match = li;
                }
            }
            const win_start = if (first_match) |fm| fm -| clamped_ctx else c.start_line;
            const win_end = if (first_match != null) @min(entry.lineCount(), last_match + 1 + clamped_ctx) else c.end_line;

            try out.print(
                allocator,
                "\n--- [{d}] {s} ({s}) lines {d}-{d} (score {d:.2}) ---\n",
                .{ rank + 1, entry.id, entry.tool_name, win_start + 1, win_end, hit.score },
            );
            var cur = win_start;
            while (cur < win_end) : (cur += 1) {
                if (out.items.len >= max_out_bytes) {
                    try out.appendSlice(allocator, "\n[...search output truncated at 16 KiB; use context_read for exact lines]\n");
                    return try out.toOwnedSlice(allocator);
                }
                const line = clipUtf8(entry.lineText(cur), 400);
                try out.print(allocator, "{d}: {s}\n", .{ cur + 1, line });
            }
        }
        return try out.toOwnedSlice(allocator);
    }

    pub fn readAlloc(
        self: *ContextStore,
        allocator: std.mem.Allocator,
        entry_id: ?[]const u8,
        start_line: usize,
        limit: usize,
    ) ![]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.read_calls += 1;

        const want_id = if (entry_id) |id| std.mem.trim(u8, id, " \t\r\n") else "";
        if (want_id.len == 0) {
            if (self.entries.items.len == 0) {
                return try allocator.dupe(u8, "No indexed outputs in Context Mode yet.");
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try out.print(
                allocator,
                "Indexed Context Mode entries ({d} active, ~{d} tokens saved total):\n",
                .{ self.entries.items.len, self.tokens_saved_estimate },
            );
            for (self.entries.items) |entry| {
                try out.print(
                    allocator,
                    "- {s} [{s}{s}] {d} lines, {d}B -> {d}B digest",
                    .{ entry.id, entry.tool_name, if (entry.is_error) " ERR" else "", entry.lineCount(), entry.raw_bytes, entry.digest_bytes },
                );
                if (entry.hint.len > 0) {
                    try out.print(allocator, " ({s})", .{entry.hint});
                }
                try out.append(allocator, '\n');
            }
            return try out.toOwnedSlice(allocator);
        }

        const entry = for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, want_id)) break e;
        } else {
            return try std.fmt.allocPrint(allocator, "Indexed entry '{s}' not found. Call context_read without id to list available entries.", .{want_id});
        };

        const total = entry.lineCount();
        if (total == 0) {
            return try std.fmt.allocPrint(allocator, "{s} ({s}) is empty.", .{ entry.id, entry.tool_name });
        }
        const first_idx = if (start_line > 0) start_line - 1 else 0;
        if (first_idx >= total) {
            return try std.fmt.allocPrint(allocator, "{s} has {d} lines; startLine {d} is past end.", .{ entry.id, total, start_line });
        }
        const clamped_limit = @min(@max(limit, 1), 500);
        const end_idx = @min(total, first_idx + clamped_limit);

        const max_out_bytes: usize = 16 * 1024;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(
            allocator,
            "{s} ({s}) lines {d}-{d} of {d}:\n",
            .{ entry.id, entry.tool_name, first_idx + 1, end_idx, total },
        );
        var idx = first_idx;
        var truncated_bytes = false;
        while (idx < end_idx) : (idx += 1) {
            const line = entry.lineText(idx);
            if (out.items.len + line.len + 16 > max_out_bytes and idx > first_idx) {
                truncated_bytes = true;
                break;
            }
            try out.print(allocator, "{d}: {s}\n", .{ idx + 1, line });
        }
        if (truncated_bytes or idx < total) {
            try out.print(
                allocator,
                "[Showing through line {d} of {d}. Pass startLine={d} to continue.]\n",
                .{ idx, total, idx + 1 },
            );
        }
        return try out.toOwnedSlice(allocator);
    }
};

fn buildLineOffsets(allocator: std.mem.Allocator, text: []const u8) ![]usize {
    var offsets: std.ArrayList(usize) = .empty;
    errdefer offsets.deinit(allocator);
    if (text.len == 0) return offsets.toOwnedSlice(allocator);
    try offsets.append(allocator, 0);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\n' and i + 1 < text.len) {
            try offsets.append(allocator, i + 1);
        }
    }
    return offsets.toOwnedSlice(allocator);
}

fn buildDigestAlloc(
    allocator: std.mem.Allocator,
    id: []const u8,
    tool_name: []const u8,
    hint: []const u8,
    text: []const u8,
    line_offsets: []const usize,
    policy: Policy,
    is_error: bool,
) ![]u8 {
    const total_lines = line_offsets.len;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    const est_raw_tok = context_budget.estimateTextTokens(text) catch (text.len / 4);
    try out.print(
        allocator,
        "[Context Mode: indexed {s}{s} output as {s} ({d} bytes, {d} lines, ~{d} tok)",
        .{ tool_name, if (is_error) " error" else "", id, text.len, total_lines, est_raw_tok },
    );
    const trimmed_hint = clipUtf8(std.mem.trim(u8, hint, " \t\r\n"), 80);
    if (trimmed_hint.len > 0) {
        try out.print(allocator, " · {s}", .{trimmed_hint});
    }
    try out.appendSlice(allocator, "]\n");

    // Extract up to 5 notable diagnostic/error lines across the full output.
    var signals: [5]struct { line_no: usize, slice: []const u8 } = undefined;
    var sig_count: usize = 0;
    for (line_offsets, 0..) |start, idx| {
        if (sig_count >= signals.len) break;
        var end = if (idx + 1 < line_offsets.len) line_offsets[idx + 1] else text.len;
        if (end > start and text[end - 1] == '\n') end -= 1;
        if (end > start and text[end - 1] == '\r') end -= 1;
        const line = std.mem.trim(u8, text[start..end], " \t");
        if (line.len == 0) continue;
        if (isSignalLine(line)) {
            signals[sig_count] = .{ .line_no = idx + 1, .slice = clipUtf8(line, 160) };
            sig_count += 1;
        }
    }
    if (sig_count > 0) {
        try out.appendSlice(allocator, "Key signals:\n");
        for (signals[0..sig_count]) |sig| {
            try out.print(allocator, "  L{d}: {s}\n", .{ sig.line_no, sig.slice });
        }
    }

    const head = clipUtf8(text, policy.preview_head_bytes);
    try out.appendSlice(allocator, "Head preview:\n");
    try out.appendSlice(allocator, head);
    if (head.len > 0 and head[head.len - 1] != '\n') try out.append(allocator, '\n');

    if (text.len > head.len + 64 and policy.preview_tail_bytes > 0) {
        const tail = clipUtf8Tail(text[head.len..], policy.preview_tail_bytes);
        if (tail.len > 0) {
            try out.print(allocator, "... ({d} bytes omitted) ...\nTail preview:\n", .{text.len - head.len - tail.len});
            try out.appendSlice(allocator, tail);
            if (tail[tail.len - 1] != '\n') try out.append(allocator, '\n');
        }
    }

    try out.print(
        allocator,
        "Retrieve details with context_search(id=\"{s}\", query=\"...\") or context_read(id=\"{s}\", startLine=1, limit=100).\n",
        .{ id, id },
    );
    return try out.toOwnedSlice(allocator);
}

fn isSignalLine(line: []const u8) bool {
    inline for (.{ "error:", "fatal:", "panic:", "traceback", "exception:", "failed:", "fail ", "assertion", "denied", "segmentation fault" }) |kw| {
        if (containsIgnoreCaseAscii(line, kw)) return true;
    }
    return false;
}

fn clipUtf8(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var n = max_bytes;
    while (n > 0 and (text[n] & 0xc0) == 0x80) : (n -= 1) {}
    return text[0..n];
}

fn clipUtf8Tail(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    var start = text.len - max_bytes;
    while (start < text.len and (text[start] & 0xc0) == 0x80) : (start += 1) {}
    // Prefer starting on a clean line boundary when close.
    if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |nl| {
        if (nl + 1 < text.len and nl - start < max_bytes / 2) {
            return text[nl + 1 ..];
        }
    }
    return text[start..];
}

fn isTermByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn countTermsFast(text: []const u8) usize {
    var count: usize = 0;
    var in_term = false;
    for (text) |c| {
        if (isTermByte(c)) {
            if (!in_term) {
                count += 1;
                in_term = true;
            }
        } else {
            in_term = false;
        }
    }
    return count;
}

fn lowerAsciiAlloc(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, text.len);
    for (text, buf) |c, *dst| dst.* = std.ascii.toLower(c);
    return buf;
}

fn tokenizeLower(allocator: std.mem.Allocator, text: []const u8) ![][]u8 {
    var terms: std.ArrayList([]u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        while (i < text.len and !isTermByte(text[i])) : (i += 1) {}
        const start = i;
        while (i < text.len and isTermByte(text[i])) : (i += 1) {}
        if (i > start) {
            const term = try lowerAsciiAlloc(allocator, text[start..i]);
            // Deduplicate query terms.
            var dup = false;
            for (terms.items) |existing| {
                if (std.mem.eql(u8, existing, term)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try terms.append(allocator, term);
            if (terms.items.len >= 16) break;
        }
    }
    return terms.toOwnedSlice(allocator);
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle_lower: []const u8) bool {
    if (needle_lower.len == 0 or needle_lower.len > haystack.len) return false;
    var i: usize = 0;
    const limit = haystack.len - needle_lower.len;
    while (i <= limit) : (i += 1) {
        var j: usize = 0;
        while (j < needle_lower.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != needle_lower[j]) break;
        }
        if (j == needle_lower.len) return true;
    }
    return false;
}

fn countOccurrencesIgnoreCaseAscii(haystack: []const u8, needle_lower: []const u8) usize {
    if (needle_lower.len == 0 or needle_lower.len > haystack.len) return 0;
    var count: usize = 0;
    var i: usize = 0;
    const limit = haystack.len - needle_lower.len;
    while (i <= limit) {
        var j: usize = 0;
        while (j < needle_lower.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != needle_lower[j]) break;
        }
        if (j == needle_lower.len) {
            count += 1;
            i += needle_lower.len;
        } else {
            i += 1;
        }
    }
    return count;
}

// ---------------------------------------------------------------------------
// Built-in Agent Tools: `context_search` and `context_read`
// ---------------------------------------------------------------------------

pub const search_tool_schema_json =
    \\{"type":"object","properties":{"query":{"type":"string","description":"Search query (keywords, error messages, symbols, or phrases)"},"id":{"type":"string","description":"Optional indexed entry ID (e.g. ctx_1). Omit to search all indexed tool outputs in this session."},"limit":{"type":"integer","minimum":1,"maximum":20,"description":"Maximum snippets to return (default 5)"},"contextLines":{"type":"integer","minimum":0,"maximum":10,"description":"Surrounding lines per match (default 2)"}},"required":["query"],"additionalProperties":false}
;

pub const read_tool_schema_json =
    \\{"type":"object","properties":{"id":{"type":"string","description":"Indexed entry ID (e.g. ctx_1). Omit to list all indexed entries in this session."},"startLine":{"type":"integer","minimum":1,"description":"1-indexed starting line (default 1)"},"limit":{"type":"integer","minimum":1,"maximum":500,"description":"Maximum lines to read (default 100)"}},"additionalProperties":false}
;

pub fn makeSearchTool(a: std.mem.Allocator, store: *ContextStore) !agent.Tool {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, search_tool_schema_json, .{});
    try agent.schema.validateDefinition(a, parsed.value);
    return .{
        .definition = .{
            .name = "context_search",
            .description = "BM25 + substring search across large tool outputs indexed by Context Mode (ctx_N). Use this to find exact lines, errors, or symbols without reloading full output into context.",
            .parameters = parsed.value,
        },
        .capability = .filesystem_read,
        .builtin = true,
        .read_only_concurrent = true,
        .context = store,
        .execute = executeSearch,
    };
}

pub fn makeReadTool(a: std.mem.Allocator, store: *ContextStore) !agent.Tool {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, read_tool_schema_json, .{});
    try agent.schema.validateDefinition(a, parsed.value);
    return .{
        .definition = .{
            .name = "context_read",
            .description = "Read a specific line range from a Context Mode indexed tool output (ctx_N), or omit id to list all indexed entries.",
            .parameters = parsed.value,
        },
        .capability = .filesystem_read,
        .builtin = true,
        .read_only_concurrent = true,
        .context = store,
        .execute = executeRead,
    };
}

fn parseOptInt(args: std.json.Value, key: []const u8, fallback: usize) !usize {
    const v = args.object.get(key) orelse return fallback;
    const n = switch (v) {
        .integer => v.integer,
        .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return error.InvalidArgument,
        else => return error.InvalidArgument,
    };
    if (n < 0 or n > std.math.maxInt(u32)) return error.InvalidArgument;
    return @intCast(n);
}

fn executeSearch(context: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const store: *ContextStore = @ptrCast(@alignCast(context orelse return error.ContextStoreUnavailable));
    if (args != .object) return error.ExpectedObject;
    const qv = args.object.get("query") orelse return error.MissingArgument;
    if (qv != .string) return error.ExpectedString;
    const entry_id: ?[]const u8 = if (args.object.get("id")) |iv| switch (iv) {
        .string => |s| s,
        .null => null,
        else => return error.ExpectedString,
    } else null;
    const limit = try parseOptInt(args, "limit", 5);
    const context_lines = try parseOptInt(args, "contextLines", 2);
    const text = try store.searchAlloc(ctx.allocator, qv.string, entry_id, limit, context_lines);
    return .{ .text = text };
}

fn executeRead(context: ?*anyopaque, ctx: agent.ToolContext, args: std.json.Value) anyerror!agent.ToolResult {
    const store: *ContextStore = @ptrCast(@alignCast(context orelse return error.ContextStoreUnavailable));
    if (args != .object) return error.ExpectedObject;
    const entry_id: ?[]const u8 = if (args.object.get("id")) |iv| switch (iv) {
        .string => |s| s,
        .null => null,
        else => return error.ExpectedString,
    } else null;
    const start_line = try parseOptInt(args, "startLine", 1);
    const limit = try parseOptInt(args, "limit", 100);
    const text = try store.readAlloc(ctx.allocator, entry_id, start_line, limit);
    return .{ .text = text };
}

// ---------------------------------------------------------------------------
// Unit Tests
// ---------------------------------------------------------------------------

test "context_store indexes bulky outputs, extracts signals, searches via BM25, and paginates lines" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{
        .mode = .auto,
        .threshold_bytes = 2048,
        .preview_head_bytes = 300,
        .preview_tail_bytes = 200,
    });
    defer store.deinit();

    // Small output stays verbatim.
    try std.testing.expectEqual(@as(?[]u8, null), try store.maybeIndexAlloc(a, "bash", "echo hi", "hi\n", false));
    // Excluded tool stays verbatim.
    const big_skip = try a.alloc(u8, 4096);
    defer a.free(big_skip);
    @memset(big_skip, 'a');
    try std.testing.expectEqual(@as(?[]u8, null), try store.maybeIndexAlloc(a, "context_read", "", big_skip, false));

    // Build a 120-line realistic log with an error signal in the middle and a CJK marker near the end.
    var log: std.ArrayList(u8) = .empty;
    defer log.deinit(a);
    for (1..121) |i| {
        if (i == 57) {
            try log.appendSlice(a, "error: AES_GCM_DECRYPT_FAILED at block 42 (nonce mismatch)\n");
        } else if (i == 95) {
            try log.appendSlice(a, "中文诊断标记: 密钥校验失败 key_digest=0xdeadbeef\n");
        } else {
            try log.print(a, "2026-12-13 INFO worker={d} processed batch payload=abcdefghijklmnopqrstuvwxyz\n", .{i});
        }
    }

    const digest = (try store.maybeIndexAlloc(a, "bash", "pytest -v", log.items, false)).?;
    defer a.free(digest);
    try std.testing.expect(std.mem.indexOf(u8, digest, "[Context Mode: indexed bash output as ctx_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "L57: error: AES_GCM_DECRYPT_FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, digest, "context_search(id=\"ctx_1\"") != null);
    try std.testing.expect(digest.len < log.items.len / 2);

    const st = store.stats();
    try std.testing.expectEqual(@as(usize, 1), st.indexed_count);
    try std.testing.expect(st.bytes_saved_total > 4000);
    try std.testing.expect(st.tokens_saved_estimate > 1000);

    // BM25 search finds line 57.
    const hit1 = try store.searchAlloc(a, "AES_GCM_DECRYPT_FAILED nonce", "ctx_1", 3, 1);
    defer a.free(hit1);
    try std.testing.expect(std.mem.indexOf(u8, hit1, "57: error: AES_GCM_DECRYPT_FAILED") != null);

    // Exact substring search finds CJK + hex line 95 across all entries.
    const hit2 = try store.searchAlloc(a, "密钥校验失败", null, 3, 0);
    defer a.free(hit2);
    try std.testing.expect(std.mem.indexOf(u8, hit2, "95: 中文诊断标记") != null);

    // context_read paginates accurately.
    const page = try store.readAlloc(a, "ctx_1", 56, 3);
    defer a.free(page);
    try std.testing.expect(std.mem.indexOf(u8, page, "57: error: AES_GCM_DECRYPT_FAILED") != null);
    try std.testing.expect(std.mem.indexOf(u8, page, "startLine=59") != null);

    // context_read with null lists entries.
    const listed = try store.readAlloc(a, null, 1, 50);
    defer a.free(listed);
    try std.testing.expect(std.mem.indexOf(u8, listed, "ctx_1 [bash]") != null);
}

test "context_store off mode disables indexing and max_entries evicts FIFO" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{ .mode = .off, .threshold_bytes = 1024, .max_entries = 2 });
    defer store.deinit();

    const payload = try a.alloc(u8, 4096);
    defer a.free(payload);
    @memset(payload, 'x');
    try std.testing.expectEqual(@as(?[]u8, null), try store.maybeIndexAlloc(a, "bash", "", payload, false));

    store.setMode(.on);
    for (0..3) |_| {
        const d = (try store.maybeIndexAlloc(a, "bash", "", payload, false)).?;
        a.free(d);
    }
    const st = store.stats();
    try std.testing.expectEqual(@as(usize, 3), st.indexed_count);
    try std.testing.expectEqual(@as(usize, 2), st.active_entries);
    // ctx_1 was evicted; ctx_2 and ctx_3 remain.
    const missing = try store.readAlloc(a, "ctx_1", 1, 10);
    defer a.free(missing);
    try std.testing.expect(std.mem.indexOf(u8, missing, "not found") != null);
}

test "context_store allocation failures roll back cleanly without leaking" {
    const a = std.testing.allocator;
    var store = ContextStore.init(a, std.testing.io, .{ .mode = .on, .threshold_bytes = 1024, .max_entries = 4 });
    defer store.deinit();

    const payload = try a.alloc(u8, 4096);
    defer a.free(payload);
    @memset(payload, 'z');
    const d1 = (try store.maybeIndexAlloc(a, "bash", "cmd1", payload, false)).?;
    a.free(d1);
    const d2 = (try store.maybeIndexAlloc(a, "read", "src/main.zig", payload, false)).?;
    a.free(d2);

    // Exhaust every single allocation point for listSummariesAlloc.
    var fail_idx: usize = 0;
    while (fail_idx < 16) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = store.listSummariesAlloc(fa.allocator());
        if (res) |items| {
            ContextStore.freeSummaries(fa.allocator(), items);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // Exhaust every single allocation point for exportEntriesAlloc.
    fail_idx = 0;
    while (fail_idx < 16) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        const res = store.exportEntriesAlloc(fa.allocator());
        if (res) |items| {
            ContextStore.freeSerializedEntries(fa.allocator(), items);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }

    // Exhaust every store-side allocation point (including entries.ensureUnusedCapacity)
    // while out_allocator succeeds, proving `digest` is freed on error.
    fail_idx = 0;
    while (fail_idx < 12) : (fail_idx += 1) {
        var store_fa = std.testing.FailingAllocator.init(a, .{ .fail_index = fail_idx });
        var fresh = ContextStore.init(store_fa.allocator(), std.testing.io, .{ .mode = .on, .threshold_bytes = 1024, .max_entries = 4 });
        defer fresh.deinit();
        const res = fresh.maybeIndexAlloc(a, "bash", "hint", payload, false);
        if (res) |maybe_digest| {
            if (maybe_digest) |dg| a.free(dg);
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
