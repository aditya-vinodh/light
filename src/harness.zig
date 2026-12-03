const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const lua_vm = @import("lua_vm.zig");
const gemini = @import("gemini.zig");
const storage = @import("storage.zig");

pub const kernel_reference = @embedFile("kernel_ref.md");
pub const managed_files = [_][]const u8{ "system.md", "context.lua", "tools.lua", "hooks.lua" };
const harness_data_root = "data/harness";

pub const NotifyHook = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque) void,

    pub fn notify(self: NotifyHook) void {
        self.func(self.ctx);
    }
};

pub const ToolOutcome = struct {
    output: []const u8,
    is_error: bool = false,
    sent_text: ?[]const u8 = null,
    did_react: bool = false,
    asked_question: bool = false,
};

/// Immutable Ring 0 core tools — Lua can never remove or shadow these.
pub const core_tools = [_]gemini.ToolDecl{
    .{
        .name = "send_message",
        .description = "Send a chat message bubble to the user immediately. Call once, call multiple times for separate bubbles, or skip it to stay silent. Plain text outside this tool is private and never shown to the user.",
        .parameters_json =
        \\{"type":"object","properties":{"text":{"type":"string","description":"Plain-text message to send to the user."},"reply_to_id":{"type":"integer","description":"Optional message ID (#id) to reply to."},"attachments":{"type":"array","items":{"type":"string"},"description":"Optional list of blob_ids (from host.blobs.create or user uploads) to attach to this message."}},"required":["text"]}
        ,
    },
    .{
        .name = "react",
        .description = "Add or remove an emoji reaction on any message in this conversation (yours or the user's). Great for quick acknowledgments without sending a text bubble.",
        .parameters_json =
        \\{"type":"object","properties":{"message_id":{"type":"integer","description":"The #id of the message to react to."},"emoji":{"type":"string","description":"Emoji to react with, e.g. ❤️, 👍, 😂, 🔥, 🎉, 👀."},"remove":{"type":"boolean","description":"Set true to remove your existing reaction instead of adding it."}},"required":["message_id","emoji"]}
        ,
    },
    .{
        .name = "ask_question",
        .description = "Display an interactive multiple-choice Question Card in the chat. Returns immediately; normally end your turn right after calling this so the user can answer.",
        .parameters_json =
        \\{"type":"object","properties":{"question":{"type":"string","description":"Short, clear question heading."},"options":{"type":"array","items":{"type":"string"},"minItems":2,"maxItems":6,"description":"2 to 6 concise option labels (single uniform phrase each)."},"multi_select":{"type":"boolean","description":"True to allow selecting multiple options (default false)."},"allow_other":{"type":"boolean","description":"True to include an inline 'Something else...' option (default true)."}},"required":["question","options"]}
        ,
    },
    .{
        .name = "harness_read",
        .description = "Read one of your harness files (system.md, context.lua, tools.lua, or hooks.lua) with line numbers. Optional 1-based start_line/end_line.",
        .parameters_json =
        \\{"type":"object","properties":{"file":{"type":"string","enum":["system.md","context.lua","tools.lua","hooks.lua"]},"start_line":{"type":"integer","description":"Optional 1-based start line (default 1)."},"end_line":{"type":"integer","description":"Optional 1-based end line (default start_line + 399)."}},"required":["file"]}
        ,
    },
    .{
        .name = "harness_patch",
        .description = "Edit system.md, context.lua, tools.lua, or hooks.lua. Prefer surgical old_text+new_text (unique match; never include 'N| ' line prefixes); or pass full content. Validated in a sandbox before saving.",
        .parameters_json =
        \\{"type":"object","properties":{"file":{"type":"string","enum":["system.md","context.lua","tools.lua","hooks.lua"]},"old_text":{"type":"string","description":"Exact unique snippet to replace (no line-number prefixes)."},"new_text":{"type":"string","description":"Replacement text for old_text."},"content":{"type":"string","description":"Full new file content (if replacing entire file)."}},"required":["file"]}
        ,
    },
    .{
        .name = "harness_rollback",
        .description = "Revert system.md, context.lua, tools.lua, or hooks.lua back to its Last-Known-Good (LKG) version.",
        .parameters_json =
        \\{"type":"object","properties":{"file":{"type":"string","enum":["system.md","context.lua","tools.lua","hooks.lua"]}},"required":["file"]}
        ,
    },
};

fn templatePath(file: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, file, "system.md")) return "harness/system.md";
    if (std.mem.eql(u8, file, "context.lua")) return "harness/context.lua";
    if (std.mem.eql(u8, file, "tools.lua")) return "harness/tools.lua";
    if (std.mem.eql(u8, file, "hooks.lua")) return "harness/hooks.lua";
    return null;
}

fn agentFilePath(agent_id: []const u8, file: []const u8, arena: std.mem.Allocator) !?[]const u8 {
    if (templatePath(file) == null) return null;
    try storage.validateAgentId(agent_id);
    return try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ harness_data_root, agent_id, file });
}

/// Ensures `data/harness/<agent_id>/` exists and every managed file is seeded from `harness/`
/// if not already present (preserving any existing customizations).
pub fn ensureAgentHarness(io: std.Io, agent_id: []const u8, arena: std.mem.Allocator) !void {
    try storage.validateAgentId(agent_id);
    const dir_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ harness_data_root, agent_id });
    try std.Io.Dir.cwd().createDirPath(io, dir_path);

    for (managed_files) |file| {
        const dst = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir_path, file });
        const exists = blk: {
            if (std.Io.Dir.cwd().statFile(io, dst, .{})) |_| break :blk true else |_| break :blk false;
        };
        if (!exists) {
            const tmpl = templatePath(file).?;
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, tmpl, arena, .limited(1024 * 1024));
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = bytes });
        }
    }
}

/// Seeds a newly created agent's isolated harness (optionally overriding `system.md`) and LKG rows.
pub fn seedAgentHarness(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    custom_system_md: ?[]const u8,
    arena: std.mem.Allocator,
) !void {
    try ensureAgentHarness(io, agent_id, arena);
    if (custom_system_md) |sys| {
        const trimmed = std.mem.trim(u8, sys, " \t\r\n");
        if (trimmed.len > 0) {
            const dst = (try agentFilePath(agent_id, "system.md", arena)).?;
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dst, .data = trimmed });
        }
    }
    try seedLkg(db, io, agent_id, arena);
}

pub fn isCoreTool(name: []const u8) bool {
    for (core_tools) |t| {
        if (std.mem.eql(u8, t.name, name)) return true;
    }
    return false;
}

fn argString(args: std.json.Value, key: []const u8) ?[]const u8 {
    if (args != .object) return null;
    const val = args.object.get(key) orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn argInt(args: std.json.Value, key: []const u8) ?usize {
    if (args != .object) return null;
    const val = args.object.get(key) orelse return null;
    return switch (val) {
        .integer => |n| if (n >= 1) @intCast(n) else null,
        else => null,
    };
}

fn argI64(args: std.json.Value, key: []const u8) ?i64 {
    if (args != .object) return null;
    const val = args.object.get(key) orelse return null;
    return switch (val) {
        .integer => |n| n,
        else => null,
    };
}

fn argBool(args: std.json.Value, key: []const u8) ?bool {
    if (args != .object) return null;
    const val = args.object.get(key) orelse return null;
    return switch (val) {
        .bool => |b| b,
        else => null,
    };
}

/// Ensures every harness file has an initial LKG snapshot in SQLite on first boot.
pub fn seedLkg(db: *Db, io: std.Io, agent_id: []const u8, arena: std.mem.Allocator) !void {
    try ensureAgentHarness(io, agent_id, arena);
    for (managed_files) |file| {
        if ((try db.loadLatestLkg(agent_id, file, arena)) == null) {
            const path = (try agentFilePath(agent_id, file, arena)).?;
            const content = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024));
            _ = try db.saveHarnessVersion(agent_id, file, content, true);
        }
    }
}

/// Restores `file` on disk from its newest LKG row in SQLite. Returns `true` if restored.
pub fn rollbackFile(db: *Db, io: std.Io, agent_id: []const u8, file: []const u8, arena: std.mem.Allocator) !bool {
    const path = (try agentFilePath(agent_id, file, arena)) orelse return false;
    const lkg = (try db.loadLatestLkg(agent_id, file, arena)) orelse return false;

    try ensureAgentHarness(io, agent_id, arena);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = lkg });
    _ = try db.saveHarnessVersion(agent_id, file, lkg, true);
    return true;
}

/// Reads the raw contents of an agent's managed harness file (auto-seeding if needed).
pub fn readRawFile(io: std.Io, agent_id: []const u8, file: []const u8, arena: std.mem.Allocator) ![]const u8 {
    try ensureAgentHarness(io, agent_id, arena);
    const path = (try agentFilePath(agent_id, file, arena)) orelse return error.InvalidHarnessFile;
    return try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024));
}

/// Validates a full replacement of `file` in a throwaway sandbox, writes it to disk,
/// and records a candidate version (`is_lkg = false`) in SQLite.
pub fn patchRawFile(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    file: []const u8,
    new_content: []const u8,
    arena: std.mem.Allocator,
) !ToolOutcome {
    const path = (try agentFilePath(agent_id, file, arena)) orelse
        return .{ .output = "Allowed files: system.md, context.lua, tools.lua, hooks.lua", .is_error = true };
    try ensureAgentHarness(io, agent_id, arena);

    if (std.mem.eql(u8, file, "context.lua")) {
        var test_vm = try lua_vm.Sandbox.init(null);
        defer test_vm.deinit();

        const dummy_msgs = [_]lua_vm.Message{.{ .role = "user", .text = "ping" }};
        const res = test_vm.runBuild(new_content, .{
            .system_md = "dry-run test",
            .messages = &dummy_msgs,
        }, arena) catch |err| {
            const msg = try std.fmt.allocPrint(
                arena,
                "Patch rejected: context.lua dry-run failed ({s}). Fix the code and try again.",
                .{@errorName(err)},
            );
            return .{ .output = msg, .is_error = true };
        };
        defer res.deinit();
    }

    if (std.mem.eql(u8, file, "tools.lua")) {
        var test_vm = try lua_vm.Sandbox.init(null);
        defer test_vm.deinit();

        _ = test_vm.loadTools(new_content, arena) catch |err| {
            const msg = try std.fmt.allocPrint(
                arena,
                "Patch rejected: tools.lua dry-run failed ({s}). Fix the code and try again.",
                .{@errorName(err)},
            );
            return .{ .output = msg, .is_error = true };
        };
    }

    if (std.mem.eql(u8, file, "hooks.lua")) {
        var test_vm = try lua_vm.Sandbox.init(null);
        defer test_vm.deinit();

        test_vm.validateHooks(new_content) catch |err| {
            const msg = try std.fmt.allocPrint(
                arena,
                "Patch rejected: hooks.lua dry-run failed ({s}). Fix the code and try again.",
                .{@errorName(err)},
            );
            return .{ .output = msg, .is_error = true };
        };
    }

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = new_content });
    const ver = try db.saveHarnessVersion(agent_id, file, new_content, false);
    const msg = try std.fmt.allocPrint(
        arena,
        "Saved {s} (version #{d}). Takes effect on the next turn.",
        .{ file, ver },
    );
    return .{ .output = msg };
}

fn readWithRange(
    io: std.Io,
    path: []const u8,
    start_line: usize,
    end_line: usize,
    arena: std.mem.Allocator,
) ![]const u8 {
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024));
    const total_lines = std.mem.count(u8, raw, "\n") + 1;
    const shown_end = @min(end_line, total_lines);

    var out: std.ArrayList(u8) = .empty;
    const header = try std.fmt.allocPrint(
        arena,
        "[lines {d}-{d} of {d}]\n",
        .{ start_line, shown_end, total_lines },
    );
    try out.appendSlice(arena, header);

    var it = std.mem.splitScalar(u8, raw, '\n');
    var line_no: usize = 0;
    var truncated = false;

    while (it.next()) |line| {
        line_no += 1;
        if (line_no < start_line) continue;
        if (line_no > end_line) {
            truncated = true;
            break;
        }
        const numbered = try std.fmt.allocPrint(arena, "{d}| {s}\n", .{ line_no, line });
        try out.appendSlice(arena, numbered);
    }

    if (truncated) {
        const note = try std.fmt.allocPrint(
            arena,
            "... (truncated after line {d}; pass start_line/end_line to read more)\n",
            .{end_line},
        );
        try out.appendSlice(arena, note);
    }
    return try out.toOwnedSlice(arena);
}

/// Runs one of Ring 0's immutable core tools.
pub fn executeCoreTool(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    call: gemini.ToolCall,
    notify: ?NotifyHook,
    arena: std.mem.Allocator,
) !ToolOutcome {
    if (std.mem.eql(u8, call.name, "send_message")) {
        const raw_text = argString(call.arguments, "text") orelse "";
        const text = std.mem.trim(u8, raw_text, " \t\r\n");

        var att_list: std.ArrayList(db_mod.Attachment) = .empty;
        if (call.arguments == .object) {
            if (call.arguments.object.get("attachments")) |att_val| {
                if (att_val == .array) {
                    for (att_val.array.items) |item| {
                        if (item != .string) continue;
                        const bid = std.mem.trim(u8, item.string, " \t\r\n");
                        if (bid.len == 0) continue;
                        const meta = (try db.getBlob(bid, arena)) orelse {
                            return .{
                                .output = try std.fmt.allocPrint(arena, "Unknown attachment blob_id: {s}", .{bid}),
                                .is_error = true,
                            };
                        };
                        try att_list.append(arena, .{
                            .blob_id = meta.blob_id,
                            .name = meta.name,
                            .mime = meta.mime,
                            .size = meta.size,
                        });
                    }
                }
            }
        }

        if (text.len == 0 and att_list.items.len == 0)
            return .{ .output = "text cannot be empty unless attachments are provided", .is_error = true };

        const reply_to_id = argI64(call.arguments, "reply_to_id");
        if (reply_to_id) |rid| {
            if (!try db.messageBelongsToAgent(rid, agent_id)) {
                return .{ .output = "reply_to_id does not match a message in this conversation.", .is_error = true };
            }
        }

        const att_json = if (att_list.items.len > 0)
            try std.json.Stringify.valueAlloc(arena, att_list.items, .{})
        else
            "";

        const new_id = try db.appendChatMessageWithAttachments(
            agent_id,
            "model_msg",
            "model",
            text,
            reply_to_id,
            "",
            att_json,
        );
        if (notify) |n| n.notify();
        const msg = try std.fmt.allocPrint(arena, "Sent message #{d}.", .{new_id});
        return .{ .output = msg, .sent_text = if (text.len > 0) text else "(sent attachment)" };
    }

    if (std.mem.eql(u8, call.name, "react")) {
        const msg_id = argI64(call.arguments, "message_id") orelse
            return .{ .output = "Missing required integer argument: message_id", .is_error = true };
        const raw_emoji = argString(call.arguments, "emoji") orelse
            return .{ .output = "Missing required string argument: emoji", .is_error = true };
        const emoji = std.mem.trim(u8, raw_emoji, " \t\r\n");
        if (emoji.len == 0 or emoji.len > 32)
            return .{ .output = "emoji must be a non-empty emoji string", .is_error = true };
        const remove = argBool(call.arguments, "remove") orelse false;

        if (!try db.messageBelongsToAgent(msg_id, agent_id)) {
            return .{ .output = "message_id does not match a message in this conversation.", .is_error = true };
        }

        const changed = try db.setReaction(agent_id, msg_id, "model", emoji, remove);
        if (changed) {
            const preview = try db.getMessagePreview(msg_id, arena);
            const payload = try std.json.Stringify.valueAlloc(arena, .{
                .event_id = msg_id,
                .emoji = emoji,
                .action = if (remove) "remove" else "add",
                .target_text = if (preview) |p| p.text else "",
            }, .{});
            _ = try db.appendMessage(agent_id, "model_reaction", "model", payload);
            if (notify) |n| n.notify();
        }

        const msg = if (remove)
            try std.fmt.allocPrint(arena, "Removed {s} from message #{d}.", .{ emoji, msg_id })
        else
            try std.fmt.allocPrint(arena, "Reacted {s} to message #{d}.", .{ emoji, msg_id });
        return .{ .output = msg, .did_react = true };
    }

    if (std.mem.eql(u8, call.name, "ask_question")) {
        const raw_q = argString(call.arguments, "question") orelse
            return .{ .output = "Missing required string argument: question", .is_error = true };
        const question = std.mem.trim(u8, raw_q, " \t\r\n");
        if (question.len == 0 or question.len > 500)
            return .{ .output = "question must be 1 to 500 characters", .is_error = true };

        const opts_val = if (call.arguments == .object) call.arguments.object.get("options") else null;
        if (opts_val == null or opts_val.? != .array)
            return .{ .output = "Missing required array argument: options", .is_error = true };

        var clean_opts: std.ArrayList([]const u8) = .empty;
        for (opts_val.?.array.items) |item| {
            if (item != .string) continue;
            const trimmed = std.mem.trim(u8, item.string, " \t\r\n");
            if (trimmed.len == 0 or trimmed.len > 200) continue;
            if (clean_opts.items.len >= 6) break;
            try clean_opts.append(arena, trimmed);
        }
        if (clean_opts.items.len < 2)
            return .{ .output = "options must contain between 2 and 6 non-empty strings", .is_error = true };

        const multi_select = argBool(call.arguments, "multi_select") orelse false;
        const allow_other = argBool(call.arguments, "allow_other") orelse true;

        const card_json = try std.json.Stringify.valueAlloc(arena, db_mod.QuestionSpec{
            .question = question,
            .options = clean_opts.items,
            .multi_select = multi_select,
            .allow_other = allow_other,
        }, .{});

        const new_id = try db.appendMessage(agent_id, "question", "model", card_json);
        if (notify) |n| n.notify();
        const msg = try std.fmt.allocPrint(arena, "Sent question #{d}.", .{new_id});
        return .{ .output = msg, .asked_question = true };
    }

    if (std.mem.eql(u8, call.name, "harness_read")) {
        const file = argString(call.arguments, "file") orelse
            return .{ .output = "Missing required string argument: file", .is_error = true };
        try ensureAgentHarness(io, agent_id, arena);
        const path = (try agentFilePath(agent_id, file, arena)) orelse
            return .{ .output = "Allowed files: system.md, context.lua, tools.lua, hooks.lua", .is_error = true };

        const start = argInt(call.arguments, "start_line") orelse 1;
        const end = argInt(call.arguments, "end_line") orelse (start + 399);
        return .{ .output = try readWithRange(io, path, start, end, arena) };
    }

    if (std.mem.eql(u8, call.name, "harness_patch")) {
        const file = argString(call.arguments, "file") orelse
            return .{ .output = "Missing required string argument: file", .is_error = true };
        try ensureAgentHarness(io, agent_id, arena);
        const path = (try agentFilePath(agent_id, file, arena)) orelse
            return .{ .output = "Allowed files: system.md, context.lua, tools.lua, hooks.lua", .is_error = true };

        // Support either surgical old_text/new_text OR full-file content
        const new_content: []const u8 = if (argString(call.arguments, "old_text")) |old_text| blk: {
            const new_text = argString(call.arguments, "new_text") orelse
                return .{ .output = "old_text requires new_text", .is_error = true };
            if (old_text.len == 0)
                return .{ .output = "old_text cannot be empty", .is_error = true };

            const current = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1024 * 1024));
            const matches = std.mem.count(u8, current, old_text);
            if (matches == 0)
                return .{ .output = "old_text not found in file. Read the file first and match exact text.", .is_error = true };
            if (matches > 1)
                return .{ .output = "old_text matched multiple places. Include more surrounding lines so it is unique.", .is_error = true };

            const pos = std.mem.find(u8, current, old_text).?;
            break :blk try std.mem.concat(arena, u8, &.{
                current[0..pos],
                new_text,
                current[pos + old_text.len ..],
            });
        } else argString(call.arguments, "content") orelse
            return .{ .output = "Provide either (old_text + new_text) or full content.", .is_error = true };

        return try patchRawFile(db, io, agent_id, file, new_content, arena);
    }

    if (std.mem.eql(u8, call.name, "harness_rollback")) {
        const file = argString(call.arguments, "file") orelse
            return .{ .output = "Missing required string argument: file", .is_error = true };
        if (try rollbackFile(db, io, agent_id, file, arena)) {
            const msg = try std.fmt.allocPrint(arena, "Rolled back {s} to Last-Known-Good.", .{file});
            return .{ .output = msg };
        }
        return .{ .output = "No LKG snapshot found for that file.", .is_error = true };
    }

    return .{ .output = "Unknown tool.", .is_error = true };
}
