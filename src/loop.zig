const std = @import("std");
const Db = @import("db.zig").Db;
const lua_vm = @import("lua_vm.zig");
const gemini = @import("gemini.zig");
const harness = @import("harness.zig");
const blobs = @import("blobs.zig");
const util = @import("util.zig");

const max_rounds = 10;
const max_tool_output_bytes = 32 * 1024;

pub const TurnResult = struct {
    text: []const u8,
    sent_count: usize = 0,
    reacted: bool = false,
    asked_question: bool = false,
    usage: gemini.Usage = .{},
    tool_rounds: usize = 0,
    last_seen_event_id: i64 = 0,
};

fn capToolOutput(output: []const u8, arena: std.mem.Allocator) ![]const u8 {
    if (output.len <= max_tool_output_bytes) return output;
    const prefix = util.trimUtf8(output, max_tool_output_bytes);
    return try std.fmt.allocPrint(
        arena,
        "{s}\n... [truncated {d} bytes by Ring 0]",
        .{ prefix, output.len - prefix.len },
    );
}

pub fn recoverIfCrashed(db: *Db, agent_id: []const u8, arena: std.mem.Allocator) !bool {
    const last_kind = (try db.lastEventKind(agent_id, arena)) orelse return false;
    if (!std.mem.eql(u8, last_kind, "tool_call")) return false;

    _ = try db.appendMessage(
        agent_id,
        "tool_result",
        "tool",
        "interrupted during execution; state unknown",
    );
    std.debug.print("[ring0] Recovered from crash during tool execution (marked state unknown).\n", .{});
    return true;
}

fn runLuaBuild(
    io: std.Io,
    agent_id: []const u8,
    host_ctx: *lua_vm.HostCtx,
    messages: []const lua_vm.Message,
    arena: std.mem.Allocator,
) !lua_vm.BuildResult {
    const system_md = try harness.readRawFile(io, agent_id, "system.md", arena);
    const context_lua = try harness.readRawFile(io, agent_id, "context.lua", arena);

    var vm = try lua_vm.Sandbox.init(host_ctx);
    defer vm.deinit();

    const built = try vm.runBuild(context_lua, .{
        .system_md = system_md,
        .messages = messages,
    }, arena);
    return built.value;
}

fn buildContext(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    host_ctx: *lua_vm.HostCtx,
    messages: []const lua_vm.Message,
    safe_mode: bool,
    arena: std.mem.Allocator,
) !lua_vm.BuildResult {
    if (safe_mode) {
        return .{
            .model = "gemini-4-hydrogen",
            .thinking_level = "low",
            .system = "You are Light running in Ring 0 SAFE MODE (Lua harness bypassed). Help the user inspect or fix harness files.",
            .messages = messages,
        };
    }

    return runLuaBuild(io, agent_id, host_ctx, messages, arena) catch |err| {
        std.debug.print("[ring0] context.lua failed ({s}); auto-rolling back to Last-Known-Good...\n", .{@errorName(err)});
        if (try harness.rollbackFile(db, io, agent_id, "context.lua", arena)) {
            return runLuaBuild(io, agent_id, host_ctx, messages, arena) catch |retry_err| {
                std.debug.print("[ring0] LKG retry also failed ({s}); using fallback mode for this turn.\n", .{@errorName(retry_err)});
                return .{
                    .model = "gemini-4-hydrogen",
                    .thinking_level = "low",
                    .system = "You are Light running in automatic Ring 0 fallback mode because context.lua failed.",
                    .messages = messages,
                };
            };
        }
        return err;
    };
}

const LoadedTools = struct {
    code: []const u8 = "",
    decls: []const gemini.ToolDecl = &.{},
};

fn loadCustomTools(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    host_ctx: *lua_vm.HostCtx,
    safe_mode: bool,
    arena: std.mem.Allocator,
) !LoadedTools {
    if (safe_mode) return .{};

    const code = harness.readRawFile(io, agent_id, "tools.lua", arena) catch return .{};
    var vm = try lua_vm.Sandbox.init(host_ctx);
    defer vm.deinit();

    const decls = vm.loadTools(code, arena) catch |err| {
        std.debug.print("[ring0] tools.lua failed ({s}); auto-rolling back to LKG...\n", .{@errorName(err)});
        if (try harness.rollbackFile(db, io, agent_id, "tools.lua", arena)) {
            const lkg_code = harness.readRawFile(io, agent_id, "tools.lua", arena) catch return .{};
            var retry_vm = try lua_vm.Sandbox.init(host_ctx);
            defer retry_vm.deinit();
            const retry_decls = retry_vm.loadTools(lkg_code, arena) catch return .{};
            return .{ .code = lkg_code, .decls = retry_decls };
        }
        return .{};
    };
    return .{ .code = code, .decls = decls };
}

const BeforeTurnState = struct {
    agent_id: []const u8,
    messages_count: usize,
    user_text: []const u8,
};

const AfterTurnState = struct {
    agent_id: []const u8,
    messages_count: usize,
    user_text: []const u8,
    reply_text: []const u8,
    usage: gemini.Usage,
    tool_rounds: usize,
};

fn runHookSafe(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    host_ctx: *lua_vm.HostCtx,
    fn_name: [*:0]const u8,
    state: anytype,
    safe_mode: bool,
    arena: std.mem.Allocator,
) void {
    if (safe_mode) return;
    const code = harness.readRawFile(io, agent_id, "hooks.lua", arena) catch return;

    var vm = lua_vm.Sandbox.init(host_ctx) catch return;
    defer vm.deinit();

    vm.runHook(code, fn_name, state, arena) catch |err| {
        std.debug.print("[ring0] hooks.lua ({s}) failed ({s}); auto-rolling back to LKG...\n", .{ fn_name, @errorName(err) });
        _ = harness.rollbackFile(db, io, agent_id, "hooks.lua", arena) catch {};
    };
}

fn runTurnOnce(
    db: *Db,
    client: *std.http.Client,
    io: std.Io,
    api_key: []const u8,
    agent_id: []const u8,
    safe_mode: bool,
    notify: ?harness.NotifyHook,
    phase_hook: ?gemini.PhaseHook,
    wake_hook: ?lua_vm.WakeHook,
    had_side_effects: *bool,
    arena: std.mem.Allocator,
) !TurnResult {
    const turn_start = std.Io.Clock.awake.now(io);
    var host_ctx = lua_vm.HostCtx{
        .db = db,
        .io = io,
        .client = client,
        .api_key = api_key,
        .wake_hook = wake_hook,
        .notify_hook = notify,
        .arena = arena,
        .agent_id = agent_id,
    };

    var last_seen_inbound_id = try db.latestInboundEventId(agent_id);
    const messages = try db.loadMessages(agent_id, arena);
    const user_text: []const u8 = if (messages.len > 0) messages[messages.len - 1].text else "";

    runHookSafe(db, io, agent_id, &host_ctx, "before_turn", BeforeTurnState{
        .agent_id = agent_id,
        .messages_count = messages.len,
        .user_text = user_text,
    }, safe_mode, arena);

    const ctx = try buildContext(db, io, agent_id, &host_ctx, messages, safe_mode, arena);
    const full_system = try std.fmt.allocPrint(
        arena,
        "{s}\n\n---\n\n{s}",
        .{ harness.kernel_reference, ctx.system },
    );
    const custom = try loadCustomTools(db, io, agent_id, &host_ctx, safe_mode, arena);

    // Merge Ring 0 immutable core tools + Ring 1 custom Lua tools (Ring 0 always wins on collisions!)
    var all_tools: std.ArrayList(gemini.ToolDecl) = .empty;
    try all_tools.appendSlice(arena, &harness.core_tools);
    for (custom.decls) |t| {
        if (!harness.isCoreTool(t.name)) {
            try all_tools.append(arena, t);
        }
    }

    const MediaResultRef = struct {
        step_index: usize,
        call_id: []const u8,
        name: []const u8,
        summary: []const u8,
    };

    var steps = try gemini.buildMessageSteps(ctx.messages, arena);
    var total_usage: gemini.Usage = .{};
    var promoted_lkg = false;
    var sent_texts: std.ArrayList([]const u8) = .empty;
    var did_react = false;
    var asked_question = false;
    var last_media_results: std.ArrayList(MediaResultRef) = .empty;

    var round: usize = 0;
    while (round < max_rounds) : (round += 1) {
        if (phase_hook) |h| h.set(.working);
        var err_detail: []const u8 = "";
        const reply = gemini.call(client, io, api_key, .{
            .model = ctx.model,
            .thinking_level = ctx.thinking_level,
            .system = full_system,
            .steps = steps.items,
            .tools = all_tools.items,
            .phase_hook = phase_hook,
            .error_detail = &err_detail,
        }, arena) catch |err| {
            // If Gemini rejected a multimodal tool result (400/413/422) mid-turn, strip the
            // offending blob(s) and feed Gemini's exact error back to the agent as a tool error
            // so it can adapt (chunk, resize, warn the user, or update tools.lua) without crashing!
            if (err == error.GeminiBadRequest and round > 0 and last_media_results.items.len > 0) {
                const detail_txt = if (err_detail.len > 0) err_detail else "Bad request / payload rejected by Gemini";
                for (last_media_results.items) |mref| {
                    const feedback = try std.fmt.allocPrint(
                        arena,
                        "Gemini rejected the attached file(s) in this tool result: {s}\nAttached: {s}\nYou can inspect the file differently (e.g. read smaller slices, ask the user for a smaller/lower-res version, or update tools.lua to add size/format checks).",
                        .{ detail_txt, mref.summary },
                    );
                    _ = db.appendMessage(agent_id, "tool_result", "tool", feedback) catch {};
                    steps.items[mref.step_index] = try gemini.makeFunctionResultStep(
                        mref.call_id,
                        mref.name,
                        feedback,
                        true,
                        arena,
                    );
                }
                last_media_results.clearRetainingCapacity();
                continue;
            }
            return err;
        };
        last_media_results.clearRetainingCapacity();

        total_usage.total_input_tokens += reply.usage.total_input_tokens;
        total_usage.total_cached_tokens += reply.usage.total_cached_tokens;
        total_usage.total_output_tokens += reply.usage.total_output_tokens;

        if (!safe_mode and !promoted_lkg) {
            for (harness.managed_files) |file| {
                try db.markLatestLkg(agent_id, file);
            }
            promoted_lkg = true;
        }

        if (reply.tool_calls.len == 0) {
            const emitted_any = sent_texts.items.len > 0 or did_react or asked_question;

            // Safe Mode fallback: if the model forgot to use `send_message`, still surface plain text.
            if (safe_mode and !emitted_any and reply.text.len > 0) {
                _ = try db.appendChatMessage(agent_id, "model_msg", "model", reply.text, null, "");
                if (notify) |n| n.notify();
                try sent_texts.append(arena, reply.text);
            }

            // Otherwise, ending with no user-visible tool call is a valid silent sleep.
            if (sent_texts.items.len == 0 and !did_react and !asked_question) {
                _ = try db.appendMessage(agent_id, "agent_sleep", "system", "went back to sleep");
            }

            const joined = if (sent_texts.items.len > 0)
                try std.mem.join(arena, "\n", sent_texts.items)
            else
                "";

            const duration_ms = turn_start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
            const cache_hit_pct: f64 = if (total_usage.total_input_tokens > 0)
                @as(f64, @floatFromInt(total_usage.total_cached_tokens)) * 100.0 /
                    @as(f64, @floatFromInt(total_usage.total_input_tokens))
            else
                0.0;
            const usage_json = std.json.Stringify.valueAlloc(arena, .{
                .model = ctx.model,
                .thinking_level = ctx.thinking_level,
                .rounds = round + 1,
                .tool_rounds = round,
                .duration_ms = duration_ms,
                .input_tokens = total_usage.total_input_tokens,
                .cached_tokens = total_usage.total_cached_tokens,
                .output_tokens = total_usage.total_output_tokens,
                .cache_hit_pct = @round(cache_hit_pct * 10.0) / 10.0,
                .sent_count = sent_texts.items.len,
                .reacted = did_react,
                .asked_question = asked_question,
            }, .{}) catch "";
            if (usage_json.len > 0) {
                _ = db.appendMessage(agent_id, "turn_usage", "system", usage_json) catch {};
            }

            runHookSafe(db, io, agent_id, &host_ctx, "after_turn", AfterTurnState{
                .agent_id = agent_id,
                .messages_count = messages.len + sent_texts.items.len,
                .user_text = user_text,
                .reply_text = joined,
                .usage = total_usage,
                .tool_rounds = round,
            }, safe_mode, arena);

            return .{
                .text = joined,
                .sent_count = sent_texts.items.len,
                .reacted = did_react,
                .asked_question = asked_question,
                .usage = total_usage,
                .tool_rounds = round,
                .last_seen_event_id = last_seen_inbound_id,
            };
        }

        try steps.appendSlice(arena, reply.new_steps);

        for (reply.tool_calls) |tc| {
            had_side_effects.* = true;
            const call_json = try std.json.Stringify.valueAlloc(arena, .{
                .id = tc.id,
                .name = tc.name,
                .arguments = tc.arguments,
            }, .{});
            _ = try db.appendMessage(agent_id, "tool_call", "model", call_json);

            std.debug.print("  [tool] {s}\n", .{tc.name});
            var outcome: harness.ToolOutcome = undefined;
            var attached_blob_ids: []const []const u8 = &.{};
            if (harness.isCoreTool(tc.name)) {
                outcome = try harness.executeCoreTool(db, io, agent_id, tc, notify, arena);
            } else {
                var tool_vm = try lua_vm.Sandbox.init(&host_ctx);
                defer tool_vm.deinit();
                const res = try tool_vm.runTool(custom.code, tc.name, tc.arguments, arena);
                outcome = .{ .output = res.output, .is_error = res.is_error };
                attached_blob_ids = res.blobs;
            }

            if (outcome.sent_text) |txt| {
                try sent_texts.append(arena, txt);
            }
            if (outcome.did_react) {
                did_react = true;
            }
            if (outcome.asked_question) {
                asked_question = true;
            }

            var output_buf: std.ArrayList(u8) = .empty;
            try output_buf.appendSlice(arena, try capToolOutput(outcome.output, arena));
            var is_err = outcome.is_error;

            var media_parts: std.ArrayList(gemini.MediaPart) = .empty;
            var media_summary: std.ArrayList(u8) = .empty;
            for (attached_blob_ids) |bid| {
                const up = try gemini.ensureFileUploaded(client, io, db, api_key, bid, arena);
                switch (up) {
                    .ok => |mp| {
                        try media_parts.append(arena, mp);
                        if (try db.getBlob(bid, arena)) |meta| {
                            if (media_summary.items.len > 0) try media_summary.appendSlice(arena, ", ");
                            const sz = try blobs.formatSize(meta.size, arena);
                            try media_summary.appendSlice(arena, try std.fmt.allocPrint(
                                arena,
                                "{s} ({s}, {s}, blob:{s})",
                                .{ meta.name, meta.mime, sz, meta.blob_id },
                            ));
                        }
                    },
                    .err => |err_msg| {
                        is_err = true;
                        if (output_buf.items.len > 0) try output_buf.append(arena, '\n');
                        try output_buf.appendSlice(arena, err_msg);
                    },
                }
            }

            const final_output = try output_buf.toOwnedSlice(arena);
            _ = try db.appendMessage(agent_id, "tool_result", "tool", final_output);
            const result_step = try gemini.makeFunctionResultStepWithMedia(
                tc.id,
                tc.name,
                final_output,
                is_err,
                media_parts.items,
                arena,
            );
            const step_idx = steps.items.len;
            try steps.append(arena, result_step);
            if (media_parts.items.len > 0) {
                try last_media_results.append(arena, .{
                    .step_index = step_idx,
                    .call_id = tc.id,
                    .name = tc.name,
                    .summary = try media_summary.toOwnedSlice(arena),
                });
            }
        }

        // Mid-turn steering: if the user or another agent sent new messages while tools ran,
        // inject them straight into the next round so the agent adapts immediately!
        const newest_inbound = try db.latestInboundEventId(agent_id);
        if (newest_inbound > last_seen_inbound_id) {
            const steered = try db.loadMessagesAfterId(agent_id, last_seen_inbound_id, arena);
            var user_only: std.ArrayList(lua_vm.Message) = .empty;
            for (steered) |m| {
                if (std.mem.eql(u8, m.role, "user")) {
                    try user_only.append(arena, m);
                }
            }
            if (user_only.items.len > 0) {
                const extra_steps = try gemini.buildMessageSteps(user_only.items, arena);
                try steps.appendSlice(arena, extra_steps.items);
                std.debug.print("  [steer] injected {d} new message(s) mid-turn\n", .{user_only.items.len});
            }
            last_seen_inbound_id = newest_inbound;
        }
    }

    return error.MaxToolRoundsExceeded;
}

/// Runs a full turn with crash recovery, automatic LKG rollback on Gemini 400 BadRequest,
/// and durable `turn_error` audit logging if all recovery attempts fail.
pub fn runTurn(
    db: *Db,
    client: *std.http.Client,
    io: std.Io,
    api_key: []const u8,
    agent_id: []const u8,
    safe_mode: bool,
    notify: ?harness.NotifyHook,
    phase_hook: ?gemini.PhaseHook,
    wake_hook: ?lua_vm.WakeHook,
    arena: std.mem.Allocator,
) !TurnResult {
    _ = try recoverIfCrashed(db, agent_id, arena);

    var had_side_effects = false;
    return runTurnOnce(db, client, io, api_key, agent_id, safe_mode, notify, phase_hook, wake_hook, &had_side_effects, arena) catch |err| {
        if (err == error.GeminiBadRequest and !safe_mode and !had_side_effects) {
            std.debug.print("[ring0] Gemini 400 BadRequest; rolling back context.lua/tools.lua to LKG and retrying...\n", .{});
            _ = harness.rollbackFile(db, io, agent_id, "context.lua", arena) catch false;
            _ = harness.rollbackFile(db, io, agent_id, "tools.lua", arena) catch false;

            var retry_side_effects = false;
            return runTurnOnce(db, client, io, api_key, agent_id, false, notify, phase_hook, wake_hook, &retry_side_effects, arena) catch |retry_err| {
                if (retry_err == error.GeminiBadRequest and !retry_side_effects) {
                    std.debug.print("[ring0] LKG retry also hit 400; retrying in Ring 0 safe fallback...\n", .{});
                    var fb_side_effects = false;
                    return runTurnOnce(db, client, io, api_key, agent_id, true, notify, phase_hook, wake_hook, &fb_side_effects, arena) catch |fb_err| {
                        logTurnError(db, agent_id, fb_err, arena);
                        return fb_err;
                    };
                }
                logTurnError(db, agent_id, retry_err, arena);
                return retry_err;
            };
        }
        logTurnError(db, agent_id, err, arena);
        return err;
    };
}

pub fn friendlyError(err: anyerror) []const u8 {
    return switch (err) {
        error.GeminiRateLimited => "Gemini rate limit reached after retries. Try again in a moment.",
        error.GeminiServerError => "Gemini is temporarily unavailable after retries.",
        error.GeminiNetworkError => "Network error reaching Gemini after retries.",
        error.GeminiAuthError => "Gemini authentication failed. Check GEMINI_API_KEY.",
        error.GeminiBadRequest => "Gemini rejected the request even after LKG rollback. Check /inspect.",
        error.MaxToolRoundsExceeded => "Agent reached the maximum tool rounds for this turn.",
        else => @errorName(err),
    };
}

fn logTurnError(db: *Db, agent_id: []const u8, err: anyerror, _: std.mem.Allocator) void {
    _ = db.appendMessage(agent_id, "turn_error", "system", friendlyError(err)) catch {};
}
