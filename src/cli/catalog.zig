//! Three-layer Model Catalog:
//! 1. Compiled-in curated defaults (zero-network startup, accurate context/cost).
//! 2. Cached online sync (`~/.zpi/agent/models-cache.json`) populated explicitly
//!    via `zpi models sync` — prefers native provider `/models` endpoints first,
//!    then enriches pricing/limits from `models.dev/api.json`.
//! 3. User `models.json` overrides (applied in `config.zig`, highest priority).
const std = @import("std");
const http_headers = @import("http_headers");
const http_transport = @import("http_transport");
const models_json = @import("models_json");
const mcp_config = @import("mcp_config");

/// Unicode General Category Cf: invisible format controls, including BiDi
/// overrides/isolates and LRM/RLM/ALM, that can spoof terminal output.
fn isFormatControl(cp: u21) bool {
    return switch (cp) {
        0x00ad, 0x061c, 0x06dd, 0x070f, 0x08e2, 0x180e, 0xfeff, 0x110bd, 0x110cd, 0xe0001 => true,
        0x0600...0x0605,
        0x0890...0x0891,
        0x200b...0x200f,
        0x202a...0x202e,
        0x2060...0x2064,
        0x2066...0x206f,
        0xfff9...0xfffb,
        0x13430...0x1343f,
        0x1bca0...0x1bca3,
        0x1d173...0x1d17a,
        0xe0020...0xe007f,
        => true,
        else => false,
    };
}

/// Validates provider and model identifiers identically to `config.isSafeIdentifier`:
/// non-empty, <= 256 bytes, valid UTF-8, and free of control / invisible format chars.
pub fn isSafeModelId(text: []const u8) bool {
    if (text.len == 0 or text.len > 256 or !std.unicode.utf8ValidateSlice(text)) return false;
    const view = std.unicode.Utf8View.initUnchecked(text);
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or cp == 0x7f or (cp >= 0x80 and cp <= 0x9f)) return false;
        if (isFormatControl(cp)) return false;
    }
    return true;
}

/// Validates discovered/selectable model IDs against both terminal-safety rules
/// (`isSafeModelId`) and runtime routing rules (`config.validateModelId`: no ASCII
/// whitespace and no leading or trailing `/`).
pub fn isSelectableModelId(text: []const u8) bool {
    if (!isSafeModelId(text)) return false;
    if (text[0] == '/' or text[text.len - 1] == '/') return false;
    for (text) |c| {
        if (std.ascii.isWhitespace(c)) return false;
    }
    return true;
}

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
        return self.estimateUsdForApiWith1h(api, input_tokens, output_tokens, cache_read_tokens, cache_write_tokens, 0);
    }

    /// API-aware cost estimation including Anthropic 1h ephemeral cache writes
    /// (`cache_write_1h_tokens` is a subset of `cache_write_tokens`, billed at
    /// 2.0x base input vs 1.25x for 5m ephemeral writes).
    pub fn estimateUsdForApiWith1h(
        self: ModelCost,
        api: Api,
        input_tokens: u64,
        output_tokens: u64,
        cache_read_tokens: u64,
        cache_write_tokens: u64,
        cache_write_1h_tokens: u64,
    ) f64 {
        const m: f64 = 1_000_000.0;
        const uncached_in: u64 = switch (api) {
            .anthropic_messages => input_tokens,
            .openai_completions, .openai_responses, .gemini_generate_content => input_tokens -| cache_read_tokens,
        };
        const effective_cache_read = if (self.cache_read > 0) self.cache_read else self.input;
        const effective_cache_write_5m = if (self.cache_write > 0) self.cache_write else self.input;
        const effective_cache_write_1h = @max(effective_cache_write_5m, self.input * 2.0);
        const write_1h = @min(cache_write_1h_tokens, cache_write_tokens);
        const write_5m = cache_write_tokens - write_1h;
        return (@as(f64, @floatFromInt(uncached_in)) / m) * self.input +
            (@as(f64, @floatFromInt(output_tokens)) / m) * self.output +
            (@as(f64, @floatFromInt(cache_read_tokens)) / m) * effective_cache_read +
            (@as(f64, @floatFromInt(write_5m)) / m) * effective_cache_write_5m +
            (@as(f64, @floatFromInt(write_1h)) / m) * effective_cache_write_1h;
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

    pub const CacheSavings = struct { gross_usd: f64, net_usd: f64 };

    pub fn estimateCacheSavingsUsd(self: ModelCost, cache_read_tokens: u64, cache_write_tokens: u64) CacheSavings {
        return self.estimateCacheSavingsUsdWith1h(cache_read_tokens, cache_write_tokens, 0);
    }

    pub fn estimateCacheSavingsUsdWith1h(self: ModelCost, cache_read_tokens: u64, cache_write_tokens: u64, cache_write_1h_tokens: u64) CacheSavings {
        const m: f64 = 1_000_000.0;
        const read_discount = if (self.cache_read > 0 and self.input > self.cache_read) self.input - self.cache_read else 0.0;
        const gross = (@as(f64, @floatFromInt(cache_read_tokens)) / m) * read_discount;
        const write_1h = @min(cache_write_1h_tokens, cache_write_tokens);
        const write_5m = cache_write_tokens - write_1h;
        const write_surcharge_5m = if (self.cache_write > self.input) self.cache_write - self.input else 0.0;
        const rate_1h = @max(if (self.cache_write > 0) self.cache_write else self.input, self.input * 2.0);
        const write_surcharge_1h = if (rate_1h > self.input) rate_1h - self.input else 0.0;
        const overhead = (@as(f64, @floatFromInt(write_5m)) / m) * write_surcharge_5m +
            (@as(f64, @floatFromInt(write_1h)) / m) * write_surcharge_1h;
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
pub const max_models_dev_lookup_per_provider: usize = 1024;
pub const max_models_dev_lookup_entries: usize = 16_384;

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

/// Strips a leading vendor/namespace prefix (e.g. `anthropic/claude-sonnet-4.5` -> `claude-sonnet-4.5`).
pub fn stripModelPrefix(id: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, id, '/')) |slash| {
        if (slash + 1 < id.len) return id[slash + 1 ..];
    }
    return id;
}

fn isDateRange(mm_str: []const u8, dd_str: []const u8) bool {
    if (mm_str.len != 2 or dd_str.len != 2) return false;
    for (mm_str) |c| if (!std.ascii.isDigit(c)) return false;
    for (dd_str) |c| if (!std.ascii.isDigit(c)) return false;
    const mm = (mm_str[0] - '0') * 10 + (mm_str[1] - '0');
    const dd = (dd_str[0] - '0') * 10 + (dd_str[1] - '0');
    return mm >= 1 and mm <= 12 and dd >= 1 and dd <= 31;
}

/// Strips trailing `-YYYYMMDD` or `-YYYY-MM-DD` release date stamps (20xx) when present.
pub fn stripTrailingDateStamp(id: []const u8) []const u8 {
    if (id.len >= 12 and id[id.len - 11] == '-' and
        id[id.len - 10] == '2' and id[id.len - 9] == '0' and
        std.ascii.isDigit(id[id.len - 8]) and std.ascii.isDigit(id[id.len - 7]) and
        id[id.len - 6] == '-' and id[id.len - 3] == '-' and
        isDateRange(id[id.len - 5 .. id.len - 3], id[id.len - 2 ..]))
    {
        return id[0 .. id.len - 11];
    }
    if (id.len >= 10 and id[id.len - 9] == '-' and
        id[id.len - 8] == '2' and id[id.len - 7] == '0' and
        std.ascii.isDigit(id[id.len - 6]) and std.ascii.isDigit(id[id.len - 5]) and
        isDateRange(id[id.len - 4 .. id.len - 2], id[id.len - 2 ..]))
    {
        return id[0 .. id.len - 9];
    }
    return id;
}

/// Case-insensitive ASCII comparison where `.` and `-` match when both sides are surrounded
/// by ASCII digits (e.g. `claude-sonnet-4.5` == `claude-sonnet-4-5`).
pub fn eqlNormalizedVersion(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b, 0..) |ca_raw, cb_raw, i| {
        const ca = std.ascii.toLower(ca_raw);
        const cb = std.ascii.toLower(cb_raw);
        if (ca == cb) continue;
        if ((ca == '.' and cb == '-') or (ca == '-' and cb == '.')) {
            if (i > 0 and i + 1 < a.len and
                std.ascii.isDigit(a[i - 1]) and std.ascii.isDigit(a[i + 1]) and
                std.ascii.isDigit(b[i - 1]) and std.ascii.isDigit(b[i + 1]))
            {
                continue;
            }
        }
        return false;
    }
    return true;
}

/// Match quality rank between a candidate catalog model ID and a query model ID:
/// - 4: exact case-insensitive match
/// - 3: exact case-insensitive match after stripping vendor prefixes (`a/b` -> `b`)
/// - 2: normalized version separator match (`4.5` <-> `4-5`) on prefix-stripped IDs
/// - 1: normalized version match after stripping trailing release date stamps (`-YYYYMMDD` / `-YYYY-MM-DD`)
/// - 0: no match
pub fn matchModelIdRank(candidate_id: []const u8, query_id: []const u8) u8 {
    if (candidate_id.len == 0 or query_id.len == 0) return 0;
    if (std.ascii.eqlIgnoreCase(candidate_id, query_id)) return 4;
    const cand_base = stripModelPrefix(candidate_id);
    const query_base = stripModelPrefix(query_id);
    if (std.ascii.eqlIgnoreCase(cand_base, query_base)) return 3;
    if (eqlNormalizedVersion(cand_base, query_base)) return 2;
    const cand_nodate = stripTrailingDateStamp(cand_base);
    const query_nodate = stripTrailingDateStamp(query_base);
    if (cand_nodate.len > 0 and query_nodate.len > 0 and eqlNormalizedVersion(cand_nodate, query_nodate)) return 1;
    return 0;
}

fn canonicalProviderPriority(provider: []const u8) u8 {
    const canonical = normalizeProviderAlias(provider);
    if (std.ascii.eqlIgnoreCase(canonical, "openai") or
        std.ascii.eqlIgnoreCase(canonical, "anthropic") or
        std.ascii.eqlIgnoreCase(canonical, "gemini") or
        std.ascii.eqlIgnoreCase(canonical, "google"))
        return 3;
    if (std.ascii.eqlIgnoreCase(canonical, "deepseek") or
        std.ascii.eqlIgnoreCase(canonical, "xai") or
        std.ascii.eqlIgnoreCase(canonical, "mistral") or
        std.ascii.eqlIgnoreCase(canonical, "qwen") or
        std.ascii.eqlIgnoreCase(canonical, "alibaba") or
        std.ascii.eqlIgnoreCase(canonical, "zhipu") or
        std.ascii.eqlIgnoreCase(canonical, "zhipuai") or
        std.ascii.eqlIgnoreCase(canonical, "moonshot") or
        std.ascii.eqlIgnoreCase(canonical, "moonshotai") or
        std.ascii.eqlIgnoreCase(canonical, "minimax") or
        std.ascii.eqlIgnoreCase(canonical, "cohere") or
        std.ascii.eqlIgnoreCase(canonical, "meta"))
        return 2;
    if (std.ascii.eqlIgnoreCase(canonical, "openrouter") or
        std.ascii.eqlIgnoreCase(canonical, "vercel") or
        std.ascii.eqlIgnoreCase(canonical, "togetherai") or
        std.ascii.eqlIgnoreCase(canonical, "fireworks-ai") or
        std.ascii.eqlIgnoreCase(canonical, "groq") or
        std.ascii.eqlIgnoreCase(canonical, "bedrock") or
        std.ascii.eqlIgnoreCase(canonical, "vertex") or
        std.ascii.eqlIgnoreCase(canonical, "azure"))
        return 1;
    return 0;
}

const MetadataCandidateScore = struct {
    rank_tier: u8,
    has_cost: u8,
    provider_priority: u8,
    exact_rank: u8,
    has_context: u8,

    fn betterThan(self: MetadataCandidateScore, other: MetadataCandidateScore) bool {
        if (self.rank_tier != other.rank_tier) return self.rank_tier > other.rank_tier;
        if (self.has_cost != other.has_cost) return self.has_cost > other.has_cost;
        if (self.provider_priority != other.provider_priority) return self.provider_priority > other.provider_priority;
        if (self.exact_rank != other.exact_rank) return self.exact_rank > other.exact_rank;
        return self.has_context > other.has_context;
    }
};

fn scoreMetadataCandidate(entry: ModelEntry, model_id: []const u8) ?MetadataCandidateScore {
    const rank = matchModelIdRank(entry.id, model_id);
    if (rank == 0) return null;
    return .{
        .rank_tier = if (rank >= 2) 2 else rank,
        .has_cost = if (entry.cost != null and !entry.cost.?.isZero()) 1 else 0,
        .provider_priority = canonicalProviderPriority(entry.provider),
        .exact_rank = rank,
        .has_context = if (entry.context_window > 0) 1 else 0,
    };
}

/// Finds the best cross-provider metadata match for `model_id` across `entries`.
/// Prefers non-date-stripped matches, non-zero pricing over subscription `$0` entries,
/// and canonical first-party providers over aggregators/relays.
pub fn findModelMetadataById(entries: []const ModelEntry, model_id: []const u8) ?ModelEntry {
    var best: ?ModelEntry = null;
    var best_score: MetadataCandidateScore = .{
        .rank_tier = 0,
        .has_cost = 0,
        .provider_priority = 0,
        .exact_rank = 0,
        .has_context = 0,
    };
    for (entries) |entry| {
        const score = scoreMetadataCandidate(entry, model_id) orelse continue;
        if (best == null or score.betterThan(best_score)) {
            best = entry;
            best_score = score;
        }
    }
    return best;
}

/// Cross-provider metadata lookup against compiled-in `builtin_models`.
pub fn findBuiltinModelById(model_id: []const u8) ?ModelEntry {
    return findModelMetadataById(&builtin_models, model_id);
}

pub const MetadataCandidates = struct {
    primary: ?ModelEntry = null,
    secondary: ?ModelEntry = null,
};

/// Returns the best cross-provider candidates across `cached` and `builtin_models`,
/// ranked by match quality, paid pricing availability, and canonical provider priority
/// (breaking ties in favor of fresher cached entries), so callers can fill missing
/// fields from `primary` and fall back per-field to `secondary`.
pub fn pickMetadataCandidates(cached: []const ModelEntry, model_id: []const u8) MetadataCandidates {
    const c_opt = findModelMetadataById(cached, model_id);
    const b_opt = findBuiltinModelById(model_id);
    if (c_opt == null) return .{ .primary = b_opt, .secondary = null };
    if (b_opt == null) return .{ .primary = c_opt, .secondary = null };
    const c_score = scoreMetadataCandidate(c_opt.?, model_id).?;
    const b_score = scoreMetadataCandidate(b_opt.?, model_id).?;
    if (b_score.betterThan(c_score)) {
        return .{ .primary = b_opt, .secondary = c_opt };
    }
    return .{ .primary = c_opt, .secondary = b_opt };
}

pub const EnrichMode = enum {
    /// Same-provider authoritative metadata (exact cache, exact models.dev, exact built-in):
    /// preserves explicit `$0` pricing instead of falling through to paid cross-provider rates.
    exact,
    /// Cross-provider fallback metadata: skips `$0` pricing so paid canonical rates can backfill.
    cross_provider,
};

/// Backfills missing (`0` / `null`) metadata on `entry` from `source` without altering
/// `entry.provider`, `entry.id`, `entry.api`, or explicitly advertised limits / zero pricing.
/// Returns true when any field changed.
pub fn enrichEntry(entry: *ModelEntry, source: ModelEntry, is_subscription: bool, mode: EnrichMode) bool {
    var changed = false;
    if (entry.context_window == 0 and source.context_window > 0) {
        entry.context_window = source.context_window;
        changed = true;
    }
    if (entry.max_tokens == 0 and source.max_tokens > 0) {
        entry.max_tokens = source.max_tokens;
        changed = true;
    }
    if (!is_subscription and entry.cost == null) {
        if (source.cost) |c| {
            if (mode == .exact or !c.isZero()) {
                entry.cost = c;
                changed = true;
            }
        }
    }
    if (!entry.reasoning and source.reasoning) {
        entry.reasoning = true;
        changed = true;
    }
    if (!entry.vision and source.vision) {
        entry.vision = true;
        changed = true;
    }
    return changed;
}

fn applyDefaultLimits(entry: *ModelEntry) void {
    if (entry.context_window == 0) {
        entry.context_window = if (entry.api == .gemini_generate_content) 1_048_576 else 128_000;
    }
    if (entry.max_tokens == 0) {
        entry.max_tokens = if (entry.api == .gemini_generate_content) 65_536 else 16_384;
    }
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
        if (!isSafeModelId(prov) or !isSelectableModelId(id)) continue;
        const api = parseApiString(jsonString(item, "api") orelse "openai-completions") orelse .openai_completions;
        const ctx_win = jsonU32(item, "contextWindow") orelse 0;
        const max_tok = jsonU32(item, "maxTokens") orelse 0;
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
    /// When true (built-in providers without an explicit `models.json` `api` override),
    /// exact compiled-in model APIs (e.g. `openai/gpt-5` -> `.openai_responses`) are
    /// preserved instead of collapsing to the provider-wide default API.
    preserve_builtin_api: bool = false,
    /// When true (e.g. a custom provider's `baseUrl` just changed), excludes stale cached
    /// entries for `provider` during offline enrichment.
    ignore_provider_cache: bool = false,
    proxy_policy: http_transport.ProxyPolicy = .system,
};

pub const SyncOptions = struct {
    provider_filter: ?[]const u8 = null,
    include_models_dev: bool = true,
    models_dev_url: []const u8 = default_models_dev_url,
    targets: []const ProviderSyncTarget = &.{},
    timeout_ms: i64 = 30_000,
    proxy_policy: http_transport.ProxyPolicy = .system,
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
    const canonical_filter = if (opts.provider_filter) |f| normalizeProviderAlias(f) else null;

    // Seed with existing cache for providers not being refreshed when filtering.
    if (canonical_filter) |filter| {
        const existing = loadCache(allocator, io, env);
        for (existing) |item| {
            if (!std.mem.eql(u8, item.provider, filter)) {
                try upsertModel(allocator, &merged, item);
            }
        }
    }

    // 1. Native provider `/models` endpoints first.
    for (opts.targets) |raw_target| {
        if (canonical_filter) |filter| {
            if (!std.mem.eql(u8, raw_target.provider, filter)) continue;
        }
        var target = raw_target;
        if (opts.proxy_policy == .none) target.proxy_policy = .none;
        const native_entries = fetchNativeModels(allocator, io, env, target) catch |err| {
            try warnings.append(allocator, try std.fmt.allocPrint(allocator, "native /models sync failed for {s}: {s}", .{ target.provider, @errorName(err) }));
            continue;
        };
        if (native_entries.len > 0) {
            report.native_providers += 1;
            report.native_models += native_entries.len;
            for (native_entries) |raw_entry| {
                var entry = raw_entry;
                if (target.preserve_builtin_api) {
                    if (findBuiltinModel(entry.provider, entry.id)) |bm| {
                        entry.api = bm.api;
                    }
                }
                try upsertModel(allocator, &merged, entry);
            }
        }
    }

    // 2. Optional `models.dev/api.json` enrichment (including cross-provider ID matching
    //    for custom relays) and curated built-in catalog expansion.
    if (opts.include_models_dev) {
        const body = httpGetJson(allocator, io, env, opts.models_dev_url, &.{}, opts.proxy_policy) catch |err| blk: {
            try warnings.append(allocator, try std.fmt.allocPrint(allocator, "models.dev fetch failed: {s}", .{@errorName(err)}));
            break :blk null;
        };
        if (body) |json_bytes| {
            const md_lookup = parseModelsDevLookup(allocator, json_bytes) catch |err| blk: {
                try warnings.append(allocator, try std.fmt.allocPrint(allocator, "models.dev parse failed: {s}", .{@errorName(err)}));
                break :blk &[_]ModelEntry{};
            };
            const md_curated = if (md_lookup.len > 0)
                parseModelsDevCatalog(allocator, json_bytes, opts.provider_filter) catch &[_]ModelEntry{}
            else
                &[_]ModelEntry{};

            // 2a. Enrich every model in refresh scope (native built-in or custom provider).
            //     Exact models.dev matches always run first; cross-provider models.dev
            //     guesses run only when there is no exact compiled-in built-in model so
            //     curated provider-specific limits (e.g. Copilot 128k vs OpenAI 1M) win.
            if (md_lookup.len > 0) {
                for (merged.items) |*existing_entry| {
                    if (canonical_filter) |filter| {
                        if (!std.mem.eql(u8, existing_entry.provider, filter)) continue;
                    }
                    const is_sub = providerIsSubscription(existing_entry.provider, opts.targets);
                    var enriched_any = false;
                    if (findEntryIndex(md_curated, existing_entry.provider, existing_entry.id)) |idx| {
                        if (enrichEntry(existing_entry, md_curated[idx], is_sub, .exact)) enriched_any = true;
                    } else if (findEntryIndex(md_lookup, existing_entry.provider, existing_entry.id)) |idx| {
                        if (enrichEntry(existing_entry, md_lookup[idx], is_sub, .exact)) enriched_any = true;
                    } else if (findBuiltinModel(existing_entry.provider, existing_entry.id) == null) {
                        if (findModelMetadataById(md_lookup, existing_entry.id)) |m| {
                            if (enrichEntry(existing_entry, m, is_sub, .cross_provider)) enriched_any = true;
                        }
                    }
                    if (enriched_any) report.models_dev_enriched += 1;
                }
            }

            // 2b. Add curated models.dev entries not already discovered natively.
            for (md_curated) |md_entry| {
                if (findEntryIndex(merged.items, md_entry.provider, md_entry.id) == null) {
                    try upsertModel(allocator, &merged, md_entry);
                    report.models_dev_added += 1;
                }
            }
        }
    }

    // 3. Offline compiled-in fallback enrichment and post-enrichment default limits.
    for (merged.items) |*existing_entry| {
        if (canonical_filter) |filter| {
            if (!std.mem.eql(u8, existing_entry.provider, filter)) continue;
        }
        const is_sub = providerIsSubscription(existing_entry.provider, opts.targets);
        if (findBuiltinModel(existing_entry.provider, existing_entry.id)) |b| {
            _ = enrichEntry(existing_entry, b, is_sub, .exact);
        } else if (findBuiltinModelById(existing_entry.id)) |b| {
            _ = enrichEntry(existing_entry, b, is_sub, .cross_provider);
        }
        if (is_sub and existing_entry.cost == null) {
            existing_entry.cost = .{};
        }
        applyDefaultLimits(existing_entry);
    }

    report.total_cached = merged.items.len;
    report.cache_path = try saveCache(allocator, io, env, merged.items);
    report.warnings = try warnings.toOwnedSlice(allocator);
    return report;
}

fn providerIsSubscription(provider: []const u8, targets: []const ProviderSyncTarget) bool {
    if (findProvider(provider)) |d| return d.subscription;
    for (targets) |t| {
        if (std.mem.eql(u8, t.provider, provider)) return t.subscription;
    }
    return false;
}

/// Merges `entries` into the existing `~/.zpi/agent/models-cache.json` without dropping
/// unrelated providers and writes atomically.
pub fn mergeIntoCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    entries: []const ModelEntry,
) ![]const u8 {
    var merged: std.ArrayList(ModelEntry) = .empty;
    const existing = loadCache(allocator, io, env);
    for (existing) |item| {
        try upsertModel(allocator, &merged, item);
    }
    for (entries) |entry| {
        if (!isSafeModelId(entry.provider) or !isSelectableModelId(entry.id)) continue;
        var next = entry;
        if (findEntryIndex(merged.items, entry.provider, entry.id)) |idx| {
            const is_sub = if (findProvider(entry.provider)) |d| d.subscription else false;
            _ = enrichEntry(&next, merged.items[idx], is_sub, .exact);
        }
        applyDefaultLimits(&next);
        try upsertModel(allocator, &merged, next);
    }
    return try saveCache(allocator, io, env, merged.items);
}

/// Replaces all cached entries for `provider` with `entries` (retaining unrelated
/// providers untouched) and persists atomically. Used when a provider's base URL
/// changes so stale inventory from the previous endpoint cannot linger in `/model`.
pub fn replaceProviderInCache(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    provider: []const u8,
    entries: []const ModelEntry,
) ![]const u8 {
    var merged: std.ArrayList(ModelEntry) = .empty;
    const existing = loadCache(allocator, io, env);
    var removed_any = false;
    for (existing) |item| {
        if (std.mem.eql(u8, item.provider, provider)) {
            removed_any = true;
            continue;
        }
        try upsertModel(allocator, &merged, item);
    }
    var added_any = false;
    for (entries) |entry| {
        if (!isSafeModelId(entry.provider) or !isSelectableModelId(entry.id)) continue;
        var next = entry;
        applyDefaultLimits(&next);
        try upsertModel(allocator, &merged, next);
        added_any = true;
    }
    if (!removed_any and !added_any) {
        return (try cacheFilePath(allocator, env)) orelse return error.MissingHome;
    }
    return try saveCache(allocator, io, env, merged.items);
}

/// Probes a provider's native `/models` endpoint with a hard wall-clock timeout and
/// enriches discovered models offline from local cache + compiled-in catalog metadata.
pub fn probeNativeModels(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    target: ProviderSyncTarget,
    timeout_ms: u64,
) ![]ModelEntry {
    if (timeout_ms == 0) return error.InvalidTimeout;
    var probe_arena = std.heap.ArenaAllocator.init(allocator);
    defer probe_arena.deinit();

    var abort_socket: http_transport.CancelSocket = .{};
    const Completion = union(enum) {
        fetch: anyerror![]ModelEntry,
        timer: std.Io.Cancelable!void,
    };
    const Helpers = struct {
        fn runFetch(
            a: std.mem.Allocator,
            task_io: std.Io,
            task_env: *const std.process.Environ.Map,
            task_target: ProviderSyncTarget,
            socket: *http_transport.CancelSocket,
        ) anyerror![]ModelEntry {
            return fetchNativeModelsWithAbort(a, task_io, task_env, task_target, socket);
        }
        fn runTimer(task_io: std.Io, ms: u64) std.Io.Cancelable!void {
            try task_io.sleep(.fromMilliseconds(@intCast(ms)), .awake);
        }
    };

    var storage: [2]Completion = undefined;
    var select = std.Io.Select(Completion).init(io, &storage);
    defer select.cancelDiscard();
    try select.concurrent(.timer, Helpers.runTimer, .{ io, timeout_ms });
    try select.concurrent(.fetch, Helpers.runFetch, .{ probe_arena.allocator(), io, env, target, &abort_socket });

    const fetched = switch (try select.await()) {
        .fetch => |res| try res,
        .timer => |res| {
            abort_socket.abort(io);
            try res;
            return error.ProbeTimeout;
        },
    };

    const raw_cached = loadCache(probe_arena.allocator(), io, env);
    const cached: []const ModelEntry = if (target.ignore_provider_cache) blk: {
        var filtered: std.ArrayList(ModelEntry) = .empty;
        for (raw_cached) |item| {
            if (!std.mem.eql(u8, item.provider, target.provider)) {
                try filtered.append(probe_arena.allocator(), item);
            }
        }
        break :blk filtered.items;
    } else raw_cached;

    const out = try allocator.alloc(ModelEntry, fetched.len);
    var initialized: usize = 0;
    errdefer {
        for (out[0..initialized]) |entry| {
            allocator.free(entry.provider);
            allocator.free(entry.id);
        }
        allocator.free(out);
    }

    for (fetched, 0..) |entry, i| {
        var enriched = entry;
        const exact_builtin = findBuiltinModel(enriched.provider, enriched.id);
        if (target.preserve_builtin_api) {
            if (exact_builtin) |bm| enriched.api = bm.api;
        }
        if (!target.ignore_provider_cache) {
            if (findEntryIndex(cached, enriched.provider, enriched.id)) |idx| {
                _ = enrichEntry(&enriched, cached[idx], target.subscription, .exact);
            }
        }
        if (exact_builtin) |bm| {
            _ = enrichEntry(&enriched, bm, target.subscription, .exact);
        } else {
            const cross = pickMetadataCandidates(cached, enriched.id);
            if (cross.primary) |m| _ = enrichEntry(&enriched, m, target.subscription, .cross_provider);
            if (cross.secondary) |m| _ = enrichEntry(&enriched, m, target.subscription, .cross_provider);
        }
        if (target.subscription and enriched.cost == null) {
            enriched.cost = .{};
        }
        applyDefaultLimits(&enriched);
        const dup_provider = try allocator.dupe(u8, enriched.provider);
        errdefer allocator.free(dup_provider);
        const dup_id = try allocator.dupe(u8, enriched.id);
        out[i] = .{
            .provider = dup_provider,
            .id = dup_id,
            .api = enriched.api,
            .context_window = enriched.context_window,
            .max_tokens = enriched.max_tokens,
            .cost = enriched.cost,
            .reasoning = enriched.reasoning,
            .vision = enriched.vision,
            .source = enriched.source,
        };
        initialized = i + 1;
    }
    return out;
}

pub fn fetchNativeModels(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    target: ProviderSyncTarget,
) ![]ModelEntry {
    return fetchNativeModelsWithAbort(allocator, io, env, target, null);
}

fn fetchNativeModelsWithAbort(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    target: ProviderSyncTarget,
    abort_socket: ?*http_transport.CancelSocket,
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

    const body = try httpGetJsonWithAbort(allocator, io, env, target.models_url, headers.items, target.proxy_policy, abort_socket);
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
        if (!isSelectableModelId(id)) continue;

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
            .context_window = ctx_window,
            .max_tokens = max_tokens,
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
        if (!isSelectableModelId(id)) continue;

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

        const ctx_win = jsonU32(item, "inputTokenLimit") orelse 0;
        const max_tok = jsonU32(item, "outputTokenLimit") orelse 0;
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

fn parseModelsDevEntry(
    allocator: std.mem.Allocator,
    provider_id: []const u8,
    api: Api,
    is_subscription: bool,
    model_id: []const u8,
    m_val: std.json.Value,
) !ModelEntry {
    var ctx_window: u32 = 0;
    var max_tokens: u32 = 0;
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

    const cost: ?ModelCost = if (is_subscription)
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

    return .{
        .provider = try allocator.dupe(u8, provider_id),
        .id = try allocator.dupe(u8, model_id),
        .api = api,
        .context_window = ctx_window,
        .max_tokens = max_tokens,
        .cost = cost,
        .reasoning = reasoning,
        .vision = vision,
        .source = .cache,
    };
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
            if (!isSelectableModelId(model_id)) continue;
            const m_val = kv.value_ptr.*;
            if (m_val != .object) continue;

            // For openai-codex, only pick codex models from models.dev's `openai` provider.
            if (std.mem.eql(u8, prov.id, "openai-codex") and std.ascii.findIgnoreCase(model_id, "codex") == null) continue;

            const model_api = if (findBuiltinModel(prov.id, model_id)) |bm| bm.api else prov.api;
            try out.append(allocator, try parseModelsDevEntry(allocator, prov.id, model_api, prov.subscription, model_id, m_val));
            count += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Parses ALL providers from `models.dev/api.json` (bounded to `max_models_dev_lookup_entries`)
/// so custom relays/proxies can enrich discovered models by cross-provider model ID lookup.
pub fn parseModelsDevLookup(
    allocator: std.mem.Allocator,
    body: []const u8,
) ![]ModelEntry {
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{ .parse_numbers = false }) catch return error.InvalidModelsResponse;
    if (parsed.value != .object) return error.InvalidModelsResponse;

    var out: std.ArrayList(ModelEntry) = .empty;
    var visited_keys: std.StringHashMapUnmanaged(void) = .empty;
    defer visited_keys.deinit(allocator);

    // Scan canonical built-in provider keys first so flagship metadata is never truncated.
    for (builtin_providers) |prov| {
        if (out.items.len >= max_models_dev_lookup_entries) break;
        const md_key = prov.models_dev_key orelse prov.id;
        if (visited_keys.contains(md_key)) continue;
        try visited_keys.put(allocator, md_key, {});
        const prov_obj = parsed.value.object.get(md_key) orelse continue;
        if (prov_obj != .object) continue;
        const models_val = prov_obj.object.get("models") orelse continue;
        if (models_val != .object) continue;

        const canonical_prov = normalizeProviderAlias(md_key);
        const is_sub = std.mem.eql(u8, canonical_prov, "github-copilot") or std.mem.eql(u8, canonical_prov, "opencode-go");
        var count: usize = 0;
        var it = models_val.object.iterator();
        while (it.next()) |kv| {
            if (count >= max_models_dev_lookup_per_provider or out.items.len >= max_models_dev_lookup_entries) break;
            const model_id = kv.key_ptr.*;
            if (!isSelectableModelId(model_id)) continue;
            const m_val = kv.value_ptr.*;
            if (m_val != .object) continue;
            const model_api = if (findBuiltinModel(canonical_prov, model_id)) |bm| bm.api else prov.api;
            try out.append(allocator, try parseModelsDevEntry(allocator, canonical_prov, model_api, is_sub, model_id, m_val));
            count += 1;
        }
    }

    // Scan remaining third-party providers (e.g. xai, mistral, qwen, zhipu, moonshot, etc.).
    var pit = parsed.value.object.iterator();
    while (pit.next()) |pkv| {
        if (out.items.len >= max_models_dev_lookup_entries) break;
        const prov_key = pkv.key_ptr.*;
        if (!isSafeModelId(prov_key) or visited_keys.contains(prov_key)) continue;
        const prov_obj = pkv.value_ptr.*;
        if (prov_obj != .object) continue;
        const models_val = prov_obj.object.get("models") orelse continue;
        if (models_val != .object) continue;

        const canonical_prov = normalizeProviderAlias(prov_key);
        const is_sub = std.mem.eql(u8, canonical_prov, "github-copilot") or std.mem.eql(u8, canonical_prov, "opencode-go");
        var count: usize = 0;
        var it = models_val.object.iterator();
        while (it.next()) |kv| {
            if (count >= max_models_dev_lookup_per_provider or out.items.len >= max_models_dev_lookup_entries) break;
            const model_id = kv.key_ptr.*;
            if (!isSelectableModelId(model_id)) continue;
            const m_val = kv.value_ptr.*;
            if (m_val != .object) continue;
            try out.append(allocator, try parseModelsDevEntry(allocator, canonical_prov, .openai_completions, is_sub, model_id, m_val));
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

fn catalogFetchUri(url: []const u8) !std.Uri {
    if (url.len == 0 or std.mem.indexOfAny(u8, url, "\x00\r\n") != null) return error.InvalidEndpoint;
    const uri = std.Uri.parse(url) catch return error.InvalidEndpoint;
    if ((!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) or uri.user != null or uri.password != null) {
        return error.InvalidEndpoint;
    }
    return uri;
}

/// Any configured or runtime header may carry a credential (custom tokens,
/// cookies, Authorization, API keys), so cross-origin redirects are only safe
/// when the request sends no extra headers at all.
fn redirectsRequireSameOrigin(headers: []const std.http.Header) bool {
    return headers.len > 0;
}

fn catalogOriginMatches(a: std.Uri, b: std.Uri) bool {
    if (!std.ascii.eqlIgnoreCase(a.scheme, b.scheme)) return false;
    var abuf: [std.Io.net.HostName.max_len]u8 = undefined;
    var bbuf: [std.Io.net.HostName.max_len]u8 = undefined;
    const ah = std.Io.net.HostName.fromUri(a, &abuf) catch return false;
    const bh = std.Io.net.HostName.fromUri(b, &bbuf) catch return false;
    if (!std.ascii.eqlIgnoreCase(ah.bytes, bh.bytes)) return false;
    const default_port: u16 = if (std.ascii.eqlIgnoreCase(a.scheme, "https")) 443 else 80;
    return (a.port orelse default_port) == (b.port orelse default_port);
}

fn isRedirectStatus(status: u16) bool {
    return status == 301 or status == 302 or status == 303 or status == 307 or status == 308;
}

fn httpGetJson(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    url: []const u8,
    headers: []const std.http.Header,
    proxy_policy: http_transport.ProxyPolicy,
) ![]u8 {
    return httpGetJsonWithAbort(allocator, io, env, url, headers, proxy_policy, null);
}

fn httpGetJsonWithAbort(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    url: []const u8,
    headers: []const std.http.Header,
    proxy_policy: http_transport.ProxyPolicy,
    abort_socket: ?*http_transport.CancelSocket,
) ![]u8 {
    try http_headers.validateAll(headers);
    const same_origin_only = redirectsRequireSameOrigin(headers);
    const initial_uri = try catalogFetchUri(url);
    var current_uri = initial_uri;
    var owned_next_url: ?[]u8 = null;
    defer if (owned_next_url) |u| allocator.free(u);
    var hop: usize = 0;
    while (true) {
        const response = try http_transport.get(allocator, io, .{
            .uri = current_uri,
            .extra_headers = headers,
            .environ = env,
            .proxy_policy = proxy_policy,
            .cancel_socket = abort_socket,
            .max_body_bytes = max_http_response_bytes,
        });
        const status_code: u16 = @backingInt(response.status);
        if (isRedirectStatus(status_code)) {
            defer response.deinit(allocator);
            if (hop >= 3) return error.HttpRequestFailed;
            const loc = response.location orelse return error.HttpRequestFailed;
            if (loc.len == 0 or loc.len > 4096) return error.InvalidEndpoint;
            var resolve_buf: [8192]u8 = undefined;
            if (loc.len > resolve_buf.len) return error.InvalidEndpoint;
            @memcpy(resolve_buf[0..loc.len], loc);
            var aux: []u8 = &resolve_buf;
            const resolved = current_uri.resolveInPlace(loc.len, &aux) catch return error.InvalidEndpoint;
            const next_url = try std.fmt.allocPrint(allocator, "{f}", .{resolved});
            errdefer allocator.free(next_url);
            const next_uri = try catalogFetchUri(next_url);
            // Redirects with any extra header may only go to the same origin.
            if (same_origin_only and !catalogOriginMatches(initial_uri, next_uri)) {
                return error.CrossOriginRedirectBlocked;
            }
            if (owned_next_url) |prev| allocator.free(prev);
            owned_next_url = next_url;
            current_uri = next_uri;
            hop += 1;
            continue;
        }
        if (response.status != .ok) {
            response.deinit(allocator);
            return error.HttpRequestFailed;
        }
        if (response.location) |loc| allocator.free(loc);
        return response.body;
    }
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

    // Anthropic 1h ephemeral cache write bills at 2.0x base input ($6.00/1M for $3.00 input).
    // 100k total writes = 40k 5m ($3.75) + 60k 1h ($6.00) -> 0.15 + 0.36 = 0.51 write cost.
    const ant_1h_usd = anthropic_pricing.estimateUsdForApiWith1h(.anthropic_messages, 0, 0, 0, 100_000, 60_000);
    try std.testing.expectApproxEqAbs(@as(f64, 0.51), ant_1h_usd, 0.0001);
    // Write surcharge: 40k * $0.75 + 60k * $3.00 = 0.03 + 0.18 = 0.21; net = 2.16 - 0.21 = 1.95.
    const ant_1h_sav = anthropic_pricing.estimateCacheSavingsUsdWith1h(800_000, 100_000, 60_000);
    try std.testing.expectApproxEqAbs(@as(f64, 1.95), ant_1h_sav.net_usd, 0.0001);

    const openai_pricing: ModelCost = .{ .input = 2.0, .output = 8.0, .cache_read = 0.50 };
    // OpenAI: input_tokens=1,000,000 includes cache_read=750,000 -> 250k uncached + 750k cached -> 75% hit
    const oai_hit = ModelCost.cacheHitPercent(.openai_responses, 1_000_000, 750_000, 0).?;
    try std.testing.expectApproxEqAbs(@as(f64, 75.0), oai_hit, 0.001);
    const oai_usd = openai_pricing.estimateUsdForApi(.openai_responses, 1_000_000, 100_000, 750_000, 0);
    // 0.25*2 + 0.1*8 + 0.75*0.5 = 0.50 + 0.80 + 0.375 = 1.675
    try std.testing.expectApproxEqAbs(@as(f64, 1.675), oai_usd, 0.0001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.04), openai_pricing.estimateInputSavingsUsd(20_000), 0.0001);
}

test "catalog redirect guards require same-origin for requests with any header" {
    try std.testing.expect(redirectsRequireSameOrigin(&.{.{ .name = "Authorization", .value = "Bearer x" }}));
    try std.testing.expect(redirectsRequireSameOrigin(&.{.{ .name = "x-token", .value = "custom" }}));
    try std.testing.expect(redirectsRequireSameOrigin(&.{.{ .name = "accept", .value = "application/json" }}));
    try std.testing.expect(!redirectsRequireSameOrigin(&.{}));

    const base = try catalogFetchUri("https://example.com/v1/models");
    try std.testing.expect(catalogOriginMatches(base, try catalogFetchUri("HTTPS://EXAMPLE.com:443/v1/models")));
    try std.testing.expect(!catalogOriginMatches(base, try catalogFetchUri("http://example.com/v1/models")));
    try std.testing.expect(!catalogOriginMatches(base, try catalogFetchUri("https://example.com:8443/v1/models")));
    try std.testing.expect(!catalogOriginMatches(base, try catalogFetchUri("https://other.example/v1/models")));
    try std.testing.expectError(error.InvalidEndpoint, catalogFetchUri("ftp://example.com/v1/models"));
    try std.testing.expectError(error.InvalidEndpoint, catalogFetchUri("https://user@example.com/v1/models"));
    try std.testing.expect(isRedirectStatus(302));
    try std.testing.expect(!isRedirectStatus(200));
}

test "catalog blocks cross-origin redirects whenever any extra header is present" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var redirect_server = try addr.listen(io, .{ .reuse_address = true });
    defer redirect_server.deinit(io);
    const redirect_port = redirect_server.socket.address.getPort();
    var target_server = try addr.listen(io, .{ .reuse_address = true });
    defer target_server.deinit(io);
    const target_port = target_server.socket.address.getPort();

    const TargetState = struct {
        hits: std.atomic.Value(usize) = .init(0),
        saw_token: std.atomic.Value(bool) = .init(false),
    };
    const TargetCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        state: *TargetState,
        fn run(ctx: @This()) void {
            var stream = ctx.srv.accept(ctx.io) catch return;
            defer stream.close(ctx.io);
            var rbuf: [4096]u8 = undefined;
            var wbuf: [4096]u8 = undefined;
            var reader = stream.reader(ctx.io, &rbuf);
            var writer = stream.writer(ctx.io, &wbuf);
            var http_server = std.http.Server.init(&reader.interface, &writer.interface);
            var req = http_server.receiveHead() catch return;
            var headers = req.iterateHeaders();
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "x-token")) ctx.state.saw_token.store(true, .monotonic);
            }
            _ = req.respond("{\"data\":[{\"id\":\"target-model\"}]}", .{
                .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
            }) catch {};
            _ = ctx.state.hits.fetchAdd(1, .monotonic);
        }
    };
    const RedirectCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        target_port: u16,
        redirect_port: u16,
        fn run(ctx: @This()) void {
            var served: usize = 0;
            while (served < 4) : (served += 1) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch return;
                if (std.mem.eql(u8, req.head.target, "/same-ok")) {
                    req.respond("{\"data\":[{\"id\":\"same-ok\"}]}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                    continue;
                }
                var loc_buf: [128]u8 = undefined;
                var location: []const u8 = "";
                if (std.mem.eql(u8, req.head.target, "/start-same")) {
                    location = std.fmt.bufPrint(&loc_buf, "http://127.0.0.1:{d}/same-ok", .{ctx.redirect_port}) catch "";
                } else {
                    location = std.fmt.bufPrint(&loc_buf, "http://127.0.0.1:{d}/target", .{ctx.target_port}) catch "";
                }
                req.respond("", .{
                    .status = .temporary_redirect,
                    .extra_headers = &.{.{ .name = "location", .value = location }},
                }) catch {};
            }
        }
    };

    var target_state: TargetState = .{};
    var redirect_thread = try std.Thread.spawn(.{}, RedirectCtx.run, .{RedirectCtx{ .srv = &redirect_server, .io = io, .target_port = target_port, .redirect_port = redirect_port }});
    var target_thread = try std.Thread.spawn(.{}, TargetCtx.run, .{TargetCtx{ .srv = &target_server, .io = io, .state = &target_state }});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const cross_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/start-cross", .{redirect_port});
    const same_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/start-same", .{redirect_port});
    const plain_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/start-plain", .{redirect_port});
    const extra_headers = [_]std.http.Header{.{ .name = "x-token", .value = "custom-secret" }};

    var cross_err: ?anyerror = null;
    var cross_body: ?[]u8 = null;
    if (httpGetJson(a, io, &env, cross_url, &extra_headers, .system)) |body| {
        cross_body = body;
    } else |err| {
        cross_err = err;
    }
    var same_body: ?[]u8 = null;
    if (httpGetJson(a, io, &env, same_url, &extra_headers, .system)) |body| {
        same_body = body;
    } else |_| {}
    var plain_body: ?[]u8 = null;
    if (httpGetJson(a, io, &env, plain_url, &.{}, .system)) |body| {
        plain_body = body;
    } else |_| {}
    redirect_thread.join();
    target_thread.join();

    try std.testing.expect(cross_body == null);
    try std.testing.expectEqual(error.CrossOriginRedirectBlocked, cross_err.?);
    try std.testing.expect(same_body != null);
    try std.testing.expect(std.mem.indexOf(u8, same_body.?, "same-ok") != null);
    try std.testing.expect(plain_body != null);
    try std.testing.expect(std.mem.indexOf(u8, plain_body.?, "target-model") != null);
    try std.testing.expectEqual(@as(usize, 1), target_state.hits.load(.monotonic));
    try std.testing.expect(!target_state.saw_token.load(.monotonic));
}

test "cross-provider model ID matching prefers paid canonical providers over subscription defaults" {
    try std.testing.expectEqualStrings("claude-sonnet-4.5", stripModelPrefix("anthropic/claude-sonnet-4.5"));
    try std.testing.expectEqualStrings("claude-sonnet-4-5", stripTrailingDateStamp("claude-sonnet-4-5-20250929"));
    try std.testing.expectEqualStrings("gpt-4o", stripTrailingDateStamp("gpt-4o-2024-11-20"));
    try std.testing.expect(eqlNormalizedVersion("claude-sonnet-4.5", "claude-sonnet-4-5"));
    try std.testing.expect(!eqlNormalizedVersion("gpt-4-turbo", "gpt-4.turbo"));

    const gpt41 = findBuiltinModelById("gpt-4.1").?;
    try std.testing.expectEqualStrings("openai", gpt41.provider);
    try std.testing.expectEqual(@as(u32, 1_047_576), gpt41.context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), gpt41.cost.?.input, 0.001);

    const sonnet = findBuiltinModelById("claude-sonnet-4.5").?;
    try std.testing.expectEqualStrings("anthropic", sonnet.provider);
    try std.testing.expectEqual(@as(u32, 200_000), sonnet.context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), sonnet.cost.?.input, 0.001);
    try std.testing.expect(sonnet.reasoning);
    try std.testing.expect(sonnet.vision);

    const dated = findBuiltinModelById("anthropic/claude-sonnet-4-5-20250929").?;
    try std.testing.expectEqualStrings("anthropic", dated.provider);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), dated.cost.?.input, 0.001);
}

test "sync enriches custom relay models from models.dev across prefixes, dot/hyphen aliases, and dates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const TestServerStopGuard = struct {
        stop: *std.atomic.Value(bool),
        port: u16,
        io: std.Io,
        thread: std.Thread,

        fn finish(self: @This()) void {
            self.stop.store(true, .release);
            const wake = std.Io.net.IpAddress.parse("127.0.0.1", self.port) catch unreachable;
            if (wake.connect(self.io, .{ .mode = .stream })) |s| {
                s.close(self.io);
            } else |_| {}
            self.thread.join();
        }
    };

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var stop_flag = std.atomic.Value(bool).init(false);

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                if (std.mem.eql(u8, req.head.target, "/v1/models")) {
                    req.respond(
                        \\{"data":[{"id":"grok-4"},{"id":"anthropic/claude-sonnet-4-5"},{"id":"claude-sonnet-4.5"},{"id":"claude-sonnet-4-5-20250929"}]}
                    , .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else {
                    req.respond(
                        \\{
                        \\  "anthropic": {
                        \\    "models": {
                        \\      "claude-sonnet-4-5": {
                        \\        "limit": {"context": 200000, "output": 64000},
                        \\        "cost": {"input": 3.0, "output": 15.0, "cache_read": 0.3},
                        \\        "reasoning": true,
                        \\        "modalities": {"input": ["text", "image"]}
                        \\      }
                        \\    }
                        \\  },
                        \\  "xai": {
                        \\    "models": {
                        \\      "grok-4": {
                        \\        "limit": {"context": 256000, "output": 32000},
                        \\        "cost": {"input": 3.0, "output": 15.0},
                        \\        "reasoning": true
                        \\      }
                        \\    }
                        \\  }
                        \\}
                    , .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                }
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .stop = &stop_flag }});
    const guard = TestServerStopGuard{ .stop = &stop_flag, .port = port, .io = io, .thread = thread };
    defer guard.finish();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models-cache.json", .{tmp.sub_path});
    const abs_cache = try std.fs.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(io, a), cache_path });

    var env = std.process.Environ.Map.init(a);
    try env.put("ZPI_MODELS_CACHE_FILE", abs_cache);
    const native_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/models", .{port});
    const md_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/api.json", .{port});

    const report = try sync(a, io, &env, .{
        .provider_filter = "my-relay",
        .include_models_dev = true,
        .models_dev_url = md_url,
        .targets = &.{.{
            .provider = "my-relay",
            .api = .openai_completions,
            .models_url = native_url,
            .credential = "sk-relay",
        }},
    });

    try std.testing.expectEqual(@as(usize, 1), report.native_providers);
    try std.testing.expectEqual(@as(usize, 4), report.native_models);
    try std.testing.expectEqual(@as(usize, 4), report.models_dev_enriched);
    try std.testing.expectEqual(@as(usize, 0), report.models_dev_added);
    try std.testing.expectEqual(@as(usize, 4), report.total_cached);

    const reloaded = loadCache(a, io, &env);
    try std.testing.expectEqual(@as(usize, 4), reloaded.len);

    const grok_idx = findEntryIndex(reloaded, "my-relay", "grok-4").?;
    try std.testing.expectEqual(@as(u32, 256_000), reloaded[grok_idx].context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), reloaded[grok_idx].cost.?.input, 0.001);
    try std.testing.expect(reloaded[grok_idx].reasoning);

    for ([_][]const u8{ "anthropic/claude-sonnet-4-5", "claude-sonnet-4.5", "claude-sonnet-4-5-20250929" }) |mid| {
        const idx = findEntryIndex(reloaded, "my-relay", mid).?;
        try std.testing.expectEqual(Api.openai_completions, reloaded[idx].api);
        try std.testing.expectEqual(@as(u32, 200_000), reloaded[idx].context_window);
        try std.testing.expectEqual(@as(u32, 64_000), reloaded[idx].max_tokens);
        try std.testing.expectApproxEqAbs(@as(f64, 3.0), reloaded[idx].cost.?.input, 0.001);
        try std.testing.expect(reloaded[idx].reasoning);
        try std.testing.expect(reloaded[idx].vision);
    }
}

test "probeNativeModels discovers models, enriches offline, and enforces timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var stop_flag = std.atomic.Value(bool).init(false);

    const State = struct {
        saw_bearer: std.atomic.Value(bool) = .init(false),
    };
    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        state: *State,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                if (std.mem.eql(u8, req.head.target, "/v1/models")) {
                    var headers = req.iterateHeaders();
                    while (headers.next()) |h| {
                        if (std.ascii.eqlIgnoreCase(h.name, "authorization") and std.mem.eql(u8, h.value, "Bearer sk-probe")) {
                            ctx.state.saw_bearer.store(true, .monotonic);
                        }
                    }
                    req.respond("{\"data\":[{\"id\":\"claude-sonnet-4-6\"},{\"id\":\"custom-local-7b\"}]}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else {
                    ctx.io.sleep(.fromMilliseconds(800), .awake) catch {};
                }
            }
        }
    };

    var state: State = .{};
    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .state = &state, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        const wake = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        thread.join();
    }

    var env = std.process.Environ.Map.init(a);
    const fast_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/v1/models", .{port});
    const slow_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/slow", .{port});

    const entries = try probeNativeModels(a, io, &env, .{
        .provider = "my-relay",
        .api = .openai_completions,
        .models_url = fast_url,
        .credential = "sk-probe",
    }, 3_000);
    try std.testing.expect(state.saw_bearer.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("claude-sonnet-4-6", entries[0].id);
    try std.testing.expectEqual(@as(u32, 200_000), entries[0].context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), entries[0].cost.?.input, 0.001);
    try std.testing.expect(entries[0].reasoning);
    try std.testing.expect(entries[0].vision);
    try std.testing.expectEqualStrings("custom-local-7b", entries[1].id);
    try std.testing.expectEqual(@as(u32, 128_000), entries[1].context_window);
    try std.testing.expect(entries[1].cost == null);

    try std.testing.expectError(error.ProbeTimeout, probeNativeModels(a, io, &env, .{
        .provider = "my-relay",
        .api = .openai_completions,
        .models_url = slow_url,
        .credential = "sk-probe",
    }, 150));
}

test "probeNativeModels preserves explicit 128k/16k limits, zero pricing, built-in APIs, ID validation, and proxy bypass" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var stop_flag = std.atomic.Value(bool).init(false);

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                if (std.mem.eql(u8, req.head.target, "/relay/models")) {
                    req.respond(
                        \\{"data":[{"id":"gpt-5","context_length":128000,"max_output_tokens":16384,"pricing":{"prompt":"0","completion":"0"}},{"id":"bad\nid"},{"id":"bidi\u202emodel"},{"id":"local model"},{"id":"/leading-slash"}]}
                    , .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else {
                    req.respond(
                        \\{"data":[{"id":"gpt-5"},{"id":"gpt-4o"}]}
                    , .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                }
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        const wake = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        thread.join();
    }

    // Even with a broken HTTP_PROXY set, loopback HTTP / proxy_policy=.none bypasses it.
    var env = std.process.Environ.Map.init(a);
    try env.put("HTTP_PROXY", "http://127.0.0.1:1");
    const relay_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/relay/models", .{port});
    const openai_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/openai/models", .{port});

    // 1. Custom relay advertising explicit 128k/16k and $0 pricing keeps those values and drops unsafe/unroutable IDs.
    const relay_entries = try probeNativeModels(a, io, &env, .{
        .provider = "my-relay",
        .api = .openai_completions,
        .models_url = relay_url,
        .credential = "sk-relay",
        .proxy_policy = .none,
    }, 3_000);
    try std.testing.expectEqual(@as(usize, 1), relay_entries.len);
    try std.testing.expectEqualStrings("gpt-5", relay_entries[0].id);
    try std.testing.expectEqual(Api.openai_completions, relay_entries[0].api);
    try std.testing.expectEqual(@as(u32, 128_000), relay_entries[0].context_window);
    try std.testing.expectEqual(@as(u32, 16_384), relay_entries[0].max_tokens);
    try std.testing.expect(relay_entries[0].cost != null and relay_entries[0].cost.?.isZero());
    try std.testing.expect(relay_entries[0].reasoning);

    // 2. Built-in OpenAI probe with preserve_builtin_api restores gpt-5 to openai_responses.
    const openai_entries = try probeNativeModels(a, io, &env, .{
        .provider = "openai",
        .api = .openai_completions,
        .models_url = openai_url,
        .credential = "sk-openai",
        .preserve_builtin_api = true,
        .proxy_policy = .system,
    }, 3_000);
    try std.testing.expectEqual(@as(usize, 2), openai_entries.len);
    try std.testing.expectEqual(Api.openai_responses, openai_entries[0].api);
    try std.testing.expectEqual(@as(u32, 400_000), openai_entries[0].context_window);
    try std.testing.expectEqual(Api.openai_completions, openai_entries[1].api);
}

test "sync prefers exact built-in limits over cross-provider models.dev and preserves exact zero pricing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var stop_flag = std.atomic.Value(bool).init(false);

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                if (std.mem.eql(u8, req.head.target, "/copilot/models")) {
                    req.respond("{\"data\":[{\"id\":\"gpt-4.1\"}]}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else if (std.mem.eql(u8, req.head.target, "/relay/models")) {
                    req.respond("{\"data\":[{\"id\":\"gpt-5\"}]}", .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                } else {
                    req.respond(
                        \\{
                        \\  "openai": {
                        \\    "models": {
                        \\      "gpt-4.1": {
                        \\        "limit": {"context": 1047576, "output": 32768},
                        \\        "cost": {"input": 2.0, "output": 8.0}
                        \\      },
                        \\      "gpt-5": {
                        \\        "limit": {"context": 400000, "output": 128000},
                        \\        "cost": {"input": 1.25, "output": 10.0}
                        \\      }
                        \\    }
                        \\  },
                        \\  "free-relay": {
                        \\    "models": {
                        \\      "gpt-5": {
                        \\        "limit": {"context": 256000, "output": 32000},
                        \\        "cost": {"input": 0.0, "output": 0.0}
                        \\      }
                        \\    }
                        \\  }
                        \\}
                    , .{
                        .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
                    }) catch {};
                }
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        const wake = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        thread.join();
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models-cache.json", .{tmp.sub_path});
    const abs_cache = try std.fs.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(io, a), cache_path });

    var env = std.process.Environ.Map.init(a);
    try env.put("ZPI_MODELS_CACHE_FILE", abs_cache);
    const copilot_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/copilot/models", .{port});
    const relay_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/relay/models", .{port});
    const md_url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/api.json", .{port});

    // 1. Copilot gpt-4.1 gets exact built-in 128k (NOT OpenAI's 1M from models.dev).
    _ = try sync(a, io, &env, .{
        .provider_filter = "github-copilot",
        .include_models_dev = true,
        .models_dev_url = md_url,
        .targets = &.{.{
            .provider = "github-copilot",
            .api = .openai_completions,
            .models_url = copilot_url,
            .credential = "ghu-test",
            .subscription = true,
        }},
    });
    const after_copilot = loadCache(a, io, &env);
    const cp_idx = findEntryIndex(after_copilot, "github-copilot", "gpt-4.1").?;
    try std.testing.expectEqual(@as(u32, 128_000), after_copilot[cp_idx].context_window);
    try std.testing.expect(after_copilot[cp_idx].cost != null and after_copilot[cp_idx].cost.?.isZero());

    // 2. Exact models.dev match for free-relay/gpt-5 preserves explicit $0 pricing.
    _ = try sync(a, io, &env, .{
        .provider_filter = "free-relay",
        .include_models_dev = true,
        .models_dev_url = md_url,
        .targets = &.{.{
            .provider = "free-relay",
            .api = .openai_completions,
            .models_url = relay_url,
            .credential = "sk-free",
        }},
    });
    const after_relay = loadCache(a, io, &env);
    const fr_idx = findEntryIndex(after_relay, "free-relay", "gpt-5").?;
    try std.testing.expectEqual(@as(u32, 256_000), after_relay[fr_idx].context_window);
    try std.testing.expect(after_relay[fr_idx].cost != null and after_relay[fr_idx].cost.?.isZero());

    // 3. Subsequent ID-only probe of free-relay preserves exact cached $0 pricing and 256k limits.
    const reprobed = try probeNativeModels(a, io, &env, .{
        .provider = "free-relay",
        .api = .openai_completions,
        .models_url = relay_url,
        .credential = "sk-free",
    }, 3_000);
    try std.testing.expectEqual(@as(usize, 1), reprobed.len);
    try std.testing.expectEqual(@as(u32, 256_000), reprobed[0].context_window);
    try std.testing.expect(reprobed[0].cost != null and reprobed[0].cost.?.isZero());

    // 4. With ignore_provider_cache=true (endpoint changed), stale free-relay cache is ignored
    //    and replaceProviderInCache purges stale free-relay models while keeping github-copilot.
    const changed = try probeNativeModels(a, io, &env, .{
        .provider = "free-relay",
        .api = .openai_completions,
        .models_url = relay_url,
        .credential = "sk-free",
        .ignore_provider_cache = true,
    }, 3_000);
    try std.testing.expectEqual(@as(u32, 400_000), changed[0].context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 1.25), changed[0].cost.?.input, 0.001);

    _ = try replaceProviderInCache(a, io, &env, "free-relay", &.{});
    const purged = loadCache(a, io, &env);
    try std.testing.expect(findEntryIndex(purged, "free-relay", "gpt-5") == null);
    try std.testing.expect(findEntryIndex(purged, "github-copilot", "gpt-4.1") != null);
}

test "parseModelsDevLookup bounds third-party provider IDs and validates selectable model IDs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long_prov = try a.alloc(u8, 300);
    @memset(long_prov, 'p');
    const json_body = try std.fmt.allocPrint(a,
        \\{{
        \\  "{s}": {{"models": {{"m1": {{"limit": {{"context": 128000}}}}}}}},
        \\  "valid-third-party": {{
        \\    "models": {{
        \\      "good-model": {{"limit": {{"context": 64000}}}},
        \\      "space model": {{"limit": {{"context": 64000}}}},
        \\      "/leading": {{"limit": {{"context": 64000}}}},
        \\      "trailing/": {{"limit": {{"context": 64000}}}}
        \\    }}
        \\  }}
        \\}}
    , .{long_prov});

    const entries = try parseModelsDevLookup(a, json_body);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("valid-third-party", entries[0].provider);
    try std.testing.expectEqualStrings("good-model", entries[0].id);
}

test "httpGetJson frees redirect Location cleanly without double-free under GPA" {
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();
    var stop_flag = std.atomic.Value(bool).init(false);

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        stop: *std.atomic.Value(bool),
        fn run(ctx: @This()) void {
            while (!ctx.stop.load(.acquire)) {
                var stream = ctx.srv.accept(ctx.io) catch return;
                defer stream.close(ctx.io);
                if (ctx.stop.load(.acquire)) return;
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var reader = stream.reader(ctx.io, &rbuf);
                var writer = stream.writer(ctx.io, &wbuf);
                var http_server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_server.receiveHead() catch continue;
                req.respond("", .{
                    .status = .found,
                    .extra_headers = &.{.{ .name = "location", .value = "https://other.example.invalid/v1/models" }},
                }) catch {};
            }
        }
    };

    const thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io, .stop = &stop_flag }});
    defer {
        stop_flag.store(true, .release);
        const wake = std.Io.net.IpAddress.parse("127.0.0.1", port) catch unreachable;
        if (wake.connect(io, .{ .mode = .stream })) |s| s.close(io) else |_| {}
        thread.join();
    }

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const url = try std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/v1/models", .{port});
    defer std.testing.allocator.free(url);
    const headers = [_]std.http.Header{.{ .name = "authorization", .value = "Bearer sk-test" }};
    try std.testing.expectError(
        error.CrossOriginRedirectBlocked,
        httpGetJson(std.testing.allocator, io, &env, url, &headers, .none),
    );
}
