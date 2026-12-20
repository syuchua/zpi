//! Native SafeAllocator unit tests for `wasm_core`.
const std = @import("std");
const core = @import("wasm_core.zig");

const CoreSession = core.CoreSession;
const Phase = core.Phase;
const mcpEncodeRequestAlloc = core.mcpEncodeRequestAlloc;
const mcpDecodeResponseAlloc = core.mcpDecodeResponseAlloc;
const mcpHandleRequestAlloc = core.mcpHandleRequestAlloc;
const mcpEncodeToolResultAlloc = core.mcpEncodeToolResultAlloc;

// ---------------------------------------------------------------------------
// Native Unit Tests (run under SafeAllocator in `zig build test`)
// ---------------------------------------------------------------------------

test "wasm_core sans-IO loop with OpenAI SSE, bulky BM25 Context Mode, and built-in context_search" {
    const a = std.testing.allocator;
    const cfg =
        \\{
        \\  "provider": "openai",
        \\  "endpoint": "https://api.example.test/v1/chat/completions",
        \\  "model": "gpt-4.1-mini",
        \\  "api_key": "sk-test",
        \\  "system_prompt": "You are a browser security auditor.",
        \\  "context_mode": { "mode": "on", "threshold_bytes": 1024, "on_threshold_bytes": 1024 },
        \\  "tools": [
        \\    {
        \\      "name": "dom_inspect",
        \\      "description": "Inspect DOM & scripts on current page",
        \\      "parameters": { "type": "object", "properties": { "selector": { "type": "string" } }, "required": ["selector"] }
        \\    }
        \\  ]
        \\}
    ;
    var sess = try CoreSession.createFromJson(a, cfg);
    defer sess.deinit();

    try sess.pushUser("Inspect scripts on this page");

    // Step 1: should emit http_request with encoded OpenAI body including context_search, context_read, dom_inspect.
    const req1 = try sess.stepAlloc();
    defer a.free(req1);
    try std.testing.expect(std.mem.indexOf(u8, req1, "\"action\":\"http_request\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "dom_inspect") != null);
    try std.testing.expect(std.mem.indexOf(u8, req1, "context_search") != null);

    // Feed SSE response emitting a tool call to `dom_inspect`.
    const sse1 =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"dom_inspect\",\"arguments\":\"{\\\"selector\\\":\\\"script\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":25,\"total_tokens\":145,\"prompt_tokens_details\":{\"cached_tokens\":60}}}\n\n" ++
        "data: [DONE]\n\n";
    const ev1 = try sess.feedSseAlloc(sse1);
    defer a.free(ev1);
    try std.testing.expect(std.mem.indexOf(u8, ev1, "\"type\":\"tool_call_end\"") != null);

    const fin1 = try sess.finishStreamAlloc();
    defer a.free(fin1);
    try std.testing.expect(std.mem.indexOf(u8, fin1, "\"phase\":\"needs_tool_results\"") != null);

    const action_tc = try sess.stepAlloc();
    defer a.free(action_tc);
    try std.testing.expect(std.mem.indexOf(u8, action_tc, "\"action\":\"tool_calls\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, action_tc, "\"id\":\"call_1\"") != null);

    // Submit a bulky (>2 KB) tool output with a hidden token in the middle so BM25 Context Mode indexes it!
    var big_out: std.ArrayList(u8) = .empty;
    defer big_out.deinit(a);
    for (0..45) |i| {
        if (i == 22) {
            try big_out.appendSlice(a, "line 22: window.__CYBER_ENDPOINT = '/api/v2/internal/debug_flags';\n");
        } else {
            const line = try a.print("line {d}: normal bundled javascript vendor chunk padding alpha beta gamma\n", .{i});
            defer a.free(line);
            try big_out.appendSlice(a, line);
        }
    }
    var tr_buf = std.Io.Writer.Allocating.init(a);
    defer tr_buf.deinit();
    var tr_json: std.json.Stringify = .{ .writer = &tr_buf.writer };
    try tr_json.beginObject();
    try tr_json.objectField("tool_call_id");
    try tr_json.write("call_1");
    try tr_json.objectField("tool_name");
    try tr_json.write("dom_inspect");
    try tr_json.objectField("output");
    try tr_json.write(big_out.items);
    try tr_json.endObject();

    const tr_res = try sess.submitToolResultAlloc(tr_buf.written());
    defer a.free(tr_res);
    try std.testing.expect(std.mem.indexOf(u8, tr_res, "\"indexed\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, tr_res, "\"phase\":\"needs_request\"") != null);

    // Step 2: request 2 sends compact ctx_1 digest instead of raw 3+ KB dump.
    const req2 = try sess.stepAlloc();
    defer a.free(req2);
    try std.testing.expect(std.mem.indexOf(u8, req2, "ctx_1") != null);

    // Model calls built-in `context_search` -> WASM executes it internally without needing host!
    const sse2 =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"call_ctx\",\"type\":\"function\",\"function\":{\"name\":\"context_search\",\"arguments\":\"{\\\"query\\\":\\\"debug_flags\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev2 = try sess.feedSseAlloc(sse2);
    defer a.free(ev2);
    const fin2 = try sess.finishStreamAlloc();
    defer a.free(fin2);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"auto_executed_context_calls\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"phase\":\"needs_request\"") != null);

    // Step 3: request 3 carries the BM25 search hit (`debug_flags`)!
    const req3 = try sess.stepAlloc();
    defer a.free(req3);
    try std.testing.expect(std.mem.indexOf(u8, req3, "debug_flags") != null);

    // Final assistant text response.
    const sse3 =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"Found /api/v2/internal/debug_flags via BM25.\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev3 = try sess.feedSseAlloc(sse3);
    defer a.free(ev3);
    const fin3 = try sess.finishStreamAlloc();
    defer a.free(fin3);
    try std.testing.expect(std.mem.indexOf(u8, fin3, "\"phase\":\"done\"") != null);

    const done_act = try sess.stepAlloc();
    defer a.free(done_act);
    try std.testing.expect(std.mem.indexOf(u8, done_act, "\"action\":\"done\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_act, "debug_flags") != null);
    try std.testing.expect(std.mem.indexOf(u8, done_act, "\"search_calls\":1") != null);

    // Export full session state (messages + BM25 ctx_1 entry), restore into a brand new session,
    // verify BM25 search still works, then run manual compaction cleanly.
    const exported = try sess.exportStateAlloc();
    defer a.free(exported);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"schema_version\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, exported, "\"context_entries\":[") != null);

    var restored = try CoreSession.createFromJson(a, cfg);
    defer restored.deinit();
    const imp = try restored.importStateAlloc(exported);
    defer a.free(imp);
    try std.testing.expect(std.mem.indexOf(u8, imp, "\"context_entries\":1") != null);

    const bm25_after = try restored.searchContextAlloc("{\"query\":\"debug_flags\"}");
    defer a.free(bm25_after);
    try std.testing.expect(std.mem.indexOf(u8, bm25_after, "debug_flags") != null);

    // Manual compaction on restored session.
    const plan_json = try restored.requestCompactionAlloc("{\"force\":true,\"instructions\":\"Keep endpoint paths\"}");
    defer a.free(plan_json);
    try std.testing.expect(std.mem.indexOf(u8, plan_json, "\"needed\":true") != null);

    const comp_req = try restored.stepAlloc();
    defer a.free(comp_req);
    try std.testing.expect(std.mem.indexOf(u8, comp_req, "\"purpose\":\"compaction\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, comp_req, "Keep endpoint paths") != null);

    const comp_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"## Goal\\nAudit scripts.\\n## Critical Context\\n- /api/v2/internal/debug_flags\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const cev = try restored.feedSseAlloc(comp_sse);
    defer a.free(cev);
    const cfin = try restored.finishStreamAlloc();
    defer a.free(cfin);
    try std.testing.expect(std.mem.indexOf(u8, cfin, "\"compacted\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, cfin, "\"compactions\":1") != null);
}

test "wasm_core sans-IO MCP client codec and dynamic tool registration" {
    const a = std.testing.allocator;

    // 1. Encode initialize request
    const init_env = try mcpEncodeRequestAlloc(a, "{\"method\":\"initialize\",\"id\":1,\"client_name\":\"zpi-playground\"}");
    defer a.free(init_env);
    try std.testing.expect(std.mem.indexOf(u8, init_env, "\"MCP-Protocol-Version\":\"2025-11-25\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, init_env, "zpi-playground") != null);

    // 2. Encode notification (no id)
    const notif_env = try mcpEncodeRequestAlloc(a, "{\"method\":\"notifications/initialized\",\"session_id\":\"sid_42\"}");
    defer a.free(notif_env);
    try std.testing.expect(std.mem.indexOf(u8, notif_env, "\"is_notification\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, notif_env, "\"Mcp-Session-Id\":\"sid_42\"") != null);

    // 3. Decode Streamable HTTP SSE tools/call response with text + image content
    const sse_resp_in =
        \\{"content_type":"text/event-stream","expected_id":9,"kind":"tools_call","body":"event: message\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":50}}\n\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"read ok\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"iVBORw0=\"}],\"isError\":false}}\n\n"}
    ;
    const dec_call = try mcpDecodeResponseAlloc(a, sse_resp_in);
    defer a.free(dec_call);
    try std.testing.expect(std.mem.indexOf(u8, dec_call, "\"ok\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, dec_call, "\"output\":\"read ok\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, dec_call, "\"mime_type\":\"image/png\"") != null);

    // 4. Dynamic registerTools on a live CoreSession (namespaced + replaceable)
    const cfg = "{\"provider\":\"openai\",\"model\":\"gpt-4.1-mini\",\"context_mode\":\"auto\"}";
    var sess = try CoreSession.createFromJson(a, cfg);
    defer sess.deinit();

    const reg1 = try sess.registerToolsAlloc(
        \\{"namespace":"local","tools":[{"name":"read","description":"Read file","inputSchema":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}}]}
    );
    defer a.free(reg1);
    try std.testing.expect(std.mem.indexOf(u8, reg1, "\"exposed_name\":\"mcp__local__read\"") != null);

    // Replace namespace with empty list removes previously registered MCP tools
    const reg2 = try sess.registerToolsAlloc("{\"namespace\":\"local\",\"replace_namespace\":true,\"tools\":[]}");
    defer a.free(reg2);
    try std.testing.expect(std.mem.indexOf(u8, reg2, "\"total_tools\":2") != null); // only context_search + context_read remain
}

test "wasm_core abort, updateConfig, schema auto-rejection, output_schema retry, rewind, and MCP server codec" {
    const a = std.testing.allocator;
    const cfg =
        \\{
        \\  "provider": "openai",
        \\  "model": "gpt-4.1-mini",
        \\  "system_prompt": "Initial prompt",
        \\  "context_mode": "off",
        \\  "output_schema": {
        \\    "type": "object",
        \\    "properties": { "ok": { "type": "boolean" }, "score": { "type": "integer" } },
        \\    "required": ["ok", "score"],
        \\    "additionalProperties": false
        \\  },
        \\  "tools": [
        \\    {
        \\      "name": "lookup",
        \\      "description": "Lookup item by numeric id",
        \\      "parameters": {
        \\        "type": "object",
        \\        "properties": { "id": { "type": "integer" } },
        \\        "required": ["id"],
        \\        "additionalProperties": false
        \\      }
        \\    }
        \\  ]
        \\}
    ;
    var sess = try CoreSession.createFromJson(a, cfg);
    defer sess.deinit();

    // 1. Hot-update config to anthropic and back to openai while preserving system prompt update
    const upd1 = try sess.updateConfigAlloc("{\"provider\":\"anthropic\",\"model\":\"claude-sonnet-4-5\",\"system_prompt\":\"Updated prompt\",\"thinking_level\":\"medium\"}");
    defer a.free(upd1);
    try std.testing.expect(std.mem.indexOf(u8, upd1, "\"provider\":\"anthropic\"") != null);
    const upd2 = try sess.updateConfigAlloc("{\"provider\":\"openai\",\"model\":\"gpt-4.1-mini\",\"thinking_level\":\"off\"}");
    defer a.free(upd2);
    try std.testing.expect(std.mem.indexOf(u8, upd2, "\"provider\":\"openai\"") != null);

    // 2. Abort mid-stream with keep_partial_text=true cleanly resets phase to idle
    try sess.pushUser("Start streaming");
    const r0 = try sess.stepAlloc();
    defer a.free(r0);
    const ev0 = try sess.feedSseAlloc("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Partial answer\"}}]}\n\n");
    defer a.free(ev0);
    const ab0 = try sess.abortAlloc("{\"keep_partial_text\":true}");
    defer a.free(ab0);
    try std.testing.expect(std.mem.indexOf(u8, ab0, "\"kept_text_bytes\":14") != null);
    try std.testing.expect(std.mem.indexOf(u8, ab0, "\"phase\":\"idle\"") != null);

    // Rewind that aborted turn so history is clean again
    const rw = try sess.rewindAlloc("{\"turns\":1}");
    defer a.free(rw);
    try std.testing.expect(std.mem.indexOf(u8, rw, "\"removed_turns\":1") != null);

    // 3. Tool call schema auto-rejection + output_schema retry
    try sess.pushUser("Lookup item and return JSON");
    const r1 = try sess.stepAlloc();
    defer a.free(r1);
    // Model passes wrong type ("abc" instead of integer) -> WASM rejects before host execution!
    const bad_tc_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"tool_calls\":[{\"index\":0,\"id\":\"c_bad\",\"type\":\"function\",\"function\":{\"name\":\"lookup\",\"arguments\":\"{\\\"id\\\":\\\"abc\\\"}\"}}]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev1 = try sess.feedSseAlloc(bad_tc_sse);
    defer a.free(ev1);
    const fin1 = try sess.finishStreamAlloc();
    defer a.free(fin1);
    try std.testing.expect(std.mem.indexOf(u8, fin1, "\"schema_rejected_calls\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin1, "\"phase\":\"needs_request\"") != null);

    // Next step feeds invalid non-JSON assistant response -> triggers automatic output_schema retry!
    const r2 = try sess.stepAlloc();
    defer a.free(r2);
    const bad_out_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"Sorry, not JSON\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev2 = try sess.feedSseAlloc(bad_out_sse);
    defer a.free(ev2);
    const fin2 = try sess.finishStreamAlloc();
    defer a.free(fin2);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"output_schema_valid\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin2, "\"phase\":\"needs_request\"") != null);

    // Retry succeeds with valid fenced JSON matching output_schema
    const r3 = try sess.stepAlloc();
    defer a.free(r3);
    const good_out_sse =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"```json\\n{\\\"ok\\\":true,\\\"score\\\":99}\\n```\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const ev3 = try sess.feedSseAlloc(good_out_sse);
    defer a.free(ev3);
    const fin3 = try sess.finishStreamAlloc();
    defer a.free(fin3);
    try std.testing.expect(std.mem.indexOf(u8, fin3, "\"output_schema_valid\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, fin3, "\"phase\":\"done\"") != null);

    const msgs = try sess.getMessagesAlloc("{\"limit\":10}");
    defer a.free(msgs);
    try std.testing.expect(std.mem.indexOf(u8, msgs, "\"total\":") != null);

    // 4. Sans-I/O MCP Server handler: tools/list + schema-validated tools/call + response encoding
    const tools_spec = "[{\"name\":\"echo\",\"description\":\"Echo text\",\"inputSchema\":{\"type\":\"object\",\"properties\":{\"text\":{\"type\":\"string\"}},\"required\":[\"text\"]}}]";
    const list_in = try a.print("{{\"body\":\"{{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":1,\\\"method\\\":\\\"tools/list\\\"}}\",\"tools\":{s}}}", .{tools_spec});
    defer a.free(list_in);
    const list_out = try mcpHandleRequestAlloc(a, list_in);
    defer a.free(list_out);
    try std.testing.expect(std.mem.indexOf(u8, list_out, "\"kind\":\"response\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, list_out, "echo") != null);

    const bad_call_in = try a.print("{{\"body\":\"{{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":2,\\\"method\\\":\\\"tools/call\\\",\\\"params\\\":{{\\\"name\\\":\\\"echo\\\",\\\"arguments\\\":{{}}}}}}\",\"tools\":{s}}}", .{tools_spec});
    defer a.free(bad_call_in);
    const bad_call_out = try mcpHandleRequestAlloc(a, bad_call_in);
    defer a.free(bad_call_out);
    try std.testing.expect(std.mem.indexOf(u8, bad_call_out, "\"kind\":\"response\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad_call_out, "Invalid arguments") != null);

    const ok_call_in = try a.print("{{\"body\":\"{{\\\"jsonrpc\\\":\\\"2.0\\\",\\\"id\\\":3,\\\"method\\\":\\\"tools/call\\\",\\\"params\\\":{{\\\"name\\\":\\\"echo\\\",\\\"arguments\\\":{{\\\"text\\\":\\\"hi edge\\\"}}}}}}\",\"tools\":{s}}}", .{tools_spec});
    defer a.free(ok_call_in);
    const ok_call_out = try mcpHandleRequestAlloc(a, ok_call_in);
    defer a.free(ok_call_out);
    try std.testing.expect(std.mem.indexOf(u8, ok_call_out, "\"kind\":\"tool_call\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ok_call_out, "\"tool_name\":\"echo\"") != null);

    const enc_tr = try mcpEncodeToolResultAlloc(a, "{\"id\":3,\"output\":\"hi edge\",\"is_error\":false}");
    defer a.free(enc_tr);
    try std.testing.expect(std.mem.indexOf(u8, enc_tr, "\"isError\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, enc_tr, "\"text\":\"hi edge\"") != null);
}
