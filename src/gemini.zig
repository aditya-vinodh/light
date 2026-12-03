const std = @import("std");
const lua_vm = @import("lua_vm.zig");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const blobs = @import("blobs.zig");
const util = @import("util.zig");

const endpoint = "https://generativelanguage.googleapis.com/v1beta/interactions";
const files_upload_endpoint = "https://generativelanguage.googleapis.com/upload/v1beta/files";
const files_base_endpoint = "https://generativelanguage.googleapis.com/v1beta/";

pub const MediaPart = struct {
    content_type: []const u8, // "image" | "audio" | "video" | "document"
    uri: []const u8,
    mime_type: []const u8,
};

pub const Usage = struct {
    total_input_tokens: i64 = 0,
    total_cached_tokens: i64 = 0,
    total_output_tokens: i64 = 0,
};

pub const ToolDecl = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema string for `parameters`, e.g. `{"type":"object","properties":{...}}`
    parameters_json: []const u8,
};

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    arguments: std.json.Value,
};

pub const Phase = enum { working, typing };

pub const PhaseHook = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, Phase) void,

    pub fn set(self: PhaseHook, phase: Phase) void {
        self.func(self.ctx, phase);
    }
};

pub const CallRequest = struct {
    model: []const u8,
    thinking_level: []const u8,
    system: []const u8,
    steps: []const std.json.Value,
    tools: []const ToolDecl = &.{},
    phase_hook: ?PhaseHook = null,
    /// Optional out-parameter populated with Gemini's trimmed error message on 4xx/5xx failures.
    error_detail: ?*[]const u8 = null,
};

pub const Reply = struct {
    text: []const u8,
    tool_calls: []const ToolCall,
    /// Raw steps produced by Gemini in this round (`thought` + `signature`, `function_call`, `model_output`).
    /// Append these verbatim to `steps` before adding `function_result` steps!
    new_steps: []const std.json.Value,
    usage: Usage = .{},
};

// --- Wire types for Gemini Interactions API (Api-Revision: 2026-05-20) ---

const TextPart = struct {
    type: []const u8 = "text",
    text: []const u8,
};

const TextStep = struct {
    type: []const u8,
    content: []const TextPart,
};

const FunctionResultStep = struct {
    type: []const u8 = "function_result",
    call_id: []const u8,
    name: []const u8,
    is_error: bool,
    result: []const TextPart,
};

const WireTool = struct {
    type: []const u8 = "function",
    name: []const u8,
    description: []const u8,
    parameters: std.json.Value,
};

const GenConfig = struct {
    thinking_level: []const u8,
};

const RequestBody = struct {
    model: []const u8,
    system_instruction: []const u8,
    input: []const std.json.Value,
    tools: ?[]const WireTool = null,
    generation_config: GenConfig,
    store: bool = false,
    stream: bool = true,
};

// --- Helpers for building JSON steps ---

fn toJsonValue(arena: std.mem.Allocator, val: anytype) !std.json.Value {
    const bytes = try std.json.Stringify.valueAlloc(arena, val, .{});
    return try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn lessThanTool(_: void, a: ToolDecl, b: ToolDecl) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

fn sanitizeModel(model: []const u8) []const u8 {
    if (std.mem.eql(u8, model, "gemini-4-hydrogen") or
        std.mem.eql(u8, model, "gemini-4-neon") or
        std.mem.eql(u8, model, "gemini-4-carbon"))
    {
        return model;
    }
    std.debug.print("[ring0] Unknown model '{s}', falling back to gemini-4-hydrogen.\n", .{model});
    return "gemini-4-hydrogen";
}

fn sanitizeThinkingLevel(level: []const u8) []const u8 {
    if (std.mem.eql(u8, level, "low") or
        std.mem.eql(u8, level, "medium") or
        std.mem.eql(u8, level, "high") or
        std.mem.eql(u8, level, "xhigh"))
    {
        return level;
    }
    return "low";
}

/// Converts Light's message history into Gemini Interactions `steps`,
/// merging consecutive same-role messages into multi-part steps and skipping empty parts
/// so alternation and schema invariants stay valid.
pub fn buildMessageSteps(
    messages: []const lua_vm.Message,
    arena: std.mem.Allocator,
) !std.ArrayList(std.json.Value) {
    var steps: std.ArrayList(std.json.Value) = .empty;
    var i: usize = 0;
    while (i < messages.len) {
        const is_model = std.mem.eql(u8, messages[i].role, "model");
        var parts: std.ArrayList(TextPart) = .empty;
        while (i < messages.len and std.mem.eql(u8, messages[i].role, "model") == is_model) : (i += 1) {
            const trimmed = std.mem.trim(u8, messages[i].text, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (!std.unicode.utf8ValidateSlice(trimmed)) continue;
            try parts.append(arena, .{ .text = trimmed });
        }
        if (parts.items.len == 0) continue;
        const step = try toJsonValue(arena, TextStep{
            .type = if (is_model) "model_output" else "user_input",
            .content = parts.items,
        });
        try steps.append(arena, step);
    }
    if (steps.items.len == 0) {
        const fallback = try toJsonValue(arena, TextStep{
            .type = "user_input",
            .content = &[_]TextPart{.{ .text = "(conversation started)" }},
        });
        try steps.append(arena, fallback);
    }
    return steps;
}

/// Builds a `function_result` step matching a `function_call`'s `id` and `name`,
/// optionally including multimodal media parts (by Gemini Files API URI).
pub fn makeFunctionResultStep(
    call_id: []const u8,
    name: []const u8,
    output: []const u8,
    is_error: bool,
    arena: std.mem.Allocator,
) !std.json.Value {
    return makeFunctionResultStepWithMedia(call_id, name, output, is_error, &.{}, arena);
}

pub fn makeFunctionResultStepWithMedia(
    call_id: []const u8,
    name: []const u8,
    output: []const u8,
    is_error: bool,
    media_parts: []const MediaPart,
    arena: std.mem.Allocator,
) !std.json.Value {
    const safe_output = if (output.len > 0) output else "(empty output)";
    if (media_parts.len == 0) {
        return try toJsonValue(arena, FunctionResultStep{
            .call_id = call_id,
            .name = name,
            .is_error = is_error,
            .result = &[_]TextPart{.{ .text = safe_output }},
        });
    }

    var parts: std.ArrayList(std.json.Value) = .empty;
    try parts.append(arena, try toJsonValue(arena, TextPart{ .text = safe_output }));
    for (media_parts) |mp| {
        const MediaWire = struct {
            type: []const u8,
            uri: []const u8,
            mime_type: []const u8,
        };
        try parts.append(arena, try toJsonValue(arena, MediaWire{
            .type = mp.content_type,
            .uri = mp.uri,
            .mime_type = mp.mime_type,
        }));
    }

    const MultimodalFunctionResultStep = struct {
        type: []const u8 = "function_result",
        call_id: []const u8,
        name: []const u8,
        is_error: bool,
        result: []const std.json.Value,
    };
    return try toJsonValue(arena, MultimodalFunctionResultStep{
        .call_id = call_id,
        .name = name,
        .is_error = is_error,
        .result = parts.items,
    });
}

fn extractErrorDetail(body: []const u8, arena: std.mem.Allocator) []const u8 {
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len == 0) return "";
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{})) |val| {
        if (val == .object) {
            if (val.object.get("error")) |err_obj| {
                if (err_obj == .object) {
                    if (getString(err_obj.object, "message")) |msg| {
                        return util.trimUtf8(msg, 600);
                    }
                }
            }
            if (getString(val.object, "message")) |msg| {
                return util.trimUtf8(msg, 600);
            }
        }
    } else |_| {}
    return util.trimUtf8(trimmed, 600);
}

pub const UploadOutcome = union(enum) {
    ok: MediaPart,
    err: []const u8,
};

/// Lazily uploads a local blob to the Gemini Files API (caching the URI for 47 hours in SQLite).
/// Returns a clean human-readable error message instead of throwing on API/format rejections so
/// Ring 1 tools can inspect and self-correct.
pub fn ensureFileUploaded(
    client: *std.http.Client,
    io: std.Io,
    db: *Db,
    api_key: []const u8,
    blob_id: []const u8,
    arena: std.mem.Allocator,
) !UploadOutcome {
    blobs.validateBlobId(blob_id) catch {
        return .{ .err = try std.fmt.allocPrint(arena, "Invalid blob_id '{s}' (expected 64-char hex sha256).", .{blob_id}) };
    };
    const meta = (try db.getBlob(blob_id, arena)) orelse {
        return .{ .err = try std.fmt.allocPrint(arena, "Blob '{s}' not found.", .{blob_id}) };
    };
    const content_type = blobs.geminiContentType(meta.mime) orelse {
        return .{ .err = try std.fmt.allocPrint(
            arena,
            "File '{s}' ({s}) is not natively supported as Gemini multimodal media. Use host.blobs.read_text for text/code/CSV/JSON files, or compute for archives/binaries.",
            .{ meta.name, meta.mime },
        ) };
    };

    const now_unix: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
    if (try db.getCachedUpload(blob_id, now_unix, arena)) |cached| {
        return .{ .ok = .{
            .content_type = content_type,
            .uri = cached.gemini_uri,
            .mime_type = cached.mime,
        } };
    }

    const bytes = blobs.readBytes(io, blob_id, blobs.max_blob_bytes, arena) catch |err| {
        return .{ .err = try std.fmt.allocPrint(arena, "Could not read blob '{s}' from disk: {s}", .{ meta.name, @errorName(err) }) };
    };

    // Step 1: Initiate Gemini resumable upload
    const len_str = try std.fmt.allocPrint(arena, "{d}", .{bytes.len});
    const meta_body = try std.json.Stringify.valueAlloc(arena, .{
        .file = .{ .display_name = meta.name },
    }, .{});

    const upload_url: []const u8 = blk: {
        const start_uri = try std.Uri.parse(files_upload_endpoint);
        var req = client.request(.POST, start_uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{
                .content_type = .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = &.{
                .{ .name = "x-goog-api-key", .value = api_key },
                .{ .name = "X-Goog-Upload-Protocol", .value = "resumable" },
                .{ .name = "X-Goog-Upload-Command", .value = "start" },
                .{ .name = "X-Goog-Upload-Header-Content-Length", .value = len_str },
                .{ .name = "X-Goog-Upload-Header-Content-Type", .value = meta.mime },
            },
        }) catch |err| {
            return .{ .err = try std.fmt.allocPrint(arena, "Gemini Files API start failed: {s}", .{@errorName(err)}) };
        };
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = meta_body.len };
        var send_body = try req.sendBodyUnflushed(&.{});
        try send_body.writer.writeAll(meta_body);
        try send_body.end();
        try req.connection.?.flush();

        var head_buf: [8 * 1024]u8 = undefined;
        var resp = req.receiveHead(&head_buf) catch |err| {
            return .{ .err = try std.fmt.allocPrint(arena, "Gemini Files API start response failed: {s}", .{@errorName(err)}) };
        };

        var found_url: ?[]const u8 = null;
        var hit = resp.head.iterateHeaders();
        while (hit.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "x-goog-upload-url")) {
                found_url = try arena.dupe(u8, std.mem.trim(u8, h.value, " \t\r\n"));
                break;
            }
        }

        var tbuf: [4096]u8 = undefined;
        var decomp: std.http.Decompress = undefined;
        const r = resp.readerDecompressing(&tbuf, &decomp, &.{});
        var body_buf = std.Io.Writer.Allocating.init(arena);
        _ = r.streamRemaining(&body_buf.writer) catch {};

        if (resp.head.status != .ok) {
            const detail = extractErrorDetail(body_buf.written(), arena);
            return .{ .err = try std.fmt.allocPrint(
                arena,
                "Gemini Files API rejected '{s}' ({s}, HTTP {d}): {s}",
                .{ meta.name, meta.mime, @backingInt(resp.head.status), detail },
            ) };
        }
        break :blk found_url orelse {
            return .{ .err = "Gemini Files API did not return an x-goog-upload-url header." };
        };
    };

    // Step 2: Upload raw bytes + finalize
    const upload_resp_body: []const u8 = blk: {
        const put_uri = std.Uri.parse(upload_url) catch {
            return .{ .err = "Gemini Files API returned an invalid upload URL." };
        };
        var req = client.request(.POST, put_uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{
                .content_type = .{ .override = meta.mime },
                .accept_encoding = .{ .override = "identity" },
            },
            .extra_headers = &.{
                .{ .name = "X-Goog-Upload-Offset", .value = "0" },
                .{ .name = "X-Goog-Upload-Command", .value = "upload, finalize" },
            },
        }) catch |err| {
            return .{ .err = try std.fmt.allocPrint(arena, "Gemini Files API upload failed: {s}", .{@errorName(err)}) };
        };
        defer req.deinit();

        req.transfer_encoding = .{ .content_length = bytes.len };
        var send_body = try req.sendBodyUnflushed(&.{});
        try send_body.writer.writeAll(bytes);
        try send_body.end();
        try req.connection.?.flush();

        var head_buf: [8 * 1024]u8 = undefined;
        var resp = req.receiveHead(&head_buf) catch |err| {
            return .{ .err = try std.fmt.allocPrint(arena, "Gemini Files API upload response failed: {s}", .{@errorName(err)}) };
        };
        var tbuf: [4096]u8 = undefined;
        var decomp: std.http.Decompress = undefined;
        const r = resp.readerDecompressing(&tbuf, &decomp, &.{});
        var body_buf = std.Io.Writer.Allocating.init(arena);
        _ = r.streamRemaining(&body_buf.writer) catch {};

        if (resp.head.status != .ok) {
            const detail = extractErrorDetail(body_buf.written(), arena);
            return .{ .err = try std.fmt.allocPrint(
                arena,
                "Gemini Files API upload rejected '{s}' (HTTP {d}): {s}",
                .{ meta.name, @backingInt(resp.head.status), detail },
            ) };
        }
        break :blk try arena.dupe(u8, body_buf.written());
    };

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, upload_resp_body, .{}) catch {
        return .{ .err = "Gemini Files API returned invalid JSON." };
    };
    const file_obj = if (parsed == .object)
        (if (parsed.object.get("file")) |f| (if (f == .object) f.object else parsed.object) else parsed.object)
    else
        return .{ .err = "Gemini Files API returned unexpected JSON shape." };

    const file_uri = getString(file_obj, "uri") orelse return .{ .err = "Gemini Files API response missing file.uri." };
    const file_name = getString(file_obj, "name") orelse "";
    var file_state = getString(file_obj, "state") orelse "ACTIVE";

    // Step 3: Wait briefly if video/audio/doc is still PROCESSING on Google's servers
    var polls: usize = 0;
    while (std.mem.eql(u8, file_state, "PROCESSING") and file_name.len > 0 and polls < 20) : (polls += 1) {
        io.sleep(.fromMilliseconds(1500), .awake) catch {};
        const poll_url = try std.fmt.allocPrint(arena, "{s}{s}", .{ files_base_endpoint, file_name });
        const poll_uri = std.Uri.parse(poll_url) catch break;
        var preq = client.request(.GET, poll_uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
            .extra_headers = &.{.{ .name = "x-goog-api-key", .value = api_key }},
        }) catch break;
        defer preq.deinit();
        preq.sendBodiless() catch break;
        var phead: [4096]u8 = undefined;
        var presp = preq.receiveHead(&phead) catch break;
        var ptbuf: [4096]u8 = undefined;
        var pdec: std.http.Decompress = undefined;
        const pr = presp.readerDecompressing(&ptbuf, &pdec, &.{});
        var pbuf = std.Io.Writer.Allocating.init(arena);
        _ = pr.streamRemaining(&pbuf.writer) catch {};
        if (presp.head.status != .ok) break;
        const pval = std.json.parseFromSliceLeaky(std.json.Value, arena, pbuf.written(), .{}) catch break;
        if (pval == .object) {
            if (getString(pval.object, "state")) |st| {
                file_state = try arena.dupe(u8, st);
            }
        }
    }

    if (std.mem.eql(u8, file_state, "FAILED")) {
        return .{ .err = try std.fmt.allocPrint(arena, "Gemini Files API failed to process '{s}' ({s}).", .{ meta.name, meta.mime }) };
    }
    if (std.mem.eql(u8, file_state, "PROCESSING")) {
        return .{ .err = try std.fmt.allocPrint(arena, "File '{s}' is still processing on Gemini servers; try again in a moment.", .{meta.name}) };
    }

    const expires_at = now_unix + 47 * 3600;
    try db.saveCachedUpload(blob_id, file_uri, file_name, meta.mime, expires_at);

    return .{ .ok = .{
        .content_type = content_type,
        .uri = file_uri,
        .mime_type = meta.mime,
    } };
}

fn classifyHttpError(status: std.http.Status) anyerror {
    return switch (status) {
        .too_many_requests => error.GeminiRateLimited,
        .request_timeout,
        .internal_server_error,
        .bad_gateway,
        .service_unavailable,
        .gateway_timeout,
        => error.GeminiServerError,
        .bad_request,
        .payload_too_large,
        .unprocessable_entity,
        => error.GeminiBadRequest,
        .unauthorized,
        .forbidden,
        => error.GeminiAuthError,
        else => error.GeminiApiError,
    };
}

fn isRetryableStatus(status: std.http.Status) bool {
    return switch (status) {
        .too_many_requests,
        .request_timeout,
        .internal_server_error,
        .bad_gateway,
        .service_unavailable,
        .gateway_timeout,
        => true,
        else => false,
    };
}

fn isTypingTool(name: []const u8) bool {
    return std.mem.eql(u8, name, "send_message") or std.mem.eql(u8, name, "ask_question");
}

fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const val = obj.get(key) orelse return null;
    return switch (val) {
        .integer => |n| n,
        else => null,
    };
}

const StreamSlot = struct {
    active: bool = false,
    kind: []const u8 = "",
    call_id: []const u8 = "",
    name: []const u8 = "",
    signature: ?[]const u8 = null,
    initial_args: ?std.json.Value = null,
    args_buf: std.ArrayList(u8) = .empty,
    text_buf: std.ArrayList(u8) = .empty,
};

const StreamAccumulator = struct {
    slots: std.ArrayList(StreamSlot) = .empty,
    usage: Usage = .{},
    phase_hook: ?PhaseHook = null,
    arena: std.mem.Allocator,

    fn ensureSlot(self: *StreamAccumulator, idx: usize) !*StreamSlot {
        while (self.slots.items.len <= idx) {
            try self.slots.append(self.arena, .{});
        }
        return &self.slots.items[idx];
    }

    fn handleDataLine(self: *StreamAccumulator, data: []const u8) !void {
        const trimmed = std.mem.trim(u8, data, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, "[DONE]")) return;

        const ev = std.json.parseFromSliceLeaky(std.json.Value, self.arena, trimmed, .{}) catch return;
        if (ev != .object) return;
        const ev_type = getString(ev.object, "event_type") orelse return;

        if (std.mem.eql(u8, ev_type, "step.start")) {
            const raw_idx = getInt(ev.object, "index") orelse return;
            if (raw_idx < 0 or raw_idx > 256) return;
            const slot = try self.ensureSlot(@intCast(raw_idx));
            const step_val = ev.object.get("step") orelse return;
            if (step_val != .object) return;

            slot.active = true;
            slot.kind = try self.arena.dupe(u8, getString(step_val.object, "type") orelse "");
            if (getString(step_val.object, "id")) |id| {
                slot.call_id = try self.arena.dupe(u8, id);
            }
            if (getString(step_val.object, "name")) |name| {
                slot.name = try self.arena.dupe(u8, name);
            }
            if (getString(step_val.object, "signature")) |sig| {
                slot.signature = try self.arena.dupe(u8, sig);
            }
            if (step_val.object.get("arguments")) |args_val| {
                if (args_val == .object and args_val.object.count() > 0) {
                    slot.initial_args = args_val;
                }
            }
            if (std.mem.eql(u8, slot.kind, "model_output")) {
                if (step_val.object.get("content")) |content| {
                    if (content == .array) {
                        for (content.array.items) |part| {
                            if (part != .object) continue;
                            if (getString(part.object, "text")) |t| {
                                try slot.text_buf.appendSlice(self.arena, t);
                            }
                        }
                    }
                }
            }

            if (self.phase_hook) |hook| {
                if (std.mem.eql(u8, slot.kind, "function_call") and isTypingTool(slot.name)) {
                    hook.set(.typing);
                } else if (std.mem.eql(u8, slot.kind, "thought") or std.mem.eql(u8, slot.kind, "function_call")) {
                    hook.set(.working);
                }
            }
            return;
        }

        if (std.mem.eql(u8, ev_type, "step.delta")) {
            const raw_idx = getInt(ev.object, "index") orelse return;
            if (raw_idx < 0 or raw_idx > 256) return;
            const slot = try self.ensureSlot(@intCast(raw_idx));
            const delta_val = ev.object.get("delta") orelse return;
            if (delta_val != .object) return;
            const delta_type = getString(delta_val.object, "type") orelse "";

            if (getString(delta_val.object, "signature")) |sig| {
                slot.signature = try self.arena.dupe(u8, sig);
            }
            if (getString(delta_val.object, "id")) |id| {
                if (slot.call_id.len == 0) slot.call_id = try self.arena.dupe(u8, id);
            }
            if (getString(delta_val.object, "name")) |name| {
                if (slot.name.len == 0) {
                    slot.name = try self.arena.dupe(u8, name);
                    if (self.phase_hook) |hook| {
                        if (isTypingTool(slot.name)) {
                            hook.set(.typing);
                        }
                    }
                }
            }
            if (std.mem.eql(u8, delta_type, "arguments_delta")) {
                if (getString(delta_val.object, "arguments")) |chunk| {
                    try slot.args_buf.appendSlice(self.arena, chunk);
                }
            } else if (std.mem.eql(u8, delta_type, "arguments")) {
                if (getString(delta_val.object, "partial_arguments")) |chunk| {
                    try slot.args_buf.appendSlice(self.arena, chunk);
                }
            } else if (std.mem.eql(u8, delta_type, "text")) {
                if (getString(delta_val.object, "text")) |chunk| {
                    try slot.text_buf.appendSlice(self.arena, chunk);
                }
            }
            return;
        }

        if (std.mem.eql(u8, ev_type, "interaction.completed")) {
            const inter = ev.object.get("interaction") orelse return;
            if (inter != .object) return;
            const usage_val = inter.object.get("usage") orelse return;
            if (usage_val != .object) return;
            if (getInt(usage_val.object, "total_input_tokens")) |v| self.usage.total_input_tokens = v;
            if (getInt(usage_val.object, "total_cached_tokens")) |v| self.usage.total_cached_tokens = v;
            if (getInt(usage_val.object, "total_output_tokens")) |v| self.usage.total_output_tokens = v;
            return;
        }

        if (std.mem.eql(u8, ev_type, "error")) {
            std.debug.print("Gemini stream error event: {s}\n", .{trimmed});
            return error.GeminiServerError;
        }
    }

    fn finalize(self: *StreamAccumulator) !Reply {
        var new_steps: std.ArrayList(std.json.Value) = .empty;
        var tool_calls: std.ArrayList(ToolCall) = .empty;
        var out_text: std.ArrayList(u8) = .empty;

        const ThoughtStep = struct {
            type: []const u8 = "thought",
            signature: ?[]const u8 = null,
        };
        const FunctionCallStep = struct {
            type: []const u8 = "function_call",
            id: []const u8,
            name: []const u8,
            arguments: std.json.Value,
        };

        for (self.slots.items) |slot| {
            if (!slot.active) continue;
            if (std.mem.eql(u8, slot.kind, "thought")) {
                if (slot.signature != null) {
                    const s = try toJsonValue(self.arena, ThoughtStep{ .signature = slot.signature });
                    try new_steps.append(self.arena, s);
                }
            } else if (std.mem.eql(u8, slot.kind, "function_call")) {
                const args_val: std.json.Value = if (slot.args_buf.items.len > 0)
                    std.json.parseFromSliceLeaky(std.json.Value, self.arena, slot.args_buf.items, .{}) catch
                        try std.json.parseFromSliceLeaky(std.json.Value, self.arena, "{}", .{})
                else if (slot.initial_args) |init_a|
                    init_a
                else
                    try std.json.parseFromSliceLeaky(std.json.Value, self.arena, "{}", .{});

                try tool_calls.append(self.arena, .{
                    .id = slot.call_id,
                    .name = slot.name,
                    .arguments = args_val,
                });
                const s = try toJsonValue(self.arena, FunctionCallStep{
                    .id = slot.call_id,
                    .name = slot.name,
                    .arguments = args_val,
                });
                try new_steps.append(self.arena, s);
            } else if (std.mem.eql(u8, slot.kind, "model_output")) {
                const text = slot.text_buf.items;
                if (text.len > 0) {
                    if (out_text.items.len > 0) try out_text.append(self.arena, '\n');
                    try out_text.appendSlice(self.arena, text);
                    const s = try toJsonValue(self.arena, TextStep{
                        .type = "model_output",
                        .content = &[_]TextPart{.{ .text = text }},
                    });
                    try new_steps.append(self.arena, s);
                }
            }
        }

        return .{
            .text = try out_text.toOwnedSlice(self.arena),
            .tool_calls = try tool_calls.toOwnedSlice(self.arena),
            .new_steps = try new_steps.toOwnedSlice(self.arena),
            .usage = self.usage,
        };
    }
};

const AttemptOutcome = union(enum) {
    ok: Reply,
    http_error: struct { status: std.http.Status, body: []const u8 },
};

fn runStreamAttempt(
    client: *std.http.Client,
    api_key: []const u8,
    body_json: []const u8,
    phase_hook: ?PhaseHook,
    arena: std.mem.Allocator,
) !AttemptOutcome {
    const uri = try std.Uri.parse(endpoint);
    var http_req = try client.request(.POST, uri, .{
        .redirect_behavior = .not_allowed,
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &.{
            .{ .name = "Api-Revision", .value = "2026-05-20" },
            .{ .name = "Accept", .value = "text/event-stream" },
            .{ .name = "x-goog-api-key", .value = api_key },
        },
    });
    defer http_req.deinit();

    http_req.transfer_encoding = .{ .content_length = body_json.len };
    var send_body = try http_req.sendBodyUnflushed(&.{});
    try send_body.writer.writeAll(body_json);
    try send_body.end();
    try http_req.connection.?.flush();

    var response = try http_req.receiveHead(&.{});
    const status = response.head.status;

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => try arena.alloc(u8, std.compress.zstd.default_window_len),
        .deflate, .gzip => try arena.alloc(u8, std.compress.flate.max_window_len),
        .compress => return error.UnsupportedCompressionMethod,
    };
    var transfer_buffer: [8 * 1024]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

    if (status != .ok) {
        var err_buf = std.Io.Writer.Allocating.init(arena);
        _ = reader.streamRemaining(&err_buf.writer) catch {};
        return .{ .http_error = .{ .status = status, .body = err_buf.written() } };
    }

    var acc = StreamAccumulator{
        .phase_hook = phase_hook,
        .arena = arena,
    };

    var line_buf = std.Io.Writer.Allocating.init(arena);
    while (true) {
        line_buf.clearRetainingCapacity();
        const got_delim = blk: {
            _ = reader.streamDelimiter(&line_buf.writer, '\n') catch |err| switch (err) {
                error.EndOfStream => break :blk false,
                error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
                else => |e| return e,
            };
            reader.toss(1);
            break :blk true;
        };

        const line = std.mem.trimEnd(u8, line_buf.written(), "\r");
        if (std.mem.startsWith(u8, line, "data:")) {
            try acc.handleDataLine(line["data:".len..]);
        }
        if (!got_delim) break;
    }

    return .{ .ok = try acc.finalize() };
}

/// Performs one streaming round-trip to Gemini Interactions API with pre-flight validation,
/// real-time `working`/`typing` phase hooks, and automatic exponential-backoff retries.
pub fn call(
    client: *std.http.Client,
    io: std.Io,
    api_key: []const u8,
    req: CallRequest,
    arena: std.mem.Allocator,
) !Reply {
    // Sort tools alphabetically by name so Gemini's implicit prompt cache never busts,
    // and skip any malformed custom tool schema rather than sending invalid JSON to Gemini.
    var wire_tools: ?[]const WireTool = null;
    if (req.tools.len > 0) {
        const sorted = try arena.dupe(ToolDecl, req.tools);
        std.mem.sort(ToolDecl, sorted, {}, lessThanTool);

        var list: std.ArrayList(WireTool) = .empty;
        var prev_name: []const u8 = "";
        for (sorted) |t| {
            if (t.name.len == 0) continue;
            if (std.mem.eql(u8, t.name, prev_name)) {
                std.debug.print("[ring0] Skipping duplicate tool '{s}'.\n", .{t.name});
                continue;
            }
            const params = std.json.parseFromSliceLeaky(std.json.Value, arena, t.parameters_json, .{}) catch {
                std.debug.print("[ring0] Skipping tool '{s}' with invalid parameter schema.\n", .{t.name});
                continue;
            };
            if (params != .object) {
                std.debug.print("[ring0] Skipping tool '{s}' whose schema is not a JSON object.\n", .{t.name});
                continue;
            }
            prev_name = t.name;
            try list.append(arena, .{
                .name = t.name,
                .description = t.description,
                .parameters = params,
            });
        }
        if (list.items.len > 0) wire_tools = list.items;
    }

    const body = RequestBody{
        .model = sanitizeModel(req.model),
        .system_instruction = req.system,
        .input = req.steps,
        .tools = wire_tools,
        .generation_config = .{ .thinking_level = sanitizeThinkingLevel(req.thinking_level) },
        .stream = true,
    };

    const body_json = try std.json.Stringify.valueAlloc(arena, body, .{
        .emit_null_optional_fields = false,
    });

    const max_attempts: usize = 3;
    var attempt: usize = 0;

    while (true) : (attempt += 1) {
        const res = runStreamAttempt(client, api_key, body_json, req.phase_hook, arena);

        if (res) |outcome| {
            switch (outcome) {
                .ok => |reply| return reply,
                .http_error => |he| {
                    std.debug.print(
                        "Gemini HTTP {d} (attempt {d}/{d}): {s}\n",
                        .{ @backingInt(he.status), attempt + 1, max_attempts, he.body },
                    );
                    if (!isRetryableStatus(he.status) or attempt + 1 >= max_attempts) {
                        if (req.error_detail) |out_detail| {
                            out_detail.* = extractErrorDetail(he.body, arena);
                        }
                        return classifyHttpError(he.status);
                    }
                },
            }
        } else |err| {
            std.debug.print(
                "Gemini stream/network error (attempt {d}/{d}): {s}\n",
                .{ attempt + 1, max_attempts, @errorName(err) },
            );
            if (attempt + 1 >= max_attempts) {
                return error.GeminiNetworkError;
            }
        }

        // Reset phase back to working before backoff retry
        if (req.phase_hook) |h| h.set(.working);

        // Exponential backoff (1s, 2s) + small jitter (0..255ms)
        var jitter_byte: [1]u8 = undefined;
        io.random(&jitter_byte);
        const base_ms: i64 = @as(i64, 1000) << @intCast(attempt);
        const delay_ms: i64 = base_ms + @as(i64, jitter_byte[0]);
        io.sleep(.fromMilliseconds(delay_ms), .awake) catch {};
    }
}

test "streaming SSE accumulator emits typing only on send_message/ask_question and reconstructs args" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const Tracker = struct {
        phases: std.ArrayList(Phase) = .empty,
        alloc: std.mem.Allocator,

        fn onPhase(ptr: *anyopaque, p: Phase) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.phases.append(self.alloc, p) catch {};
        }
    };
    var tracker = Tracker{ .alloc = arena };

    var acc = StreamAccumulator{
        .phase_hook = .{ .ctx = @ptrCast(&tracker), .func = Tracker.onPhase },
        .arena = arena,
    };

    try acc.handleDataLine("{\"index\":0,\"step\":{\"type\":\"thought\",\"signature\":\"sig_abc\"},\"event_type\":\"step.start\"}");
    try acc.handleDataLine("{\"index\":1,\"step\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"name\":\"memory_search\",\"arguments\":{}},\"event_type\":\"step.start\"}");
    try acc.handleDataLine("{\"index\":1,\"delta\":{\"type\":\"arguments_delta\",\"arguments\":\"{\\\"query\\\":\\\"gym\\\"}\"},\"event_type\":\"step.delta\"}");
    try acc.handleDataLine("{\"index\":2,\"step\":{\"type\":\"function_call\",\"id\":\"fc_2\",\"name\":\"send_message\",\"arguments\":{}},\"event_type\":\"step.start\"}");
    try acc.handleDataLine("{\"index\":2,\"delta\":{\"type\":\"arguments_delta\",\"arguments\":\"{\\\"text\\\":\\\"Hi \"},\"event_type\":\"step.delta\"}");
    try acc.handleDataLine("{\"index\":2,\"delta\":{\"type\":\"arguments_delta\",\"arguments\":\"there!\\\"}\"},\"event_type\":\"step.delta\"}");
    try acc.handleDataLine("{\"interaction\":{\"usage\":{\"total_input_tokens\":50,\"total_cached_tokens\":20,\"total_output_tokens\":12}},\"event_type\":\"interaction.completed\"}");

    const reply = try acc.finalize();
    try std.testing.expectEqual(@as(usize, 3), tracker.phases.items.len);
    try std.testing.expectEqual(Phase.working, tracker.phases.items[0]);
    try std.testing.expectEqual(Phase.working, tracker.phases.items[1]);
    try std.testing.expectEqual(Phase.typing, tracker.phases.items[2]);

    try std.testing.expectEqual(@as(usize, 2), reply.tool_calls.len);
    try std.testing.expectEqualStrings("memory_search", reply.tool_calls[0].name);
    try std.testing.expectEqualStrings("send_message", reply.tool_calls[1].name);
    try std.testing.expectEqualStrings("Hi there!", reply.tool_calls[1].arguments.object.get("text").?.string);
    try std.testing.expectEqual(@as(usize, 3), reply.new_steps.len);
    try std.testing.expectEqual(@as(i64, 50), reply.usage.total_input_tokens);
    try std.testing.expectEqual(@as(i64, 20), reply.usage.total_cached_tokens);
}
