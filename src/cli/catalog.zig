//! Three-layer Model Catalog:
//! 1. Compiled-in curated defaults (zero-network startup, accurate context/cost).
//! 2. Cached online sync (`~/.zpi/agent/models-cache.json`) populated explicitly
//!    via `zpi models sync` — prefers native provider `/models` endpoints first,
//!    then enriches pricing/limits from `models.dev/api.json`.
//! 3. User `models.json` overrides (applied in `config.zig`, highest priority).
const std = @import("std");
const http_headers = @import("http_headers");
const models_json = @import("models_json");
const mcp_config = @import("mcp_config");

pub const Api = enum {
    openai_completions,
    openai_responses,
    anthropic_messages,
    gemini_generate_content,

    pub fn label(self: Api) []const u8 {
        return switch (self) {
            .openai_completions => "openai-completions",
            .openai_responses => "openai-responses",
            .anthropic_messages => "anthropic-messages",
            .gemini_generate_content => "gemini-generate-content",
        };
    }
};

pub const ModelCost = struct {
    /// USD per 1,000,000 tokens (matches pi models.json `cost` object).
    input: f64 = 0,
    output: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,

    pub fn estimateUsd(self: ModelCost, input_tokens: u64, output_tokens: u64, cache_read_tokens: u64, cache_write_tokens: u64) f64 {
        return self.estimateUsdForApi(.anthropic_messages, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens);
    }

    /// API-aware cost estimation:
    /// - Anthropic `input_tokens` excludes cached tokens (additive).
    /// - OpenAI / Gemini `input_tokens` includes `cache_read_tokens`, so cached
    ///   tokens are billed at `cache_read` rate rather than double-counted.
    pub fn estimateUsdForApi(self: ModelCost, api: Api, input_tokens: u64, output_tokens: u64, cache_read_tokens: u64, cache_write_tokens: u64) f64 {
        const m: f64 = 1_000_000.0;
        const uncached_in: u64 = switch (api) {
            .anthropic_messages => input_tokens,
            .openai_completions, .openai_responses, .gemini_generate_content => input_tokens -| cache_read_tokens,
        };
        const effective_cache_read = if (self.cache_read > 0) self.cache_read else self.input;
        const effective_cache_write = if (self.cache_write > 0) self.cache_write else self.input;
        return (@as(f64, @floatFromInt(uncached_in)) / m) * self.input +
            (@as(f64, @floatFromInt(output_tokens)) / m) * self.output +
            (@as(f64, @floatFromInt(cache_read_tokens)) / m) * effective_cache_read +
            (@as(f64, @floatFromInt(cache_write_tokens)) / m) * effective_cache_write;
    }

    pub fn promptTotalTokens(api: Api, input_tokens: u64, cache_read_tokens: u64, cache_write_tokens: u64) u64 {
        return switch (api) {
            .anthropic_messages => input_tokens +| cache_read_tokens +| cache_write_tokens,
            .openai_completions, .openai_responses, .gemini_generate_content => @max(input_tokens, cache_read_tokens),
        };
    }

    pub fn cacheHitPercent(api: Api, input_tokens: u64, cache_read_tokens: u64, cache_write_tokens: u64) ?f64 {
        const total = promptTotalTokens(api, input_tokens, cache_read_tokens, cache_write_tokens);
        if (total == 0) return null;
        const pct = (@as(f64, @floatFromInt(cache_read_tokens)) * 100.0) / @as(f64, @floatFromInt(total));
        return @min(100.0, @max(0.0, pct));
    }

    pub fn estimateCacheSavingsUsd(self: ModelCost, cache_read_tokens: u64, cache_write_tokens: u64) struct { gross_usd: f64, net_usd: f64 } {
        const m: f64 = 1_000_000.0;
        const read_discount = if (self.cache_read > 0 and self.input > self.cache_read) self.input - self.cache_read else 0.0;
        const gross = (@as(f64, @floatFromInt(cache_read_tokens)) / m) * read_discount;
        const write_surcharge = if (self.cache_write > self.input) self.cache_write - self.input else 0.0;
        const overhead = (@as(f64, @floatFromInt(cache_write_tokens)) / m) * write_surcharge;
        return .{ .gross_usd = gross, .net_usd = gross - overhead };
    }

    pub fn estimateInputSavingsUsd(self: ModelCost, tokens_saved: u64) f64 {
        if (tokens_saved == 0 or self.input <= 0) return 0.0;
        return (@as(f64, @floatFromInt(tokens_saved)) / 1_000_000.0) * self.input;
    }

    pub fn isZero(self: ModelCost) bool {
        return self.input == 0 and self.output == 0 and self.cache_read == 0 and self.cache_write == 0;
    }
};

pub const EntrySource = enum {
    builtin,
    cache,
    custom,

    pub fn label(self: EntrySource) []const u8 {
        return switch (self) {
            .builtin => "builtin",
            .cache => "cache",
            .custom => "custom",
        };
    }
};

pub const ModelEntry = struct {
    provider: []const u8,
    id: []const u8,
    api: Api,
    context_window: u32 = 128_000,
    max_tokens: u32 = 16_384,
    cost: ?ModelCost = null,
    reasoning: bool = false,
    vision: bool = false,
    source: EntrySource = .builtin,
};

pub const ProviderDefaults = struct {
    id: []const u8,
    name: []const u8,
    api: Api,
    base_url: []const u8,
    /// Optional explicit URL for native `/models` inventory when it differs from `<base_url>/models`.
    models_url: ?[]const u8 = null,
    default_model: []const u8,
    env_keys: []const []const u8,
    base_url_env: ?[]const u8 = null,
    model_env: ?[]const u8 = null,
    supports_oauth: bool = false,
    subscription: bool = false,
    /// Provider key inside `models.dev/api.json`, if different from `id`.
    models_dev_key: ?[]const u8 = null,
};

pub const default_models_dev_url = "https://models.dev/api.json";
pub const max_cache_bytes: usize = 8 * 1024 * 1024;
pub const max_http_response_bytes: usize = 16 * 1024 * 1024;
pub const max_models_per_provider: usize = 256;

pub const builtin_providers = [_]ProviderDefaults{
    .{
        .id = "openai",
        .name = "OpenAI",
        .api = .openai_completions,
        .base_url = "https://api.openai.com/v1",
        .default_model = "gpt-4o-mini",
        .env_keys = &.{"OPENAI_API_KEY"},
        .base_url_env = "OPENAI_BASE_URL",
        .model_env = "OPENAI_MODEL",
        .supports_oauth = false,
        .subscription = false,
        .models_dev_key = "openai",
    },
    .{
        .id = "openai-codex",
        .name = "OpenAI Codex (ChatGPT Subscription)",
        .api = .openai_responses,
        .base_url = "https://chatgpt.com/backend-api/codex/responses",
        .default_model = "gpt-5.3-codex",
        .env_keys = &.{"OPENAI_CODEX_ACCESS_TOKEN"},
        .base_url_env = "OPENAI_CODEX_BASE_URL",
        .model_env = "OPENAI_CODEX_MODEL",
        .supports_oauth = true,
        .subscription = true,
        .models_dev_key = "openai",
    },
    .{
        .id = "anthropic",
        .name = "Anthropic Claude",
        .api = .anthropic_messages,
        .base_url = "https://api.anthropic.com/v1",
        .default_model = "claude-sonnet-4-5",
        .env_keys = &.{"ANTHROPIC_API_KEY"},
        .base_url_env = "ANTHROPIC_BASE_URL",
        .model_env = "ANTHROPIC_MODEL",
        .supports_oauth = true,
        .subscription = false,
        .models_dev_key = "anthropic",
    },
    .{
        .id = "gemini",
        .name = "Google Gemini",
        .api = .gemini_generate_content,
        .base_url = "https://generativelanguage.googleapis.com/v1beta",
        .default_model = "gemini-2.5-flash",
        .env_keys = &.{ "GEMINI_API_KEY", "GOOGLE_API_KEY" },
        .base_url_env = "GEMINI_BASE_URL",
        .model_env = "GEMINI_MODEL",
        .supports_oauth = true,
        .subscription = false,
        .models_dev_key = "google",
    },
    .{
        .id = "github-copilot",
        .name = "GitHub Copilot",
        .api = .openai_completions,
        .base_url = "https://api.githubcopilot.com",
        .models_url = "https://api.githubcopilot.com/models",
        .default_model = "gpt-4.1",
        .env_keys = &.{ "GITHUB_COPILOT_TOKEN", "COPILOT_GITHUB_TOKEN" },
        .base_url_env = "GITHUB_COPILOT_BASE_URL",
        .model_env = "GITHUB_COPILOT_MODEL",
        .supports_oauth = true,
        .subscription = true,
        .models_dev_key = "github-copilot",
    },
    .{
        .id = "openrouter",
        .name = "OpenRouter",
        .api = .openai_completions,
        .base_url = "https://openrouter.ai/api/v1",
        .default_model = "anthropic/claude-sonnet-4.5",
        .env_keys = &.{"OPENROUTER_API_KEY"},
        .base_url_env = "OPENROUTER_BASE_URL",
        .model_env = "OPENROUTER_MODEL",
        .supports_oauth = true,
        .subscription = false,
        .models_dev_key = "openrouter",
    },
    .{
        .id = "opencode-go",
        .name = "OpenCode Go",
        .api = .openai_completions,
        .base_url = "https://opencode.ai/zen/go/v1",
        .models_url = "https://opencode.ai/inference/go/v1/models",
        .default_model = "kimi-k2.7-code",
        .env_keys = &.{ "OPENCODE_API_KEY", "OPENCODE_GO_API_KEY" },
        .base_url_env = "OPENCODE_GO_BASE_URL",
        .model_env = "OPENCODE_GO_MODEL",
        .supports_oauth = true,
        .subscription = true,
        .models_dev_key = "opencode",
    },
    .{
        .id = "deepseek",
        .name = "DeepSeek",
        .api = .openai_completions,
        .base_url = "https://api.deepseek.com/v1",
        .default_model = "deepseek-chat",
        .env_keys = &.{"DEEPSEEK_API_KEY"},
        .base_url_env = "DEEPSEEK_BASE_URL",
        .model_env = "DEEPSEEK_MODEL",
        .supports_oauth = false,
        .subscription = false,
        .models_dev_key = "deepseek",
    },
};

pub const builtin_models = [_]ModelEntry{
    // OpenAI
    .{ .provider = "openai", .id = "gpt-4o-mini", .api = .openai_completions, .context_window = 128_000, .max_tokens = 16_384, .cost = .{ .input = 0.15, .output = 0.60, .cache_read = 0.075 }, .vision = true },
    .{ .provider = "openai", .id = "gpt-4o", .api = .openai_completions, .context_window = 128_000, .max_tokens = 16_384, .cost = .{ .input = 2.50, .output = 10.0, .cache_read = 1.25 }, .vision = true },
    .{ .provider = "openai", .id = "gpt-4.1", .api = .openai_responses, .context_window = 1_047_576, .max_tokens = 32_768, .cost = .{ .input = 2.00, .output = 8.00, .cache_read = 0.50 }, .vision = true },
    .{ .provider = "openai", .id = "gpt-4.1-mini", .api = .openai_responses, .context_window = 1_047_576, .max_tokens = 32_768, .cost = .{ .input = 0.40, .output = 1.60, .cache_read = 0.10 }, .vision = true },
    .{ .provider = "openai", .id = "gpt-5", .api = .openai_responses, .context_window = 400_000, .max_tokens = 128_000, .cost = .{ .input = 1.25, .output = 10.0, .cache_read = 0.125 }, .reasoning = true, .vision = true },
    .{ .provider = "openai", .id = "gpt-5-mini", .api = .openai_responses, .context_window = 400_000, .max_tokens = 128_000, .cost = .{ .input = 0.25, .output = 2.00, .cache_read = 0.025 }, .reasoning = true, .vision = true },
    .{ .provider = "openai", .id = "o3", .api = .openai_responses, .context_window = 200_000, .max_tokens = 100_000, .cost = .{ .input = 2.00, .output = 8.00, .cache_read = 0.50 }, .reasoning = true, .vision = true },
    .{ .provider = "openai", .id = "o4-mini", .api = .openai_responses, .context_window = 200_000, .max_tokens = 100_000, .cost = .{ .input = 1.10, .output = 4.40, .cache_read = 0.275 }, .reasoning = true, .vision = true },

    // OpenAI Codex (ChatGPT Plus/Pro OAuth)
    .{ .provider = "openai-codex", .id = "gpt-5.3-codex", .api = .openai_responses, .context_window = 400_000, .max_tokens = 128_000, .cost = .{}, .reasoning = true, .vision = true },
    .{ .provider = "openai-codex", .id = "gpt-5.2-codex", .api = .openai_responses, .context_window = 400_000, .max_tokens = 128_000, .cost = .{}, .reasoning = true, .vision = true },
    .{ .provider = "openai-codex", .id = "gpt-5.1-codex", .api = .openai_responses, .context_window = 400_000, .max_tokens = 128_000, .cost = .{}, .reasoning = true, .vision = true },
    .{ .provider = "openai-codex", .id = "gpt-5.1-codex-mini", .api = .openai_responses, .context_window = 400_000, .max_tokens = 128_000, .cost = .{}, .reasoning = true, .vision = true },
    .{ .provider = "openai-codex", .id = "gpt-5-codex", .api = .openai_responses, .context_window = 400_000, .max_tokens = 128_000, .cost = .{}, .reasoning = true, .vision = true },

    // Anthropic Claude
    .{ .provider = "anthropic", .id = "claude-sonnet-4-5", .api = .anthropic_messages, .context_window = 200_000, .max_tokens = 64_000, .cost = .{ .input = 3.00, .output = 15.0, .cache_read = 0.30, .cache_write = 3.75 }, .reasoning = true, .vision = true },
    .{ .provider = "anthropic", .id = "claude-sonnet-4-6", .api = .anthropic_messages, .context_window = 200_000, .max_tokens = 64_000, .cost = .{ .input = 3.00, .output = 15.0, .cache_read = 0.30, .cache_write = 3.75 }, .reasoning = true, .vision = true },
    .{ .provider = "anthropic", .id = "claude-opus-4-6", .api = .anthropic_messages, .context_window = 200_000, .max_tokens = 64_000, .cost = .{ .input = 5.00, .output = 25.0, .cache_read = 0.50, .cache_write = 6.25 }, .reasoning = true, .vision = true },
    .{ .provider = "anthropic", .id = "claude-opus-4-5", .api = .anthropic_messages, .context_window = 200_000, .max_tokens = 64_000, .cost = .{ .input = 5.00, .output = 25.0, .cache_read = 0.50, .cache_write = 6.25 }, .reasoning = true, .vision = true },
    .{ .provider = "anthropic", .id = "claude-haiku-4-5", .api = .anthropic_messages, .context_window = 200_000, .max_tokens = 64_000, .cost = .{ .input = 1.00, .output = 5.00, .cache_read = 0.10, .cache_write = 1.25 }, .reasoning = true, .vision = true },

    // Google Gemini
    .{ .provider = "gemini", .id = "gemini-2.5-flash", .api = .gemini_generate_content, .context_window = 1_048_576, .max_tokens = 65_536, .cost = .{ .input = 0.30, .output = 2.50, .cache_read = 0.075 }, .reasoning = true, .vision = true },
    .{ .provider = "gemini", .id = "gemini-2.5-pro", .api = .gemini_generate_content, .context_window = 1_048_576, .max_tokens = 65_536, .cost = .{ .input = 1.25, .output = 10.0, .cache_read = 0.3125 }, .reasoning = true, .vision = true },
    .{ .provider = "gemini", .id = "gemini-2.5-flash-lite", .api = .gemini_generate_content, .context_window = 1_048_576, .max_tokens = 65_536, .cost = .{ .input = 0.10, .output = 0.40, .cache_read = 0.025 }, .vision = true },
    .{ .provider = "gemini", .id = "gemini-3-flash-preview", .api = .gemini_generate_content, .context_window = 1_048_576, .max_tokens = 65_536, .cost = .{ .input = 0.50, .output = 3.00, .cache_read = 0.125 }, .reasoning = true, .vision = true },
    .{ .provider = "gemini", .id = "gemini-3-pro-preview", .api = .gemini_generate_content, .context_window = 1_048_576, .max_tokens = 65_536, .cost = .{ .input = 2.00, .output = 12.0, .cache_read = 0.50 }, .reasoning = true, .vision = true },

    // GitHub Copilot (subscription included)
    .{ .provider = "github-copilot", .id = "gpt-4.1", .api = .openai_completions, .context_window = 128_000, .max_tokens = 16_384, .cost = .{}, .vision = true },
    .{ .provider = "github-copilot", .id = "gpt-4o", .api = .openai_completions, .context_window = 128_000, .max_tokens = 16_384, .cost = .{}, .vision = true },
    .{ .provider = "github-copilot", .id = "claude-sonnet-4.5", .api = .openai_completions, .context_window = 200_000, .max_tokens = 16_384, .cost = .{}, .reasoning = true, .vision = true },
    .{ .provider = "github-copilot", .id = "gemini-2.5-pro", .api = .openai_completions, .context_window = 128_000, .max_tokens = 16_384, .cost = .{}, .reasoning = true, .vision = true },
    .{ .provider = "github-copilot", .id = "o3-mini", .api = .openai_completions, .context_window = 128_000, .max_tokens = 16_384, .cost = .{}, .reasoning = true },

    // OpenRouter
    .{ .provider = "openrouter", .id = "anthropic/claude-sonnet-4.5", .api = .openai_completions, .context_window = 200_000, .max_tokens = 64_000, .cost = .{ .input = 3.00, .output = 15.0, .cache_read = 0.30, .cache_write = 3.75 }, .reasoning = true, .vision = true },
    .{ .provider = "openrouter", .id = "openai/gpt-4.1", .api = .openai_completions, .context_window = 1_047_576, .max_tokens = 32_768, .cost = .{ .input = 2.00, .output = 8.00, .cache_read = 0.50 }, .vision = true },
    .{ .provider = "openrouter", .id = "google/gemini-2.5-pro", .api = .openai_completions, .context_window = 1_048_576, .max_tokens = 65_536, .cost = .{ .input = 1.25, .output = 10.0 }, .reasoning = true, .vision = true },
    .{ .provider = "openrouter", .id = "deepseek/deepseek-r1", .api = .openai_completions, .context_window = 163_840, .max_tokens = 32_768, .cost = .{ .input = 0.55, .output = 2.19 }, .reasoning = true },
    .{ .provider = "openrouter", .id = "deepseek/deepseek-chat-v3-0324", .api = .openai_completions, .context_window = 163_840, .max_tokens = 32_768, .cost = .{ .input = 0.27, .output = 1.10 } },

    // OpenCode Go (subscription included)
    .{ .provider = "opencode-go", .id = "kimi-k2.7-code", .api = .openai_completions, .context_window = 256_000, .max_tokens = 32_768, .cost = .{}, .reasoning = true },
    .{ .provider = "opencode-go", .id = "deepseek-v4-pro", .api = .openai_completions, .context_window = 256_000, .max_tokens = 32_768, .cost = .{}, .reasoning = true },
    .{ .provider = "opencode-go", .id = "glm-5.1", .api = .openai_completions, .context_window = 200_000, .max_tokens = 32_768, .cost = .{}, .reasoning = true },
    .{ .provider = "opencode-go", .id = "mimo-v2.5-pro", .api = .openai_completions, .context_window = 200_000, .max_tokens = 32_768, .cost = .{}, .reasoning = true },

    // DeepSeek
    .{ .provider = "deepseek", .id = "deepseek-chat", .api = .openai_completions, .context_window = 128_000, .max_tokens = 8_192, .cost = .{ .input = 0.27, .output = 1.10, .cache_read = 0.07 } },
    .{ .provider = "deepseek", .id = "deepseek-reasoner", .api = .openai_completions, .context_window = 128_000, .max_tokens = 64_000, .cost = .{ .input = 0.55, .output = 2.19, .cache_read = 0.14 }, .reasoning = true },
};

pub fn normalizeProviderAlias(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "claude")) return "anthropic";
    if (std.mem.eql(u8, name, "google") or std.mem.eql(u8, name, "google-gemini-cli")) return "gemini";
    if (std.mem.eql(u8, name, "codex")) return "openai-codex";
    if (std.mem.eql(u8, name, "copilot")) return "github-copilot";
    if (std.mem.eql(u8, name, "opencode")) return "opencode-go";
    return name;
}

pub fn findProvider(provider: []const u8) ?ProviderDefaults {
    const canonical = normalizeProviderAlias(provider);
    for (builtin_providers) |entry| {
        if (std.mem.eql(u8, entry.id, canonical)) return entry;
    }
    return null;
}

pub fn findBuiltinModel(provider: []const u8, model_id: []const u8) ?ModelEntry {
    const canonical = normalizeProviderAlias(provider);
    for (builtin_models) |entry| {
        if (std.mem.eql(u8, entry.provider, canonical) and std.mem.eql(u8, entry.id, model_id)) {
            return entry;
        }
    }
    return null;
}

pub fn resolveEnvApiKey(defaults: ProviderDefaults, env: *const std.process.Environ.Map) ?[]const u8 {
    for (defaults.env_keys) |env_name| {
        if (env.get(env_name)) |val| {
            if (val.len > 0) return val;
        }
    }
    return null;
}

pub fn cacheFilePath(allocator: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("ZPI_MODELS_CACHE_FILE")) |explicit| {
        if (explicit.len > 0) return try allocator.dupe(u8, explicit);
    }
    if (env.get("PI_CODING_AGENT_DIR")) |dir| {
        if (dir.len > 0) return try std.fs.path.join(allocator, &.{ dir, "models-cache.json" });
    }
    const home = @import("platform").env.homeDir(env) orelse return null;
    return try std.fs.path.join(allocator, &.{ home, ".zpi", "agent", "models-cache.json" });
}

/// Loads cached dynamic models from `~/.zpi/agent/models-cache.json`.
/// Never fails startup when the cache is absent or malformed — returns empty slice.
pub fn loadCache(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) []ModelEntry {
    const path = (cacheFilePath(allocator, env) catch return &.{}) orelse return &.{};
    return loadCacheFromPath(allocator, io, path) catch &.{};
}

pub fn loadCacheFromPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]ModelEntry {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
        else => return err,
    };
    if (stat.kind != .file or stat.size > max_cache_bytes) return &.{};
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(max_cache_bytes + 1)) catch return &.{};
    if (text.len > max_cache_bytes or !std.unicode.utf8ValidateSlice(text)) return &.{};
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{ .parse_numbers = false }) catch return &.{};
    if (parsed.value != .object) return &.{};
    const models_val = parsed.value.object.get("models") orelse return &.{};
    if (models_val != .array) return &.{};

    var out: std.ArrayList(ModelEntry) = .empty;
    for (models_val.array.items) |item| {
        if (item != .object) continue;
        const prov = jsonString(item, "provider") orelse continue;
        const id = jsonString(item, "id") orelse continue;
        if (prov.len == 0 or id.len == 0) continue;
        const api = parseApiString(jsonString(item, "api") orelse "openai-completions") orelse .openai_completions;
        const ctx_win = jsonU32(item, "contextWindow") orelse 128_000;
        const max_tok = jsonU32(item, "maxTokens") orelse 16_384;
        const reasoning = jsonBool(item, "reasoning") orelse false;
        const vision = jsonBool(item, "vision") orelse false;
        const cost = if (item.object.get("cost")) |cv| parseFlatCost(cv) else null;
        try out.append(allocator, .{
            .provider = try allocator.dupe(u8, prov),
            .id = try allocator.dupe(u8, id),
            .api = api,
            .context_window = ctx_win,
            .max_tokens = max_tok,
            .cost = cost,
            .reasoning = reasoning,
            .vision = vision,
            .source = .cache,
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn saveCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    entries: []const ModelEntry,
) ![]const u8 {
    const path = (try cacheFilePath(allocator, env)) orelse return error.MissingHome;
    try saveCacheToPath(allocator, io, path, entries);
    return path;
}

pub fn saveCacheToPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    entries: []const ModelEntry,
) !void {
    const now = std.Io.Clock.real.now(io);
    const updated_at: i64 = @intCast(@divTrunc(now.nanoseconds, std.time.ns_per_s));

    var root: std.json.ObjectMap = .empty;
    try root.put(allocator, "version", .{ .integer = 1 });
    try root.put(allocator, "updatedAt", .{ .integer = updated_at });

    var models_arr = std.json.Array.init(allocator);
    for (entries) |entry| {
        var obj: std.json.ObjectMap = .empty;
        try obj.put(allocator, "provider", .{ .string = entry.provider });
        try obj.put(allocator, "id", .{ .string = entry.id });
        try obj.put(allocator, "api", .{ .string = entry.api.label() });
        try obj.put(allocator, "contextWindow", .{ .integer = @intCast(entry.context_window) });
        try obj.put(allocator, "maxTokens", .{ .integer = @intCast(entry.max_tokens) });
        try obj.put(allocator, "reasoning", .{ .bool = entry.reasoning });
        try obj.put(allocator, "vision", .{ .bool = entry.vision });
        if (entry.cost) |cost| {
            var cost_obj: std.json.ObjectMap = .empty;
            try cost_obj.put(allocator, "input", .{ .float = cost.input });
            try cost_obj.put(allocator, "output", .{ .float = cost.output });
            try cost_obj.put(allocator, "cacheRead", .{ .float = cost.cache_read });
            try cost_obj.put(allocator, "cacheWrite", .{ .float = cost.cache_write });
            try obj.put(allocator, "cost", .{ .object = cost_obj });
        }
        try models_arr.append(.{ .object = obj });
    }
    try root.put(allocator, "models", .{ .array = models_arr });
    try mcp_config.writeJsonPrivateAtomic(allocator, io, path, .{ .object = root });
}

pub const ProviderSyncTarget = struct {
    provider: []const u8,
    api: Api,
    models_url: []const u8,
    credential: []const u8,
    is_oauth_bearer: bool = false,
    extra_headers: []const std.http.Header = &.{},
    subscription: bool = false,
};

pub const SyncOptions = struct {
    provider_filter: ?[]const u8 = null,
    include_models_dev: bool = true,
    models_dev_url: []const u8 = default_models_dev_url,
    targets: []const ProviderSyncTarget = &.{},
    timeout_ms: i64 = 30_000,
};

pub const SyncReport = struct {
    native_providers: usize = 0,
    native_models: usize = 0,
    models_dev_enriched: usize = 0,
    models_dev_added: usize = 0,
    total_cached: usize = 0,
    cache_path: []const u8 = "",
    warnings: []const []const u8 = &.{},
};

/// Syncs model catalog online:
/// 1. Queries each target provider's native `/models` endpoint first.
/// 2. Optionally fetches `models.dev/api.json` to enrich pricing/limits and fill
///    in curated providers not queried natively.
/// 3. Persists merged catalog atomically to `~/.zpi/agent/models-cache.json`.
pub fn sync(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    opts: SyncOptions,
) !SyncReport {
    var report: SyncReport = .{};
    var warnings: std.ArrayList([]const u8) = .empty;
    var merged: std.ArrayList(ModelEntry) = .empty;

    // Seed with existing cache for providers not being refreshed when filtering.
    if (opts.provider_filter) |filter| {
        const canonical_filter = normalizeProviderAlias(filter);
        const existing = loadCache(allocator, io, env);
        for (existing) |item| {
            if (!std.mem.eql(u8, item.provider, canonical_filter)) {
                try upsertModel(allocator, &merged, item);
            }
        }
    }

    // 1. Native provider `/models` endpoints first.
    for (opts.targets) |target| {
        if (opts.provider_filter) |filter| {
            if (!std.mem.eql(u8, target.provider, normalizeProviderAlias(filter))) continue;
        }
        const native_entries = fetchNativeModels(allocator, io, env, target) catch |err| {
            try warnings.append(allocator, try std.fmt.allocPrint(allocator, "native /models sync failed for {s}: {s}", .{ target.provider, @errorName(err) }));
            continue;
        };
        if (native_entries.len > 0) {
            report.native_providers += 1;
            report.native_models += native_entries.len;
            for (native_entries) |entry| {
                var enriched = entry;
                if (findBuiltinModel(entry.provider, entry.id)) |b| {
                    if (enriched.context_window == 0) enriched.context_window = b.context_window;
                    if (enriched.max_tokens == 0) enriched.max_tokens = b.max_tokens;
                    if (enriched.cost == null) enriched.cost = b.cost;
                    enriched.reasoning = enriched.reasoning or b.reasoning;
                    enriched.vision = enriched.vision or b.vision;
                }
                if (target.subscription and enriched.cost == null) {
                    enriched.cost = .{};
                }
                try upsertModel(allocator, &merged, enriched);
            }
        }
    }

    // 2. Optional `models.dev/api.json` enrichment and catalog expansion.
    if (opts.include_models_dev) {
        const body = httpGetJson(allocator, io, env, opts.models_dev_url, &.{}) catch |err| blk: {
            try warnings.append(allocator, try std.fmt.allocPrint(allocator, "models.dev fetch failed: {s}", .{@errorName(err)}));
            break :blk null;
        };
        if (body) |json_bytes| {
            const md_entries = parseModelsDevCatalog(allocator, json_bytes, opts.provider_filter) catch |err| blk: {
                try warnings.append(allocator, try std.fmt.allocPrint(allocator, "models.dev parse failed: {s}", .{@errorName(err)}));
                break :blk &[_]ModelEntry{};
            };
            for (md_entries) |md_entry| {
                if (findEntryIndex(merged.items, md_entry.provider, md_entry.id)) |idx| {
                    // Enrich natively discovered model with pricing/limits from models.dev.
                    var existing_entry = &merged.items[idx];
                    const prov_defaults = findProvider(existing_entry.provider);
                    const is_sub = if (prov_defaults) |d| d.subscription else false;
                    if (existing_entry.context_window == 0 or existing_entry.context_window == 128_000) {
                        if (md_entry.context_window > 0) existing_entry.context_window = md_entry.context_window;
                    }
                    if (existing_entry.max_tokens == 0 or existing_entry.max_tokens == 16_384) {
                        if (md_entry.max_tokens > 0) existing_entry.max_tokens = md_entry.max_tokens;
                    }
                    if (!is_sub and (existing_entry.cost == null or existing_entry.cost.?.isZero())) {
                        if (md_entry.cost) |c| existing_entry.cost = c;
                    }
                    existing_entry.reasoning = existing_entry.reasoning or md_entry.reasoning;
                    existing_entry.vision = existing_entry.vision or md_entry.vision;
                    report.models_dev_enriched += 1;
                } else {
                    try upsertModel(allocator, &merged, md_entry);
                    report.models_dev_added += 1;
                }
            }
        }
    }

    report.total_cached = merged.items.len;
    report.cache_path = try saveCache(allocator, io, env, merged.items);
    report.warnings = try warnings.toOwnedSlice(allocator);
    return report;
}

pub fn fetchNativeModels(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    target: ProviderSyncTarget,
) ![]ModelEntry {
    var headers: std.ArrayList(std.http.Header) = .empty;
    defer headers.deinit(allocator);
    try headers.append(allocator, .{ .name = "accept", .value = "application/json" });
    var auth_header_val: ?[]u8 = null;
    defer if (auth_header_val) |v| allocator.free(v);

    switch (target.api) {
        .anthropic_messages => {
            try headers.append(allocator, .{ .name = "anthropic-version", .value = "2023-06-01" });
            if (target.is_oauth_bearer or std.mem.startsWith(u8, target.credential, "sk-ant-oat")) {
                auth_header_val = try std.fmt.allocPrint(allocator, "Bearer {s}", .{target.credential});
                try headers.append(allocator, .{ .name = "authorization", .value = auth_header_val.? });
                try headers.append(allocator, .{ .name = "anthropic-beta", .value = "oauth-2025-04-20" });
            } else if (target.credential.len > 0) {
                try headers.append(allocator, .{ .name = "x-api-key", .value = target.credential });
            }
        },
        .gemini_generate_content => {
            if (target.is_oauth_bearer or std.mem.startsWith(u8, target.credential, "ya29.")) {
                auth_header_val = try std.fmt.allocPrint(allocator, "Bearer {s}", .{target.credential});
                try headers.append(allocator, .{ .name = "authorization", .value = auth_header_val.? });
            } else if (target.credential.len > 0) {
                try headers.append(allocator, .{ .name = "x-goog-api-key", .value = target.credential });
            }
        },
        .openai_completions, .openai_responses => {
            if (target.credential.len > 0) {
                auth_header_val = try std.fmt.allocPrint(allocator, "Bearer {s}", .{target.credential});
                try headers.append(allocator, .{ .name = "authorization", .value = auth_header_val.? });
            }
        },
    }
    for (target.extra_headers) |h| {
        try headers.append(allocator, h);
    }

    const body = try httpGetJson(allocator, io, env, target.models_url, headers.items);
    return switch (target.api) {
        .gemini_generate_content => try parseGeminiModelsResponse(allocator, target.provider, body),
        .anthropic_messages => try parseOpenAiLikeModelsResponse(allocator, target.provider, .anthropic_messages, body),
        .openai_completions, .openai_responses => try parseOpenAiLikeModelsResponse(allocator, target.provider, target.api, body),
    };
}

pub fn parseOpenAiLikeModelsResponse(
    allocator: std.mem.Allocator,
    provider: []const u8,
    default_api: Api,
    body: []const u8,
) ![]ModelEntry {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{ .parse_numbers = false }) catch return error.InvalidModelsResponse;
    if (parsed.value != .object) return error.InvalidModelsResponse;
    const data_val = parsed.value.object.get("data") orelse parsed.value.object.get("models") orelse return error.InvalidModelsResponse;
    if (data_val != .array) return error.InvalidModelsResponse;

    var out: std.ArrayList(ModelEntry) = .empty;
    for (data_val.array.items) |item| {
        if (out.items.len >= max_models_per_provider) break;
        if (item != .object) continue;
        const id = jsonString(item, "id") orelse continue;
        if (id.len == 0 or id.len > 256) continue;

        var ctx_window: u32 = jsonU32(item, "context_length") orelse jsonU32(item, "context_window") orelse 0;
        var max_tokens: u32 = jsonU32(item, "max_completion_tokens") orelse jsonU32(item, "max_output_tokens") orelse 0;
        if (item.object.get("top_provider")) |tp| {
            if (tp == .object) {
                if (ctx_window == 0) ctx_window = jsonU32(tp, "context_length") orelse 0;
                if (max_tokens == 0) max_tokens = jsonU32(tp, "max_completion_tokens") orelse 0;
            }
        }
        if (item.object.get("capabilities")) |caps| {
            if (caps == .object) {
                if (caps.object.get("limits")) |lim| {
                    if (lim == .object) {
                        if (ctx_window == 0) ctx_window = jsonU32(lim, "max_context_window_tokens") orelse jsonU32(lim, "max_prompt_tokens") orelse 0;
                        if (max_tokens == 0) max_tokens = jsonU32(lim, "max_output_tokens") orelse 0;
                    }
                }
            }
        }

        // OpenRouter returns per-token USD strings under `pricing: { prompt, completion }`.
        var cost: ?ModelCost = null;
        if (item.object.get("pricing")) |pr| {
            if (pr == .object) {
                const prompt_tok = jsonFloat(pr, "prompt");
                const comp_tok = jsonFloat(pr, "completion");
                if (prompt_tok != null or comp_tok != null) {
                    const cache_read_tok = jsonFloat(pr, "input_cache_read") orelse 0;
                    const cache_write_tok = jsonFloat(pr, "input_cache_write") orelse 0;
                    cost = .{
                        .input = @max(0.0, (prompt_tok orelse 0) * 1_000_000.0),
                        .output = @max(0.0, (comp_tok orelse 0) * 1_000_000.0),
                        .cache_read = @max(0.0, cache_read_tok * 1_000_000.0),
                        .cache_write = @max(0.0, cache_write_tok * 1_000_000.0),
                    };
                }
            }
        }

        try out.append(allocator, .{
            .provider = try allocator.dupe(u8, provider),
            .id = try allocator.dupe(u8, id),
            .api = default_api,
            .context_window = if (ctx_window > 0) ctx_window else 128_000,
            .max_tokens = if (max_tokens > 0) max_tokens else 16_384,
            .cost = cost,
            .source = .cache,
        });
    }
    return out.toOwnedSlice(allocator);
}

pub fn parseGeminiModelsResponse(
    allocator: std.mem.Allocator,
    provider: []const u8,
    body: []const u8,
) ![]ModelEntry {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{ .parse_numbers = false }) catch return error.InvalidModelsResponse;
    if (parsed.value != .object) return error.InvalidModelsResponse;
    const models_val = parsed.value.object.get("models") orelse return error.InvalidModelsResponse;
    if (models_val != .array) return error.InvalidModelsResponse;

    var out: std.ArrayList(ModelEntry) = .empty;
    for (models_val.array.items) |item| {
        if (out.items.len >= max_models_per_provider) break;
        if (item != .object) continue;
        const raw_name = jsonString(item, "name") orelse continue;
        const id = if (std.mem.startsWith(u8, raw_name, "models/")) raw_name["models/".len..] else raw_name;
        if (id.len == 0 or id.len > 256) continue;

        // Filter out embedding-only models when supportedGenerationMethods is provided.
        if (item.object.get("supportedGenerationMethods")) |methods| {
            if (methods == .array) {
                var supports_gen = false;
                for (methods.array.items) |m| {
                    if (m == .string and (std.mem.eql(u8, m.string, "generateContent") or std.mem.eql(u8, m.string, "streamGenerateContent"))) {
                        supports_gen = true;
                        break;
                    }
                }
                if (!supports_gen) continue;
            }
        }

        const ctx_win = jsonU32(item, "inputTokenLimit") orelse 1_048_576;
        const max_tok = jsonU32(item, "outputTokenLimit") orelse 65_536;
        try out.append(allocator, .{
            .provider = try allocator.dupe(u8, provider),
            .id = try allocator.dupe(u8, id),
            .api = .gemini_generate_content,
            .context_window = ctx_win,
            .max_tokens = max_tok,
            .source = .cache,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Parses `models.dev/api.json` supporting both classic flat `cost` and nested
/// `cost.text.{input,output}` schemas, mapping known providers to Zpi names.
pub fn parseModelsDevCatalog(
    allocator: std.mem.Allocator,
    body: []const u8,
    provider_filter: ?[]const u8,
) ![]ModelEntry {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{ .parse_numbers = false }) catch return error.InvalidModelsResponse;
    if (parsed.value != .object) return error.InvalidModelsResponse;

    const canonical_filter = if (provider_filter) |f| normalizeProviderAlias(f) else null;
    var out: std.ArrayList(ModelEntry) = .empty;

    for (builtin_providers) |prov| {
        if (canonical_filter) |f| {
            if (!std.mem.eql(u8, prov.id, f)) continue;
        }
        const md_key = prov.models_dev_key orelse prov.id;
        const prov_obj = parsed.value.object.get(md_key) orelse continue;
        if (prov_obj != .object) continue;
        const models_val = prov_obj.object.get("models") orelse continue;
        if (models_val != .object) continue;

        var count: usize = 0;
        var it = models_val.object.iterator();
        while (it.next()) |kv| {
            if (count >= max_models_per_provider) break;
            const model_id = kv.key_ptr.*;
            if (model_id.len == 0 or model_id.len > 256) continue;
            const m_val = kv.value_ptr.*;
            if (m_val != .object) continue;

            // For openai-codex, only pick codex models from models.dev's `openai` provider.
            if (std.mem.eql(u8, prov.id, "openai-codex") and std.ascii.findIgnoreCase(model_id, "codex") == null) continue;

            var ctx_window: u32 = 128_000;
            var max_tokens: u32 = 16_384;
            if (m_val.object.get("limit")) |lim| {
                if (lim == .object) {
                    if (jsonU32(lim, "context")) |c| if (c > 0) {
                        ctx_window = c;
                    };
                    if (jsonU32(lim, "output")) |o| if (o > 0) {
                        max_tokens = o;
                    };
                }
            }

            const cost: ?ModelCost = if (prov.subscription)
                ModelCost{}
            else if (m_val.object.get("cost")) |c_val|
                parseModelsDevCost(c_val)
            else
                null;

            var reasoning = jsonBool(m_val, "reasoning") orelse false;
            var vision = false;
            if (m_val.object.get("capabilities")) |caps| {
                if (caps == .object) {
                    if (jsonBool(caps, "reasoning")) |r| reasoning = reasoning or r;
                }
            }
            if (m_val.object.get("modalities")) |mods| {
                if (mods == .object) {
                    if (mods.object.get("input")) |inp| {
                        if (inp == .array) {
                            for (inp.array.items) |mod| {
                                if (mod == .string and std.mem.eql(u8, mod.string, "image")) vision = true;
                            }
                        }
                    }
                }
            }

            try out.append(allocator, .{
                .provider = try allocator.dupe(u8, prov.id),
                .id = try allocator.dupe(u8, model_id),
                .api = prov.api,
                .context_window = ctx_window,
                .max_tokens = max_tokens,
                .cost = cost,
                .reasoning = reasoning,
                .vision = vision,
                .source = .cache,
            });
            count += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn parseModelsDevCost(val: std.json.Value) ?ModelCost {
    if (val != .object) return null;
    // Nested schema: cost.text.{input: {price, cache: {read, write}}, output: {price}}
    if (val.object.get("text")) |text_val| {
        if (text_val == .object) {
            var cost: ModelCost = .{};
            var any = false;
            if (text_val.object.get("input")) |inp| {
                if (inp == .object) {
                    if (jsonFloat(inp, "price")) |p| {
                        cost.input = p;
                        any = true;
                    }
                    if (inp.object.get("cache")) |cache| {
                        if (cache == .object) {
                            if (jsonFloat(cache, "read")) |r| {
                                cost.cache_read = r;
                                any = true;
                            }
                            if (jsonFloat(cache, "write")) |w| {
                                cost.cache_write = w;
                                any = true;
                            }
                        }
                    }
                } else if (parseNumberValue(inp)) |p| {
                    cost.input = p;
                    any = true;
                }
            }
            if (text_val.object.get("output")) |out_v| {
                if (out_v == .object) {
                    if (jsonFloat(out_v, "price")) |p| {
                        cost.output = p;
                        any = true;
                    }
                } else if (parseNumberValue(out_v)) |p| {
                    cost.output = p;
                    any = true;
                }
            }
            if (any) return cost;
        }
    }
    return parseFlatCost(val);
}

fn parseFlatCost(val: std.json.Value) ?ModelCost {
    if (val != .object) return null;
    var cost: ModelCost = .{};
    var any = false;
    if (jsonFloat(val, "input")) |v| {
        cost.input = v;
        any = true;
    }
    if (jsonFloat(val, "output")) |v| {
        cost.output = v;
        any = true;
    }
    if (jsonFloat(val, "cacheRead") orelse jsonFloat(val, "cache_read")) |v| {
        cost.cache_read = v;
        any = true;
    }
    if (jsonFloat(val, "cacheWrite") orelse jsonFloat(val, "cache_write")) |v| {
        cost.cache_write = v;
        any = true;
    }
    return if (any) cost else null;
}

fn httpGetJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    url: []const u8,
    headers: []const std.http.Header,
) ![]u8 {
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    if ((!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) or uri.user != null or uri.password != null) {
        return error.InvalidEndpoint;
    }
    try http_headers.validateAll(headers);

    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    var proxy_arena = std.heap.ArenaAllocator.init(allocator);
    defer proxy_arena.deinit();
    client.initDefaultProxies(proxy_arena.allocator(), env) catch {};

    var req = try client.request(.GET, uri, .{
        .extra_headers = headers,
        .redirect_behavior = @fromBackingInt(@intCast(3)),
    });
    defer req.deinit();
    try req.sendBodiless();

    var redirect_buf: [8192]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    if (response.head.status != .ok) return error.HttpRequestFailed;

    var transfer_buf: [8192]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var decompress_buf: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = response.readerDecompressing(&transfer_buf, &decompress, &decompress_buf);
    return reader.allocRemaining(allocator, .limited(max_http_response_bytes)) catch |err| switch (err) {
        error.StreamTooLong => error.ResponseTooLarge,
        else => err,
    };
}

fn findEntryIndex(entries: []const ModelEntry, provider: []const u8, id: []const u8) ?usize {
    for (entries, 0..) |entry, idx| {
        if (std.mem.eql(u8, entry.provider, provider) and std.mem.eql(u8, entry.id, id)) return idx;
    }
    return null;
}

fn upsertModel(allocator: std.mem.Allocator, list: *std.ArrayList(ModelEntry), entry: ModelEntry) !void {
    if (findEntryIndex(list.items, entry.provider, entry.id)) |idx| {
        list.items[idx] = entry;
        return;
    }
    try list.append(allocator, entry);
}

pub fn parseApiString(raw: []const u8) ?Api {
    if (std.mem.eql(u8, raw, "openai-completions")) return .openai_completions;
    if (std.mem.eql(u8, raw, "openai-responses")) return .openai_responses;
    if (std.mem.eql(u8, raw, "anthropic-messages")) return .anthropic_messages;
    if (std.mem.eql(u8, raw, "gemini-generate-content")) return .gemini_generate_content;
    return null;
}

fn jsonString(obj: std.json.Value, key: []const u8) ?[]const u8 {
    if (obj != .object) return null;
    const val = obj.object.get(key) orelse return null;
    return if (val == .string) val.string else null;
}

fn jsonBool(obj: std.json.Value, key: []const u8) ?bool {
    if (obj != .object) return null;
    const val = obj.object.get(key) orelse return null;
    return if (val == .bool) val.bool else null;
}

fn jsonU32(obj: std.json.Value, key: []const u8) ?u32 {
    if (obj != .object) return null;
    const val = obj.object.get(key) orelse return null;
    return switch (val) {
        .integer => |n| if (n >= 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        .number_string => |s| std.fmt.parseInt(u32, s, 10) catch null,
        .string => |s| std.fmt.parseInt(u32, s, 10) catch null,
        else => null,
    };
}

fn parseNumberValue(val: std.json.Value) ?f64 {
    const n: f64 = switch (val) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        .string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    return if (std.math.isFinite(n) and n >= 0 and n <= 1_000_000) n else null;
}

fn jsonFloat(obj: std.json.Value, key: []const u8) ?f64 {
    if (obj != .object) return null;
    const val = obj.object.get(key) orelse return null;
    return parseNumberValue(val);
}

test "builtin catalog exposes curated models and aliases" {
    try std.testing.expectEqualStrings("anthropic", normalizeProviderAlias("claude"));
    try std.testing.expectEqualStrings("openai-codex", normalizeProviderAlias("codex"));
    try std.testing.expectEqualStrings("github-copilot", normalizeProviderAlias("copilot"));
    try std.testing.expectEqualStrings("opencode-go", normalizeProviderAlias("opencode"));
    const sonnet = findBuiltinModel("claude", "claude-sonnet-4-5").?;
    try std.testing.expectEqual(@as(u32, 200_000), sonnet.context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), sonnet.cost.?.input, 0.001);
    const codex = findProvider("openai-codex").?;
    try std.testing.expectEqual(Api.openai_responses, codex.api);
    try std.testing.expect(codex.supports_oauth);
}

test "parse native OpenRouter, Gemini, and models.dev catalogs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const or_json =
        \\{"data":[{"id":"acme/coder-1","context_length":262144,"top_provider":{"max_completion_tokens":32768},"pricing":{"prompt":"0.0000015","completion":"0.000006"}}]}
    ;
    const or_models = try parseOpenAiLikeModelsResponse(a, "openrouter", .openai_completions, or_json);
    try std.testing.expectEqual(@as(usize, 1), or_models.len);
    try std.testing.expectEqualStrings("acme/coder-1", or_models[0].id);
    try std.testing.expectEqual(@as(u32, 262_144), or_models[0].context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), or_models[0].cost.?.input, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 6.0), or_models[0].cost.?.output, 0.001);

    const gem_json =
        \\{"models":[{"name":"models/gemini-2.5-pro","inputTokenLimit":1048576,"outputTokenLimit":65536,"supportedGenerationMethods":["generateContent"]},{"name":"models/text-embedding-004","supportedGenerationMethods":["embedContent"]}]}
    ;
    const gem_models = try parseGeminiModelsResponse(a, "gemini", gem_json);
    try std.testing.expectEqual(@as(usize, 1), gem_models.len);
    try std.testing.expectEqualStrings("gemini-2.5-pro", gem_models[0].id);

    const md_json =
        \\{
        \\  "openai": {
        \\    "models": {
        \\      "gpt-5-new": {
        \\        "limit": {"context": 400000, "output": 128000},
        \\        "cost": {"text": {"input": {"price": 1.25, "cache": {"read": 0.125}}, "output": {"price": 10.0}}},
        \\        "capabilities": {"reasoning": true}
        \\      }
        \\    }
        \\  },
        \\  "anthropic": {
        \\    "models": {
        \\      "claude-sonnet-4-5": {
        \\        "limit": {"context": 200000, "output": 64000},
        \\        "cost": {"input": 3.0, "output": 15.0, "cache_read": 0.3, "cache_write": 3.75},
        \\        "reasoning": true
        \\      }
        \\    }
        \\  }
        \\}
    ;
    const md_models = try parseModelsDevCatalog(a, md_json, "openai");
    try std.testing.expectEqual(@as(usize, 1), md_models.len);
    try std.testing.expectEqualStrings("gpt-5-new", md_models[0].id);
    try std.testing.expectEqual(@as(u32, 400_000), md_models[0].context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), md_models[0].cost.?.input, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.125), md_models[0].cost.?.cache_read, 0.001);
    try std.testing.expect(md_models[0].reasoning);
}

test "sync fetches native /models then enriches from models.dev and persists cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(ctx: @This()) void {
            var served: usize = 0;
            while (served < 2) : (served += 1) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch return;
                if (std.mem.eql(u8, req.head.target, "/v1/models")) {
                    req.respond("{\"data\":[{\"id\":\"gpt-5-live\"}]}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else {
                    req.respond(
                        \\{"openai":{"models":{"gpt-5-live":{"limit":{"context":400000,"output":128000},"cost":{"input":1.25,"output":10.0},"reasoning":true},"gpt-5-extra":{"limit":{"context":200000,"output":32000},"cost":{"input":0.5,"output":2.0}}}}}
                    , .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                }
            }
        }
    };

    var thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io }});
    defer thread.join();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models-cache.json", .{tmp.sub_path});
    const abs_cache = try std.fs.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(io, a), cache_path });

    var env = std.process.Environ.Map.init(a);
    try env.put("ZPI_MODELS_CACHE_FILE", abs_cache);
    const native_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/models", .{port});
    const md_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/api.json", .{port});

    const report = try sync(a, io, &env, .{
        .provider_filter = "openai",
        .include_models_dev = true,
        .models_dev_url = md_url,
        .targets = &.{.{
            .provider = "openai",
            .api = .openai_completions,
            .models_url = native_url,
            .credential = "sk-test",
        }},
    });

    try std.testing.expectEqual(@as(usize, 1), report.native_providers);
    try std.testing.expectEqual(@as(usize, 1), report.native_models);
    try std.testing.expectEqual(@as(usize, 1), report.models_dev_enriched);
    try std.testing.expectEqual(@as(usize, 1), report.models_dev_added);
    try std.testing.expectEqual(@as(usize, 2), report.total_cached);

    const reloaded = loadCache(a, io, &env);
    try std.testing.expectEqual(@as(usize, 2), reloaded.len);
    const idx = findEntryIndex(reloaded, "openai", "gpt-5-live").?;
    try std.testing.expectEqual(@as(u32, 400_000), reloaded[idx].context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), reloaded[idx].cost.?.input, 0.001);
    try std.testing.expect(reloaded[idx].reasoning);
}

test "ModelCost computes API-aware cost, prompt cache hit rate, and savings accurately" {
    const anthropic_pricing: ModelCost = .{ .input = 3.0, .output = 15.0, .cache_read = 0.30, .cache_write = 3.75 };
    // Anthropic: 100k uncached + 800k cache_read + 100k cache_write = 1M total prompt -> 80% cache hit
    const ant_hit = ModelCost.cacheHitPercent(.anthropic_messages, 100_000, 800_000, 100_000).?;
    try std.testing.expectApproxEqAbs(@as(f64, 80.0), ant_hit, 0.001);
    const ant_usd = anthropic_pricing.estimateUsdForApi(.anthropic_messages, 100_000, 10_000, 800_000, 100_000);
    // 0.30 + 0.15 + 0.24 + 0.375 = 1.065
    try std.testing.expectApproxEqAbs(@as(f64, 1.065), ant_usd, 0.0001);
    const ant_sav = anthropic_pricing.estimateCacheSavingsUsd(800_000, 100_000);
    // gross = 0.8 * (3.0 - 0.3) = 2.16; write_overhead = 0.1 * 0.75 = 0.075; net = 2.085
    try std.testing.expectApproxEqAbs(@as(f64, 2.16), ant_sav.gross_usd, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 2.085), ant_sav.net_usd, 0.0001);

    const openai_pricing: ModelCost = .{ .input = 2.0, .output = 8.0, .cache_read = 0.50 };
    // OpenAI: input_tokens=1,000,000 includes cache_read=750,000 -> 250k uncached + 750k cached -> 75% hit
    const oai_hit = ModelCost.cacheHitPercent(.openai_responses, 1_000_000, 750_000, 0).?;
    try std.testing.expectApproxEqAbs(@as(f64, 75.0), oai_hit, 0.001);
    const oai_usd = openai_pricing.estimateUsdForApi(.openai_responses, 1_000_000, 100_000, 750_000, 0);
    // 0.25*2 + 0.1*8 + 0.75*0.5 = 0.50 + 0.80 + 0.375 = 1.675
    try std.testing.expectApproxEqAbs(@as(f64, 1.675), oai_usd, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.04), openai_pricing.estimateInputSavingsUsd(20_000), 0.0001);
}
