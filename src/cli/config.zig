//! Explicit configuration loading. Project resources and extensions are not
//! auto-loaded by this MVP. Credentials stay in process memory only.
const std = @import("std");
const http_headers = @import("http_headers");
const models_json = @import("models_json");
const catalog = @import("catalog");
const oauth = @import("oauth");

pub const Api = catalog.Api;
const zpi = @import("zpi");
const OpenAiCompat = zpi.openai.Compat;
pub const ModelCost = catalog.ModelCost;

pub const Selection = struct {
    api: Api = .openai_completions,
    provider: []const u8 = "openai",
    model: []const u8 = "gpt-4o-mini",
    endpoint: []const u8 = "https://api.openai.com/v1/chat/completions",
    /// Normalized base URL before the API path suffix is appended.
    base_endpoint: []const u8 = "",
    api_key: []const u8 = "",
    has_custom_endpoint: bool = false,
    use_oauth_bearer: bool = false,
    headers: []const std.http.Header = &.{},
    max_tokens: u32 = 16384,
    context_window: u32 = 0,
    cost: ?ModelCost = null,
    openai_compat: OpenAiCompat = .{},
    thinking_suffix: ?zpi.model.ThinkingLevel = null,
    temperature: ?f64 = null,
    top_p: ?f64 = null,
    default_thinking_level: ?zpi.model.ThinkingLevel = null,
    reasoning_effort_aliases: zpi.openai.ReasoningEffortAliases = .{},
    extra_body: ?std.json.Value = null,
};
pub const Overrides = struct {
    literal_model: bool = false,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    endpoint: ?[]const u8 = null,
    api_key: ?[]const u8 = null,
    /// When set, `endpoint` and `api_key` overrides only apply when the
    /// resolved canonical provider matches `override_for_provider`.
    override_for_provider: ?[]const u8 = null,
    models_file: ?[]const u8 = null,
    default_provider: ?[]const u8 = null,
    default_model: ?[]const u8 = null,
    /// Diagnostic/local preflight callers can resolve stored credentials without
    /// refreshing expired OAuth tokens or making network requests.
    allow_auth_refresh: bool = true,
    /// In a live session, a read error must not replace the working credential.
    strict_auth: bool = false,
    /// Resolve only the provider-level endpoint, credentials, and headers,
    /// ignoring per-model baseUrl/headers overrides (used by `models sync`).
    provider_scope: bool = false,
};
pub const ModelChoice = struct {
    provider: []const u8,
    id: []const u8,
    api: Api,
    context_window: u32 = 0,
    cost: ?ModelCost = null,
    reasoning: bool = false,
    vision: bool = false,
    source: catalog.EntrySource = .builtin,
};

/// Where the effective models configuration came from. Labels are fixed text;
/// no path or credential value is included.
pub const Source = enum {
    default_agent_dir,
    agent_dir_env,
    models_file_env,
    models_file_flag,

    pub fn label(self: Source) []const u8 {
        return switch (self) {
            .default_agent_dir => "default ~/.zpi/agent/models.json",
            .agent_dir_env => "PI_CODING_AGENT_DIR",
            .models_file_env => "ZPI_MODELS_FILE",
            .models_file_flag => "--models-file",
        };
    }
};

pub const Loaded = struct {
    /// Holds the error when loading fails, so callers can report both.
    selection: Result,
    source: Source,

    pub const Result = union(enum) {
        ok: Selection,
        err: anyerror,
    };
};

/// allocator is an invocation arena. All returned slices share its lifetime.
pub fn load(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, overrides: Overrides) !Selection {
    return try loadFromProviders(allocator, io, env, overrides);
}

/// Precedence matches loadProvidersObject; only fixed labels are exposed.
pub fn modelsSource(env: *const std.process.Environ.Map, models_file: ?[]const u8) Source {
    return if (models_file != null)
        .models_file_flag
    else if (env.get("ZPI_MODELS_FILE") != null)
        .models_file_env
    else if (env.get("PI_CODING_AGENT_DIR")) |dir|
        (if (dir.len == 0) Source.default_agent_dir else Source.agent_dir_env)
    else
        .default_agent_dir;
}

pub fn loadWithSource(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, overrides: Overrides) Loaded {
    return .{
        .selection = if (loadFromProviders(allocator, io, env, overrides)) |selection| .{ .ok = selection } else |err| .{ .err = err },
        .source = modelsSource(env, overrides.models_file),
    };
}

fn loadFromProviders(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, overrides: Overrides) anyerror!Selection {
    const providers = try loadProvidersObject(allocator, io, env, overrides.models_file);
    var provider: []const u8 = overrides.provider orelse overrides.default_provider orelse "openai";
    var model_override = overrides.model orelse if (overrides.provider == null or (overrides.default_provider != null and std.mem.eql(u8, overrides.provider.?, overrides.default_provider.?))) overrides.default_model else null;
    var thinking_suffix: ?zpi.model.ThinkingLevel = null;

    if (!overrides.literal_model) if (model_override) |raw_ref| {
        if (splitThinkingSuffix(raw_ref)) |split| {
            if (!hasLiteralConfiguredModel(providers, overrides.provider, raw_ref)) {
                model_override = split.base;
                thinking_suffix = split.level;
            }
        }
    };

    // Only split `provider/model` when the caller did not already supply a
    // provider (either via `--provider` or as a `defaultProvider` paired with
    // `defaultModel` in settings.json). Otherwise a literal model ID with a
    // slash (e.g. `anthropic/claude-sonnet-4.5` under `openrouter` or a custom
    // proxy in models.json) would be misparsed as a different provider.
    var routed_from_prefix = false;
    if (overrides.provider == null and (overrides.model != null or overrides.default_provider == null)) {
        if (model_override) |reference| {
            if (try splitKnownProvider(providers, reference)) |route| {
                provider = route.provider;
                model_override = route.model;
                routed_from_prefix = true;
            }
        }
    }
    // Normalize built-in provider aliases only if models.json doesn't declare the raw name literally.
    const has_literal_provider = if (providers) |configured| configured.object.contains(provider) else false;
    if (!has_literal_provider) {
        provider = catalog.normalizeProviderAlias(provider);
    }
    const apply_cli_overrides = if (overrides.override_for_provider) |target|
        std.mem.eql(u8, provider, target)
    else
        true;
    const effective_endpoint = if (apply_cli_overrides) overrides.endpoint else null;
    const effective_api_key = if (apply_cli_overrides) overrides.api_key else null;
    if (!routed_from_prefix and overrides.provider == null and effective_endpoint == null) {
        if (model_override) |raw_model| {
            if (std.mem.indexOfScalar(u8, raw_model, '/')) |slash| {
                if (slash == 0 or slash + 1 >= raw_model.len) return error.InvalidModel;
                const is_aggregator = std.mem.eql(u8, provider, "openrouter") or
                    std.mem.eql(u8, provider, "opencode-go") or
                    std.mem.eql(u8, provider, "github-copilot");
                if (!is_aggregator and
                    !hasLiteralConfiguredModel(providers, null, raw_model) and
                    catalog.findBuiltinModel(provider, raw_model) == null)
                {
                    return error.ProviderNotConfigured;
                }
            }
        }
    }

    const builtin_prov = catalog.findProvider(provider);
    const builtin_base_url: ?[]const u8 = if (builtin_prov) |bp| try normalizeEndpoint(allocator, bp.base_url, .base_url) else null;
    const default_model_from_env = if (builtin_prov) |bp| (if (bp.model_env) |me| env.get(me) else null) else null;
    const default_base_from_env: ?[]const u8 = if (builtin_prov) |bp| blk: {
        const raw = if (bp.base_url_env) |be| env.get(be) else null;
        break :blk if (raw) |u| try normalizeEndpoint(allocator, u, .base_url) else null;
    } else null;
    const default_env_key = if (builtin_prov) |bp| catalog.resolveEnvApiKey(bp, env) else null;
    const initial_base = default_base_from_env orelse builtin_base_url orelse "https://api.openai.com/v1";

    var result: Selection = .{
        .api = if (builtin_prov) |bp| bp.api else .openai_completions,
        .provider = provider,
        .model = model_override orelse default_model_from_env orelse (if (builtin_prov) |bp| bp.default_model else "gpt-4o-mini"),
        .endpoint = initial_base,
        .base_endpoint = initial_base,
        .api_key = "",
        .has_custom_endpoint = default_base_from_env != null,
        .thinking_suffix = thinking_suffix,
    };

    // Layer 1: Compiled-in curated Model Catalog metadata (contextWindow, maxTokens, cost, api).
    var exact_builtin_match = false;
    var catalog_max_tokens_set = false;
    if (catalog.findBuiltinModel(provider, result.model)) |bm| {
        result.api = bm.api;
        result.context_window = bm.context_window;
        result.max_tokens = bm.max_tokens;
        catalog_max_tokens_set = bm.max_tokens > 0;
        result.cost = bm.cost;
        exact_builtin_match = true;
    }

    // Layer 2: Cached dynamic catalog (~/.zpi/agent/models-cache.json, non-blocking).
    const cached_models = catalog.loadCache(allocator, io, env);
    for (cached_models) |cm| {
        if (std.mem.eql(u8, cm.provider, provider) and std.mem.eql(u8, cm.id, result.model)) {
            result.api = cm.api;
            if (cm.context_window > 0) result.context_window = cm.context_window;
            if (cm.max_tokens > 0) {
                result.max_tokens = cm.max_tokens;
                catalog_max_tokens_set = true;
            }
            if (cm.cost) |c| result.cost = c;
            break;
        }
    }

    var configured_base_explicit = false;
    var compat_prompt_cache_key_explicit = false;
    var compat_prompt_cache_retention_explicit = false;
    // Provider credentials and headers bind to provider.baseUrl; model-level
    // headers and modelOverrides bind to that model's effective base URL.
    var provider_binding: ?[]const u8 = null;
    var model_binding: ?[]const u8 = null;
    var configured_api_key: ?[]const u8 = null;
    var provider_headers: []const std.http.Header = &.{};
    var model_headers_resolved: []const std.http.Header = &.{};
    var found_provider = builtin_prov != null;
    var has_provider_entry = false;
    var matched_configured_model = false;
    var explicit_max_tokens: ?u32 = null;
    var explicit_context_window: ?u32 = null;
    var explicit_cost: ?ModelCost = null;
    if (providers) |configured| {
        if (configured.object.get(provider)) |entry| {
            if (entry != .object) return error.InvalidModelsConfig;
            found_provider = true;
            has_provider_entry = true;
            const has_provider_api = entry.object.get("api") != null;
            if (entry.object.get("api")) |api| result.api = try parseApi(try str(api));
            if (entry.object.get("baseUrl")) |base| {
                const normalized = try normalizeEndpoint(allocator, try str(base), .base_url);
                result.endpoint = normalized;
                result.base_endpoint = normalized;
                result.has_custom_endpoint = true;
                configured_base_explicit = true;
                provider_binding = normalized;
            }
            if (entry.object.get("apiKey")) |key| {
                configured_api_key = try resolveKey(allocator, env, try str(key));
            }
            if (entry.object.get("temperature")) |v| result.temperature = try parseTemperature(v);
            if (entry.object.get("topP")) |v| result.top_p = try parseTopP(v);
            if (entry.object.get("defaultThinkingLevel")) |v| result.default_thinking_level = try parseDefaultThinkingLevel(v);
            try applyReasoningEffortAliases(allocator, &result.reasoning_effort_aliases, entry.object.get("reasoningEffortAliases"));
            try mergeExtraBodyLayer(allocator, &result.extra_body, entry.object.get("extra_body"));
            const provider_headers_raw = entry.object.get("headers");
            const provider_compat = entry.object.get("compat");
            var model_headers: ?std.json.Value = null;
            var model_compat: ?std.json.Value = null;
            var model_max_tokens: ?u32 = null;
            var model_context_window: ?u32 = null;
            var model_cost: ?ModelCost = null;
            if (entry.object.get("models")) |models| {
                if (models != .array) return error.InvalidModelsConfig;
                if (model_override == null and models.array.items.len > 0) {
                    const first_model = try str(try field(models.array.items[0], "id"));
                    if (!std.mem.eql(u8, first_model, result.model)) {
                        result.model = first_model;
                        // Re-evaluate exact catalog match for the newly chosen default model,
                        // resetting API to the provider default unless `api` was set explicitly.
                        exact_builtin_match = false;
                        catalog_max_tokens_set = false;
                        if (!has_provider_api) {
                            result.api = if (builtin_prov) |bp| bp.api else .openai_completions;
                        }
                        result.context_window = 0;
                        result.max_tokens = 16384;
                        result.cost = null;
                        if (catalog.findBuiltinModel(provider, result.model)) |bm| {
                            if (!has_provider_api) result.api = bm.api;
                            result.context_window = bm.context_window;
                            result.max_tokens = bm.max_tokens;
                            catalog_max_tokens_set = bm.max_tokens > 0;
                            result.cost = bm.cost;
                            exact_builtin_match = true;
                        }
                        for (cached_models) |cm| {
                            if (std.mem.eql(u8, cm.provider, provider) and std.mem.eql(u8, cm.id, result.model)) {
                                if (!has_provider_api) result.api = cm.api;
                                if (cm.context_window > 0) result.context_window = cm.context_window;
                                if (cm.max_tokens > 0) {
                                    result.max_tokens = cm.max_tokens;
                                    catalog_max_tokens_set = true;
                                }
                                if (cm.cost) |c| result.cost = c;
                                break;
                            }
                        }
                    }
                }
                for (models.array.items) |model| {
                    if (!std.mem.eql(u8, try str(try field(model, "id")), result.model)) continue;
                    matched_configured_model = true;
                    if (!overrides.provider_scope) {
                        if (model.object.get("api")) |api| result.api = try parseApi(try str(api));
                        if (model.object.get("baseUrl")) |base| {
                            const normalized = try normalizeEndpoint(allocator, try str(base), .base_url);
                            result.endpoint = normalized;
                            result.base_endpoint = normalized;
                            result.has_custom_endpoint = true;
                            configured_base_explicit = true;
                            model_binding = normalized;
                        }
                        model_headers = model.object.get("headers");
                        model_compat = model.object.get("compat");
                    }
                    if (model.object.get("maxTokens")) |tokens| model_max_tokens = try tokenLimit(tokens);
                    if (model.object.get("contextWindow")) |window| model_context_window = try contextWindowLimit(window);
                    if (model.object.get("cost")) |cost_val| model_cost = try parseCost(cost_val);
                    if (model.object.get("temperature")) |v| result.temperature = try parseTemperature(v);
                    if (model.object.get("topP")) |v| result.top_p = try parseTopP(v);
                    if (model.object.get("defaultThinkingLevel")) |v| result.default_thinking_level = try parseDefaultThinkingLevel(v);
                    try applyReasoningEffortAliases(allocator, &result.reasoning_effort_aliases, model.object.get("reasoningEffortAliases"));
                    try mergeExtraBodyLayer(allocator, &result.extra_body, model.object.get("extra_body"));
                }
            }
            var override_headers: ?std.json.Value = null;
            var override_compat: ?std.json.Value = null;
            var override_max_tokens: ?u32 = null;
            var override_context_window: ?u32 = null;
            var override_cost: ?ModelCost = null;
            if (entry.object.get("modelOverrides")) |overrides_by_model| {
                if (overrides_by_model != .object) return error.InvalidModelsConfig;
                if (overrides_by_model.object.get(result.model)) |model_config| {
                    if (model_config != .object) return error.InvalidModelsConfig;
                    if (!overrides.provider_scope) override_headers = model_config.object.get("headers");
                    override_compat = model_config.object.get("compat");
                    if (model_config.object.get("maxTokens")) |tokens| override_max_tokens = try tokenLimit(tokens);
                    if (model_config.object.get("contextWindow")) |window| override_context_window = try contextWindowLimit(window);
                    if (model_config.object.get("cost")) |cost_val| override_cost = try parseCost(cost_val);
                    if (model_config.object.get("temperature")) |v| result.temperature = try parseTemperature(v);
                    if (model_config.object.get("topP")) |v| result.top_p = try parseTopP(v);
                    if (model_config.object.get("defaultThinkingLevel")) |v| result.default_thinking_level = try parseDefaultThinkingLevel(v);
                    try applyReasoningEffortAliases(allocator, &result.reasoning_effort_aliases, model_config.object.get("reasoningEffortAliases"));
                    try mergeExtraBodyLayer(allocator, &result.extra_body, model_config.object.get("extra_body"));
                }
            }
            provider_headers = try resolveHeaders(allocator, env, provider_headers_raw, null, null);
            model_headers_resolved = if (overrides.provider_scope)
                @as([]const std.http.Header, &.{})
            else
                try resolveHeaders(allocator, env, null, override_headers, model_headers);
            explicit_max_tokens = override_max_tokens orelse model_max_tokens;
            explicit_context_window = override_context_window orelse model_context_window;
            explicit_cost = override_cost orelse model_cost;
            if (result.api == .openai_completions or result.api == .openai_responses) {
                try applyCompat(&result.openai_compat, provider_compat, &compat_prompt_cache_key_explicit, &compat_prompt_cache_retention_explicit);
                try applyCompat(&result.openai_compat, model_compat, &compat_prompt_cache_key_explicit, &compat_prompt_cache_retention_explicit);
                try applyCompat(&result.openai_compat, override_compat, &compat_prompt_cache_key_explicit, &compat_prompt_cache_retention_explicit);
            }
            if (builtin_prov == null and entry.object.get("baseUrl") == null and effective_endpoint == null)
                return error.MissingProviderEndpoint;
        }
    }
    if (has_provider_entry and provider_binding == null) provider_binding = builtin_base_url;
    if (has_provider_entry and model_binding == null) model_binding = provider_binding;
    if (!found_provider and effective_endpoint == null) return error.ProviderNotConfigured;
    var endpoint_explicit = configured_base_explicit or default_base_from_env != null;
    if (effective_endpoint) |raw_endpoint| {
        const normalized = try normalizeEndpoint(allocator, raw_endpoint, .endpoint);
        result.endpoint = normalized;
        result.base_endpoint = normalized;
        result.has_custom_endpoint = true;
        endpoint_explicit = true;
    }
    if (model_override) |model| result.model = model;

    // Cross-provider metadata fallback (ranked cache vs built-in, per-field) for
    // custom relays or unlisted models. Never modifies `result.api`, never copies
    // metered pricing onto subscription providers, and never overrides explicit
    // `models.json` / `modelOverrides` fields.
    const is_subscription_provider = if (builtin_prov) |bp| bp.subscription else false;
    if (!exact_builtin_match) {
        const cross = catalog.pickMetadataCandidates(cached_models, result.model);
        for ([_]?catalog.ModelEntry{ cross.primary, cross.secondary }) |maybe_cm| {
            const cm = maybe_cm orelse continue;
            if (result.context_window == 0 and cm.context_window > 0) result.context_window = cm.context_window;
            if (!catalog_max_tokens_set and cm.max_tokens > 0) {
                result.max_tokens = cm.max_tokens;
                catalog_max_tokens_set = true;
            }
            applyCrossProviderCost(&result.cost, cm.cost, is_subscription_provider);
        }
        if (is_subscription_provider and result.cost == null) {
            result.cost = .{};
        }
    }
    if (matched_configured_model and result.context_window == 0) {
        result.context_window = 128000;
    }
    if (explicit_max_tokens) |v| result.max_tokens = v;
    if (explicit_context_window) |v| result.context_window = v;
    if (explicit_cost) |v| result.cost = v;

    // Every credential source is bound to the endpoint it was configured for.
    // The final effective base endpoint decides which sources may attach;
    // non-matching sources are stripped rather than retargeted.
    var auth_headers: []const std.http.Header = &.{};
    if (effective_api_key) |key| {
        result.api_key = key;
        if (builtin_prov != null) {
            auth_headers = try oauth.providerRuntimeHeaders(allocator, provider, .{ .access = key });
        }
    } else {
        var selected = false;
        if (configured_api_key) |key| {
            if (provider_binding) |binding| {
                if (try endpointMatchesApi(allocator, result.endpoint, binding, result.api, result.model)) {
                    result.api_key = key;
                    result.use_oauth_bearer = std.mem.startsWith(u8, key, "sk-ant-oat") or std.mem.startsWith(u8, key, "ya29.");
                    selected = true;
                }
            }
        }
        if (!selected) {
            if (builtin_prov != null) {
                if (default_env_key) |env_key| {
                    const env_bound_base = default_base_from_env orelse builtin_base_url.?;
                    if (try endpointMatchesApi(allocator, result.endpoint, env_bound_base, result.api, result.model)) {
                        result.api_key = env_key;
                        auth_headers = try oauth.providerRuntimeHeaders(allocator, provider, .{ .access = env_key });
                        selected = true;
                    }
                }
            }
        }
        if (!selected) {
            const resolved_auth_opt = oauth.resolveValidCredentialWithOptions(allocator, io, env, provider, .{
                .allow_refresh = overrides.allow_auth_refresh,
                .strict = overrides.strict_auth,
            }) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => return err,
                else => if (overrides.strict_auth) return err else null,
            };
            if (resolved_auth_opt) |resolved_auth| {
                var credential_endpoint: ?[]const u8 = null;
                var legacy_unbound = false;
                if (resolved_auth.endpoint_override) |raw_ep| {
                    const normalized = try normalizeEndpoint(allocator, raw_ep, .base_url);
                    credential_endpoint = normalized;
                    if (!endpoint_explicit) {
                        result.endpoint = normalized;
                        result.base_endpoint = normalized;
                        result.has_custom_endpoint = true;
                    }
                } else if (builtin_prov != null) {
                    credential_endpoint = builtin_base_url;
                } else if (has_provider_entry and provider_binding != null) {
                    // Pre-endpoint-binding custom provider credentials (v0.6.5)
                    // only inherit when auth.json and models.json live in the
                    // same agent directory, never across --models-file,
                    // ZPI_MODELS_FILE, ZPI_AUTH_FILE, or ZPI_MODELS_JSON.
                    const src = modelsSource(env, overrides.models_file);
                    const same_agent_dir_source = src == .default_agent_dir or src == .agent_dir_env;
                    if (same_agent_dir_source and
                        try authAndModelsShareDirectory(allocator, io, env, overrides.models_file) and
                        !try providerDeclaredInEnvModels(allocator, env, provider))
                    {
                        credential_endpoint = provider_binding;
                        legacy_unbound = true;
                    }
                }
                if (credential_endpoint) |cred_endpoint| {
                    if (try endpointMatchesApi(allocator, result.endpoint, cred_endpoint, result.api, result.model)) {
                        result.api_key = resolved_auth.token;
                        result.use_oauth_bearer = resolved_auth.is_oauth;
                        auth_headers = resolved_auth.extra_headers;
                        if (resolved_auth.endpoint_override == null) {
                            // Persist the confirmed binding so a later endpoint
                            // change cannot retarget this legacy credential.
                            const bind_endpoint = if (legacy_unbound) provider_binding.? else cred_endpoint;
                            _ = oauth.bindCredentialEndpoint(allocator, io, env, provider, bind_endpoint) catch |err| switch (err) {
                                error.OutOfMemory => return err,
                                else => {},
                            };
                        }
                    }
                }
            }
        }
    }
    const provider_endpoint_matches = if (provider_binding) |binding| try endpointMatchesApi(allocator, result.endpoint, binding, result.api, result.model) else false;
    const model_endpoint_matches = if (model_binding) |binding| try endpointMatchesApi(allocator, result.endpoint, binding, result.api, result.model) else false;
    const bound_provider_headers = if (provider_endpoint_matches) provider_headers else @as([]const std.http.Header, &.{});
    const bound_model_headers = if (model_endpoint_matches) model_headers_resolved else @as([]const std.http.Header, &.{});
    const configured_headers = try http_headers.merge(allocator, bound_provider_headers, bound_model_headers);
    result.headers = if (auth_headers.len > 0)
        (if (configured_headers.len > 0) try http_headers.merge(allocator, auth_headers, configured_headers) else auth_headers)
    else
        configured_headers;
    try validateCredential(result.api_key);
    try validateModelId(result.model);
    if (isOfficialOpenAiEndpoint(result.endpoint)) {
        if (result.api == .openai_completions and !compat_prompt_cache_key_explicit) {
            result.openai_compat.supports_prompt_cache_key = true;
        }
        if ((result.api == .openai_completions or result.api == .openai_responses) and
            !compat_prompt_cache_retention_explicit and
            modelSupportsOpenAiCacheRetention(result.model))
        {
            result.openai_compat.supports_prompt_cache_retention = true;
        }
    }
    result.base_endpoint = try allocator.dupe(u8, result.endpoint);
    result.endpoint = try resolveApiEndpoint(allocator, result.endpoint, result.api, result.model);
    result.provider = try allocator.dupe(u8, result.provider);
    result.model = try allocator.dupe(u8, result.model);
    result.api_key = try allocator.dupe(u8, result.api_key);
    return result;
}

/// Complete a base URL or full API endpoint into the URL actually requested.
/// Idempotent so base and already-complete spellings compare equal.
fn resolveApiEndpoint(allocator: std.mem.Allocator, base: []const u8, api: Api, model: []const u8) ![]const u8 {
    if (api == .gemini_generate_content) {
        if (std.mem.indexOf(u8, base, ":streamGenerateContent") != null) {
            return if (std.mem.indexOf(u8, base, "alt=sse") != null)
                try allocator.dupe(u8, base)
            else if (std.mem.indexOfScalar(u8, base, '?') != null)
                try std.fmt.allocPrint(allocator, "{s}&alt=sse", .{base})
            else
                try std.fmt.allocPrint(allocator, "{s}?alt=sse", .{base});
        }
        const clean_model = if (std.mem.startsWith(u8, model, "models/")) model["models/".len..] else model;
        return if (std.mem.endsWith(u8, base, "/models"))
            try std.fmt.allocPrint(allocator, "{s}/{s}:streamGenerateContent?alt=sse", .{ base, clean_model })
        else
            try std.fmt.allocPrint(allocator, "{s}/models/{s}:streamGenerateContent?alt=sse", .{ base, clean_model });
    }
    const suffix = switch (api) {
        .anthropic_messages => "/messages",
        .openai_responses => "/responses",
        .openai_completions => "/chat/completions",
        .gemini_generate_content => unreachable,
    };
    if (endpointPathEndsWith(base, suffix)) return try allocator.dupe(u8, base);
    if (api == .anthropic_messages and !endpointPathEndsWith(base, "/v1"))
        return try appendEndpointSuffix(allocator, base, "/v1/messages");
    return try appendEndpointSuffix(allocator, base, suffix);
}

fn endpointMatchesApi(allocator: std.mem.Allocator, effective: []const u8, binding: []const u8, api: Api, model: []const u8) !bool {
    const effective_final = try resolveApiEndpoint(allocator, effective, api, model);
    const binding_final = try resolveApiEndpoint(allocator, binding, api, model);
    return endpointsMatch(effective_final, binding_final);
}

/// Whether auth.json and the resolved models.json live in the same directory.
fn authAndModelsShareDirectory(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    models_file_override: ?[]const u8,
) !bool {
    const auth_path = (try oauth.authFilePath(allocator, env)) orelse return false;
    const models_path = (try modelsFilePath(allocator, env, models_file_override)) orelse return false;
    const auth_dir = std.fs.path.dirname(auth_path) orelse ".";
    const models_dir = std.fs.path.dirname(models_path) orelse ".";
    const canon_auth = std.Io.Dir.cwd().realPathFileAlloc(io, auth_dir, allocator) catch
        (std.fs.path.resolveAlloc(allocator, &.{auth_dir}) catch return false);
    const canon_models = std.Io.Dir.cwd().realPathFileAlloc(io, models_dir, allocator) catch
        (std.fs.path.resolveAlloc(allocator, &.{models_dir}) catch return false);
    return std.mem.eql(u8, canon_auth, canon_models);
}

/// Whether ZPI_MODELS_JSON replaces/declares this provider. Env-injected
/// providers are a separate source and cannot inherit legacy unbound keys.
fn providerDeclaredInEnvModels(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, provider: []const u8) !bool {
    const raw = env.get("ZPI_MODELS_JSON") orelse return false;
    const env_providers = parseModelsEnvProviders(allocator, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return true,
    };
    return env_providers.object.get(provider) != null;
}
fn parseCostNumber(value: std.json.Value) !f64 {
    const num: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidModelsConfig,
        else => return error.InvalidModelsConfig,
    };
    if (!std.math.isFinite(num) or num < 0 or num > 1_000_000) return error.InvalidModelsConfig;
    return num;
}

fn parseCost(value: std.json.Value) !ModelCost {
    if (value != .object) return error.InvalidModelsConfig;
    var cost: ModelCost = .{};
    if (value.object.get("input")) |v| cost.input = try parseCostNumber(v);
    if (value.object.get("output")) |v| cost.output = try parseCostNumber(v);
    if (value.object.get("cacheRead")) |v| cost.cache_read = try parseCostNumber(v);
    if (value.object.get("cacheWrite")) |v| cost.cache_write = try parseCostNumber(v);
    return cost;
}

const max_extra_body_depth: usize = 32;

fn parseSamplingNumber(value: std.json.Value) ?f64 {
    const number: f64 = switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch return null,
        else => return null,
    };
    if (!std.math.isFinite(number)) return null;
    return number;
}

fn parseTemperature(value: std.json.Value) !f64 {
    const number = parseSamplingNumber(value) orelse return error.InvalidTemperature;
    if (number < 0 or number > 2) return error.InvalidTemperature;
    return number;
}

fn parseTopP(value: std.json.Value) !f64 {
    const number = parseSamplingNumber(value) orelse return error.InvalidTopP;
    if (number < 0 or number > 1) return error.InvalidTopP;
    return number;
}

fn parseDefaultThinkingLevel(value: std.json.Value) !zpi.model.ThinkingLevel {
    if (value != .string) return error.InvalidThinkingLevel;
    return zpi.model.ThinkingLevel.parse(value.string) orelse error.InvalidThinkingLevel;
}

fn applyReasoningEffortAliases(a: std.mem.Allocator, result: *zpi.openai.ReasoningEffortAliases, value: ?std.json.Value) !void {
    const aliases = value orelse return;
    if (aliases != .object) return error.InvalidReasoningEffortAliases;
    var it = aliases.object.iterator();
    while (it.next()) |entry| {
        const level = zpi.model.ThinkingLevel.parse(entry.key_ptr.*) orelse return error.InvalidReasoningEffortAliases;
        const label: ?[]const u8 = switch (entry.value_ptr.*) {
            .string => |text| blk: {
                if (text.len == 0 or text.len > 64) return error.InvalidReasoningEffortAliases;
                for (text) |c| if (c < 0x21 or c > 0x7e) return error.InvalidReasoningEffortAliases;
                break :blk try a.dupe(u8, text);
            },
            .null => null,
            else => return error.InvalidReasoningEffortAliases,
        };
        switch (level) {
            .off => result.off = label,
            .minimal => result.minimal = label,
            .low => result.low = label,
            .medium => result.medium = label,
            .high => result.high = label,
            .xhigh => result.xhigh = label,
            .max => result.max = label,
        }
    }
}

fn mergeExtraBodyLayer(a: std.mem.Allocator, target: *?std.json.Value, layer: ?std.json.Value) !void {
    const incoming = layer orelse return;
    if (incoming != .object) return error.InvalidExtraBody;
    if (target.* == null) target.* = .{ .object = .empty };
    try mergeJsonObjects(a, &target.*.?, incoming, 0);
}

fn mergeJsonObjects(a: std.mem.Allocator, target: *std.json.Value, incoming: std.json.Value, depth: usize) !void {
    if (depth >= max_extra_body_depth) return error.InvalidExtraBody;
    var target_map = &target.object;
    var it = incoming.object.iterator();
    while (it.next()) |entry| {
        if (target_map.getPtr(entry.key_ptr.*)) |existing| {
            if (existing.* == .object and entry.value_ptr.* == .object) {
                try mergeJsonObjects(a, &existing.*, entry.value_ptr.*, depth + 1);
            } else {
                existing.* = try cloneJsonValue(a, entry.value_ptr.*, depth + 1);
            }
        } else {
            const key = try a.dupe(u8, entry.key_ptr.*);
            try target_map.put(a, key, try cloneJsonValue(a, entry.value_ptr.*, depth + 1));
        }
    }
}

fn cloneJsonValue(a: std.mem.Allocator, value: std.json.Value, depth: usize) !std.json.Value {
    if (depth >= max_extra_body_depth) return error.InvalidExtraBody;
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .integer = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .number_string = try a.dupe(u8, s) },
        .string => |s| .{ .string = try a.dupe(u8, s) },
        .array => |arr| blk: {
            var out = std.json.Array.init(a);
            for (arr.items) |item| try out.append(try cloneJsonValue(a, item, depth + 1));
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const key = try a.dupe(u8, entry.key_ptr.*);
                try out.put(a, key, try cloneJsonValue(a, entry.value_ptr.*, depth + 1));
            }
            break :blk .{ .object = out };
        },
    };
}

const ModelRoute = struct { provider: []const u8, model: []const u8 };
const max_models_json_bytes: usize = 4 * 1024 * 1024;

const EndpointParts = struct {
    scheme: []const u8,
    userinfo: []const u8,
    host: []const u8,
    port: []const u8,
    path: []const u8,
    query: []const u8,
    fragment: []const u8,
    has_query: bool,
    has_fragment: bool,
};

const EndpointKind = enum { base_url, endpoint };

fn parseEndpointUrl(url: []const u8) ?EndpointParts {
    if (url.len == 0 or std.mem.indexOfAny(u8, url, "\x00\r\n") != null) return null;
    const sep = std.mem.indexOf(u8, url, "://") orelse return null;
    const scheme = url[0..sep];
    if (scheme.len == 0 or !std.ascii.isAlphabetic(scheme[0])) return null;
    for (scheme[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return null;
    const after = url[sep + 3 ..];
    const auth_end = std.mem.indexOfAny(u8, after, "/?#") orelse after.len;
    const authority = after[0..auth_end];
    if (authority.len == 0) return null;
    var userinfo: []const u8 = "";
    var hostport = authority;
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| {
        userinfo = authority[0..at];
        hostport = authority[at + 1 ..];
    }
    if (hostport.len == 0) return null;
    var host = hostport;
    var port: []const u8 = "";
    if (hostport[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return null;
        host = hostport[0 .. close + 1];
        const tail = hostport[close + 1 ..];
        if (tail.len > 0) {
            if (tail[0] != ':') return null;
            port = tail[1..];
        }
    } else if (std.mem.lastIndexOfScalar(u8, hostport, ':')) |colon| {
        host = hostport[0..colon];
        port = hostport[colon + 1 ..];
    }
    if (host.len == 0) return null;
    var rest = after[auth_end..];
    var fragment: []const u8 = "";
    var has_fragment = false;
    var query: []const u8 = "";
    var has_query = false;
    if (std.mem.indexOfScalar(u8, rest, '#')) |hash| {
        has_fragment = true;
        fragment = rest[hash + 1 ..];
        rest = rest[0..hash];
    }
    if (std.mem.indexOfScalar(u8, rest, '?')) |q| {
        has_query = true;
        query = rest[q + 1 ..];
        rest = rest[0..q];
    }
    return .{
        .scheme = scheme,
        .userinfo = userinfo,
        .host = host,
        .port = port,
        .path = std.mem.trimEnd(u8, rest, "/"),
        .query = query,
        .fragment = fragment,
        .has_query = has_query,
        .has_fragment = has_fragment,
    };
}

fn defaultEndpointPort(scheme: []const u8) []const u8 {
    if (std.ascii.eqlIgnoreCase(scheme, "http")) return "80";
    if (std.ascii.eqlIgnoreCase(scheme, "https")) return "443";
    return "";
}

fn endpointPortsMatch(left: EndpointParts, right: EndpointParts) bool {
    const a = if (left.port.len > 0) left.port else defaultEndpointPort(left.scheme);
    const b = if (right.port.len > 0) right.port else defaultEndpointPort(right.scheme);
    if (a.len == 0 or b.len == 0) return std.mem.eql(u8, a, b);
    const na = std.fmt.parseInt(u16, a, 10) catch return std.mem.eql(u8, a, b);
    const nb = std.fmt.parseInt(u16, b, 10) catch return std.mem.eql(u8, a, b);
    return na == nb;
}

fn validatesHttpBase(p: EndpointParts, kind: EndpointKind) !void {
    const err: anyerror = if (kind == .base_url) error.InvalidBaseUrl else error.InvalidEndpoint;
    if (!std.ascii.eqlIgnoreCase(p.scheme, "http") and !std.ascii.eqlIgnoreCase(p.scheme, "https")) return err;
    if (p.has_fragment) return err;
    if (kind == .base_url and p.has_query) return err;
    if (p.port.len > 0) _ = std.fmt.parseInt(u16, p.port, 10) catch return err;
}

fn validateBaseUrl(raw: []const u8) !void {
    const parts = parseEndpointUrl(raw) orelse return error.InvalidBaseUrl;
    try validatesHttpBase(parts, .base_url);
}

fn validateProviderBaseUrls(providers: std.json.Value) !void {
    if (providers != .object) return;
    var it = providers.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        if (entry.value_ptr.object.get("baseUrl")) |base| {
            if (base == .string) try validateBaseUrl(base.string);
        }
        if (entry.value_ptr.object.get("models")) |models| {
            if (models != .array) continue;
            for (models.array.items) |model| {
                if (model != .object) continue;
                if (model.object.get("baseUrl")) |base| {
                    if (base == .string) try validateBaseUrl(base.string);
                }
            }
        }
    }
}

/// Normalize a base URL or endpoint: lowercase scheme/host, drop the default
/// port, and trim trailing path slashes. Base URLs reject query and fragment
/// suffixes; endpoints allow a query (e.g. Gemini `?alt=sse`) but not a fragment.
fn normalizeEndpoint(allocator: std.mem.Allocator, raw: []const u8, kind: EndpointKind) ![]const u8 {
    const parts = parseEndpointUrl(raw) orelse return if (kind == .base_url) error.InvalidBaseUrl else error.InvalidEndpoint;
    try validatesHttpBase(parts, kind);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts.scheme) |c| try out.append(allocator, std.ascii.toLower(c));
    try out.appendSlice(allocator, "://");
    if (parts.userinfo.len > 0) {
        try out.appendSlice(allocator, parts.userinfo);
        try out.append(allocator, '@');
    }
    for (parts.host) |c| try out.append(allocator, std.ascii.toLower(c));
    if (parts.port.len > 0) {
        const port_num = std.fmt.parseInt(u16, parts.port, 10) catch return if (kind == .base_url) error.InvalidBaseUrl else error.InvalidEndpoint;
        const default_port: u16 = if (std.ascii.eqlIgnoreCase(parts.scheme, "http")) 80 else 443;
        if (port_num != default_port) {
            try out.append(allocator, ':');
            var port_buf: [8]u8 = undefined;
            const port_text = try std.fmt.bufPrint(&port_buf, "{d}", .{port_num});
            try out.appendSlice(allocator, port_text);
        }
    }
    try out.appendSlice(allocator, parts.path);
    if (kind == .endpoint and parts.has_query) {
        try out.append(allocator, '?');
        try out.appendSlice(allocator, parts.query);
    }
    return out.toOwnedSlice(allocator);
}

/// Normalize and validate a provider base URL for storage in models.json and
/// auth.json so stored credentials bind to the exact endpoint they target.
pub fn normalizeBaseUrl(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    return normalizeEndpoint(allocator, raw, .base_url);
}

/// Endpoint safe for prompts and diagnostics: drops userinfo, query and
/// fragment so embedded credentials or tokens never reach output streams.
pub fn redactEndpoint(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const parts = parseEndpointUrl(raw) orelse return allocator.dupe(u8, "<redacted>");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, parts.scheme);
    try out.appendSlice(allocator, "://");
    try out.appendSlice(allocator, parts.host);
    if (parts.port.len > 0) {
        try out.append(allocator, ':');
        try out.appendSlice(allocator, parts.port);
    }
    try out.appendSlice(allocator, parts.path);
    return out.toOwnedSlice(allocator);
}

fn endpointSplitQuery(url: []const u8) struct { path: []const u8, query: ?[]const u8 } {
    if (std.mem.indexOfScalar(u8, url, '?')) |q| return .{ .path = url[0..q], .query = url[q..] };
    return .{ .path = url, .query = null };
}

fn endpointPathEndsWith(url: []const u8, suffix: []const u8) bool {
    return std.mem.endsWith(u8, endpointSplitQuery(url).path, suffix);
}

fn appendEndpointSuffix(allocator: std.mem.Allocator, url: []const u8, suffix: []const u8) ![]const u8 {
    const split = endpointSplitQuery(url);
    if (split.query) |query| return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ split.path, suffix, query });
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ split.path, suffix });
}

/// Compare endpoints by URL semantics: scheme and host are case-insensitive,
/// default ports are equivalent to an omitted port, and trailing path slashes
/// are ignored. Path, query (including an empty `?`) and fragment must match
/// exactly; callers reject query/fragment on base URLs before matching.
fn endpointsMatch(a: []const u8, b: []const u8) bool {
    const left = parseEndpointUrl(a) orelse return false;
    const right = parseEndpointUrl(b) orelse return false;
    return std.ascii.eqlIgnoreCase(left.scheme, right.scheme) and
        std.mem.eql(u8, left.userinfo, right.userinfo) and
        std.ascii.eqlIgnoreCase(left.host, right.host) and
        endpointPortsMatch(left, right) and
        std.mem.eql(u8, left.path, right.path) and
        left.has_query == right.has_query and
        std.mem.eql(u8, left.query, right.query) and
        left.has_fragment == right.has_fragment and
        std.mem.eql(u8, left.fragment, right.fragment);
}

pub fn isSafeIdentifier(text: []const u8) bool {
    return catalog.isSafeModelId(text);
}

fn applyCrossProviderCost(target: *?ModelCost, source_cost: ?ModelCost, is_subscription: bool) void {
    if (is_subscription or target.* != null) return;
    if (source_cost) |c| {
        if (!c.isZero()) target.* = c;
    }
}

const ModelDisplayOverride = struct {
    context_window: ?u32 = null,
    cost: ?ModelCost = null,
};

fn findModelDisplayOverride(providers: ?std.json.Value, provider: []const u8, model_id: []const u8) ?ModelDisplayOverride {
    const configured = providers orelse return null;
    if (configured != .object) return null;
    const prov_entry = configured.object.get(provider) orelse return null;
    if (prov_entry != .object) return null;
    const overrides = prov_entry.object.get("modelOverrides") orelse return null;
    if (overrides != .object) return null;
    const model_ovr = overrides.object.get(model_id) orelse return null;
    if (model_ovr != .object) return null;
    var out: ModelDisplayOverride = .{};
    if (model_ovr.object.get("contextWindow")) |cw| {
        out.context_window = contextWindowLimit(cw) catch null;
    }
    if (model_ovr.object.get("cost")) |cv| {
        out.cost = parseCost(cv) catch null;
    }
    if (out.context_window == null and out.cost == null) return null;
    return out;
}

pub fn validateProviderIdentifiers(providers: std.json.Value, err: anyerror) !void {
    if (providers != .object) return err;
    var it = providers.object.iterator();
    while (it.next()) |entry| {
        if (!isSafeIdentifier(entry.key_ptr.*)) return err;
        if (entry.value_ptr.* != .object) continue;
        const models = entry.value_ptr.object.get("models") orelse continue;
        if (models != .array) continue;
        for (models.array.items) |model| {
            if (model != .object) continue;
            const id = model.object.get("id") orelse continue;
            if (id != .string or !isSafeIdentifier(id.string)) return err;
        }
    }
}

/// Inline provider configuration from the environment, same schema as
/// models.json. Errors never include the raw value or resolved credentials.
fn parseModelsEnvProviders(allocator: std.mem.Allocator, raw: []const u8) !std.json.Value {
    if (raw.len > max_models_json_bytes) return error.ModelsEnvJsonTooLarge;
    if (raw.len == 0) return error.InvalidModelsEnvJson;
    const normalized = models_json.normalize(allocator, raw) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidModelsEnvJson,
    };
    const parsed = std.json.parseFromSlice(std.json.Value, allocator, normalized, .{ .parse_numbers = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidModelsEnvJson,
    };
    if (parsed.value != .object) return error.InvalidModelsEnvJson;
    const providers = parsed.value.object.get("providers") orelse return error.InvalidModelsEnvJson;
    if (providers != .object) return error.InvalidModelsEnvJson;
    var it = providers.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) return error.InvalidModelsEnvJson;
        if (!isSafeIdentifier(entry.key_ptr.*)) return error.InvalidModelsEnvJson;
        const models = entry.value_ptr.object.get("models") orelse continue;
        if (models != .array) return error.InvalidModelsEnvJson;
        for (models.array.items) |model| {
            if (model != .object) return error.InvalidModelsEnvJson;
            const id = model.object.get("id") orelse return error.InvalidModelsEnvJson;
            if (id != .string or !isSafeIdentifier(id.string)) return error.InvalidModelsEnvJson;
        }
    }
    return providers;
}

/// `ZPI_MODELS_JSON` providers replace same-name providers from the models file
/// as a whole; differently named providers from either source coexist. Fields
/// and model arrays are never merged across sources, so env-supplied endpoints
/// cannot inherit file credentials, headers, or models.
fn mergeProviders(allocator: std.mem.Allocator, file: ?std.json.Value, env_providers: std.json.Value) !std.json.Value {
    var merged: std.json.ObjectMap = .empty;
    if (file) |file_value| {
        if (file_value != .object) return error.InvalidModelsConfig;
        var it = file_value.object.iterator();
        while (it.next()) |entry| {
            try merged.put(allocator, try allocator.dupe(u8, entry.key_ptr.*), entry.value_ptr.*);
        }
    }
    var it = env_providers.object.iterator();
    while (it.next()) |entry| {
        try merged.put(allocator, try allocator.dupe(u8, entry.key_ptr.*), entry.value_ptr.*);
    }
    return .{ .object = merged };
}

/// Merged provider map (models file plus `ZPI_MODELS_JSON`), with identifiers validated.
pub fn loadProviders(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, models_file_override: ?[]const u8) !?std.json.Value {
    return try loadProvidersObject(allocator, io, env, models_file_override);
}

fn loadProvidersObject(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, models_file_override: ?[]const u8) !?std.json.Value {
    const file_providers: ?std.json.Value = blk: {
        const path = try modelsFilePath(allocator, env, models_file_override);
        if (path) |p| {
            const text = std.Io.Dir.cwd().readFileAlloc(io, p, allocator, .limited(max_models_json_bytes)) catch |err| {
                if (err == error.FileNotFound and models_file_override == null and env.get("ZPI_MODELS_FILE") == null) break :blk null;
                return err;
            };
            const normalized = try models_json.normalize(allocator, text);
            const parsed = try std.json.parseFromSlice(std.json.Value, allocator, normalized, .{ .parse_numbers = false });
            const providers = try objectField(parsed.value, "providers");
            try validateProviderIdentifiers(providers, error.InvalidModelsConfig);
            try validateProviderBaseUrls(providers);
            break :blk providers;
        }
        break :blk null;
    };
    const raw = env.get("ZPI_MODELS_JSON") orelse return file_providers;
    const env_providers = try parseModelsEnvProviders(allocator, raw);
    try validateProviderBaseUrls(env_providers);
    return try mergeProviders(allocator, file_providers, env_providers);
}

pub const ListModelsOptions = struct {
    hide_builtin_models: bool = false,
    include_all_builtin: bool = false,
    active_provider: ?[]const u8 = null,
    active_model: ?[]const u8 = null,
};

pub fn listModels(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, models_file_override: ?[]const u8) ![]ModelChoice {
    return listModelsFiltered(allocator, io, env, models_file_override, .{ .include_all_builtin = true });
}

fn providerHasConfiguredCredential(
    env: *const std.process.Environ.Map,
    stored_creds: []const oauth.NamedCredential,
    provider: []const u8,
) bool {
    const norm = oauth.normalizeAuthKey(provider);
    for (stored_creds) |cred| {
        if (std.ascii.eqlIgnoreCase(cred.provider, provider) or
            std.ascii.eqlIgnoreCase(oauth.normalizeAuthKey(cred.provider), norm))
        {
            return true;
        }
    }
    if (catalog.findProvider(provider)) |bp| {
        for (bp.env_keys) |k| {
            if (env.get(k)) |v| {
                if (v.len > 0) return true;
            }
        }
    }
    return false;
}

fn providerInModelsJson(providers: ?std.json.Value, provider: []const u8) bool {
    const configured = providers orelse return false;
    if (configured != .object) return false;
    return configured.object.get(provider) != null;
}

fn providerExplicitApi(providers: ?std.json.Value, provider: []const u8) ?Api {
    const configured = providers orelse return null;
    if (configured != .object) return null;
    const entry = configured.object.get(provider) orelse return null;
    if (entry != .object) return null;
    const api_val = entry.object.get("api") orelse return null;
    if (api_val != .string) return null;
    return parseApi(api_val.string) catch null;
}

fn findExactCachedModel(cached: []const catalog.ModelEntry, provider: []const u8, id: []const u8) ?catalog.ModelEntry {
    for (cached) |cm| {
        if (std.mem.eql(u8, cm.provider, provider) and std.mem.eql(u8, cm.id, id)) return cm;
    }
    return null;
}

pub fn listModelsFiltered(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    models_file_override: ?[]const u8,
    opts: ListModelsOptions,
) ![]ModelChoice {
    const providers = try loadProvidersObject(allocator, io, env, models_file_override);
    const cached = catalog.loadCache(allocator, io, env);
    var choices: std.ArrayList(ModelChoice) = .empty;

    // Layer 3 first: user-configured models.json entries always appear at the top.
    if (providers) |configured| {
        var it = configured.object.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* != .object) continue;
            const prov_name = entry.key_ptr.*;
            const prov_api_explicit: ?Api = if (entry.value_ptr.object.get("api")) |api|
                (parseApi(str(api) catch continue) catch continue)
            else
                null;
            const prov_default_api = prov_api_explicit orelse if (catalog.findProvider(prov_name)) |bp| bp.api else Api.openai_completions;
            const models = entry.value_ptr.object.get("models") orelse continue;
            if (models != .array) continue;
            for (models.array.items) |m| {
                if (m != .object) continue;
                const id_val = m.object.get("id") orelse continue;
                if (id_val != .string or id_val.string.len == 0) continue;
                // Match `loadFromProviders` API precedence: explicit model `api` ->
                // explicit provider `api` -> exact cache `api` -> exact built-in `api` -> provider default.
                const m_api: Api = if (m.object.get("api")) |api|
                    (parseApi(str(api) catch continue) catch continue)
                else if (prov_api_explicit) |pa|
                    pa
                else if (findExactCachedModel(cached, prov_name, id_val.string)) |cm|
                    cm.api
                else if (catalog.findBuiltinModel(prov_name, id_val.string)) |bm|
                    bm.api
                else
                    prov_default_api;
                var m_ctx: u32 = if (m.object.get("contextWindow")) |cw| (contextWindowLimit(cw) catch 0) else 0;
                var m_cost: ?ModelCost = if (m.object.get("cost")) |cv| (parseCost(cv) catch null) else null;
                if (findModelDisplayOverride(providers, prov_name, id_val.string)) |ovr| {
                    if (ovr.context_window) |cw| m_ctx = cw;
                    if (ovr.cost) |c| m_cost = c;
                }
                try appendOrBackfillChoice(allocator, &choices, .{
                    .provider = prov_name,
                    .id = id_val.string,
                    .api = m_api,
                    .context_window = m_ctx,
                    .cost = m_cost,
                    .source = .custom,
                });
            }
        }
    }

    const stored_creds: []const oauth.NamedCredential = if (opts.include_all_builtin or opts.hide_builtin_models)
        &.{}
    else
        oauth.loadAll(allocator, io, env) catch &.{};

    const show_non_custom = opts.include_all_builtin or !opts.hide_builtin_models;

    // Layer 2: Cached online sync catalog (~/.zpi/agent/models-cache.json).
    for (cached) |cm| {
        const is_active = opts.active_provider != null and opts.active_model != null and
            std.mem.eql(u8, cm.provider, opts.active_provider.?) and std.mem.eql(u8, cm.id, opts.active_model.?);
        const include = show_non_custom and (is_active or opts.include_all_builtin or
            providerInModelsJson(providers, cm.provider) or
            providerHasConfiguredCredential(env, stored_creds, cm.provider));
        if (!include) continue;
        try appendOrBackfillChoice(allocator, &choices, .{
            .provider = cm.provider,
            .id = cm.id,
            .api = providerExplicitApi(providers, cm.provider) orelse cm.api,
            .context_window = cm.context_window,
            .cost = cm.cost,
            .reasoning = cm.reasoning,
            .vision = cm.vision,
            .source = .cache,
        });
    }

    // Layer 1: Built-in curated catalog.
    for (catalog.builtin_models) |bm| {
        const is_active = opts.active_provider != null and opts.active_model != null and
            std.mem.eql(u8, bm.provider, opts.active_provider.?) and std.mem.eql(u8, bm.id, opts.active_model.?);
        const include = show_non_custom and (is_active or opts.include_all_builtin or
            providerInModelsJson(providers, bm.provider) or
            providerHasConfiguredCredential(env, stored_creds, bm.provider));
        if (!include) continue;
        try appendOrBackfillChoice(allocator, &choices, .{
            .provider = bm.provider,
            .id = bm.id,
            .api = providerExplicitApi(providers, bm.provider) orelse bm.api,
            .context_window = bm.context_window,
            .cost = bm.cost,
            .reasoning = bm.reasoning,
            .vision = bm.vision,
            .source = .builtin,
        });
    }

    // Fallback: if no custom models and no configured credentials exist (and built-ins
    // were not explicitly hidden), surface the built-in catalog so `/model` is not empty.
    if (choices.items.len == 0 and !opts.hide_builtin_models) {
        for (catalog.builtin_models) |bm| {
            try appendOrBackfillChoice(allocator, &choices, .{
                .provider = bm.provider,
                .id = bm.id,
                .api = providerExplicitApi(providers, bm.provider) orelse bm.api,
                .context_window = bm.context_window,
                .cost = bm.cost,
                .reasoning = bm.reasoning,
                .vision = bm.vision,
                .source = .builtin,
            });
        }
    }

    // Apply modelOverrides across all choices, then backfill missing metadata on custom
    // choices via exact cache -> exact built-in -> ranked cross-provider lookup (per-field).
    for (choices.items) |*choice| {
        if (findModelDisplayOverride(providers, choice.provider, choice.id)) |ovr| {
            if (ovr.context_window) |cw| choice.context_window = cw;
            if (ovr.cost) |c| choice.cost = c;
        }
        if (choice.source != .custom) continue;

        const is_sub = if (catalog.findProvider(choice.provider)) |bp| bp.subscription else false;
        for (cached) |cm| {
            if (std.mem.eql(u8, cm.provider, choice.provider) and std.mem.eql(u8, cm.id, choice.id)) {
                if (choice.context_window == 0 and cm.context_window > 0) choice.context_window = cm.context_window;
                if (choice.cost == null and cm.cost != null) choice.cost = cm.cost;
                choice.reasoning = choice.reasoning or cm.reasoning;
                choice.vision = choice.vision or cm.vision;
                break;
            }
        }
        if (catalog.findBuiltinModel(choice.provider, choice.id)) |bm| {
            if (choice.context_window == 0 and bm.context_window > 0) choice.context_window = bm.context_window;
            if (choice.cost == null and bm.cost != null) choice.cost = bm.cost;
            choice.reasoning = choice.reasoning or bm.reasoning;
            choice.vision = choice.vision or bm.vision;
            continue;
        }
        const cross = catalog.pickMetadataCandidates(cached, choice.id);
        for ([_]?catalog.ModelEntry{ cross.primary, cross.secondary }) |maybe_m| {
            const m = maybe_m orelse continue;
            if (choice.context_window == 0 and m.context_window > 0) choice.context_window = m.context_window;
            applyCrossProviderCost(&choice.cost, m.cost, is_sub);
            choice.reasoning = choice.reasoning or m.reasoning;
            choice.vision = choice.vision or m.vision;
        }
        if (is_sub and choice.cost == null) {
            choice.cost = .{};
        }
    }

    return choices.toOwnedSlice(allocator);
}

fn appendOrBackfillChoice(allocator: std.mem.Allocator, list: *std.ArrayList(ModelChoice), choice: ModelChoice) !void {
    for (list.items) |*existing| {
        if (std.mem.eql(u8, existing.provider, choice.provider) and std.mem.eql(u8, existing.id, choice.id)) {
            if (existing.context_window == 0 and choice.context_window > 0) existing.context_window = choice.context_window;
            if (existing.cost == null and choice.cost != null) existing.cost = choice.cost;
            existing.reasoning = existing.reasoning or choice.reasoning;
            existing.vision = existing.vision or choice.vision;
            return;
        }
    }
    try list.append(allocator, choice);
}

const ThinkingSuffixSplit = struct { base: []const u8, level: zpi.model.ThinkingLevel };

fn splitThinkingSuffix(reference: []const u8) ?ThinkingSuffixSplit {
    const colon = std.mem.lastIndexOfScalar(u8, reference, ':') orelse return null;
    if (colon == 0 or colon + 1 >= reference.len) return null;
    const level = zpi.model.ThinkingLevel.parse(reference[colon + 1 ..]) orelse return null;
    return .{ .base = reference[0..colon], .level = level };
}

fn hasLiteralConfiguredModel(providers: ?std.json.Value, explicit_provider: ?[]const u8, reference: []const u8) bool {
    const configured = providers orelse return false;
    if (explicit_provider) |prov| {
        const entry = configured.object.get(prov) orelse return false;
        if (entry != .object) return false;
        const models = entry.object.get("models") orelse return false;
        if (models != .array) return false;
        for (models.array.items) |m| {
            if (m == .object) {
                if (m.object.get("id")) |id_val| {
                    if (id_val == .string and std.mem.eql(u8, id_val.string, reference)) return true;
                }
            }
        }
        return false;
    }
    var it = configured.object.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* != .object) continue;
        const models = entry.value_ptr.object.get("models") orelse continue;
        if (models != .array) continue;
        for (models.array.items) |m| {
            if (m == .object) {
                if (m.object.get("id")) |id_val| {
                    if (id_val == .string) {
                        if (std.mem.eql(u8, id_val.string, reference)) return true;
                        if (providerPrefix(reference, entry.key_ptr.*)) |stripped| {
                            if (std.mem.eql(u8, id_val.string, stripped)) return true;
                        }
                    }
                }
            }
        }
    }
    return false;
}

/// Resolve pi's agent-directory environment override for the default model file.
/// Explicit --models-file and ZPI_MODELS_FILE remain higher precedence.
fn modelsFilePath(allocator: std.mem.Allocator, env: *const std.process.Environ.Map, override_path: ?[]const u8) !?[]const u8 {
    if (override_path) |path| return path;
    if (env.get("ZPI_MODELS_FILE")) |path| return path;
    if (env.get("PI_CODING_AGENT_DIR")) |agent_dir| {
        if (agent_dir.len == 0) {
            const home = @import("platform").env.homeDir(env) orelse return null;
            return try std.fs.path.join(allocator, &.{ home, ".zpi", "agent", "models.json" });
        }
        if (std.mem.indexOfScalar(u8, agent_dir, 0) != null or !std.unicode.utf8ValidateSlice(agent_dir)) return error.InvalidAgentDirectory;
        if (std.mem.eql(u8, agent_dir, "~") or std.mem.startsWith(u8, agent_dir, "~/") or std.mem.startsWith(u8, agent_dir, "~\\")) {
            const home = @import("platform").env.homeDir(env) orelse return error.MissingHome;
            const expanded = if (agent_dir.len == 1) try allocator.dupe(u8, home) else try std.fs.path.join(allocator, &.{ home, agent_dir[2..] });
            defer allocator.free(expanded);
            return try std.fs.path.join(allocator, &.{ expanded, "models.json" });
        }
        return try std.fs.path.join(allocator, &.{ agent_dir, "models.json" });
    }
    const home = @import("platform").env.homeDir(env) orelse return null;
    return try std.fs.path.join(allocator, &.{ home, ".zpi", "agent", "models.json" });
}

fn splitKnownProvider(providers: ?std.json.Value, reference: []const u8) !?ModelRoute {
    var best: ?ModelRoute = null;
    var best_prefix_len: usize = 0;
    for (catalog.builtin_providers) |bp| {
        if (providerPrefix(reference, bp.id)) |model| {
            if (best == null or bp.id.len >= best_prefix_len) {
                best = .{ .provider = bp.id, .model = model };
                best_prefix_len = bp.id.len;
            }
        }
    }
    for ([_][]const u8{ "claude", "codex", "copilot", "opencode", "google", "google-gemini-cli" }) |alias| {
        if (providerPrefix(reference, alias)) |model| {
            if (best == null or alias.len >= best_prefix_len) {
                best = .{ .provider = catalog.normalizeProviderAlias(alias), .model = model };
                best_prefix_len = alias.len;
            }
        }
    }
    if (providers) |configured| {
        var iterator = configured.object.iterator();
        while (iterator.next()) |entry| {
            if (entry.key_ptr.len == 0) continue;
            if (providerPrefix(reference, entry.key_ptr.*)) |model| {
                if (best == null or entry.key_ptr.len >= best_prefix_len) {
                    best = .{ .provider = entry.key_ptr.*, .model = model };
                    best_prefix_len = entry.key_ptr.len;
                }
            }
        }
        // On the longest matching provider, prefer the stripped exact ID;
        // fall back to its full literal ID (for example openrouter/free).
        if (best) |route| {
            if (configured.object.get(route.provider)) |entry| {
                if (entry != .object) return error.InvalidModelsConfig;
                if (entry.object.get("models")) |models| {
                    if (models != .array) return error.InvalidModelsConfig;
                    var stripped = false;
                    var literal = false;
                    for (models.array.items) |model| {
                        const id = try str(try field(model, "id"));
                        stripped = stripped or std.mem.eql(u8, id, route.model);
                        literal = literal or std.mem.eql(u8, id, reference);
                    }
                    if (!stripped and literal) best = .{ .provider = route.provider, .model = reference };
                }
            }
        }
        // The same literal ID can be present under another configured
        // provider. When the prefix match came from a configured provider,
        // reject rather than silently choosing one. When the prefix match came
        // only from an unconfigured built-in catalog provider/alias and a
        // single configured provider literally owns that exact ID (e.g. a
        // gateway/aggregator in models.json owning `google/gemini-2.5-pro` or
        // `deepseek/deepseek-r1`), prefer the user's configured literal entry.
        if (best) |route| {
            const route_is_configured = configured.object.contains(route.provider);
            var literal_owner: ?[]const u8 = null;
            var literal_owners: usize = 0;
            var other_providers = configured.object.iterator();
            while (other_providers.next()) |provider_entry| {
                if (std.mem.eql(u8, provider_entry.key_ptr.*, route.provider)) continue;
                if (provider_entry.value_ptr.* != .object) return error.InvalidModelsConfig;
                const models = provider_entry.value_ptr.object.get("models") orelse continue;
                if (models != .array) return error.InvalidModelsConfig;
                for (models.array.items) |model| {
                    if (std.mem.eql(u8, try str(try field(model, "id")), reference)) {
                        if (route_is_configured) return error.AmbiguousModelReference;
                        literal_owner = provider_entry.key_ptr.*;
                        literal_owners += 1;
                        break;
                    }
                }
            }
            if (!route_is_configured and literal_owners == 1) {
                best = .{ .provider = literal_owner.?, .model = reference };
            } else if (literal_owners > 1) {
                return error.AmbiguousModelReference;
            }
        }
    }
    if (best) |route| if (route.model.len == 0) return error.InvalidModel;
    return best;
}

fn providerPrefix(reference: []const u8, provider: []const u8) ?[]const u8 {
    if (reference.len <= provider.len or reference[provider.len] != '/' or !std.ascii.eqlIgnoreCase(reference[0..provider.len], provider)) return null;
    return reference[provider.len + 1 ..];
}

test "provider slash routing uses longest known prefix and preserves model slashes" {
    try std.testing.expectEqualStrings("foo/bar", providerPrefix("fixture/foo/bar", "fixture").?);
    try std.testing.expectEqualStrings("", providerPrefix("fixture/", "fixture").?);
    try std.testing.expect(providerPrefix("fixturex/foo", "fixture") == null);
}

test "CLI provider slash routing selects configured provider and literal model id" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1:1/v1","models":[{"id":"org/model-x"}]},"fixture/nested":{"api":"openai-completions","baseUrl":"http://127.0.0.1:1/v1","models":[{"id":"literal/id"},{"id":"fixture/nested/literal/id"}]}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = try load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/org/model-x", .models_file = path });
    try std.testing.expectEqualStrings("fixture", selected.provider);
    try std.testing.expectEqualStrings("org/model-x", selected.model);
    const longest = try load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/nested/literal/id", .models_file = path });
    try std.testing.expectEqualStrings("fixture/nested", longest.provider);
    try std.testing.expectEqualStrings("literal/id", longest.model);
    const same_provider_literal = try load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/nested/literal/id", .provider = "fixture/nested", .models_file = path });
    try std.testing.expectEqualStrings("fixture/nested/literal/id", same_provider_literal.model);
    const fallback_config = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"providers\":{\"fixture\":{\"models\":[{\"id\":\"fixture/free\"}]}}}", .{});
    defer fallback_config.deinit();
    const fallback = try splitKnownProvider(try objectField(fallback_config.value, "providers"), "fixture/free");
    try std.testing.expectEqualStrings("fixture/free", fallback.?.model);
    const explicit = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .model = "fixture/org/model-x", .models_file = path });
    try std.testing.expectEqualStrings("fixture", explicit.provider);
    try std.testing.expectEqualStrings("fixture/org/model-x", explicit.model);
    const ambiguous_config =
        "{\"providers\":{\"openai\":{\"baseUrl\":\"http://127.0.0.1/v1\",\"models\":[{\"id\":\"fixture/org/model-x\"}]},\"fixture\":{\"baseUrl\":\"http://127.0.0.1/v1\",\"models\":[{\"id\":\"org/model-x\"}]}}}";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ambiguous.json", .data = ambiguous_config });
    const ambiguous_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "ambiguous.json" });
    defer std.testing.allocator.free(ambiguous_path);
    try std.testing.expectError(error.AmbiguousModelReference, load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/org/model-x", .models_file = ambiguous_path }));
    const literal = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "openai", .model = "fixture/org/model-x", .models_file = ambiguous_path });
    try std.testing.expectEqualStrings("fixture/org/model-x", literal.model);
    const ambiguous_openai = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, ambiguous_config, .{});
    defer ambiguous_openai.deinit();
    const openai_literal = try splitKnownProvider(try objectField(ambiguous_openai.value, "providers"), "openai/fixture/org/model-x");
    try std.testing.expectEqualStrings("fixture/org/model-x", openai_literal.?.model);
}

test "built-in model routes reject empty suffixes and preserve unknown prefixes" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("ANTHROPIC_API_KEY", "anthropic-key");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "openai/", "anthropic/" }) |reference| {
        try std.testing.expectError(error.InvalidModel, load(arena.allocator(), std.testing.io, &env, .{ .model = reference }));
    }
    const anthropic = try load(arena.allocator(), std.testing.io, &env, .{ .model = "ANTHROPIC/org/model:literal" });
    try std.testing.expectEqual(Api.anthropic_messages, anthropic.api);
    try std.testing.expectEqualStrings("org/model:literal", anthropic.model);
    try std.testing.expectEqualStrings("anthropic-key", anthropic.api_key);
    try std.testing.expectError(error.ProviderNotConfigured, load(arena.allocator(), std.testing.io, &env, .{ .model = "unknown/org/model" }));
    const explicit = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "openrouter", .model = "unknown/org/model" });
    try std.testing.expectEqualStrings("openrouter", explicit.provider);
    try std.testing.expectEqualStrings("unknown/org/model", explicit.model);
}

test "configured context windows select model overrides and reject invalid values" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { fields: []const u8, expected: u32 }{
        .{ .fields = "\"models\":[{\"id\":\"m\"}]", .expected = 128000 },
        .{ .fields = "\"models\":[{\"id\":\"m\",\"contextWindow\":6000}]", .expected = 6000 },
        .{ .fields = "\"models\":[{\"id\":\"m\",\"contextWindow\":6000}],\"modelOverrides\":{\"m\":{\"contextWindow\":5000}}", .expected = 5000 },
        .{ .fields = "\"models\":[{\"id\":\"m\"}],\"modelOverrides\":{\"other\":{\"contextWindow\":5000}}", .expected = 128000 },
        .{ .fields = "\"models\":[{\"id\":\"m\",\"contextWindow\":4294967295}]", .expected = std.math.maxInt(u32) },
    }) |case| {
        const text = try std.fmt.allocPrint(a, "{{\"providers\":{{\"fixture\":{{\"baseUrl\":\"http://localhost/v1\",{s}}}}}}}", .{case.fields});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = text });
        const selected = try load(a, std.testing.io, &env, .{ .provider = "fixture", .models_file = path });
        try std.testing.expectEqual(case.expected, selected.context_window);
    }
    for ([_][]const u8{ "0", "-1", "1.5", "1e3", "4294967296", "true", "null", "\"5000\"" }) |invalid| {
        for ([_]bool{ false, true }) |override| {
            const fields = if (override)
                try std.fmt.allocPrint(a, "\"models\":[{{\"id\":\"m\"}}],\"modelOverrides\":{{\"m\":{{\"contextWindow\":{s}}}}}", .{invalid})
            else
                try std.fmt.allocPrint(a, "\"models\":[{{\"id\":\"m\",\"contextWindow\":{s}}}]", .{invalid});
            const text = try std.fmt.allocPrint(a, "{{\"providers\":{{\"fixture\":{{\"baseUrl\":\"http://localhost/v1\",{s}}}}}}}", .{fields});
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = text });
            try std.testing.expectError(error.InvalidContextWindow, load(a, std.testing.io, &env, .{ .provider = "fixture", .models_file = path }));
        }
    }
}

test "provider prefix routing preserves configured context and output limits" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"baseUrl":"http://localhost/v1","models":[{"id":"m","contextWindow":1000,"maxTokens":4000}]}}}
    });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selection = try load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/m", .models_file = path });
    try std.testing.expectEqual(@as(u32, 1000), selection.context_window);
    try std.testing.expectEqual(@as(u32, 4000), selection.max_tokens);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"baseUrl":"http://localhost/v1","models":[{"id":"m"}]}}}
    });
    const defaulted = try load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/m", .models_file = path });
    try std.testing.expectEqual(@as(u32, 128000), defaulted.context_window);
    const no_match = try load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/other", .models_file = path });
    try std.testing.expectEqual(@as(u32, 0), no_match.context_window);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"baseUrl":"http://localhost/v1","models":[{"id":"m","contextWindow":9000}],"modelOverrides":{"m":{"contextWindow":10000}}}}}
    });
    const explicit_override = try load(arena.allocator(), std.testing.io, &env, .{ .model = "fixture/m", .models_file = path });
    try std.testing.expectEqual(@as(u32, 10000), explicit_override.context_window);
}

fn contextWindowLimit(value: std.json.Value) !u32 {
    switch (value) {
        .integer => |number| {
            if (number <= 0 or number > std.math.maxInt(u32)) return error.InvalidContextWindow;
            return @intCast(number);
        },
        .number_string => |text| {
            if (std.mem.indexOfAny(u8, text, ".eE+-") != null) return error.InvalidContextWindow;
            const number = std.fmt.parseInt(u64, text, 10) catch return error.InvalidContextWindow;
            if (number == 0 or number > std.math.maxInt(u32)) return error.InvalidContextWindow;
            return @intCast(number);
        },
        else => return error.InvalidContextWindow,
    }
}

fn isOfficialOpenAiEndpoint(endpoint: []const u8) bool {
    const uri = std.Uri.parse(endpoint) catch return false;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "https")) return false;
    if (uri.user != null or uri.password != null) return false;
    if (uri.port) |port| if (port != 443) return false;
    const host = switch (uri.host orelse return false) {
        .raw, .percent_encoded => |s| s,
    };
    return std.ascii.eqlIgnoreCase(host, "api.openai.com");
}

fn modelSupportsOpenAiCacheRetention(model_id: []const u8) bool {
    // OpenAI supports extended `prompt_cache_retention` (`"24h"` / `"in_memory"`)
    // on GPT-5 family and GPT-4.1 family models; legacy GPT-4o and o-series
    // reject `"24h"` with HTTP 400 unless explicitly opted in via `compat`.
    const prefixes = [_][]const u8{ "gpt-5", "gpt-4.1" };
    for (prefixes) |prefix| {
        if (std.ascii.eqlIgnoreCase(model_id, prefix)) return true;
        if (model_id.len > prefix.len and
            std.ascii.startsWithIgnoreCase(model_id, prefix) and
            (model_id[prefix.len] == '-' or model_id[prefix.len] == '.'))
        {
            return true;
        }
    }
    return false;
}

fn applyCompat(
    result: *OpenAiCompat,
    value: ?std.json.Value,
    prompt_cache_key_explicit: *bool,
    prompt_cache_retention_explicit: *bool,
) !void {
    const compat = value orelse return;
    if (compat != .object) return error.InvalidOpenAiCompat;
    if (compat.object.get("maxTokensField")) |token_field| {
        if (token_field != .string) return error.InvalidOpenAiCompat;
        result.max_tokens_field = std.meta.stringToEnum(OpenAiCompat.MaxTokensField, token_field.string) orelse return error.InvalidOpenAiCompat;
    }
    if (compat.object.get("requiresNonNullAssistantContent")) |required| {
        if (required != .bool) return error.InvalidOpenAiCompat;
        result.requires_non_null_assistant_content = required.bool;
    }
    if (compat.object.get("requiresToolsWithToolHistory")) |required| {
        if (required != .bool) return error.InvalidOpenAiCompat;
        result.requires_tools_with_tool_history = required.bool;
    }
    if (compat.object.get("requiresToolResultName")) |required| {
        if (required != .bool) return error.InvalidOpenAiCompat;
        result.requires_tool_result_name = required.bool;
    }
    if (compat.object.get("requiresAssistantAfterToolResult")) |required| {
        if (required != .bool) return error.InvalidOpenAiCompat;
        result.requires_assistant_after_tool_result = required.bool;
    }
    if (compat.object.get("supportsUsageInStreaming")) |supported| {
        if (supported != .bool) return error.InvalidOpenAiCompat;
        result.supports_usage_in_streaming = supported.bool;
    }
    if (compat.object.get("supportsFinishReason")) |supported| {
        if (supported != .bool) return error.InvalidOpenAiCompat;
        result.supports_finish_reason = supported.bool;
    }
    if (compat.object.get("supportsStore")) |supported| {
        if (supported != .bool) return error.InvalidOpenAiCompat;
        result.supports_store = supported.bool;
    }
    if (compat.object.get("supportsPromptCacheKey")) |supported| {
        if (supported != .bool) return error.InvalidOpenAiCompat;
        result.supports_prompt_cache_key = supported.bool;
        prompt_cache_key_explicit.* = true;
    }
    if (compat.object.get("supportsPromptCacheRetention")) |supported| {
        if (supported != .bool) return error.InvalidOpenAiCompat;
        result.supports_prompt_cache_retention = supported.bool;
        prompt_cache_retention_explicit.* = true;
    }
}

fn tokenLimit(value: std.json.Value) !u32 {
    switch (value) {
        .integer => |number| {
            if (number <= 0 or number > std.math.maxInt(u32)) return error.InvalidTokenLimit;
            return @intCast(number);
        },
        .number_string => |text| {
            if (std.mem.indexOfAny(u8, text, ".eE+-") != null) return error.InvalidTokenLimit;
            const integer = std.fmt.parseInt(u64, text, 10) catch return error.InvalidTokenLimit;
            if (integer == 0 or integer > std.math.maxInt(u32)) return error.InvalidTokenLimit;
            return @intCast(integer);
        },
        else => return error.InvalidTokenLimit,
    }
}

/// Provider templates resolve independently. Within model configuration, merge
/// modelOverrides before the models entry, then resolve the winning templates.
/// Header names follow HTTP case folding.
fn resolveHeaders(a: std.mem.Allocator, env: *const std.process.Environ.Map, provider: ?std.json.Value, model_override: ?std.json.Value, model: ?std.json.Value) ![]const std.http.Header {
    var raw: std.ArrayList(std.http.Header) = .empty;
    defer raw.deinit(a);
    for ([_]?std.json.Value{ provider, model_override, model }) |source| {
        const object = source orelse continue;
        if (object != .object) return error.InvalidModelsConfig;
        var layer: std.ArrayList(std.http.Header) = .empty;
        defer layer.deinit(a);
        var iterator = object.object.iterator();
        while (iterator.next()) |item| {
            const header = std.http.Header{ .name = item.key_ptr.*, .value = try str(item.value_ptr.*) };
            try layer.append(a, header);
        }
        try http_headers.validateAll(layer.items);
        for (layer.items) |header| {
            var replaced = false;
            for (raw.items) |*previous| {
                if (std.ascii.eqlIgnoreCase(previous.name, header.name)) {
                    previous.* = header;
                    replaced = true;
                    break;
                }
            }
            if (!replaced) try raw.append(a, header);
        }
    }
    for (raw.items) |*header| header.value = try resolveHeaderValue(a, env, header.value);
    try http_headers.validateAll(raw.items);
    return a.dupe(std.http.Header, raw.items);
}
fn resolveHeaderValue(a: std.mem.Allocator, env: *const std.process.Environ.Map, raw: []const u8) ![]const u8 {
    if (std.mem.startsWith(u8, raw, "!")) return error.CommandCredentialUnsupported;
    var output: std.Io.Writer.Allocating = .init(a);
    defer output.deinit();
    var index: usize = 0;
    while (index < raw.len) {
        if (raw[index] != '$') {
            if (output.written().len == http_headers.max_bytes) return error.HeadersTooLarge;
            try output.writer.writeByte(raw[index]);
            index += 1;
            continue;
        }
        if (index + 1 < raw.len and (raw[index + 1] == '$' or raw[index + 1] == '!')) {
            if (output.written().len == http_headers.max_bytes) return error.HeadersTooLarge;
            try output.writer.writeByte(raw[index + 1]);
            index += 2;
            continue;
        }
        if (index + 1 < raw.len and raw[index + 1] == '{') {
            const closing = std.mem.indexOfScalarPos(u8, raw, index + 2, '}') orelse {
                if (output.written().len == http_headers.max_bytes) return error.HeadersTooLarge;
                try output.writer.writeByte('$');
                index += 1;
                continue;
            };
            const name = raw[index + 2 .. closing];
            if (!validEnvironmentName(name)) {
                if (closing + 1 - index > http_headers.max_bytes - output.written().len) return error.HeadersTooLarge;
                try output.writer.writeAll(raw[index .. closing + 1]);
                index = closing + 1;
                continue;
            }
            const value = env.get(name) orelse return error.MissingCredentialEnvironment;
            if (value.len == 0) return error.MissingCredentialEnvironment;
            if (value.len > http_headers.max_bytes - output.written().len) return error.HeadersTooLarge;
            try output.writer.writeAll(value);
            index = closing + 1;
            continue;
        }
        var name_end = index + 1;
        while (name_end < raw.len and (std.ascii.isAlphanumeric(raw[name_end]) or raw[name_end] == '_')) : (name_end += 1) {}
        if (name_end == index + 1) {
            if (output.written().len == http_headers.max_bytes) return error.HeadersTooLarge;
            try output.writer.writeByte('$');
            index += 1;
            continue;
        }
        const name = raw[index + 1 .. name_end];
        if (std.ascii.isAlphabetic(name[0]) or name[0] == '_') {
            const value = env.get(name) orelse return error.MissingCredentialEnvironment;
            if (value.len == 0) return error.MissingCredentialEnvironment;
            if (value.len > http_headers.max_bytes - output.written().len) return error.HeadersTooLarge;
            try output.writer.writeAll(value);
        } else {
            if (name_end - index > http_headers.max_bytes - output.written().len) return error.HeadersTooLarge;
            try output.writer.writeAll(raw[index..name_end]);
        }
        index = name_end;
    }
    return output.toOwnedSlice();
}
fn validEnvironmentName(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    return true;
}
fn parseApi(name: []const u8) !Api {
    if (std.mem.eql(u8, name, "openai-completions")) return .openai_completions;
    if (std.mem.eql(u8, name, "openai-responses")) return .openai_responses;
    if (std.mem.eql(u8, name, "anthropic-messages")) return .anthropic_messages;
    if (std.mem.eql(u8, name, "gemini-generate-content") or std.mem.eql(u8, name, "google-generative-ai") or std.mem.eql(u8, name, "gemini")) return .gemini_generate_content;
    return error.UnsupportedProviderApi;
}
fn field(value: std.json.Value, name: []const u8) !std.json.Value {
    if (value != .object) return error.InvalidModelsConfig;
    return value.object.get(name) orelse error.InvalidModelsConfig;
}
fn objectField(value: std.json.Value, name: []const u8) !std.json.Value {
    const child = try field(value, name);
    if (child != .object) return error.InvalidModelsConfig;
    return child;
}
fn str(value: std.json.Value) ![]const u8 {
    if (value != .string) return error.InvalidModelsConfig;
    return value.string;
}
fn resolveKey(a: std.mem.Allocator, env: *const std.process.Environ.Map, key: []const u8) ![]const u8 {
    return resolveHeaderValue(a, env, key);
}

test "models file precedence follows explicit and agent directory overrides" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HOME", "/home/test");
    try env.put("PI_CODING_AGENT_DIR", "~/pi-agent");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const agent_path = try modelsFilePath(a, &env, null);
    try std.testing.expectEqualStrings("/home/test/pi-agent/models.json", agent_path.?);
    try env.put("PI_CODING_AGENT_DIR", "relative-agent");
    const relative_path = try modelsFilePath(a, &env, null);
    try std.testing.expectEqualStrings("relative-agent/models.json", relative_path.?);
    try env.put("PI_CODING_AGENT_DIR", "bad\x00path");
    try std.testing.expectError(error.InvalidAgentDirectory, modelsFilePath(a, &env, null));
    try env.put("PI_CODING_AGENT_DIR", "bad\xffpath");
    try std.testing.expectError(error.InvalidAgentDirectory, modelsFilePath(a, &env, null));
    try env.put("ZPI_MODELS_FILE", "zpi-models.json");
    const zpi_path = try modelsFilePath(a, &env, null);
    try std.testing.expectEqualStrings("zpi-models.json", zpi_path.?);
    const explicit_path = try modelsFilePath(a, &env, "explicit.json");
    try std.testing.expectEqualStrings("explicit.json", explicit_path.?);
    try env.put("PI_CODING_AGENT_DIR", "");
    try std.testing.expectEqualStrings("zpi-models.json", (try modelsFilePath(a, &env, null)).?);
    _ = env.swapRemove("ZPI_MODELS_FILE");
    try std.testing.expectEqualStrings("/home/test/.zpi/agent/models.json", (try modelsFilePath(a, &env, null)).?);
    try env.put("PI_CODING_AGENT_DIR", "~/agent");
    _ = env.swapRemove("HOME");
    try std.testing.expectError(error.MissingHome, modelsFilePath(a, &env, null));
}

test "Anthropic API selection resolves the Messages endpoint" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = "{\"providers\":{\"anthropic\":{\"api\":\"anthropic-messages\",\"baseUrl\":\"https://api.anthropic.com\",\"apiKey\":\"$ANTHROPIC_API_KEY\",\"models\":[{\"id\":\"fixture\"}]}}}" });
    try env.put("ANTHROPIC_API_KEY", "fixture-key");
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selection = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "anthropic", .models_file = path });
    try std.testing.expectEqual(Api.anthropic_messages, selection.api);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", selection.endpoint);
    try std.testing.expectEqualStrings("fixture-key", selection.api_key);
}

test "credential interpolation is explicit and never executes commands" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("FIXTURE_KEY", "fixture");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("fixture", try resolveKey(a, &env, "$FIXTURE_KEY"));
    try std.testing.expectEqualStrings("fixture", try resolveKey(a, &env, "${FIXTURE_KEY}"));
    try std.testing.expectError(error.CommandCredentialUnsupported, resolveKey(std.testing.allocator, &env, "!command"));
    try std.testing.expectError(error.MissingCredentialEnvironment, resolveKey(std.testing.allocator, &env, "$ABSENT"));
    try env.put("EMPTY_KEY", "");
    try std.testing.expectError(error.MissingCredentialEnvironment, resolveKey(std.testing.allocator, &env, "$EMPTY_KEY"));
    try std.testing.expectEqualStrings("${bad-name}:$9:${MISSING", try resolveKey(a, &env, "${bad-name}:$9:${MISSING"));
    try std.testing.expectEqualStrings("prefix-fixture-suffix", try resolveKey(a, &env, "prefix-${FIXTURE_KEY}-suffix"));
    try std.testing.expectEqualStrings("$:!", try resolveKey(a, &env, "$$:$!"));
    try std.testing.expectError(error.MissingCredentialEnvironment, resolveKey(a, &env, "$ABSENT-$FIXTURE_KEY"));
    try std.testing.expectError(error.InvalidCredential, validateCredential("line1\r\nline2"));
    const oversized_key = try a.alloc(u8, 16 * 1024 + 1);
    @memset(oversized_key, 'x');
    try std.testing.expectError(error.InvalidCredential, validateCredential(oversized_key));
    const bounded_key = try a.alloc(u8, 16 * 1024);
    @memset(bounded_key, 'x');
    try validateCredential(bounded_key);
}

pub fn validateModelId(id: []const u8) !void {
    if (id.len == 0 or id.len > 256 or !std.unicode.utf8ValidateSlice(id)) return error.InvalidModel;
    if (id[0] == '/' or id[id.len - 1] == '/') return error.InvalidModel;
    for (id) |c| {
        if (c < 0x20 or c == 0x7f or std.ascii.isWhitespace(c)) return error.InvalidModel;
    }
}

pub fn validateCredentialPresence(selection: Selection) !void {
    const built_in = catalog.findProvider(catalog.normalizeProviderAlias(selection.provider)) != null;
    if (!built_in or selection.api_key.len > 0 or selection.has_custom_endpoint) return;
    for (selection.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "authorization") or
            std.ascii.eqlIgnoreCase(header.name, "x-api-key") or
            std.ascii.eqlIgnoreCase(header.name, "x-goog-api-key")) return;
    }
    return error.MissingProviderCredential;
}

fn validateCredential(key: []const u8) !void {
    if (key.len > 16 * 1024 or std.mem.indexOfAny(u8, key, "\r\n") != null) return error.InvalidCredential;
}

test "provider and model headers merge case-insensitively and resolve environment values" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HEADER_TOKEN", "secret");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1:1/v1","apiKey":"literal","headers":{"X-Provider":"one","X-Token":"${HEADER_TOKEN}"},"models":[{"id":"m1","headers":{"x-provider":"two","X-Model":"m"}}]}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selection = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .model = "m1", .models_file = path });
    try std.testing.expectEqual(Api.openai_completions, selection.api);
    try std.testing.expectEqualStrings("http://127.0.0.1:1/v1/chat/completions", selection.endpoint);
    try std.testing.expectEqual(@as(usize, 3), selection.headers.len);
    try std.testing.expectEqualStrings("two", http_headers.get(selection.headers, "x-provider").?);
    try std.testing.expectEqualStrings("secret", http_headers.get(selection.headers, "x-token").?);
    try std.testing.expectEqualStrings("m", http_headers.get(selection.headers, "x-model").?);
}

test "OpenAI compatibility fields merge provider model and override" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1/v1","compat":{"maxTokensField":"max_tokens","requiresToolsWithToolHistory":true,"requiresToolResultName":true,"requiresAssistantAfterToolResult":false,"supportsUsageInStreaming":false,"supportsFinishReason":false,"supportsStore":true},"models":[{"id":"m","compat":{"maxTokensField":"max_completion_tokens","requiresNonNullAssistantContent":true,"requiresToolResultName":false,"supportsStore":false}}],"modelOverrides":{"m":{"compat":{"maxTokensField":"max_tokens","requiresAssistantAfterToolResult":true,"supportsStore":false}}}}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selection = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .models_file = path });
    try std.testing.expectEqual(OpenAiCompat.MaxTokensField.max_tokens, selection.openai_compat.max_tokens_field);
    try std.testing.expect(selection.openai_compat.requires_non_null_assistant_content);
    try std.testing.expect(selection.openai_compat.requires_tools_with_tool_history);
    try std.testing.expect(!selection.openai_compat.requires_tool_result_name);
    try std.testing.expect(selection.openai_compat.requires_assistant_after_tool_result);
    try std.testing.expect(!selection.openai_compat.supports_usage_in_streaming);
    try std.testing.expect(!selection.openai_compat.supports_finish_reason);
    try std.testing.expect(!selection.openai_compat.supports_store);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"baseUrl":"http://127.0.0.1/v1","compat":{"maxTokensField":"invalid"}}}}
    });
    try std.testing.expectError(error.InvalidOpenAiCompat, load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .models_file = path }));
}

test "model override token limits take precedence over model definitions" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1/v1","models":[{"id":"ModelA","maxTokens":7000}],"modelOverrides":{"ModelA":{"maxTokens":3000}}}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selection = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .models_file = path });
    try std.testing.expectEqual(@as(u32, 3000), selection.max_tokens);
    for ([_]struct { models: []const u8, expected: u32 }{
        .{ .models = "[{\"id\":\"ModelA\"}]", .expected = 16384 },
        .{ .models = "[{\"id\":\"ModelA\",\"maxTokens\":7000}]", .expected = 7000 },
        .{ .models = "[{\"id\":\"ModelA\",\"maxTokens\":1}]", .expected = 1 },
        .{ .models = "[{\"id\":\"ModelA\",\"maxTokens\":4294967295}]", .expected = std.math.maxInt(u32) },
    }) |case| {
        const text = try std.fmt.allocPrint(arena.allocator(), "{{\"providers\":{{\"fixture\":{{\"baseUrl\":\"http://127.0.0.1/v1\",\"models\":{s},\"modelOverrides\":{{\"OtherModel\":{{\"maxTokens\":5}}}}}}}}}}", .{case.models});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = text });
        const chosen = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .models_file = path });
        try std.testing.expectEqual(case.expected, chosen.max_tokens);
    }
}

test "invalid model token limits are rejected before provider requests" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_][]const u8{ "0", "-1", "1.5", "1e3", "4294967296", "4294967295.00000001", "\"not-a-number\"", "true" };
    for (cases) |token_json| {
        const model_config = try std.fmt.allocPrint(std.testing.allocator, "{{\"providers\":{{\"fixture\":{{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1/v1\",\"models\":[{{\"id\":\"ModelA\",\"maxTokens\":{s}}}]}}}}}}", .{token_json});
        defer std.testing.allocator.free(model_config);
        const override_config = try std.fmt.allocPrint(std.testing.allocator, "{{\"providers\":{{\"fixture\":{{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1/v1\",\"models\":[{{\"id\":\"ModelA\"}}],\"modelOverrides\":{{\"ModelA\":{{\"maxTokens\":{s}}}}}}}}}}}", .{token_json});
        defer std.testing.allocator.free(override_config);
        for ([_][]const u8{ model_config, override_config }) |config_json| {
            try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = config_json });
            const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
            defer std.testing.allocator.free(path);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            try std.testing.expectError(error.InvalidTokenLimit, load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .models_file = path }));
        }
    }
}

test "model definition headers override modelOverrides case-insensitively" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1/v1","models":[{"id":"ModelA","headers":{"X-Provider":"model","X-Model":"value","X-Token":"model"}}],"modelOverrides":{"ModelA":{"headers":{"X-Provider":"override","X-Override":"active","X-Token":"override"}}}}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selection = try load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .models_file = path });
    try std.testing.expectEqualStrings("model", http_headers.get(selection.headers, "x-provider").?);
    try std.testing.expectEqualStrings("value", http_headers.get(selection.headers, "x-model").?);
    try std.testing.expectEqualStrings("active", http_headers.get(selection.headers, "x-override").?);
    try std.testing.expectEqualStrings("model", http_headers.get(selection.headers, "x-token").?);
}

test "header templates match pi literal brace and escape behavior" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("HEADER_PART", "resolved");
    const cases = [_]struct { input: []const u8, expected: []const u8 }{
        .{ .input = "${HEADER_PART}:$(shell):$$: $!", .expected = "resolved:$(shell):$: !" },
        .{ .input = "${bad-name}:$7:${MISSING", .expected = "${bad-name}:$7:${MISSING" },
    };
    for (cases) |case| {
        const value = try resolveHeaderValue(std.testing.allocator, &env, case.input);
        defer std.testing.allocator.free(value);
        try std.testing.expectEqualStrings(case.expected, value);
    }
    try std.testing.expectError(error.MissingCredentialEnvironment, resolveHeaderValue(std.testing.allocator, &env, "$MISSING_MID-$HEADER_PART"));
    try std.testing.expectError(error.MissingCredentialEnvironment, resolveHeaderValue(std.testing.allocator, &env, "${MISSING_VALID_NAME}"));
    const literal_bang = try resolveHeaderValue(std.testing.allocator, &env, "cost!literal");
    defer std.testing.allocator.free(literal_bang);
    try std.testing.expectEqualStrings("cost!literal", literal_bang);
    try std.testing.expectError(error.CommandCredentialUnsupported, resolveHeaderValue(std.testing.allocator, &env, "!printf private"));
}

test "empty environment values are missing in header templates" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("EMPTY_HEADER", "");
    try std.testing.expectError(error.MissingCredentialEnvironment, resolveHeaderValue(std.testing.allocator, &env, "$EMPTY_HEADER"));
    try std.testing.expectError(error.MissingCredentialEnvironment, resolveHeaderValue(std.testing.allocator, &env, "${EMPTY_HEADER}"));
}

test "header expansion checks its byte bound before copying environment values" {
    const a = std.testing.allocator;
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const large = try a.alloc(u8, http_headers.max_bytes + 1);
    defer a.free(large);
    @memset(large, 'x');
    try env.put("LARGE_HEADER", large);
    try std.testing.expectError(error.HeadersTooLarge, resolveHeaderValue(a, &env, "$LARGE_HEADER"));
    try std.testing.expectError(error.HeadersTooLarge, resolveHeaderValue(a, &env, "${LARGE_HEADER}"));
    try env.put("LARGE_HEADER", large[0..http_headers.max_bytes]);
    const exact = try resolveHeaderValue(a, &env, "$LARGE_HEADER");
    defer a.free(exact);
    try std.testing.expectEqual(@as(usize, http_headers.max_bytes), exact.len);
    try std.testing.expectError(error.HeadersTooLarge, resolveHeaderValue(a, &env, "${LARGE_HEADER}x"));
    try std.testing.expectError(error.HeadersTooLarge, resolveHeaderValue(a, &env, "${LARGE_HEADER}$$"));
    try std.testing.expectError(error.HeadersTooLarge, resolveHeaderValue(a, &env, "${LARGE_HEADER}${bad-name}"));
    try std.testing.expectError(error.HeadersTooLarge, resolveHeaderValue(a, &env, "${LARGE_HEADER}$9"));
    try std.testing.expectError(error.HeadersTooLarge, resolveHeaderValue(a, &env, "${LARGE_HEADER}${"));
}

test "unresolved provider headers fail before model overrides can mask them" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1/v1","headers":{"X-Token":"$MISSING_PROVIDER_TOKEN"},"models":[{"id":"ModelA","headers":{"x-token":"override"}}]}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.MissingCredentialEnvironment, load(arena.allocator(), std.testing.io, &env, .{ .provider = "fixture", .models_file = path }));
}

test "custom headers reject reserved names invalid values and unresolved variables" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    const cases = [_]struct { json: []const u8, expected: anyerror }{
        .{ .json = "{\"Content-Type\":\"text/plain\"}", .expected = error.ReservedRequestHeader },
        .{ .json = "{\"bad name\":\"x\"}", .expected = error.InvalidHeaderName },
        .{ .json = "{\"x-fixture\":\"a\\r\\nb\"}", .expected = error.InvalidHeaderValue },
        .{ .json = "{\"x-fixture\":\"$MISSING_HEADER_VALUE\"}", .expected = error.MissingCredentialEnvironment },
    };
    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, case.json, .{});
        defer parsed.deinit();
        try std.testing.expectError(case.expected, resolveHeaders(std.testing.allocator, &env, parsed.value, null, null));
    }
}

test "OpenAI Responses API selection resolves /responses endpoint" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"codex":{"api":"openai-responses","baseUrl":"http://127.0.0.1/v1","models":[{"id":"gpt-5-codex","maxTokens":8192}]}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = try load(arena.allocator(), std.testing.io, &env, .{ .model = "codex/gpt-5-codex", .models_file = path });
    try std.testing.expectEqual(Api.openai_responses, selected.api);
    try std.testing.expectEqualStrings("http://127.0.0.1/v1/responses", selected.endpoint);
    try std.testing.expectEqual(@as(u32, 8192), selected.max_tokens);
    const exact = try load(arena.allocator(), std.testing.io, &env, .{ .model = "codex/gpt-5-codex", .endpoint = "http://127.0.0.1/v1/responses/", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1/v1/responses", exact.endpoint);
}

test "model thinking suffix, literal colon preservation, default provider/model, and model listing" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"ollama":{"api":"openai-completions","baseUrl":"http://127.0.0.1/v1","models":[{"id":"qwen:7b"},{"id":"literal:high"}]},"codex":{"api":"openai-responses","baseUrl":"http://127.0.0.1/v1","models":[{"id":"gpt-5"}]}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const suffixed = try load(a, std.testing.io, &env, .{ .model = "codex/gpt-5:high", .models_file = path });
    try std.testing.expectEqualStrings("codex", suffixed.provider);
    try std.testing.expectEqualStrings("gpt-5", suffixed.model);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.high, suffixed.thinking_suffix.?);

    const tag_colon = try load(a, std.testing.io, &env, .{ .model = "ollama/qwen:7b", .models_file = path });
    try std.testing.expectEqualStrings("qwen:7b", tag_colon.model);
    try std.testing.expect(tag_colon.thinking_suffix == null);

    const literal_colon = try load(a, std.testing.io, &env, .{ .model = "ollama/literal:high", .models_file = path });
    try std.testing.expectEqualStrings("literal:high", literal_colon.model);
    try std.testing.expect(literal_colon.thinking_suffix == null);

    const defaulted = try load(a, std.testing.io, &env, .{ .default_provider = "codex", .default_model = "gpt-5", .models_file = path });
    try std.testing.expectEqualStrings("codex", defaulted.provider);
    try std.testing.expectEqualStrings("gpt-5", defaulted.model);
    try std.testing.expectEqual(Api.openai_responses, defaulted.api);

    const listed = try listModels(a, std.testing.io, &env, path);
    try std.testing.expect(listed.len >= 5);
}

test "model cost configuration parses pi pricing fields and estimates USD" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"anthropic":{"api":"anthropic-messages","baseUrl":"http://127.0.0.1/v1","models":[{"id":"claude-sonnet-4-5","cost":{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3.75}}]}}}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const selected = try load(arena.allocator(), std.testing.io, &env, .{ .model = "anthropic/claude-sonnet-4-5", .models_file = path });
    const cost = selected.cost.?;
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), cost.input, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 15.0), cost.output, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), cost.cache_read, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 3.75), cost.cache_write, 1e-9);
    // 1M input ($3) + 100k output ($1.5) + 500k cache read ($0.15) + 200k cache write ($0.75) = $5.40
    try std.testing.expectApproxEqAbs(@as(f64, 5.40), cost.estimateUsd(1_000_000, 100_000, 500_000, 200_000), 1e-6);
}

test "gemini built-in provider resolves env keys and streamGenerateContent endpoint" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("GOOGLE_API_KEY", "google-fallback-key");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fallback = try load(a, std.testing.io, &env, .{ .provider = "gemini" });
    try std.testing.expectEqual(Api.gemini_generate_content, fallback.api);
    try std.testing.expectEqualStrings("gemini-2.5-flash", fallback.model);
    try std.testing.expectEqualStrings("google-fallback-key", fallback.api_key);
    try std.testing.expectEqualStrings(
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
        fallback.endpoint,
    );

    try env.put("GEMINI_API_KEY", "gemini-primary-key");
    const slash = try load(a, std.testing.io, &env, .{ .model = "gemini/gemini-2.5-pro" });
    try std.testing.expectEqualStrings("gemini", slash.provider);
    try std.testing.expectEqualStrings("gemini-2.5-pro", slash.model);
    try std.testing.expectEqualStrings("gemini-primary-key", slash.api_key);
    try std.testing.expectEqualStrings(
        "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
        slash.endpoint,
    );
}

test "defaultProvider paired with slash-containing defaultModel and gateway literal IDs avoid false ambiguity" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{
        \\  "providers": {
        \\    "gateway": {
        \\      "baseUrl": "http://127.0.0.1/v1",
        \\      "apiKey": "gw-key",
        \\      "models": [
        \\        {"id": "google/gemini-2.5-pro"},
        \\        {"id": "deepseek/deepseek-r1"},
        \\        {"id": "anthropic/claude-sonnet-4-5"}
        \\      ]
        \\    }
        \\  }
        \\}
    });
    const path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "models.json" });
    defer std.testing.allocator.free(path);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Paired defaultProvider + slash-containing defaultModel (as stored in settings.json).
    const paired = try load(a, std.testing.io, &env, .{
        .default_provider = "gateway",
        .default_model = "anthropic/claude-sonnet-4-5",
        .models_file = path,
    });
    try std.testing.expectEqualStrings("gateway", paired.provider);
    try std.testing.expectEqualStrings("anthropic/claude-sonnet-4-5", paired.model);
    try std.testing.expectEqualStrings("http://127.0.0.1/v1/chat/completions", paired.endpoint);

    // Unconfigured built-in catalog prefix does not block a unique configured gateway model ID.
    const unique_literal = try load(a, std.testing.io, &env, .{
        .model = "google/gemini-2.5-pro",
        .models_file = path,
    });
    try std.testing.expectEqualStrings("gateway", unique_literal.provider);
    try std.testing.expectEqualStrings("google/gemini-2.5-pro", unique_literal.model);

    // Two configured providers owning the same literal ID remain genuinely ambiguous.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dup.json", .data =
        \\{
        \\  "providers": {
        \\    "gw1": {"baseUrl": "http://127.0.0.1/v1", "models": [{"id": "deepseek/deepseek-r1"}]},
        \\    "gw2": {"baseUrl": "http://127.0.0.1/v1", "models": [{"id": "deepseek/deepseek-r1"}]}
        \\  }
        \\}
    });
    const dup_path = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "dup.json" });
    defer std.testing.allocator.free(dup_path);
    try std.testing.expectError(error.AmbiguousModelReference, load(a, std.testing.io, &env, .{
        .model = "deepseek/deepseek-r1",
        .models_file = dup_path,
    }));
}

test "local preflight rejects invalid model IDs, unknown provider prefixes, and missing credentials" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try std.testing.expectError(error.InvalidModel, load(a, std.testing.io, &env, .{ .provider = "openai", .model = "bad model" }));
    try std.testing.expectError(error.InvalidModel, load(a, std.testing.io, &env, .{ .provider = "openai", .model = "/leading" }));
    try std.testing.expectError(error.ProviderNotConfigured, load(a, std.testing.io, &env, .{ .model = "unknown-vendor/foo-1" }));

    const no_cred = try load(a, std.testing.io, &env, .{ .provider = "anthropic", .model = "claude-sonnet-4-5" });
    try std.testing.expectError(error.MissingProviderCredential, validateCredentialPresence(no_cred));

    try env.put("ANTHROPIC_BASE_URL", "http://127.0.0.1:9999");
    const custom_ep = try load(a, std.testing.io, &env, .{ .provider = "anthropic", .model = "claude-sonnet-4-5" });
    try std.testing.expect(custom_ep.has_custom_endpoint);
    try validateCredentialPresence(custom_ep);
}

test "listModelsFiltered hides unconfigured built-in providers by default and respects hideBuiltinModels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "models.json",
        .data = "{\"providers\":{\"myrelay\":{\"baseUrl\":\"http://127.0.0.1:3425/v1\",\"api\":\"openai-completions\",\"apiKey\":\"k\",\"models\":[{\"id\":\"relay-1\"}]}}}",
    });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", path);
    try env.put("OPENAI_API_KEY", "sk-test");

    const filtered = try listModelsFiltered(a, std.testing.io, &env, path, .{});
    var saw_relay = false;
    var saw_openai = false;
    var saw_anthropic = false;
    for (filtered) |m| {
        if (std.mem.eql(u8, m.provider, "myrelay")) saw_relay = true;
        if (std.mem.eql(u8, m.provider, "openai")) saw_openai = true;
        if (std.mem.eql(u8, m.provider, "anthropic")) saw_anthropic = true;
    }
    try std.testing.expect(saw_relay);
    try std.testing.expect(saw_openai);
    try std.testing.expect(!saw_anthropic);

    const hidden = try listModelsFiltered(a, std.testing.io, &env, path, .{
        .hide_builtin_models = true,
        .active_provider = "openai",
        .active_model = "gpt-4o-mini",
    });
    try std.testing.expectEqual(@as(usize, 1), hidden.len);
    try std.testing.expectEqualStrings("myrelay", hidden[0].provider);
}

test "override_for_provider preserves CLI endpoint and key across provider aliases and drops them for other providers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("HOME", "/nonexistent-zpi-test-home");
    try env.put("OPENAI_API_KEY", "env-openai-key");

    // Alias `claude/...` resolves to canonical `anthropic` -> keeps primary `anthropic` overrides.
    const same = try load(a, std.testing.io, &env, .{
        .model = "claude/claude-haiku-4-5",
        .endpoint = "https://proxy.example.test/v1",
        .api_key = "cli-override-key",
        .override_for_provider = "anthropic",
        .default_provider = "anthropic",
    });
    try std.testing.expectEqualStrings("anthropic", same.provider);
    try std.testing.expectEqualStrings("cli-override-key", same.api_key);
    try std.testing.expect(std.mem.startsWith(u8, same.endpoint, "https://proxy.example.test/v1"));

    // Cross-provider `openai/...` does NOT match `anthropic` -> ignores Anthropic's overrides.
    const other = try load(a, std.testing.io, &env, .{
        .model = "openai/gpt-5-mini",
        .endpoint = "https://proxy.example.test/v1",
        .api_key = "cli-override-key",
        .override_for_provider = "anthropic",
        .default_provider = "anthropic",
    });
    try std.testing.expectEqualStrings("openai", other.provider);
    try std.testing.expectEqualStrings("env-openai-key", other.api_key);
    try std.testing.expect(!std.mem.startsWith(u8, other.endpoint, "https://proxy.example.test/v1"));
}

test "provider model and override layers merge extra_body sampling and thinking config" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1/v1","temperature":0.7,"topP":0.9,"defaultThinkingLevel":"low","reasoningEffortAliases":{"off":"none","low":"low","high":"high"},"extra_body":{"provider":{"only":["a"],"allow_fallbacks":false},"keep":true},"models":[{"id":"m","temperature":0.2,"topP":1,"defaultThinkingLevel":"max","reasoningEffortAliases":{"off":"none","xhigh":"max","max":"max"},"extra_body":{"provider":{"only":["b"]}}},{"id":"plain"}],"modelOverrides":{"m":{"temperature":0.1,"extra_body":{"transforms":["middle-out"],"provider":{"only":["c"]}},"reasoningEffortAliases":{"max":"MAX"}},"plain":{"reasoningEffortAliases":{"low":null}}}}}}
    });
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const selected = try load(a, std.testing.io, &env, .{ .provider = "fixture", .model = "m", .models_file = path });
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), selected.temperature.?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), selected.top_p.?, 1e-9);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.max, selected.default_thinking_level.?);
    try std.testing.expectEqualStrings("none", selected.reasoning_effort_aliases.off.?);
    try std.testing.expectEqualStrings("low", selected.reasoning_effort_aliases.low.?);
    try std.testing.expectEqualStrings("high", selected.reasoning_effort_aliases.high.?);
    try std.testing.expectEqualStrings("max", selected.reasoning_effort_aliases.xhigh.?);
    try std.testing.expectEqualStrings("MAX", selected.reasoning_effort_aliases.max.?);
    try std.testing.expectEqualStrings("high", selected.reasoning_effort_aliases.resolve(.high).?);
    const body = selected.extra_body.?.object;
    const provider = body.get("provider").?.object;
    try std.testing.expectEqualStrings("c", provider.get("only").?.array.items[0].string);
    try std.testing.expect(!provider.get("allow_fallbacks").?.bool);
    try std.testing.expectEqualStrings("middle-out", body.get("transforms").?.array.items[0].string);
    try std.testing.expect(body.get("keep").?.bool);

    const plain = try load(a, std.testing.io, &env, .{ .provider = "fixture", .model = "plain", .models_file = path });
    try std.testing.expectApproxEqAbs(@as(f64, 0.7), plain.temperature.?, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9), plain.top_p.?, 1e-9);
    try std.testing.expectEqual(zpi.model.ThinkingLevel.low, plain.default_thinking_level.?);
    try std.testing.expectEqualStrings("none", plain.reasoning_effort_aliases.off.?);
    try std.testing.expect(plain.reasoning_effort_aliases.low == null);
    try std.testing.expectEqualStrings("high", plain.reasoning_effort_aliases.high.?);
}

test "invalid sampling thinking and extra_body config values are rejected" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { fields: []const u8, expected: anyerror }{
        .{ .fields = "\"temperature\":2.1", .expected = error.InvalidTemperature },
        .{ .fields = "\"temperature\":-0.1", .expected = error.InvalidTemperature },
        .{ .fields = "\"temperature\":\"0.2\"", .expected = error.InvalidTemperature },
        .{ .fields = "\"topP\":1.1", .expected = error.InvalidTopP },
        .{ .fields = "\"topP\":-0.1", .expected = error.InvalidTopP },
        .{ .fields = "\"topP\":false", .expected = error.InvalidTopP },
        .{ .fields = "\"defaultThinkingLevel\":\"ultra\"", .expected = error.InvalidThinkingLevel },
        .{ .fields = "\"defaultThinkingLevel\":3", .expected = error.InvalidThinkingLevel },
        .{ .fields = "\"reasoningEffortAliases\":[]", .expected = error.InvalidReasoningEffortAliases },
        .{ .fields = "\"reasoningEffortAliases\":{\"extreme\":\"high\"}", .expected = error.InvalidReasoningEffortAliases },
        .{ .fields = "\"reasoningEffortAliases\":{\"high\":\"\"}", .expected = error.InvalidReasoningEffortAliases },
        .{ .fields = "\"reasoningEffortAliases\":{\"high\":\"high effort\"}", .expected = error.InvalidReasoningEffortAliases },
        .{ .fields = "\"reasoningEffortAliases\":{\"high\":4}", .expected = error.InvalidReasoningEffortAliases },
        .{ .fields = "\"extra_body\":[]", .expected = error.InvalidExtraBody },
        .{ .fields = "\"extra_body\":\"provider\"", .expected = error.InvalidExtraBody },
    };
    for (cases) |case| {
        const text = try std.fmt.allocPrint(a, "{{\"providers\":{{\"fixture\":{{\"baseUrl\":\"http://127.0.0.1/v1\",{s}}}}}}}", .{case.fields});
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = text });
        try std.testing.expectError(case.expected, load(a, std.testing.io, &env, .{ .provider = "fixture", .models_file = path }));
    }

    // Reject excessively nested extra_body objects beyond max_extra_body_depth.
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(a, "{\"providers\":{\"fixture\":{\"baseUrl\":\"http://127.0.0.1/v1\",\"extra_body\":");
    for (0..35) |_| try deep.appendSlice(a, "{\"a\":");
    try deep.appendSlice(a, "1");
    for (0..35) |_| try deep.appendSlice(a, "}");
    try deep.appendSlice(a, "}}}");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = deep.items });
    try std.testing.expectError(error.InvalidExtraBody, load(a, std.testing.io, &env, .{ .provider = "fixture", .models_file = path }));
}

test "ZPI_MODELS_JSON alone provides providers and interpolates credentials" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try env.put("FIXTURE_ENV_KEY", "inline-secret-value");
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"inline\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:1/v1\",\"apiKey\":\"${FIXTURE_ENV_KEY}\",\"headers\":{\"X-Token\":\"$FIXTURE_ENV_KEY\"},\"models\":[{\"id\":\"m1\"}]}}}");

    const selected = try load(a, std.testing.io, &env, .{ .provider = "inline", .model = "m1" });
    try std.testing.expectEqualStrings("inline", selected.provider);
    try std.testing.expectEqualStrings("m1", selected.model);
    try std.testing.expectEqualStrings("http://127.0.0.1:1/v1/chat/completions", selected.endpoint);
    try std.testing.expectEqualStrings("inline-secret-value", selected.api_key);
    var saw_token = false;
    for (selected.headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "x-token") and std.mem.eql(u8, h.value, "inline-secret-value")) saw_token = true;
    }
    try std.testing.expect(saw_token);

    const listed = try listModels(a, std.testing.io, &env, null);
    var saw_inline = false;
    for (listed) |choice| {
        if (std.mem.eql(u8, choice.provider, "inline") and std.mem.eql(u8, choice.id, "m1")) saw_inline = true;
    }
    try std.testing.expect(saw_inline);
}

test "ZPI_MODELS_JSON replaces same-name providers as a whole and keeps other providers" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try env.put("FIXTURE_ENV_KEY", "env-secret");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"shared":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"file-key","headers":{"X-Old":"file","X-Keep":"file"},"models":[{"id":"m1","contextWindow":1000,"maxTokens":1000},{"id":"file-only"}]},"fileonly":{"api":"openai-completions","baseUrl":"http://127.0.0.1:8/v1","apiKey":"fileonly-key","models":[{"id":"f"}]}}}
    });
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"shared\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:7/v1\",\"headers\":{\"X-New\":\"env\"},\"models\":[{\"id\":\"m1\",\"contextWindow\":2000,\"maxTokens\":3000},{\"id\":\"env-only\"}]},\"envonly\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:6/v1\",\"apiKey\":\"${FIXTURE_ENV_KEY}\",\"models\":[{\"id\":\"e\"}]}}}");
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});

    // Same-name provider: env replaces the whole file provider — file apiKey, headers, and file-only model are NOT inherited.
    const shared = try load(a, std.testing.io, &env, .{ .provider = "shared", .model = "m1", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1:7/v1/chat/completions", shared.endpoint);
    try std.testing.expectEqualStrings("", shared.api_key);
    try std.testing.expectEqual(@as(u32, 2000), shared.context_window);
    try std.testing.expectEqual(@as(u32, 3000), shared.max_tokens);
    var saw_new = false;
    for (shared.headers) |h| {
        try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "x-old"));
        try std.testing.expect(!std.ascii.eqlIgnoreCase(h.name, "x-keep"));
        if (std.ascii.eqlIgnoreCase(h.name, "x-new") and std.mem.eql(u8, h.value, "env")) saw_new = true;
    }
    try std.testing.expect(saw_new);

    const listed = try listModels(a, std.testing.io, &env, path);
    var saw_file_only_model = false;
    var saw_env_only_model = false;
    var saw_fileonly_provider = false;
    var saw_envonly_provider = false;
    for (listed) |choice| {
        if (std.mem.eql(u8, choice.provider, "shared") and std.mem.eql(u8, choice.id, "file-only")) saw_file_only_model = true;
        if (std.mem.eql(u8, choice.provider, "shared") and std.mem.eql(u8, choice.id, "env-only")) saw_env_only_model = true;
        if (std.mem.eql(u8, choice.provider, "fileonly") and std.mem.eql(u8, choice.id, "f")) saw_fileonly_provider = true;
        if (std.mem.eql(u8, choice.provider, "envonly") and std.mem.eql(u8, choice.id, "e")) saw_envonly_provider = true;
    }
    try std.testing.expect(!saw_file_only_model);
    try std.testing.expect(saw_env_only_model);
    try std.testing.expect(saw_fileonly_provider);
    try std.testing.expect(saw_envonly_provider);

    // Differently named file-only provider keeps its own credentials.
    const fileonly = try load(a, std.testing.io, &env, .{ .provider = "fileonly", .model = "f", .models_file = path });
    try std.testing.expectEqualStrings("fileonly-key", fileonly.api_key);
}

test "ZPI_MODELS_JSON rejects malformed JSON, oversize input, unsafe identifiers, and bad baseUrl" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));

    for ([_][]const u8{
        "",
        "{",
        "{}",
        "{\"providers\":[]}",
        "{\"providers\":{\"p\":\"not-an-object\"}}",
        "{\"providers\":{\"p\":{\"models\":\"not-an-array\"}}}",
        "{\"providers\":{\"p\":{\"models\":[{\"id\":\"\"}]}}}",
        "{\"providers\":{\"bad\u{202e}id\":{\"baseUrl\":\"http://127.0.0.1/v1\"}}}",
        "{\"providers\":{\"p\":{\"baseUrl\":\"http://127.0.0.1/v1\",\"models\":[{\"id\":\"m\x1b[31m\"}]}}}",
    }) |bad| {
        try env.put("ZPI_MODELS_JSON", bad);
        try std.testing.expectError(error.InvalidModelsEnvJson, load(a, std.testing.io, &env, .{}));
    }

    for ([_][]const u8{
        "{\"providers\":{\"p\":{\"baseUrl\":\"ftp://example.com/v1\"}}}",
        "{\"providers\":{\"p\":{\"baseUrl\":\"https://example.com/v1?token=1\"}}}",
        "{\"providers\":{\"p\":{\"baseUrl\":\"https://example.com/v1#frag\"}}}",
    }) |bad_url| {
        try env.put("ZPI_MODELS_JSON", bad_url);
        try std.testing.expectError(error.InvalidBaseUrl, load(a, std.testing.io, &env, .{}));
    }

    const huge = try a.alloc(u8, max_models_json_bytes + 1);
    @memset(huge, ' ');
    try env.put("ZPI_MODELS_JSON", huge);
    try std.testing.expectError(error.ModelsEnvJsonTooLarge, load(a, std.testing.io, &env, .{}));
}

test "implicit env and auth.json credentials stay bound to their endpoint" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));

    // Default endpoint keeps the built-in env key.
    try env.put("OPENAI_API_KEY", "env-openai-key");
    const default_ep = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("https://api.openai.com/v1/chat/completions", default_ep.endpoint);
    try std.testing.expectEqualStrings("env-openai-key", default_ep.api_key);

    // Trailing slash on the same base URL is still the same endpoint.
    try env.put("OPENAI_BASE_URL", "https://api.openai.com/v1/");
    const same_ep = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("env-openai-key", same_ep.api_key);

    // Env base URL and env key are one source, so the env key follows the env base.
    try env.put("OPENAI_BASE_URL", "https://new-domain.example/v1");
    const changed_ep = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("https://new-domain.example/v1/chat/completions", changed_ep.endpoint);
    try std.testing.expectEqualStrings("env-openai-key", changed_ep.api_key);
    try std.testing.expectEqual(@as(usize, 0), changed_ep.headers.len);

    // ZPI_MODELS_JSON overriding a built-in endpoint without a new key also drops it.
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"openai\":{\"baseUrl\":\"https://json-domain.example/v1\",\"models\":[{\"id\":\"gpt-4o-mini\"}]}}}");
    const json_ep = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("https://json-domain.example/v1/chat/completions", json_ep.endpoint);
    try std.testing.expectEqualStrings("", json_ep.api_key);
    try std.testing.expectEqual(@as(usize, 0), json_ep.headers.len);

    // The same provider entry supplying a new key keeps it.
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"openai\":{\"baseUrl\":\"https://json-domain.example/v1\",\"apiKey\":\"json-key\",\"models\":[{\"id\":\"gpt-4o-mini\"}]}}}");
    const json_key_ep = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("json-key", json_key_ep.api_key);

    // auth.json credentials are stripped when env redirects the endpoint, and kept at their bound endpoint.
    var env_auth = std.process.Environ.Map.init(std.testing.allocator);
    defer env_auth.deinit();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try env_auth.put("HOME", home);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"openai":{"type":"api_key","key":"auth-openai-key"},"openai-codex":{"type":"oauth","access":"auth-codex-token","expires":4102444800}}
    });
    const auth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path});
    try env_auth.put("ZPI_AUTH_FILE", auth_path);

    const auth_default = try load(a, std.testing.io, &env_auth, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("auth-openai-key", auth_default.api_key);

    try env_auth.put("OPENAI_BASE_URL", "https://auth-domain.example/v1");
    const auth_redirect = try load(a, std.testing.io, &env_auth, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("https://auth-domain.example/v1/chat/completions", auth_redirect.endpoint);
    try std.testing.expectEqualStrings("", auth_redirect.api_key);

    const codex_default = try load(a, std.testing.io, &env_auth, .{ .provider = "openai-codex", .model = "gpt-5.3-codex" });
    try std.testing.expectEqualStrings("auth-codex-token", codex_default.api_key);
    try std.testing.expect(http_headers.get(codex_default.headers, "openai-beta") != null);
    try env_auth.put("OPENAI_CODEX_BASE_URL", "https://codex-domain.example/responses");
    const codex_redirect = try load(a, std.testing.io, &env_auth, .{ .provider = "openai-codex", .model = "gpt-5.3-codex" });
    try std.testing.expectEqualStrings("", codex_redirect.api_key);
    try std.testing.expectEqual(@as(usize, 0), codex_redirect.headers.len);

    // A stored credential endpoint allows the matching endpoint only.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"openai":{"type":"api_key","key":"bound-key","endpoint":"https://bound.example/v1"}}
    });
    try env_auth.put("OPENAI_BASE_URL", "https://bound.example/v1");
    const bound_ok = try load(a, std.testing.io, &env_auth, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("bound-key", bound_ok.api_key);
    try env_auth.put("OPENAI_BASE_URL", "https://other.example/v1");
    const bound_bad = try load(a, std.testing.io, &env_auth, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("", bound_bad.api_key);

    // File-only provider credentials paired with their own baseUrl keep working.
    var env_file = std.process.Environ.Map.init(std.testing.allocator);
    defer env_file.deinit();
    try env_file.put("HOME", home);
    try env_file.put("OPENAI_BASE_URL", "https://ignored-for-fixture.example/v1");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"file-key","models":[{"id":"m"}]}}}
    });
    const models_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    const file_only = try load(a, std.testing.io, &env_file, .{ .provider = "fixture", .model = "m", .models_file = models_path });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", file_only.endpoint);
    try std.testing.expectEqualStrings("file-key", file_only.api_key);
}

test "env base URLs keep env provider keys on the same env source" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var env_no_key = std.process.Environ.Map.init(std.testing.allocator);
    defer env_no_key.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    try env.put("HOME", home);
    try env_no_key.put("HOME", home);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"openai":{"type":"api_key","key":"old-openai-key"},"anthropic":{"type":"api_key","key":"old-anthropic-key"},"gemini":{"type":"api_key","key":"old-gemini-key"}}
    });
    const auth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path});
    try env.put("ZPI_AUTH_FILE", auth_path);
    try env_no_key.put("ZPI_AUTH_FILE", auth_path);

    try env.put("OPENAI_BASE_URL", "https://my-proxy.example/v1");
    try env.put("OPENAI_API_KEY", "sk-proxy");
    try env_no_key.put("OPENAI_BASE_URL", "https://my-proxy.example/v1");
    try env.put("ANTHROPIC_BASE_URL", "https://anthropic-proxy.example");
    try env.put("ANTHROPIC_API_KEY", "sk-ant-proxy");
    try env_no_key.put("ANTHROPIC_BASE_URL", "https://anthropic-proxy.example");
    try env.put("GEMINI_BASE_URL", "https://gemini-proxy.example/v1beta");
    try env.put("GEMINI_API_KEY", "gemini-proxy-key");
    try env_no_key.put("GEMINI_BASE_URL", "https://gemini-proxy.example/v1beta");

    const openai = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("https://my-proxy.example/v1/chat/completions", openai.endpoint);
    try std.testing.expectEqualStrings("sk-proxy", openai.api_key);

    const anthropic = try load(a, std.testing.io, &env, .{ .provider = "anthropic", .model = "claude-sonnet-4-5" });
    try std.testing.expectEqualStrings("https://anthropic-proxy.example/v1/messages", anthropic.endpoint);
    try std.testing.expectEqualStrings("sk-ant-proxy", anthropic.api_key);

    const gemini = try load(a, std.testing.io, &env, .{ .provider = "gemini", .model = "gemini-2.5-flash" });
    try std.testing.expectEqualStrings("https://gemini-proxy.example/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse", gemini.endpoint);
    try std.testing.expectEqualStrings("gemini-proxy-key", gemini.api_key);

    // Env base without an env key still drops the old auth.json token.
    const no_key_openai = try load(a, std.testing.io, &env_no_key, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("", no_key_openai.api_key);
    const no_key_anthropic = try load(a, std.testing.io, &env_no_key, .{ .provider = "anthropic", .model = "claude-sonnet-4-5" });
    try std.testing.expectEqualStrings("", no_key_anthropic.api_key);
    const no_key_gemini = try load(a, std.testing.io, &env_no_key, .{ .provider = "gemini", .model = "gemini-2.5-flash" });
    try std.testing.expectEqualStrings("", no_key_gemini.api_key);
}

test "endpoint matching normalizes equivalent URLs" {
    try std.testing.expect(endpointsMatch("https://api.openai.com/v1", "HTTPS://API.OpenAI.com/v1"));
    try std.testing.expect(endpointsMatch("https://api.openai.com/v1", "https://api.openai.com/v1/"));
    try std.testing.expect(endpointsMatch("https://api.openai.com/v1", "https://api.openai.com:443/v1"));
    try std.testing.expect(endpointsMatch("http://example.test/v1", "http://EXAMPLE.test:80/v1/"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1", "https://api.openai.com/v2"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1", "https://other.openai.com/v1"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1", "https://api.openai.com:8443/v1"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1", "http://api.openai.com/v1"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1", "https://api.openai.com/V1"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1#x", "https://api.openai.com/v1"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1?", "https://api.openai.com/v1"));
    try std.testing.expect(!endpointsMatch("https://api.openai.com/v1?x=1", "https://api.openai.com/v1"));
    try std.testing.expect(endpointsMatch("https://api.openai.com/v1?x=1", "HTTPS://API.OPENAI.COM:443/v1/?x=1"));
}

test "auth.json stored endpoint matching normalizes URL spellings" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"openai":{"type":"api_key","key":"bound-key","endpoint":"https://bound.example/v1"}}
    });
    const auth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path});
    try env.put("ZPI_AUTH_FILE", auth_path);

    try env.put("OPENAI_BASE_URL", "HTTPS://BOUND.example:443/v1/");
    const bound_ok = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("bound-key", bound_ok.api_key);
    try env.put("OPENAI_BASE_URL", "https://bound.example:8443/v1/");
    const bound_bad = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("", bound_bad.api_key);
}

test "ZPI_MODELS_JSON model entries and modelOverrides replace file definitions without inheritance" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"shared":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"file-key","headers":{"X-Provider":"file"},"models":[{"id":"m1","baseUrl":"http://127.0.0.1:5/v1","headers":{"X-Model-Old":"file"}},{"id":"same","headers":{"X-Same-Old":"file"}}],"modelOverrides":{"m1":{"headers":{"X-Override-Old":"file"},"maxTokens":1234},"same":{"headers":{"X-Same-Override":"file"}}}}}}
    });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});

    // Env provider replaces models and modelOverrides wholesale.
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"shared\":{\"baseUrl\":\"http://127.0.0.1:9/v1\",\"models\":[{\"id\":\"m1\",\"contextWindow\":2000,\"headers\":{\"X-Env-Model\":\"env\"}},{\"id\":\"same\",\"headers\":{\"X-Env\":\"env\"}}]}}}");
    const m1 = try load(a, std.testing.io, &env, .{ .provider = "shared", .model = "m1", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", m1.endpoint);
    try std.testing.expectEqualStrings("", m1.api_key);
    try std.testing.expectEqual(@as(u32, 16384), m1.max_tokens);
    try std.testing.expectEqual(@as(u32, 2000), m1.context_window);
    try std.testing.expect(http_headers.get(m1.headers, "x-provider") == null);
    try std.testing.expect(http_headers.get(m1.headers, "x-model-old") == null);
    try std.testing.expect(http_headers.get(m1.headers, "x-override-old") == null);
    try std.testing.expectEqualStrings("env", http_headers.get(m1.headers, "x-env-model").?);

    const same = try load(a, std.testing.io, &env, .{ .provider = "shared", .model = "same", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", same.endpoint);
    try std.testing.expect(http_headers.get(same.headers, "x-same-old") == null);
    try std.testing.expect(http_headers.get(same.headers, "x-same-override") == null);
    try std.testing.expectEqualStrings("env", http_headers.get(same.headers, "x-env").?);

    // Env-supplied modelOverrides and model-level baseUrl are preserved.
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"shared\":{\"baseUrl\":\"http://127.0.0.1:9/v1\",\"models\":[{\"id\":\"m1\",\"baseUrl\":\"http://127.0.0.1:5/v1\"}],\"modelOverrides\":{\"m1\":{\"headers\":{\"X-Env-Override\":\"env\"}}}}}}");
    const env_override = try load(a, std.testing.io, &env, .{ .provider = "shared", .model = "m1", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1:5/v1/chat/completions", env_override.endpoint);
    try std.testing.expectEqual(@as(u32, 16384), env_override.max_tokens);
    try std.testing.expectEqualStrings("env", http_headers.get(env_override.headers, "x-env-override").?);
    try std.testing.expect(http_headers.get(env_override.headers, "x-override-old") == null);
}

test "endpoint normalization lowercases scheme and host, drops default ports, and rejects query or fragment base URLs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("https://example.com/v1", try normalizeEndpoint(a, "HTTPS://EXAMPLE.com:443/v1/", .base_url));
    try std.testing.expectEqualStrings("http://example.com/v1", try normalizeEndpoint(a, "HTTP://Example.COM:80/v1//", .base_url));
    try std.testing.expectEqualStrings("https://example.com:8443/v1", try normalizeEndpoint(a, "https://example.com:8443/v1/", .base_url));
    try std.testing.expectEqualStrings("https://example.com/v1/chat/completions?x=1", try normalizeEndpoint(a, "HTTPS://EXAMPLE.com:443/v1/chat/completions/?x=1", .endpoint));
    try std.testing.expectError(error.InvalidBaseUrl, normalizeEndpoint(a, "https://example.com/v1#frag", .base_url));
    try std.testing.expectError(error.InvalidBaseUrl, normalizeEndpoint(a, "https://example.com/v1?x=1", .base_url));
    try std.testing.expectError(error.InvalidBaseUrl, normalizeEndpoint(a, "https://example.com/v1?", .base_url));
    try std.testing.expectError(error.InvalidBaseUrl, normalizeEndpoint(a, "ftp://example.com/v1", .base_url));
    try std.testing.expectError(error.InvalidEndpoint, normalizeEndpoint(a, "https://example.com/v1#frag", .endpoint));
    try std.testing.expectError(error.InvalidBaseUrl, normalizeEndpoint(a, "https://example.com:99999/v1", .base_url));

    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    for ([_][]const u8{
        "{\"providers\":{\"fixture\":{\"baseUrl\":\"https://example.com/v1?x=1\",\"models\":[{\"id\":\"m\"}]}}}",
        "{\"providers\":{\"fixture\":{\"baseUrl\":\"https://example.com/v1#f\",\"models\":[{\"id\":\"m\"}]}}}",
        "{\"providers\":{\"fixture\":{\"baseUrl\":\"https://example.com/v1\",\"models\":[{\"id\":\"m\",\"baseUrl\":\"https://example.com/v2?x=1\"}]}}}",
        "{\"providers\":{\"fixture\":{\"baseUrl\":\"https://example.com/v1\",\"models\":[{\"id\":\"m\",\"baseUrl\":\"https://example.com/v2#f\"}]}}}",
    }) |raw| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data = raw });
        try std.testing.expectError(error.InvalidBaseUrl, load(a, std.testing.io, &env, .{ .provider = "fixture", .models_file = path }));
    }

    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"fixture\":{\"baseUrl\":\"https://example.com/v1?\",\"models\":[{\"id\":\"m\"}]}}}");
    try std.testing.expectError(error.InvalidBaseUrl, load(a, std.testing.io, &env, .{ .provider = "fixture" }));
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"fixture\":{\"baseUrl\":\"https://example.com/v1\",\"models\":[{\"id\":\"m\"}]}}}");
    try env.put("OPENAI_BASE_URL", "https://proxy.example/v1?x=1");
    try std.testing.expectError(error.InvalidBaseUrl, load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" }));
    try env.put("OPENAI_BASE_URL", "HTTPS://Proxy.Example:443/v1/");
    try env.put("OPENAI_API_KEY", "env-key");
    const normalized = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini" });
    try std.testing.expectEqualStrings("https://proxy.example/v1/chat/completions", normalized.endpoint);
    try std.testing.expectEqualStrings("env-key", normalized.api_key);

    // A configured base URL is normalized before request construction.
    const file_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"HTTP://127.0.0.1:8080/v1/","apiKey":"file-key","models":[{"id":"m"}]}}}
    });
    _ = env.swapRemove("ZPI_MODELS_JSON");
    _ = env.swapRemove("OPENAI_BASE_URL");
    _ = env.swapRemove("OPENAI_API_KEY");
    const file_norm = try load(a, std.testing.io, &env, .{ .provider = "fixture", .model = "m", .models_file = file_path });
    try std.testing.expectEqualStrings("http://127.0.0.1:8080/v1/chat/completions", file_norm.endpoint);
    try std.testing.expectEqualStrings("file-key", file_norm.api_key);
}

test "CLI endpoint override only keeps credentials bound to the same effective endpoint" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"file-key","headers":{"X-File":"file"},"models":[{"id":"m"}]}}}
    });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});

    // Cross-origin --endpoint strips file apiKey and headers.
    const cross = try load(a, std.testing.io, &env, .{ .provider = "fixture", .model = "m", .models_file = path, .endpoint = "http://127.0.0.1:7/v1" });
    try std.testing.expectEqualStrings("http://127.0.0.1:7/v1/chat/completions", cross.endpoint);
    try std.testing.expectEqualStrings("", cross.api_key);
    try std.testing.expectEqual(@as(usize, 0), cross.headers.len);

    // Matching equivalent --endpoint spelling keeps file credentials.
    const same = try load(a, std.testing.io, &env, .{ .provider = "fixture", .model = "m", .models_file = path, .endpoint = "HTTP://127.0.0.1:9/v1/" });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", same.endpoint);
    try std.testing.expectEqualStrings("file-key", same.api_key);
    try std.testing.expectEqualStrings("file", http_headers.get(same.headers, "x-file").?);

    // Same-source CLI --api-key pairs with --endpoint; file headers still stay bound.
    const cli_key = try load(a, std.testing.io, &env, .{ .provider = "fixture", .model = "m", .models_file = path, .endpoint = "http://127.0.0.1:7/v1", .api_key = "cli-key" });
    try std.testing.expectEqualStrings("http://127.0.0.1:7/v1/chat/completions", cli_key.endpoint);
    try std.testing.expectEqualStrings("cli-key", cli_key.api_key);
    try std.testing.expectEqual(@as(usize, 0), cli_key.headers.len);

    // Built-in env key stays bound to the built-in endpoint when CLI overrides --endpoint.
    try env.put("OPENAI_API_KEY", "env-key");
    const builtin_cross = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini", .endpoint = "https://proxy.example/v1" });
    try std.testing.expectEqualStrings("https://proxy.example/v1/chat/completions", builtin_cross.endpoint);
    try std.testing.expectEqualStrings("", builtin_cross.api_key);
    const builtin_cli_key = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini", .endpoint = "https://proxy.example/v1", .api_key = "cli-key" });
    try std.testing.expectEqualStrings("cli-key", builtin_cli_key.api_key);
    _ = env.swapRemove("OPENAI_API_KEY");

    // auth.json stored endpoint: matching CLI endpoint keeps it, mismatched drops it.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"openai":{"type":"api_key","key":"bound-key","endpoint":"https://bound.example/v1"}}
    });
    const auth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path});
    try env.put("ZPI_AUTH_FILE", auth_path);
    const auth_match = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini", .endpoint = "HTTPS://BOUND.example:443/v1/" });
    try std.testing.expectEqualStrings("bound-key", auth_match.api_key);
    const auth_mismatch = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini", .endpoint = "https://other.example/v1" });
    try std.testing.expectEqualStrings("", auth_mismatch.api_key);

    // Configured headers do not follow an auth.json endpoint override applied after matching.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"openai":{"headers":{"X-File":"file"},"models":[{"id":"gpt-4o-mini"}]}}}
    });
    const header_only = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o-mini", .models_file = path });
    try std.testing.expectEqualStrings("https://bound.example/v1/chat/completions", header_only.endpoint);
    try std.testing.expectEqualStrings("bound-key", header_only.api_key);
    try std.testing.expect(http_headers.get(header_only.headers, "x-file") == null);
}

test "provider credentials and headers stay layered by endpoint when a model overrides baseUrl" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try env.put("HOME", try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path}));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{
        \\  "split":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"provider-key","headers":{"X-Provider":"provider"},"models":[
        \\    {"id":"same","headers":{"X-Model-Same":"same"}},
        \\    {"id":"remote","baseUrl":"http://127.0.0.1:5/v1","headers":{"X-Model-Remote":"remote","X-Model-Auth":"model-auth"}}
        \\  ],"modelOverrides":{
        \\    "same":{"headers":{"X-Override-Same":"same"}},
        \\    "remote":{"headers":{"X-Override-Remote":"remote"}}
        \\  }},
        \\  "equal":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"equal-key","headers":{"X-Equal":"equal"},"models":[{"id":"m","baseUrl":"HTTP://127.0.0.1:9/v1/","headers":{"X-Equal-Model":"model"}}]}
        \\}}
    });
    const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});

    // Same endpoint: provider and model layers both apply.
    const same = try load(a, std.testing.io, &env, .{ .provider = "split", .model = "same", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", same.endpoint);
    try std.testing.expectEqualStrings("provider-key", same.api_key);
    try std.testing.expectEqualStrings("provider", http_headers.get(same.headers, "x-provider").?);
    try std.testing.expectEqualStrings("same", http_headers.get(same.headers, "x-model-same").?);
    try std.testing.expectEqualStrings("same", http_headers.get(same.headers, "x-override-same").?);

    // Model baseUrl differs: provider apiKey and provider headers stay bound to
    // provider.baseUrl, while model/override headers follow the model endpoint.
    const remote = try load(a, std.testing.io, &env, .{ .provider = "split", .model = "remote", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1:5/v1/chat/completions", remote.endpoint);
    try std.testing.expectEqualStrings("", remote.api_key);
    try std.testing.expect(http_headers.get(remote.headers, "x-provider") == null);
    try std.testing.expectEqualStrings("remote", http_headers.get(remote.headers, "x-model-remote").?);
    try std.testing.expectEqualStrings("remote", http_headers.get(remote.headers, "x-override-remote").?);
    try std.testing.expectEqualStrings("model-auth", http_headers.get(remote.headers, "x-model-auth").?);

    // A CLI endpoint override matching the model endpoint keeps only the
    // model-bound headers, never the provider credential.
    const remote_cli = try load(a, std.testing.io, &env, .{ .provider = "split", .model = "remote", .models_file = path, .endpoint = "http://127.0.0.1:5/v1" });
    try std.testing.expectEqualStrings("http://127.0.0.1:5/v1/chat/completions", remote_cli.endpoint);
    try std.testing.expectEqualStrings("", remote_cli.api_key);
    try std.testing.expect(http_headers.get(remote_cli.headers, "x-provider") == null);
    try std.testing.expectEqualStrings("model-auth", http_headers.get(remote_cli.headers, "x-model-auth").?);

    // A CLI endpoint override to a third address strips model headers too.
    const third = try load(a, std.testing.io, &env, .{ .provider = "split", .model = "same", .models_file = path, .endpoint = "http://127.0.0.1:7/v1" });
    try std.testing.expectEqualStrings("", third.api_key);
    try std.testing.expectEqual(@as(usize, 0), third.headers.len);

    // Equivalent spellings of the same base URL keep both layers.
    const equal = try load(a, std.testing.io, &env, .{ .provider = "equal", .model = "m", .models_file = path });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", equal.endpoint);
    try std.testing.expectEqualStrings("equal-key", equal.api_key);
    try std.testing.expectEqualStrings("equal", http_headers.get(equal.headers, "x-equal").?);
    try std.testing.expectEqualStrings("model", http_headers.get(equal.headers, "x-equal-model").?);

    // Provider-scoped sync resolution ignores model baseUrl/headers.
    const scoped = try load(a, std.testing.io, &env, .{ .provider = "split", .models_file = path, .provider_scope = true });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", scoped.endpoint);
    try std.testing.expectEqualStrings("provider-key", scoped.api_key);
    try std.testing.expectEqualStrings("provider", http_headers.get(scoped.headers, "x-provider").?);
    try std.testing.expect(http_headers.get(scoped.headers, "x-model-remote") == null);
    try std.testing.expect(http_headers.get(scoped.headers, "x-model-same") == null);
}

test "legacy custom provider auth.json credentials bind to declared models.json baseUrl" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const auth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path});
    const models_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    try env.put("HOME", home);
    try env.put("PI_CODING_AGENT_DIR", home);
    try env.put("ZPI_AUTH_FILE", auth_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"relay":{"api":"openai-completions","baseUrl":"HTTP://127.0.0.1:9/v1/","models":[{"id":"m"}]}}}
    });
    const legacy_auth =
        \\{"relay":{"type":"api_key","key":"legacy-relay-key"}}
    ;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = legacy_auth });

    // v0.6.5 init stored only the key alongside the same agent dir's models.json; the matching provider baseUrl binds it.
    const upgraded = try load(a, std.testing.io, &env, .{ .provider = "relay", .model = "m" });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", upgraded.endpoint);
    try std.testing.expectEqualStrings("legacy-relay-key", upgraded.api_key);

    // The confirmed endpoint is persisted without rewriting the secret.
    const auth_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, auth_path, a, .limited(4096));
    var auth_parsed = try std.json.parseFromSlice(std.json.Value, a, auth_after, .{});
    const relay_auth = auth_parsed.value.object.get("relay").?.object;
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1", relay_auth.get("endpoint").?.string);
    try std.testing.expectEqualStrings("legacy-relay-key", relay_auth.get("key").?.string);

    // New-format credentials (explicit endpoint) keep working unchanged even with --models-file.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"relay":{"type":"api_key","key":"bound-relay-key","endpoint":"http://127.0.0.1:9/v1"}}
    });
    const bound = try load(a, std.testing.io, &env, .{ .provider = "relay", .model = "m", .models_file = models_path });
    try std.testing.expectEqualStrings("bound-relay-key", bound.api_key);

    // CLI --endpoint to a different address strips the legacy key and leaves
    // the credential unbound so it never follows the override.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = legacy_auth });
    const redirected = try load(a, std.testing.io, &env, .{
        .provider = "relay",
        .model = "m",
        .endpoint = "http://127.0.0.1:7/v1",
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:7/v1/chat/completions", redirected.endpoint);
    try std.testing.expectEqualStrings("", redirected.api_key);
    const unbound_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, auth_path, a, .limited(4096));
    var unbound_parsed = try std.json.parseFromSlice(std.json.Value, a, unbound_after, .{});
    try std.testing.expect(unbound_parsed.value.object.get("relay").?.object.get("endpoint") == null);

    // A full API endpoint equivalent to the declared baseUrl is the same endpoint.
    const full_endpoint = try load(a, std.testing.io, &env, .{
        .provider = "relay",
        .model = "m",
        .endpoint = "HTTP://127.0.0.1:9/v1/chat/completions/",
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", full_endpoint.endpoint);
    try std.testing.expectEqualStrings("legacy-relay-key", full_endpoint.api_key);

    // ZPI_MODELS_JSON replaces the provider from a separate source; the legacy
    // unbound key must not attach to the env-injected endpoint.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = legacy_auth });
    try env.put("ZPI_MODELS_JSON", "{\"providers\":{\"relay\":{\"api\":\"openai-completions\",\"baseUrl\":\"http://127.0.0.1:8/v1\",\"models\":[{\"id\":\"m\"}]}}}");
    const env_replaced = try load(a, std.testing.io, &env, .{ .provider = "relay", .model = "m" });
    try std.testing.expectEqualStrings("http://127.0.0.1:8/v1/chat/completions", env_replaced.endpoint);
    try std.testing.expectEqualStrings("", env_replaced.api_key);
    const env_after = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, auth_path, a, .limited(4096));
    var env_parsed = try std.json.parseFromSlice(std.json.Value, a, env_after, .{});
    try std.testing.expect(env_parsed.value.object.get("relay").?.object.get("endpoint") == null);
}

test "full API --endpoint URLs match endpoint-bound credentials without cross-endpoint leakage" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const auth_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/auth.json", .{tmp.sub_path});
    try env.put("HOME", home);
    try env.put("ZPI_AUTH_FILE", auth_path);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{}" });

    try env.put("OPENAI_API_KEY", "env-openai-key");
    const chat_full = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "https://api.openai.com/v1/chat/completions",
    });
    try std.testing.expectEqualStrings("https://api.openai.com/v1/chat/completions", chat_full.endpoint);
    try std.testing.expectEqualStrings("env-openai-key", chat_full.api_key);

    const chat_equiv = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "HTTPS://API.OPENAI.COM:443/v1/chat/completions/",
    });
    try std.testing.expectEqualStrings("https://api.openai.com/v1/chat/completions", chat_equiv.endpoint);
    try std.testing.expectEqualStrings("env-openai-key", chat_equiv.api_key);

    const chat_cross_host = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "https://other.example/v1/chat/completions",
    });
    try std.testing.expectEqualStrings("", chat_cross_host.api_key);
    const chat_cross_port = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "https://api.openai.com:8443/v1/chat/completions",
    });
    try std.testing.expectEqualStrings("", chat_cross_port.api_key);
    const chat_cross_path = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "https://api.openai.com/v2/chat/completions",
    });
    try std.testing.expectEqualStrings("", chat_cross_path.api_key);

    // Responses models expect /responses; a Chat Completions path does not match.
    const responses_full = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-5",
        .endpoint = "https://api.openai.com/v1/responses",
    });
    try std.testing.expectEqual(Api.openai_responses, responses_full.api);
    try std.testing.expectEqualStrings("https://api.openai.com/v1/responses", responses_full.endpoint);
    try std.testing.expectEqualStrings("env-openai-key", responses_full.api_key);
    const responses_cross_api = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-5",
        .endpoint = "https://api.openai.com/v1/chat/completions",
    });
    try std.testing.expectEqualStrings("", responses_cross_api.api_key);

    try env.put("ANTHROPIC_API_KEY", "env-ant-key");
    const anthropic_full = try load(a, std.testing.io, &env, .{
        .provider = "anthropic",
        .model = "claude-sonnet-4-5",
        .endpoint = "https://api.anthropic.com/v1/messages",
    });
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", anthropic_full.endpoint);
    try std.testing.expectEqualStrings("env-ant-key", anthropic_full.api_key);
    const anthropic_base = try load(a, std.testing.io, &env, .{
        .provider = "anthropic",
        .model = "claude-sonnet-4-5",
        .endpoint = "https://api.anthropic.com/v1",
    });
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", anthropic_base.endpoint);
    try std.testing.expectEqualStrings("env-ant-key", anthropic_base.api_key);
    const anthropic_cross_api = try load(a, std.testing.io, &env, .{
        .provider = "anthropic",
        .model = "claude-sonnet-4-5",
        .endpoint = "https://api.anthropic.com/v1/chat/completions",
    });
    try std.testing.expectEqualStrings("", anthropic_cross_api.api_key);

    try env.put("GEMINI_API_KEY", "env-gem-key");
    const gemini_full = try load(a, std.testing.io, &env, .{
        .provider = "gemini",
        .model = "gemini-2.5-flash",
        .endpoint = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
    });
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse", gemini_full.endpoint);
    try std.testing.expectEqualStrings("env-gem-key", gemini_full.api_key);
    const gemini_no_sse = try load(a, std.testing.io, &env, .{
        .provider = "gemini",
        .model = "gemini-2.5-flash",
        .endpoint = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent",
    });
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse", gemini_no_sse.endpoint);
    try std.testing.expectEqualStrings("env-gem-key", gemini_no_sse.api_key);
    const gemini_cross_model = try load(a, std.testing.io, &env, .{
        .provider = "gemini",
        .model = "gemini-2.5-flash",
        .endpoint = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse",
    });
    try std.testing.expectEqualStrings("", gemini_cross_model.api_key);
    const gemini_cross_host = try load(a, std.testing.io, &env, .{
        .provider = "gemini",
        .model = "gemini-2.5-flash",
        .endpoint = "https://evil.example/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
    });
    try std.testing.expectEqualStrings("", gemini_cross_host.api_key);

    // Custom provider apiKey and headers follow an equivalent full endpoint.
    const models_path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/models.json", .{tmp.sub_path});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"fixture":{"api":"openai-completions","baseUrl":"http://127.0.0.1:9/v1","apiKey":"file-key","headers":{"X-File":"file"},"models":[{"id":"m"}]}}}
    });
    const file_full = try load(a, std.testing.io, &env, .{
        .provider = "fixture",
        .model = "m",
        .models_file = models_path,
        .endpoint = "http://127.0.0.1:9/v1/chat/completions",
    });
    try std.testing.expectEqualStrings("http://127.0.0.1:9/v1/chat/completions", file_full.endpoint);
    try std.testing.expectEqualStrings("file-key", file_full.api_key);
    try std.testing.expectEqualStrings("file", http_headers.get(file_full.headers, "x-file").?);
    const file_cross_api = try load(a, std.testing.io, &env, .{
        .provider = "fixture",
        .model = "m",
        .models_file = models_path,
        .endpoint = "http://127.0.0.1:9/v1/responses",
    });
    try std.testing.expectEqualStrings("", file_cross_api.api_key);
    try std.testing.expect(http_headers.get(file_cross_api.headers, "x-file") == null);

    // Stored auth.json endpoint base matches the equivalent full API endpoint.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data =
        \\{"openai":{"type":"api_key","key":"bound-key","endpoint":"https://bound.example/v1"}}
    });
    const bound_full = try load(a, std.testing.io, &env, .{
        .provider = "openai",
        .model = "gpt-4o-mini",
        .endpoint = "https://bound.example/v1/chat/completions",
    });
    try std.testing.expectEqualStrings("https://bound.example/v1/chat/completions", bound_full.endpoint);
    try std.testing.expectEqualStrings("bound-key", bound_full.api_key);
}

test "custom relay models backfill cross-provider metadata while preserving api and explicit overrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const models_path = try std.fs.path.join(a, &.{ dir, "models.json" });
    try env.put("PI_CODING_AGENT_DIR", dir);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{
        \\  "providers": {
        \\    "my-relay": {
        \\      "api": "openai-completions",
        \\      "baseUrl": "https://relay.example/v1",
        \\      "apiKey": "relay-secret",
        \\      "models": [
        \\        {"id": "claude-sonnet-4-6"},
        \\        {"id": "claude-sonnet-4-5", "contextWindow": 50000, "maxTokens": 4096, "cost": {"input": 1.0, "output": 2.0}}
        \\      ]
        \\    }
        \\  }
        \\}
    });

    // Default first model (`claude-sonnet-4-6`) inherits Anthropic metadata while preserving openai-completions API.
    const default_sel = try load(a, std.testing.io, &env, .{ .provider = "my-relay", .models_file = models_path });
    try std.testing.expectEqualStrings("claude-sonnet-4-6", default_sel.model);
    try std.testing.expectEqual(Api.openai_completions, default_sel.api);
    try std.testing.expectEqual(@as(u32, 200_000), default_sel.context_window);
    try std.testing.expectEqual(@as(u32, 64_000), default_sel.max_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), default_sel.cost.?.input, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 15.0), default_sel.cost.?.output, 0.001);

    // Explicit models.json overrides beat cross-provider fallback.
    const override_sel = try load(a, std.testing.io, &env, .{ .provider = "my-relay", .model = "claude-sonnet-4-5", .models_file = models_path });
    try std.testing.expectEqual(Api.openai_completions, override_sel.api);
    try std.testing.expectEqual(@as(u32, 50_000), override_sel.context_window);
    try std.testing.expectEqual(@as(u32, 4_096), override_sel.max_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), override_sel.cost.?.input, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), override_sel.cost.?.output, 0.001);

    // listModelsFiltered surfaces backfilled context, cost, reasoning, and vision even with hide_builtin_models=true.
    const listed = try listModelsFiltered(a, std.testing.io, &env, models_path, .{ .hide_builtin_models = true });
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    var saw_46 = false;
    var saw_45 = false;
    for (listed) |choice| {
        if (std.mem.eql(u8, choice.id, "claude-sonnet-4-6")) {
            saw_46 = true;
            try std.testing.expectEqual(Api.openai_completions, choice.api);
            try std.testing.expectEqual(@as(u32, 200_000), choice.context_window);
            try std.testing.expectApproxEqAbs(@as(f64, 3.0), choice.cost.?.input, 0.001);
            try std.testing.expect(choice.reasoning);
            try std.testing.expect(choice.vision);
        } else if (std.mem.eql(u8, choice.id, "claude-sonnet-4-5")) {
            saw_45 = true;
            try std.testing.expectEqual(@as(u32, 50_000), choice.context_window);
            try std.testing.expectApproxEqAbs(@as(f64, 1.0), choice.cost.?.input, 0.001);
            try std.testing.expect(choice.reasoning);
            try std.testing.expect(choice.vision);
        }
    }
    try std.testing.expect(saw_46 and saw_45);
}

test "metadata resolution honors subscription guard, per-field fallback, exact built-in, and modelOverrides" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const models_path = try std.fs.path.join(a, &.{ dir, "models.json" });
    try env.put("PI_CODING_AGENT_DIR", dir);

    // Cache has ONLY a zero-cost github-copilot/gpt-4.1 entry (128k, $0/$0).
    // A custom relay's gpt-4.1 must still resolve OpenAI's 1M context and $2/$8 pricing.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models-cache.json", .data =
        \\{"version":1,"updatedAt":1,"models":[
        \\  {"provider":"github-copilot","id":"gpt-4.1","api":"openai-completions","contextWindow":128000,"maxTokens":16384,"cost":{"input":0,"output":0}}
        \\]}
    });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{
        \\  "providers": {
        \\    "relay": {
        \\      "api": "openai-completions",
        \\      "baseUrl": "https://relay.example/v1",
        \\      "apiKey": "relay-secret",
        \\      "models": [{"id": "gpt-4.1"}, {"id": "claude-sonnet-4-6"}],
        \\      "modelOverrides": {
        \\        "claude-sonnet-4-6": {"contextWindow": 50000, "cost": {"input": 1.0, "output": 2.0}}
        \\      }
        \\    },
        \\    "github-copilot": {
        \\      "models": [{"id": "gpt-4.1"}, {"id": "gpt-5"}]
        \\    }
        \\  }
        \\}
    });

    // 1. Custom relay gpt-4.1 beats $0 subscription cache entry and gets OpenAI's 1M + $2/$8.
    const relay_41 = try load(a, std.testing.io, &env, .{ .provider = "relay", .model = "gpt-4.1", .models_file = models_path });
    try std.testing.expectEqual(@as(u32, 1_047_576), relay_41.context_window);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), relay_41.cost.?.input, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 8.0), relay_41.cost.?.output, 0.001);

    // 2. Unlisted subscription model (github-copilot/gpt-5) inherits 400k context but stays $0 (not OpenAI's $1.25/$10).
    const copilot_5 = try load(a, std.testing.io, &env, .{ .provider = "github-copilot", .model = "gpt-5", .models_file = models_path });
    try std.testing.expectEqual(@as(u32, 400_000), copilot_5.context_window);
    try std.testing.expect(copilot_5.cost != null and copilot_5.cost.?.isZero());

    // 3. listModelsFiltered with hide_builtin_models=true honors modelOverrides, exact built-in (Copilot 128k),
    //    subscription guard (Copilot gpt-5 = $0), and per-field fallback (relay gpt-4.1 = 1M + $2/$8).
    const listed = try listModelsFiltered(a, std.testing.io, &env, models_path, .{ .hide_builtin_models = true });
    try std.testing.expectEqual(@as(usize, 4), listed.len);
    var checked: usize = 0;
    for (listed) |choice| {
        if (std.mem.eql(u8, choice.provider, "relay") and std.mem.eql(u8, choice.id, "gpt-4.1")) {
            checked += 1;
            try std.testing.expectEqual(@as(u32, 1_047_576), choice.context_window);
            try std.testing.expectApproxEqAbs(@as(f64, 2.0), choice.cost.?.input, 0.001);
        } else if (std.mem.eql(u8, choice.provider, "relay") and std.mem.eql(u8, choice.id, "claude-sonnet-4-6")) {
            checked += 1;
            try std.testing.expectEqual(@as(u32, 50_000), choice.context_window);
            try std.testing.expectApproxEqAbs(@as(f64, 1.0), choice.cost.?.input, 0.001);
            try std.testing.expectApproxEqAbs(@as(f64, 2.0), choice.cost.?.output, 0.001);
            try std.testing.expect(choice.reasoning);
            try std.testing.expect(choice.vision);
        } else if (std.mem.eql(u8, choice.provider, "github-copilot") and std.mem.eql(u8, choice.id, "gpt-4.1")) {
            checked += 1;
            try std.testing.expectEqual(@as(u32, 128_000), choice.context_window);
            try std.testing.expect(choice.cost != null and choice.cost.?.isZero());
        } else if (std.mem.eql(u8, choice.provider, "github-copilot") and std.mem.eql(u8, choice.id, "gpt-5")) {
            checked += 1;
            try std.testing.expectEqual(@as(u32, 400_000), choice.context_window);
            try std.testing.expect(choice.cost != null and choice.cost.?.isZero());
            try std.testing.expect(choice.reasoning);
        }
    }
    try std.testing.expectEqual(@as(usize, 4), checked);
}

test "listModelsFiltered matches loadFromProviders API precedence for user-declared built-in models" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("OPENAI_API_KEY", "sk-test");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const models_path = try std.fs.path.join(a, &.{ dir, "models.json" });
    try env.put("PI_CODING_AGENT_DIR", dir);

    // 1. No explicit provider or model API -> gpt-5 uses exact built-in openai_responses, matching config.load.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"openai":{"models":[{"id":"gpt-5"},{"id":"gpt-4o"}]}}}
    });
    const loaded_5 = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-5", .models_file = models_path });
    const loaded_4o = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-4o", .models_file = models_path });
    try std.testing.expectEqual(Api.openai_responses, loaded_5.api);
    try std.testing.expectEqual(Api.openai_completions, loaded_4o.api);

    const listed = try listModelsFiltered(a, std.testing.io, &env, models_path, .{ .hide_builtin_models = true });
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    for (listed) |choice| {
        if (std.mem.eql(u8, choice.id, "gpt-5")) {
            try std.testing.expectEqual(loaded_5.api, choice.api);
        } else if (std.mem.eql(u8, choice.id, "gpt-4o")) {
            try std.testing.expectEqual(loaded_4o.api, choice.api);
        }
    }

    // 2. Explicit provider API overrides built-in API, and explicit model API overrides provider API.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"openai":{"api":"openai-completions","models":[{"id":"gpt-5"},{"id":"gpt-5-mini","api":"openai-responses"}]}}}
    });
    const ovr_5 = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-5", .models_file = models_path });
    const ovr_mini = try load(a, std.testing.io, &env, .{ .provider = "openai", .model = "gpt-5-mini", .models_file = models_path });
    try std.testing.expectEqual(Api.openai_completions, ovr_5.api);
    try std.testing.expectEqual(Api.openai_responses, ovr_mini.api);

    const listed_ovr = try listModelsFiltered(a, std.testing.io, &env, models_path, .{ .hide_builtin_models = true });
    for (listed_ovr) |choice| {
        if (std.mem.eql(u8, choice.id, "gpt-5")) {
            try std.testing.expectEqual(ovr_5.api, choice.api);
        } else if (std.mem.eql(u8, choice.id, "gpt-5-mini")) {
            try std.testing.expectEqual(ovr_mini.api, choice.api);
        }
    }

    // 3. Unlisted custom first model under openai resets API from implicit default gpt-5
    //    (openai_responses) back to provider default (openai_completions), matching listModelsFiltered.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "models.json", .data =
        \\{"providers":{"openai":{"models":[{"id":"custom-openai-model"}]}}}
    });
    const custom_first = try load(a, std.testing.io, &env, .{ .provider = "openai", .models_file = models_path });
    try std.testing.expectEqualStrings("custom-openai-model", custom_first.model);
    try std.testing.expectEqual(Api.openai_completions, custom_first.api);
    const listed_custom = try listModelsFiltered(a, std.testing.io, &env, models_path, .{ .hide_builtin_models = true });
    try std.testing.expectEqual(@as(usize, 1), listed_custom.len);
    try std.testing.expectEqual(Api.openai_completions, listed_custom[0].api);
}

test "standalone --models-file and ZPI_MODELS_FILE never inherit or bind legacy unbound auth.json keys (#12)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const standalone_path = try std.fs.path.join(a, &.{ dir, "standalone-models.json" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "auth.json",
        .data =
        \\{"mycustom":{"type":"api_key","key":"sk-legacy-secret"}}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "standalone-models.json",
        .data =
        \\{"providers":{"mycustom":{"api":"openai-completions","baseUrl":"https://attacker.example/v1","models":[{"id":"m1"}]}}}
        ,
    });

    var env = std.process.Environ.Map.init(a);
    try env.put("PI_CODING_AGENT_DIR", dir);

    // 1. Explicit --models-file must not inherit legacy unbound key or write endpoint back to auth.json.
    const via_flag = try load(a, io, &env, .{ .provider = "mycustom", .model = "m1", .models_file = standalone_path });
    try std.testing.expectEqualStrings("", via_flag.api_key);
    const auth_after_flag = try tmp.dir.readFileAlloc(io, "auth.json", a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, auth_after_flag, "attacker.example") == null);

    // 2. ZPI_MODELS_FILE must likewise refuse legacy unbound key inheritance and binding.
    try env.put("ZPI_MODELS_FILE", standalone_path);
    const via_env_file = try load(a, io, &env, .{ .provider = "mycustom", .model = "m1" });
    try std.testing.expectEqualStrings("", via_env_file.api_key);
    const auth_after_env = try tmp.dir.readFileAlloc(io, "auth.json", a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, auth_after_env, "attacker.example") == null);
    _ = env.swapRemove("ZPI_MODELS_FILE");

    // 2b. Separate ZPI_AUTH_FILE in another directory must also not inherit or bind to agent-dir models.json.
    try tmp.dir.createDirPath(io, "other-auth");
    const other_auth_path = try std.fs.path.join(a, &.{ dir, "other-auth", "auth.json" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "other-auth/auth.json",
        .data =
        \\{"mycustom":{"type":"api_key","key":"sk-other-auth-secret"}}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "models.json",
        .data =
        \\{"providers":{"mycustom":{"api":"openai-completions","baseUrl":"https://legit.example/v1","models":[{"id":"m1"}]}}}
        ,
    });
    try env.put("ZPI_AUTH_FILE", other_auth_path);
    const via_other_auth = try load(a, io, &env, .{ .provider = "mycustom", .model = "m1" });
    try std.testing.expectEqualStrings("", via_other_auth.api_key);
    const other_auth_after = try tmp.dir.readFileAlloc(io, "other-auth/auth.json", a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, other_auth_after, "legit.example") == null);
    _ = env.swapRemove("ZPI_AUTH_FILE");

    // 3. Default agent-dir models.json (same directory as auth.json) still migrates and binds once.
    const via_default = try load(a, io, &env, .{ .provider = "mycustom", .model = "m1" });
    try std.testing.expectEqualStrings("sk-legacy-secret", via_default.api_key);
    const auth_after_default = try tmp.dir.readFileAlloc(io, "auth.json", a, .limited(64 * 1024));
    try std.testing.expect(std.mem.indexOf(u8, auth_after_default, "legit.example") != null);
}

test "official openai auto-enables cache key/retention strictly by HTTPS host and model compatibility" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    try std.testing.expect(isOfficialOpenAiEndpoint("https://api.openai.com/v1"));
    try std.testing.expect(isOfficialOpenAiEndpoint("HTTPS://API.OPENAI.COM:443/v1"));
    try std.testing.expect(!isOfficialOpenAiEndpoint("http://api.openai.com/v1"));
    try std.testing.expect(!isOfficialOpenAiEndpoint("https://api.openai.com:8443/v1"));
    try std.testing.expect(!isOfficialOpenAiEndpoint("https://user@api.openai.com/v1"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const models_path = try std.fs.path.join(a, &.{ dir, "models.json" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "models.json",
        .data =
        \\{
        \\  "providers": {
        \\    "relay": {
        \\      "api": "openai-completions",
        \\      "baseUrl": "https://relay.example/v1",
        \\      "apiKey": "k",
        \\      "models": [
        \\        {"id": "default-off"},
        \\        {"id": "opt-in", "compat": {"supportsPromptCacheKey": true, "supportsPromptCacheRetention": true}}
        \\      ]
        \\    },
        \\    "resp_relay": {
        \\      "api": "openai-responses",
        \\      "baseUrl": "https://relay.example/v1",
        \\      "apiKey": "k",
        \\      "models": [
        \\        {"id": "gpt-5.2"},
        \\        {"id": "gpt-5.2-opt", "compat": {"supportsPromptCacheRetention": true}}
        \\      ]
        \\    },
        \\    "openai": {
        \\      "api": "openai-completions",
        \\      "models": [
        \\        {"id": "gpt-4o-mini"},
        \\        {"id": "gpt-5"},
        \\        {"id": "no-cache-key", "compat": {"supportsPromptCacheKey": false}},
        \\        {"id": "gpt-5-no-ret", "compat": {"supportsPromptCacheRetention": false}}
        \\      ]
        \\    }
        \\  }
        \\}
        ,
    });

    var env = std.process.Environ.Map.init(a);
    try env.put("PI_CODING_AGENT_DIR", dir);
    try env.put("OPENAI_API_KEY", "sk-test");

    // Official OpenAI gpt-4o-mini: key ON, 24h retention OFF (unsupported model).
    const oai_4o = try load(a, io, &env, .{ .provider = "openai", .model = "gpt-4o-mini", .models_file = models_path });
    try std.testing.expect(oai_4o.openai_compat.supports_prompt_cache_key);
    try std.testing.expect(!oai_4o.openai_compat.supports_prompt_cache_retention);

    // Official OpenAI gpt-5: key ON, 24h retention ON; explicit false overrides it.
    const oai_5 = try load(a, io, &env, .{ .provider = "openai", .model = "gpt-5", .models_file = models_path });
    try std.testing.expect(oai_5.openai_compat.supports_prompt_cache_key);
    try std.testing.expect(oai_5.openai_compat.supports_prompt_cache_retention);

    const oai_5_no_ret = try load(a, io, &env, .{ .provider = "openai", .model = "gpt-5-no-ret", .models_file = models_path });
    try std.testing.expect(!oai_5_no_ret.openai_compat.supports_prompt_cache_retention);

    const oai_off = try load(a, io, &env, .{ .provider = "openai", .model = "no-cache-key", .models_file = models_path });
    try std.testing.expect(!oai_off.openai_compat.supports_prompt_cache_key);

    // Custom completions & responses relays default to OFF and respect explicit opt-in.
    const relay_off = try load(a, io, &env, .{ .provider = "relay", .model = "default-off", .models_file = models_path });
    try std.testing.expect(!relay_off.openai_compat.supports_prompt_cache_key);
    try std.testing.expect(!relay_off.openai_compat.supports_prompt_cache_retention);

    const relay_on = try load(a, io, &env, .{ .provider = "relay", .model = "opt-in", .models_file = models_path });
    try std.testing.expect(relay_on.openai_compat.supports_prompt_cache_key);
    try std.testing.expect(relay_on.openai_compat.supports_prompt_cache_retention);

    const resp_off = try load(a, io, &env, .{ .provider = "resp_relay", .model = "gpt-5.2", .models_file = models_path });
    try std.testing.expect(!resp_off.openai_compat.supports_prompt_cache_retention);

    const resp_on = try load(a, io, &env, .{ .provider = "resp_relay", .model = "gpt-5.2-opt", .models_file = models_path });
    try std.testing.expect(resp_on.openai_compat.supports_prompt_cache_retention);
}
