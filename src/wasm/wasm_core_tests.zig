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

test "wasm_core importStateAlloc rolls back cleanly on OOM with tool calls/results/images and enforces context budget" {
    const a = std.testing.allocator;
    const cfg = "{\"provider\":\"openai\",\"model\":\"gpt-4.1-mini\",\"context_mode\":{\"mode\":\"on\",\"threshold_bytes\":512,\"on_threshold_bytes\":512}}";
    // Valid 1x1 transparent PNG in base64.
    const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";
    const snapshot =
        \\{
        \\  "schema_version": 1,
        \\  "turns": 2,
        \\  "compactions": 0,
        \\  "usage": { "input_tokens": 10, "output_tokens": 5, "total_tokens": 15, "cache_read_tokens": 0, "cache_write_tokens": 0 },
        \\  "messages": [
        \\    { "role": "system", "texts": ["Be concise."] },
        \\    { "role": "user", "texts": ["Hello"], "images": [{ "mime_type": "image/png", "data": "
    ++ png_b64 ++
        \\" }] },
        \\    {
        \\      "role": "assistant",
        \\      "texts": ["Checking context"],
        \\      "thinkings": [{ "text": "plan", "signature": "sig-1", "item_id": "item-1" }],
        \\      "tool_calls": [{ "id": "call_1", "name": "context_search", "arguments": { "query": "run" }, "thought_signature": "tsig-1" }]
        \\    },
        \\    {
        \\      "role": "tool_result",
        \\      "tool_call_id": "call_1",
        \\      "tool_name": "context_search",
        \\      "is_error": false,
        \\      "texts": ["Found match"]
        \\    }
        \\  ],
        \\  "context_entries": [
        \\    {
        \\      "id": "ctx_1",
        \\      "tool_name": "read",
        \\      "hint": "src/demo.py",
        \\      "content": "class Demo:\n    def run(self):\n        return 42\n",
        \\      "content_kind": "python",
        \\      "digest_bytes": 120,
        \\      "is_error": false
        \\    }
        \\  ]
        \\}
    ;

    var fail_idx: usize = 0;
    while (fail_idx < 180) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
        var sess = try CoreSession.createFromJson(fa.allocator(), cfg);
        defer sess.deinit();
        try sess.pushUser("existing message that must stay intact on failed import");

        // Trigger OOM at every allocation point inside importStateAlloc.
        fa.fail_index = fa.alloc_index + fail_idx;
        const res = sess.importStateAlloc(snapshot);
        fa.fail_index = std.math.maxInt(usize);
        if (res) |ok_json| {
            defer fa.allocator().free(ok_json);
            try std.testing.expect(std.mem.indexOf(u8, ok_json, "\"ok\":true") != null);
            break;
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            try std.testing.expectEqual(@as(usize, 1), sess.messages.items.len);
        }
    }

    // R3-9: Importing 129 context entries must be rejected against default max_entries=128 without mutating session.
    var over_json: std.ArrayList(u8) = .empty;
    defer over_json.deinit(a);
    try over_json.appendSlice(a, "{\"schema_version\":1,\"messages\":[],\"context_entries\":[");
    for (0..129) |i| {
        if (i > 0) try over_json.append(a, ',');
        try over_json.print(a, "{{\"id\":\"ctx_{d}\",\"tool_name\":\"read\",\"hint\":\"a.txt\",\"content\":\"hello {d}\",\"digest_bytes\":10,\"is_error\":false}}", .{ i + 1, i });
    }
    try over_json.appendSlice(a, "]}");

    var sess2 = try CoreSession.createFromJson(a, cfg);
    defer sess2.deinit();
    try sess2.pushUser("stay intact");
    try std.testing.expectError(error.ContextBudgetExceeded, sess2.importStateAlloc(over_json.items));
    try std.testing.expectEqual(@as(usize, 1), sess2.messages.items.len);
}

test "wasm_core finishStreamAlloc rolls back cleanly on OOM across built-in context calls, schema rejections, host calls, and compaction" {
    const a = std.testing.allocator;
    const cfg =
        \\{
        \\  "provider": "openai",
        \\  "model": "gpt-4.1-mini",
        \\  "context_mode": { "mode": "on", "threshold_bytes": 512, "on_threshold_bytes": 512 },
        \\  "tools": [
        \\    {
        \\      "name": "echo",
        \\      "description": "Echo text",
        \\      "parameters": { "type": "object", "properties": { "text": { "type": "string" } }, "required": ["text"] }
        \\    }
        \\  ]
        \\}
    ;
    const sse_tools =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"reasoning_content\":\"checking\",\"content\":\"running tools\",\"tool_calls\":[" ++
        "{\"index\":0,\"id\":\"c_ctx\",\"type\":\"function\",\"function\":{\"name\":\"context_search\",\"arguments\":\"{\\\"query\\\":\\\"needle\\\"}\"}}," ++
        "{\"index\":1,\"id\":\"c_bad\",\"type\":\"function\",\"function\":{\"name\":\"echo\",\"arguments\":\"{}\"}}," ++
        "{\"index\":2,\"id\":\"c_ok\",\"type\":\"function\",\"function\":{\"name\":\"echo\",\"arguments\":\"{\\\"text\\\":\\\"hi\\\"}\"}}" ++
        "]}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        "data: [DONE]\n\n";

    var fail_idx: usize = 0;
    while (fail_idx < 220) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
        var sess = try CoreSession.createFromJson(fa.allocator(), cfg);
        defer sess.deinit();
        try sess.store.restoreEntryWithKind("ctx_1", "read", "demo.py", "def f():\n    return 'needle'\n", 20, false, .python);
        try sess.pushUser("search and echo");
        const act = try sess.stepAlloc();
        fa.allocator().free(act);
        const ev = try sess.feedSseAlloc(sse_tools);
        fa.allocator().free(ev);

        fa.fail_index = fa.alloc_index + fail_idx;
        const fin = sess.finishStreamAlloc();
        fa.fail_index = std.math.maxInt(usize);
        if (fin) |ok_json| {
            defer fa.allocator().free(ok_json);
            try std.testing.expect(std.mem.indexOf(u8, ok_json, "\"auto_executed_context_calls\":1") != null);
            try std.testing.expect(std.mem.indexOf(u8, ok_json, "\"schema_rejected_calls\":1") != null);
            try std.testing.expect(std.mem.indexOf(u8, ok_json, "\"pending_host_calls\":1") != null);
            break;
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            // Existing history must remain clean with no partially appended messages or dangling pointers.
            try std.testing.expectEqual(@as(usize, 1), sess.messages.items.len);
        }
    }

    // Also inject OOM across compaction finishStreamAlloc.
    const sse_comp =
        "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"## Summary\\nCompacted\"}}]}\n\n" ++
        "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
        "data: [DONE]\n\n";
    const big_turn =
        "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu " ++
        "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu " ++
        "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu ";
    fail_idx = 0;
    while (fail_idx < 120) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
        var sess = try CoreSession.createFromJson(fa.allocator(), cfg);
        defer sess.deinit();
        sess.compaction_settings.keep_recent_tokens = 1;
        try sess.pushUser(big_turn);
        try sess.pushUser(big_turn);
        try sess.pushUser("latest user prompt");
        const req_c = try sess.requestCompactionAlloc("{\"force\":true}");
        fa.allocator().free(req_c);
        const c_act = try sess.stepAlloc();
        fa.allocator().free(c_act);
        const c_ev = try sess.feedSseAlloc(sse_comp);
        fa.allocator().free(c_ev);

        fa.fail_index = fa.alloc_index + fail_idx;
        const c_fin = sess.finishStreamAlloc();
        fa.fail_index = std.math.maxInt(usize);
        if (c_fin) |ok_json| {
            defer fa.allocator().free(ok_json);
            try std.testing.expect(std.mem.indexOf(u8, ok_json, "\"compacted\":true") != null);
            break;
        } else |err| {
            try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
            try std.testing.expectEqual(@as(usize, 3), sess.messages.items.len);
            // R4-2: After compaction OOM, pending_compaction MUST be cleared and phase restored to .idle
            // so the next ordinary user turn is NOT treated as a compaction summary.
            try std.testing.expect(sess.pending_compaction == null);
            try std.testing.expectEqual(Phase.idle, sess.phase);

            try sess.pushUser("follow-up normal prompt");
            const follow_act = try sess.stepAlloc();
            fa.allocator().free(follow_act);
            const follow_ev = try sess.feedSseAlloc(
                "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"normal reply\"}}]}\n\n" ++
                    "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                    "data: [DONE]\n\n",
            );
            fa.allocator().free(follow_ev);
            const follow_fin = try sess.finishStreamAlloc();
            defer fa.allocator().free(follow_fin);
            try std.testing.expect(std.mem.indexOf(u8, follow_fin, "\"compacted\":true") == null);
            try std.testing.expectEqual(@as(usize, 5), sess.messages.items.len);
        }
    }

    // R4-2: Incomplete manual compaction stream MUST clear pending_compaction and phase so next turn succeeds normally.
    {
        var sess = try CoreSession.createFromJson(a, cfg);
        defer sess.deinit();
        sess.compaction_settings.enabled = false;
        sess.compaction_settings.keep_recent_tokens = 1;
        try sess.pushUser(big_turn);
        try sess.pushUser(big_turn);
        try sess.pushUser("keep me");
        const rc = try sess.requestCompactionAlloc("{\"force\":true}");
        a.free(rc);
        const ca = try sess.stepAlloc();
        a.free(ca);
        const partial = try sess.feedSseAlloc("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"half\"}}]}\n\n");
        a.free(partial);
        try std.testing.expectError(error.IncompleteStream, sess.finishStreamAlloc());
        try std.testing.expect(sess.pending_compaction == null);
        const idle_step = try sess.stepAlloc();
        defer a.free(idle_step);
        try std.testing.expect(std.mem.indexOf(u8, idle_step, "\"action\":\"idle\"") != null);

        try sess.pushUser("normal prompt after incomplete compaction");
        const na = try sess.stepAlloc();
        a.free(na);
        const nev = try sess.feedSseAlloc(
            "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"ordinary answer\"}}]}\n\n" ++
                "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" ++
                "data: [DONE]\n\n",
        );
        a.free(nev);
        const nfin = try sess.finishStreamAlloc();
        defer a.free(nfin);
        try std.testing.expect(std.mem.indexOf(u8, nfin, "\"compacted\":true") == null);
        try std.testing.expectEqual(@as(usize, 5), sess.messages.items.len);
    }

    // Pre-existing P1: submitToolResultAlloc OOM & invalid-image safety (zero leaks, zero double-frees).
    {
        const png_b64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=";
        const valid_tr =
            \\{"tool_call_id":"c_ok","tool_name":"echo","output":"hello tool output","hint":"out.txt","is_error":false,"images":[{"mime_type":"image/png","data":"
        ++ png_b64 ++
            \\"}]}
        ;
        const bad_img_tr =
            \\{"tool_call_id":"c_ok","tool_name":"echo","output":"hello tool output","hint":"out.txt","is_error":false,"images":[{"mime_type":"image/png","data":"!!!not-base64!!!"}]}
        ;
        var sess_bad = try CoreSession.createFromJson(a, cfg);
        defer sess_bad.deinit();
        try std.testing.expectError(error.InvalidImageBase64, sess_bad.submitToolResultAlloc(bad_img_tr));
        try std.testing.expectEqual(@as(usize, 0), sess_bad.messages.items.len);

        fail_idx = 0;
        while (fail_idx < 120) : (fail_idx += 1) {
            var fa = std.testing.FailingAllocator.init(a, .{ .fail_index = std.math.maxInt(usize) });
            var sess = try CoreSession.createFromJson(fa.allocator(), cfg);
            defer sess.deinit();
            fa.fail_index = fa.alloc_index + fail_idx;
            const tr_res = sess.submitToolResultAlloc(valid_tr);
            fa.fail_index = std.math.maxInt(usize);
            if (tr_res) |ok_json| {
                defer fa.allocator().free(ok_json);
                try std.testing.expect(std.mem.indexOf(u8, ok_json, "\"stored_bytes\":") != null);
                try std.testing.expectEqual(@as(usize, 1), sess.messages.items.len);
                break;
            } else |err| {
                try std.testing.expect(err == error.OutOfMemory or err == error.WriteFailed);
                try std.testing.expectEqual(@as(usize, 0), sess.messages.items.len);
            }
        }
    }
}

test "wasm core sorts outbound tools deterministically and honors prompt_cache & batch_step updates" {
    const a = std.testing.allocator;
    const cfg =
        \\{
        \\  "provider": "openai",
        \\  "endpoint": "https://api.openai.com/v1/chat/completions",
        \\  "model": "gpt-5",
        \\  "api_key": "k",
        \\  "context_mode": "off",
        \\  "batch_step": 12,
        \\  "compat": { "supports_prompt_cache_key": true, "supports_prompt_cache_retention": true },
        \\  "prompt_cache": { "enabled": true, "key": "wasm-k1", "retention": "24h" },
        \\  "tools": [
        \\    { "name": "zeta", "description": "z", "parameters": { "type": "object", "properties": {} } },
        \\    { "name": "alpha", "description": "a", "parameters": { "type": "object", "properties": {} } }
        \\  ]
        \\}
    ;
    var sess = try CoreSession.createFromJson(a, cfg);
    defer sess.deinit();
    try std.testing.expectEqual(@as(usize, 12), sess.mask_policy.batch_step);

    try sess.pushUser("hello");
    const req1 = try sess.stepAlloc();
    defer a.free(req1);
    var p1 = try std.json.parseFromSlice(std.json.Value, a, req1, .{});
    defer p1.deinit();
    const body1 = p1.value.object.get("body").?.string;
    var b1 = try std.json.parseFromSlice(std.json.Value, a, body1, .{});
    defer b1.deinit();
    try std.testing.expectEqualStrings("wasm-k1", b1.value.object.get("prompt_cache_key").?.string);
    try std.testing.expectEqualStrings("24h", b1.value.object.get("prompt_cache_retention").?.string);
    const wire_tools = b1.value.object.get("tools").?.array.items;
    try std.testing.expectEqualStrings("alpha", wire_tools[0].object.get("function").?.object.get("name").?.string);
    try std.testing.expectEqualStrings("zeta", wire_tools[1].object.get("function").?.object.get("name").?.string);

    // Abort in-flight stream to return to idle before hot-updating config.
    const ab = try sess.abortAlloc("{}");
    defer a.free(ab);
    const upd = try sess.updateConfigAlloc("{\"batch_step\":4,\"prompt_cache\":{\"enabled\":false}}");
    defer a.free(upd);
    try std.testing.expectEqual(@as(usize, 4), sess.mask_policy.batch_step);
    try std.testing.expect(!sess.prompt_cache);
}
