const std = @import("std");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const gemini = @import("gemini.zig");
const harness = @import("harness.zig");
const lua_vm = @import("lua_vm.zig");
const loop = @import("loop.zig");
const blobs = @import("blobs.zig");
const storage = @import("storage.zig");
const util = @import("util.zig");

pub const WorkingPhase = enum { idle, working, typing };

pub const WorkingAgentEntry = struct {
    agent_id: []const u8,
    phase: []const u8,
};

const AgentPhaseCtx = struct {
    state: *ServerState,
    agent_id: []const u8,

    fn hookFn(ptr: *anyopaque, phase: gemini.Phase) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.state.setAgentWorkingPhase(self.agent_id, switch (phase) {
            .working => .working,
            .typing => .typing,
        });
    }

    fn asHook(self: *AgentPhaseCtx) gemini.PhaseHook {
        return .{ .ctx = @ptrCast(self), .func = hookFn };
    }
};

pub const ServerState = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    db: *Db,
    client: *std.http.Client,
    api_key: []const u8,

    /// Per-agent turn mutex map + active-runner guard so rapid-fire messages steer or coalesce cleanly.
    locks_mu: std.Io.Mutex = .init,
    agent_locks: std.StringHashMapUnmanaged(*std.Io.Mutex) = .empty,
    running_turns: std.StringHashMapUnmanaged(void) = .empty,
    tasks: ?*std.Io.Group = null,

    /// Protects SSE state (`version`, `active_agents`, `safe_mode`, `error_*`) + wakes waiting browsers.
    state_mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    version: u64 = 0,
    safe_mode: bool = false,
    active_agents: std.StringHashMapUnmanaged(WorkingPhase) = .empty,
    error_agent_buf: [64]u8 = undefined,
    error_agent_len: usize = 0,
    error_msg_buf: [256]u8 = undefined,
    error_msg_len: usize = 0,

    fn getAgentLock(self: *ServerState, agent_id: []const u8) *std.Io.Mutex {
        self.locks_mu.lockUncancelable(self.io);
        defer self.locks_mu.unlock(self.io);
        if (self.agent_locks.get(agent_id)) |mu| return mu;
        const mu = self.gpa.create(std.Io.Mutex) catch @panic("OutOfMemory allocating agent lock");
        mu.* = .init;
        const key = self.gpa.dupe(u8, agent_id) catch @panic("OutOfMemory allocating agent lock key");
        self.agent_locks.put(self.gpa, key, mu) catch @panic("OutOfMemory storing agent lock");
        return mu;
    }

    fn setAgentWorking(self: *ServerState, agent_id: []const u8, active: bool) void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        if (active) {
            if (self.active_agents.getPtr(agent_id)) |p| {
                p.* = .working;
            } else {
                const key = self.gpa.dupe(u8, agent_id) catch return;
                self.active_agents.put(self.gpa, key, .working) catch {
                    self.gpa.free(key);
                    return;
                };
            }
            // Starting a turn clears any previous error on this agent
            if (self.error_agent_len == agent_id.len and
                std.mem.eql(u8, self.error_agent_buf[0..self.error_agent_len], agent_id))
            {
                self.error_agent_len = 0;
                self.error_msg_len = 0;
            }
        } else {
            if (self.active_agents.fetchRemove(agent_id)) |kv| {
                self.gpa.free(kv.key);
            }
        }
        self.version += 1;
        self.cond.broadcast(self.io);
    }

    fn setAgentWorkingPhase(self: *ServerState, agent_id: []const u8, next: WorkingPhase) void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const ptr = self.active_agents.getPtr(agent_id) orelse return;
        if (ptr.* == next) return;
        ptr.* = next;
        self.version += 1;
        self.cond.broadcast(self.io);
    }

    fn wakeHookFn(ptr: *anyopaque, target_agent_id: []const u8) void {
        const self: *ServerState = @ptrCast(@alignCast(ptr));
        spawnBackgroundTurn(self, target_agent_id);
    }

    fn wakeHook(self: *ServerState) lua_vm.WakeHook {
        return .{ .ctx = @ptrCast(self), .func = wakeHookFn };
    }

    fn setTurnError(self: *ServerState, agent_id: []const u8, msg: []const u8) void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        const an = @min(agent_id.len, self.error_agent_buf.len);
        @memcpy(self.error_agent_buf[0..an], agent_id[0..an]);
        self.error_agent_len = an;
        const mn = @min(msg.len, self.error_msg_buf.len);
        @memcpy(self.error_msg_buf[0..mn], msg[0..mn]);
        self.error_msg_len = mn;
        self.version += 1;
        self.cond.broadcast(self.io);
    }

    fn clearTurnError(self: *ServerState, agent_id: []const u8) void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        if (self.error_agent_len == agent_id.len and
            std.mem.eql(u8, self.error_agent_buf[0..self.error_agent_len], agent_id))
        {
            self.error_agent_len = 0;
            self.error_msg_len = 0;
            self.version += 1;
            self.cond.broadcast(self.io);
        }
    }

    fn setSafeMode(self: *ServerState, enabled: bool) void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        self.safe_mode = enabled;
        self.version += 1;
        self.cond.broadcast(self.io);
    }

    fn bump(self: *ServerState) void {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        self.version += 1;
        self.cond.broadcast(self.io);
    }

    fn bumpHook(ptr: *anyopaque) void {
        const self: *ServerState = @ptrCast(@alignCast(ptr));
        self.bump();
    }

    fn notifyHook(self: *ServerState) harness.NotifyHook {
        return .{ .ctx = @ptrCast(self), .func = bumpHook };
    }

    const Snapshot = struct {
        version: u64,
        status: []const u8,
        working_phase: []const u8,
        working_agents: []const WorkingAgentEntry,
        safe_mode: bool,
        error_agent_buf: [64]u8,
        error_agent_len: usize,
        error_msg_buf: [256]u8,
        error_msg_len: usize,

        fn workingAgentId(self: *const Snapshot) ?[]const u8 {
            return if (self.working_agents.len > 0) self.working_agents[0].agent_id else null;
        }

        fn errorAgentId(self: *const Snapshot) ?[]const u8 {
            return if (self.error_agent_len > 0) self.error_agent_buf[0..self.error_agent_len] else null;
        }

        fn errorMessage(self: *const Snapshot) ?[]const u8 {
            return if (self.error_msg_len > 0) self.error_msg_buf[0..self.error_msg_len] else null;
        }
    };

    fn snapshot(self: *ServerState, alloc: std.mem.Allocator) !Snapshot {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);

        var list: std.ArrayList(WorkingAgentEntry) = .empty;
        var it = self.active_agents.iterator();
        while (it.next()) |entry| {
            try list.append(alloc, .{
                .agent_id = try alloc.dupe(u8, entry.key_ptr.*),
                .phase = @tagName(entry.value_ptr.*),
            });
        }
        const entries = try list.toOwnedSlice(alloc);
        const first_phase: []const u8 = if (entries.len > 0) entries[0].phase else "idle";

        return .{
            .version = self.version,
            .status = if (entries.len > 0) "working" else "idle",
            .working_phase = first_phase,
            .working_agents = entries,
            .safe_mode = self.safe_mode,
            .error_agent_buf = self.error_agent_buf,
            .error_agent_len = self.error_agent_len,
            .error_msg_buf = self.error_msg_buf,
            .error_msg_len = self.error_msg_len,
        };
    }

    fn isSafeMode(self: *ServerState) bool {
        self.state_mu.lockUncancelable(self.io);
        defer self.state_mu.unlock(self.io);
        return self.safe_mode;
    }
};

/// Multi-user auth boundary: today resolves to single default user; later resolves from session cookie.
const UserContext = struct {
    db: *Db,

    fn defaultAgentId(self: UserContext, arena: std.mem.Allocator) ![]const u8 {
        return (try self.db.firstPeerAgentId(arena)) orelse "main";
    }
};

fn resolveUser(state: *ServerState) UserContext {
    return .{ .db = state.db };
}

pub fn serve(state: *ServerState, port: u16) !void {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    var listener = try addr.listen(state.io, .{ .reuse_address = true });
    defer listener.deinit(state.io);

    std.debug.print("Light server listening on http://127.0.0.1:{d}\n", .{port});

    var group: std.Io.Group = .init;
    defer group.cancel(state.io);
    state.tasks = &group;
    defer state.tasks = null;

    // Background scheduler fiber: wakes agents when durable SQLite schedules come due
    group.concurrent(state.io, runSchedulerLoop, .{state}) catch |err| {
        std.debug.print("[schedule] failed to start scheduler loop: {s}\n", .{@errorName(err)});
    };

    while (true) {
        const stream = listener.accept(state.io) catch |err| {
            std.debug.print("[http] accept error: {s}\n", .{@errorName(err)});
            continue;
        };
        group.concurrent(state.io, handleConnection, .{ state, stream }) catch |err| {
            std.debug.print("[http] spawn error: {s}\n", .{@errorName(err)});
            stream.close(state.io);
        };
    }
}

fn handleConnection(state: *ServerState, stream: std.Io.net.Stream) void {
    defer stream.close(state.io);

    var read_buf: [16 * 1024]u8 = undefined;
    var write_buf: [16 * 1024]u8 = undefined;
    var r = stream.reader(state.io, &read_buf);
    var w = stream.writer(state.io, &write_buf);
    var http_server = std.http.Server.init(&r.interface, &w.interface);

    while (true) {
        var req = http_server.receiveHead() catch return;
        const keep_going = handleRequest(state, &req) catch |err| {
            std.debug.print("[http] request error: {s}\n", .{@errorName(err)});
            return;
        };
        if (!keep_going) return;
    }
}

/// Returns `true` to keep the HTTP keep-alive connection open, `false` to close it (e.g. after SSE).
fn handleRequest(state: *ServerState, req: *std.http.Server.Request) !bool {
    var req_arena = std.heap.ArenaAllocator.init(state.gpa);
    defer req_arena.deinit();
    const arena = req_arena.allocator();

    // IMPORTANT in Zig 0.17: reading the request body invalidates `req.head` strings,
    // so copy `method` and `target` first!
    const method = req.head.method;
    const raw_target = try arena.dupe(u8, req.head.target);
    const q_idx = std.mem.findScalar(u8, raw_target, '?');
    const path = if (q_idx) |i| raw_target[0..i] else raw_target;
    const query = if (q_idx) |i| raw_target[i + 1 ..] else "";

    // SSE stream (long-lived connection)
    if (method == .GET and std.mem.eql(u8, path, "/api/events")) {
        try handleSse(state, req);
        return false;
    }

    const user = resolveUser(state);

    if (method == .GET and std.mem.eql(u8, path, "/api/agents")) {
        const agents = try user.db.listPeerAgents(arena);
        const sections = try user.db.listSections(arena);
        const snap = try state.snapshot(arena);
        try sendJson(req, .ok, .{
            .agents = agents,
            .sections = sections,
            .status = snap.status,
            .working_agent_id = snap.workingAgentId(),
            .working_phase = snap.working_phase,
            .working_agents = snap.working_agents,
            .safe_mode = snap.safe_mode,
        }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/agents/read")) {
        const body = try readBody(req, arena);
        const ReadReq = struct { agent_id: []const u8, event_id: ?i64 = null };
        const parsed = std.json.parseFromSliceLeaky(ReadReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const updated = try user.db.markAgentRead(parsed.agent_id, parsed.event_id);
        if (updated) state.bump();
        try sendJson(req, .ok, .{ .ok = true }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/agents")) {
        const body = try readBody(req, arena);
        const CreateReq = struct { name: []const u8, section_id: ?[]const u8 = null };
        const parsed = std.json.parseFromSliceLeaky(CreateReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const name = std.mem.trim(u8, parsed.name, " \t\r\n");
        if (name.len == 0 or name.len > 48) {
            try sendJson(req, .bad_request, .{ .@"error" = "Name must be 1 to 48 characters" }, arena);
            return true;
        }

        var raw: [6]u8 = undefined;
        state.io.random(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const new_id = try std.fmt.allocPrint(arena, "agent-{s}", .{hex});

        try user.db.createAgent(new_id, name, "peer", null, parsed.section_id orelse "");
        try harness.seedLkg(user.db, state.io, new_id, arena);
        state.bump();
        try sendJson(req, .ok, .{ .id = new_id, .name = name }, arena);
        return true;
    }

    if (method == .PATCH and std.mem.eql(u8, path, "/api/agents")) {
        const body = try readBody(req, arena);
        const UpdateReq = struct {
            id: []const u8,
            name: ?[]const u8 = null,
            avatar: ?[]const u8 = null,
            pinned: ?bool = null,
            section_id: ?[]const u8 = null,
            sort_order: ?i64 = null,
        };
        const parsed = std.json.parseFromSliceLeaky(UpdateReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        if (parsed.name == null and parsed.avatar == null and parsed.pinned == null and parsed.section_id == null and parsed.sort_order == null) {
            try sendJson(req, .bad_request, .{ .@"error" = "Provide at least one field to update" }, arena);
            return true;
        }
        if (!try user.db.agentExists(parsed.id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }

        if (parsed.name) |raw_name| {
            const name = std.mem.trim(u8, raw_name, " \t\r\n");
            if (name.len == 0 or name.len > 48) {
                try sendJson(req, .bad_request, .{ .@"error" = "Name must be 1 to 48 characters" }, arena);
                return true;
            }
            _ = try user.db.renameAgent(parsed.id, name);
        }

        if (parsed.avatar) |raw_avatar| {
            const avatar = std.mem.trim(u8, raw_avatar, " \t\r\n");
            if (avatar.len > 64 * 1024) {
                try sendJson(req, .bad_request, .{ .@"error" = "Avatar data too large (max 64 KB)" }, arena);
                return true;
            }
            if (avatar.len > 0 and
                !std.mem.startsWith(u8, avatar, "preset:") and
                !std.mem.startsWith(u8, avatar, "data:image/"))
            {
                try sendJson(req, .bad_request, .{ .@"error" = "Invalid avatar format" }, arena);
                return true;
            }
            _ = try user.db.updateAgentAvatar(parsed.id, avatar);
        }

        if (parsed.pinned != null or parsed.section_id != null or parsed.sort_order != null) {
            try user.db.updateAgentPlacement(parsed.id, parsed.pinned, parsed.section_id, parsed.sort_order);
        }

        state.bump();
        try sendJson(req, .ok, .{ .id = parsed.id }, arena);
        return true;
    }

    if (method == .DELETE and std.mem.eql(u8, path, "/api/agents")) {
        const id = queryParam(query, "id") orelse {
            try sendJson(req, .bad_request, .{ .@"error" = "Missing agent id" }, arena);
            return true;
        };
        if (!try user.db.agentExists(id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const lock = state.getAgentLock(id);
        lock.lockUncancelable(state.io);
        defer lock.unlock(state.io);

        const ok = try user.db.deleteAgent(id);
        if (!ok) {
            try sendJson(req, .bad_request, .{ .@"error" = "Cannot delete your last remaining agent" }, arena);
            return true;
        }
        if (storage.validateAgentId(id)) |_| {
            if (std.fmt.allocPrint(arena, "data/harness/{s}", .{id})) |hdir| {
                std.Io.Dir.cwd().deleteTree(state.io, hdir) catch {};
            } else |_| {}
            if (std.fmt.allocPrint(arena, "data/workspace/{s}", .{id})) |wdir| {
                std.Io.Dir.cwd().deleteTree(state.io, wdir) catch {};
            } else |_| {}
        } else |_| {}
        state.clearTurnError(id);
        state.bump();
        try sendJson(req, .ok, .{ .ok = true }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/agents/reorder")) {
        const body = try readBody(req, arena);
        const AgentOrderItem = struct {
            id: []const u8,
            pinned: ?bool = null,
            section_id: ?[]const u8 = null,
            sort_order: ?i64 = null,
        };
        const SectionOrderItem = struct {
            id: []const u8,
            sort_order: i64,
        };
        const ReorderReq = struct {
            agents: ?[]const AgentOrderItem = null,
            sections: ?[]const SectionOrderItem = null,
        };
        const parsed = std.json.parseFromSliceLeaky(ReorderReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };

        if (parsed.agents) |items| {
            for (items) |item| {
                try user.db.updateAgentPlacement(item.id, item.pinned, item.section_id, item.sort_order);
            }
        }
        if (parsed.sections) |items| {
            for (items) |item| {
                try user.db.updateSectionOrder(item.id, item.sort_order);
            }
        }

        state.bump();
        try sendJson(req, .ok, .{ .ok = true }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/sections")) {
        const body = try readBody(req, arena);
        const CreateSecReq = struct { name: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(CreateSecReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const name = std.mem.trim(u8, parsed.name, " \t\r\n");
        if (name.len == 0 or name.len > 48) {
            try sendJson(req, .bad_request, .{ .@"error" = "Section name must be 1 to 48 characters" }, arena);
            return true;
        }
        var raw: [6]u8 = undefined;
        state.io.random(&raw);
        const hex = std.fmt.bytesToHex(raw, .lower);
        const new_id = try std.fmt.allocPrint(arena, "sec-{s}", .{hex});

        try user.db.createSection(new_id, name);
        state.bump();
        try sendJson(req, .ok, .{ .id = new_id, .name = name }, arena);
        return true;
    }

    if (method == .PATCH and std.mem.eql(u8, path, "/api/sections")) {
        const body = try readBody(req, arena);
        const RenameSecReq = struct { id: []const u8, name: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(RenameSecReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const name = std.mem.trim(u8, parsed.name, " \t\r\n");
        if (name.len == 0 or name.len > 48) {
            try sendJson(req, .bad_request, .{ .@"error" = "Section name must be 1 to 48 characters" }, arena);
            return true;
        }
        const ok = try user.db.renameSection(parsed.id, name);
        if (!ok) {
            try sendJson(req, .not_found, .{ .@"error" = "Section not found" }, arena);
            return true;
        }
        state.bump();
        try sendJson(req, .ok, .{ .id = parsed.id, .name = name }, arena);
        return true;
    }

    if (method == .DELETE and std.mem.eql(u8, path, "/api/sections")) {
        const id = queryParam(query, "id") orelse {
            try sendJson(req, .bad_request, .{ .@"error" = "Missing section id" }, arena);
            return true;
        };
        const ok = try user.db.deleteSection(id);
        if (!ok) {
            try sendJson(req, .not_found, .{ .@"error" = "Section not found" }, arena);
            return true;
        }
        state.bump();
        try sendJson(req, .ok, .{ .ok = true }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/search")) {
        const raw_q = queryParam(query, "q") orelse "";
        const decoded = try util.urlDecode(raw_q, arena);
        const q = std.mem.trim(u8, decoded, " \t\r\n");
        if (q.len == 0) {
            const empty: []const u32 = &.{};
            try sendJson(req, .ok, .{ .messages = empty, .files = empty }, arena);
            return true;
        }
        const messages = try user.db.searchChatMessages(q, 10, arena);
        const files = try user.db.searchWorkspacePrefix(q, 8, arena);
        try sendJson(req, .ok, .{
            .messages = messages,
            .files = files,
        }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/reactions")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const min_id = parseQueryInt(query, "min_id") orelse 0;
        const max_id = parseQueryInt(query, "max_id") orelse std.math.maxInt(i64);
        const reactions = try user.db.loadReactionsForRange(agent_id, min_id, max_id, arena);
        const answers = try user.db.loadQuestionAnswersForRange(agent_id, min_id, max_id, arena);
        try sendJson(req, .ok, .{
            .agent_id = agent_id,
            .reactions = reactions,
            .answers = answers,
        }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/messages")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const before_id = parseQueryInt(query, "before_id");
        const after_id = parseQueryInt(query, "after_id");
        const around_id = parseQueryInt(query, "around_id");
        const reactions_from = parseQueryInt(query, "reactions_from");
        const raw_limit = parseQueryInt(query, "limit") orelse 40;
        const limit = std.math.clamp(raw_limit, 1, 200);

        const page = try user.db.loadChatPage(.{
            .agent_id = agent_id,
            .before_id = before_id,
            .after_id = after_id,
            .around_id = around_id,
            .limit = limit,
        }, arena);

        const max_sync_id: i64 = if (page.messages.len > 0)
            page.messages[page.messages.len - 1].id
        else
            after_id orelse std.math.maxInt(i64);

        const synced_reactions: ?[]db_mod.MessageReactions = if (reactions_from) |min_id|
            try user.db.loadReactionsForRange(agent_id, min_id, max_sync_id, arena)
        else
            null;

        const synced_answers: ?[]db_mod.QuestionAnswerItem = if (reactions_from) |min_id|
            try user.db.loadQuestionAnswersForRange(agent_id, min_id, max_sync_id, arena)
        else
            null;

        const snap = try state.snapshot(arena);
        var agent_busy = false;
        for (snap.working_agents) |wa| {
            if (std.mem.eql(u8, wa.agent_id, agent_id)) {
                agent_busy = true;
                break;
            }
        }
        const persisted_error: ?[]const u8 = if (agent_busy)
            null
        else if (snap.errorAgentId() != null and std.mem.eql(u8, snap.errorAgentId().?, agent_id))
            snap.errorMessage()
        else
            try user.db.latestTurnError(agent_id, arena);

        try sendJson(req, .ok, .{
            .agent_id = agent_id,
            .messages = page.messages,
            .reactions = synced_reactions,
            .answers = synced_answers,
            .has_more = page.has_more,
            .has_newer = page.has_newer,
            .status = snap.status,
            .working_agent_id = snap.workingAgentId(),
            .working_phase = snap.working_phase,
            .safe_mode = snap.safe_mode,
            .last_error = persisted_error,
        }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/messages/react")) {
        const body = try readBody(req, arena);
        const ReactReq = struct {
            agent_id: ?[]const u8 = null,
            event_id: i64,
            emoji: []const u8,
        };
        const parsed = std.json.parseFromSliceLeaky(ReactReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };

        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const emoji = std.mem.trim(u8, parsed.emoji, " \t\r\n");
        if (emoji.len == 0 or emoji.len > 32) {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid emoji" }, arena);
            return true;
        }
        if (!try user.db.messageBelongsToAgent(parsed.event_id, agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Message not found" }, arena);
            return true;
        }

        const added = try user.db.toggleReactionAndLog(agent_id, parsed.event_id, emoji, arena);
        state.bump();

        // Every user event wakes the agent asynchronously; it decides whether to reply, react, or sleep.
        spawnBackgroundTurn(state, agent_id);

        try sendJson(req, .ok, .{
            .ok = true,
            .added = added,
            .event_id = parsed.event_id,
            .emoji = emoji,
        }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/questions/answer")) {
        const body = try readBody(req, arena);
        const AnswerReq = struct {
            agent_id: ?[]const u8 = null,
            question_id: i64,
            selected: ?[]const []const u8 = null,
            other_text: ?[]const u8 = null,
        };
        const parsed = std.json.parseFromSliceLeaky(AnswerReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };

        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }

        const spec = (try user.db.getQuestionSpec(parsed.question_id, agent_id, arena)) orelse {
            try sendJson(req, .not_found, .{ .@"error" = "Question not found" }, arena);
            return true;
        };

        var clean_selected: std.ArrayList([]const u8) = .empty;
        if (parsed.selected) |raw_sel| {
            for (raw_sel) |s| {
                const t = std.mem.trim(u8, s, " \t\r\n");
                if (t.len == 0 or t.len > 300) continue;
                if (clean_selected.items.len >= 6) break;
                try clean_selected.append(arena, t);
            }
        }
        const other_text = std.mem.trim(u8, parsed.other_text orelse "", " \t\r\n");
        if (clean_selected.items.len == 0 and other_text.len == 0) {
            try sendJson(req, .bad_request, .{ .@"error" = "Select an option or enter an answer" }, arena);
            return true;
        }

        const answered = try user.db.saveQuestionAnswer(
            agent_id,
            parsed.question_id,
            spec.question,
            clean_selected.items,
            util.trimUtf8(other_text, 500),
            arena,
        );
        if (answered) {
            state.bump();
            spawnBackgroundTurn(state, agent_id);
        }

        try sendJson(req, .ok, .{
            .ok = true,
            .answered = answered,
            .question_id = parsed.question_id,
        }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/chat/retry")) {
        const body = try readBody(req, arena);
        const RetryReq = struct { agent_id: ?[]const u8 = null };
        const parsed = std.json.parseFromSliceLeaky(RetryReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        state.clearTurnError(agent_id);
        spawnBackgroundTurn(state, agent_id);
        try sendJson(req, .ok, .{ .ok = true }, arena);
        return true;
    }

    // Blob upload (`POST /api/blobs?name=...`) — streams raw file bytes directly to disk store
    if (method == .POST and std.mem.eql(u8, path, "/api/blobs")) {
        const raw_name = if (queryParam(query, "name")) |n| try util.urlDecode(n, arena) else "file";
        const q_mime = if (queryParam(query, "mime")) |m| try util.urlDecode(m, arena) else "";
        const req_ct: []const u8 = if (q_mime.len > 0)
            q_mime
        else
            (req.head.content_type orelse "");

        var rbuf: [16 * 1024]u8 = undefined;
        const reader = try req.readerExpectContinue(&rbuf);
        const raw_bytes = reader.allocRemaining(arena, .limited(blobs.max_blob_bytes)) catch |err| switch (err) {
            error.StreamTooLong => {
                try sendJson(req, .payload_too_large, .{ .@"error" = "File exceeds 100 MB upload limit" }, arena);
                return true;
            },
            else => return err,
        };

        const meta = blobs.store(user.db, state.io, raw_bytes, raw_name, req_ct, arena) catch |err| switch (err) {
            error.EmptyBlob => {
                try sendJson(req, .bad_request, .{ .@"error" = "Cannot upload an empty file" }, arena);
                return true;
            },
            error.BlobTooLarge => {
                try sendJson(req, .payload_too_large, .{ .@"error" = "File exceeds 100 MB upload limit" }, arena);
                return true;
            },
            else => return err,
        };
        try sendJson(req, .ok, meta, arena);
        return true;
    }

    // Blob serving (`GET /api/blobs/<sha256>[?download=1]`)
    if (method == .GET and std.mem.startsWith(u8, path, "/api/blobs/")) {
        const bid = path["/api/blobs/".len..];
        blobs.validateBlobId(bid) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid blob id" }, arena);
            return true;
        };
        const meta = (try user.db.getBlob(bid, arena)) orelse {
            try sendJson(req, .not_found, .{ .@"error" = "File not found" }, arena);
            return true;
        };
        const bytes = blobs.readBytes(state.io, bid, blobs.max_blob_bytes, arena) catch {
            try sendJson(req, .not_found, .{ .@"error" = "File missing on disk" }, arena);
            return true;
        };

        const force_download = queryParam(query, "download") != null;
        const safe_inline = !force_download and
            (std.mem.startsWith(u8, meta.mime, "image/") and !std.mem.eql(u8, meta.mime, "image/svg+xml") or
                std.mem.eql(u8, meta.mime, "application/pdf") or
                std.mem.startsWith(u8, meta.mime, "audio/") or
                std.mem.startsWith(u8, meta.mime, "video/"));
        const disp = try std.fmt.allocPrint(
            arena,
            "{s}; filename=\"{s}\"",
            .{ if (safe_inline) "inline" else "attachment", meta.name },
        );

        try req.respond(bytes, .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "content-type", .value = meta.mime },
                .{ .name = "cache-control", .value = "public, max-age=31536000, immutable" },
                .{ .name = "x-content-type-options", .value = "nosniff" },
                .{ .name = "content-disposition", .value = disp },
            },
        });
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/chat")) {
        const body = try readBody(req, arena);
        const ChatReq = struct {
            message: []const u8 = "",
            agent_id: ?[]const u8 = null,
            request_id: ?[]const u8 = null,
            reply_to_id: ?i64 = null,
            quotes: ?[]const db_mod.Quote = null,
            attachments: ?[]const []const u8 = null,
        };
        const parsed = std.json.parseFromSliceLeaky(ChatReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };

        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }

        const msg = std.mem.trim(u8, parsed.message, " \t\r\n");

        var att_list: std.ArrayList(db_mod.Attachment) = .empty;
        if (parsed.attachments) |raw_atts| {
            for (raw_atts) |raw_bid| {
                if (att_list.items.len >= 12) break;
                const bid = std.mem.trim(u8, raw_bid, " \t\r\n");
                if (bid.len == 0) continue;
                const meta = (try user.db.getBlob(bid, arena)) orelse {
                    try sendJson(req, .bad_request, .{ .@"error" = "Attached file not found" }, arena);
                    return true;
                };
                try att_list.append(arena, .{
                    .blob_id = meta.blob_id,
                    .name = meta.name,
                    .mime = meta.mime,
                    .size = meta.size,
                });
            }
        }

        if (msg.len == 0 and att_list.items.len == 0) {
            try sendJson(req, .bad_request, .{ .@"error" = "Message cannot be empty" }, arena);
            return true;
        }

        if (parsed.reply_to_id) |rid| {
            if (!try user.db.messageBelongsToAgent(rid, agent_id)) {
                try sendJson(req, .bad_request, .{ .@"error" = "Reply target message not found" }, arena);
                return true;
            }
        }

        var quotes_json: []const u8 = "";
        if (parsed.quotes) |raw_quotes| {
            var clean: std.ArrayList(db_mod.Quote) = .empty;
            for (raw_quotes) |q| {
                if (clean.items.len >= 8) break;
                const qt = std.mem.trim(u8, q.text, " \t\r\n");
                if (qt.len == 0) continue;
                try clean.append(arena, .{
                    .event_id = q.event_id,
                    .text = util.trimUtf8(qt, 600),
                    .start = q.start,
                    .end = q.end,
                });
            }
            if (clean.items.len > 0) {
                quotes_json = try std.json.Stringify.valueAlloc(arena, clean.items, .{});
            }
        }

        const attachments_json = if (att_list.items.len > 0)
            try std.json.Stringify.valueAlloc(arena, att_list.items, .{})
        else
            "";

        const new_id = (try user.db.appendUserMessageIfNew(
            agent_id,
            msg,
            parsed.request_id,
            parsed.reply_to_id,
            quotes_json,
            attachments_json,
        )) orelse {
            try sendJson(req, .ok, .{ .deduplicated = true }, arena);
            return true;
        };

        state.clearTurnError(agent_id);
        state.bump();
        spawnBackgroundTurn(state, agent_id);

        try sendJson(req, .ok, .{
            .ok = true,
            .id = new_id,
        }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/agents")) {
        const scope_raw = queryParam(query, "agent_id");
        const scope_agent: ?[]const u8 = if (scope_raw) |s|
            if (s.len > 0 and !std.mem.eql(u8, s, "*")) s else null
        else
            null;
        const all_agents = try user.db.listAgents(null, true, arena);
        const schedules = try user.db.listSchedules(null, true, arena);
        const stats = try user.db.getInspectStats(scope_agent, arena);
        const snap = try state.snapshot(arena);
        try sendJson(req, .ok, .{
            .agents = all_agents,
            .schedules = schedules,
            .working_agents = snap.working_agents,
            .stats = stats,
        }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/events")) {
        const agent_raw = queryParam(query, "agent_id");
        const agent_filter: ?[]const u8 = if (agent_raw) |a|
            if (a.len > 0 and !std.mem.eql(u8, a, "*")) a else null
        else
            null;
        const kind_raw = queryParam(query, "kind");
        const kind_filter: ?[]const u8 = if (kind_raw) |k|
            if (k.len > 0 and !std.mem.eql(u8, k, "all")) k else null
        else
            null;
        const q_raw = queryParam(query, "q");
        const q_decoded: ?[]const u8 = if (q_raw) |qr| try util.urlDecode(qr, arena) else null;
        const before_id = parseQueryInt(query, "before_id");
        const after_id = parseQueryInt(query, "after_id");
        const limit = parseQueryInt(query, "limit") orelse 100;

        const page = try user.db.listInspectEvents(.{
            .agent_id = agent_filter,
            .kind = kind_filter,
            .query = q_decoded,
            .before_id = before_id,
            .after_id = after_id,
            .limit = limit,
        }, arena);
        try sendJson(req, .ok, .{
            .agent_id = agent_filter orelse "*",
            .events = page.events,
            .has_more = page.has_more,
        }, arena);
        return true;
    }

    if (method == .GET and std.mem.startsWith(u8, path, "/api/inspect/events/")) {
        const id_str = path["/api/inspect/events/".len..];
        const event_id = std.fmt.parseInt(i64, id_str, 10) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid event id" }, arena);
            return true;
        };
        const detail = (try user.db.getInspectEvent(event_id, arena)) orelse {
            try sendJson(req, .not_found, .{ .@"error" = "Event not found" }, arena);
            return true;
        };
        try sendJson(req, .ok, detail, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/harness/versions")) {
        const file = queryParam(query, "file") orelse "system.md";
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const limit = parseQueryInt(query, "limit") orelse 50;
        const versions = try user.db.listHarnessVersions(agent_id, file, limit, arena);
        try sendJson(req, .ok, .{
            .agent_id = agent_id,
            .file = file,
            .versions = versions,
        }, arena);
        return true;
    }

    if (method == .GET and std.mem.startsWith(u8, path, "/api/inspect/harness/versions/")) {
        const id_str = path["/api/inspect/harness/versions/".len..];
        const ver_id = std.fmt.parseInt(i64, id_str, 10) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid version id" }, arena);
            return true;
        };
        const detail = (try user.db.getHarnessVersion(ver_id, arena)) orelse {
            try sendJson(req, .not_found, .{ .@"error" = "Version not found" }, arena);
            return true;
        };
        try sendJson(req, .ok, detail, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/harness")) {
        const file = queryParam(query, "file") orelse "system.md";
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const content = harness.readRawFile(state.io, agent_id, file, arena) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid harness file" }, arena);
            return true;
        };
        try sendJson(req, .ok, .{
            .agent_id = agent_id,
            .file = file,
            .content = content,
            .files = harness.managed_files,
        }, arena);
        return true;
    }

    if (method == .PUT and std.mem.eql(u8, path, "/api/inspect/harness")) {
        const body = try readBody(req, arena);
        const PatchReq = struct { file: []const u8, content: []const u8, agent_id: ?[]const u8 = null };
        const parsed = std.json.parseFromSliceLeaky(PatchReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const outcome = try harness.patchRawFile(user.db, state.io, agent_id, parsed.file, parsed.content, arena);
        if (!outcome.is_error) state.bump();
        try sendJson(req, if (outcome.is_error) .bad_request else .ok, .{
            .ok = !outcome.is_error,
            .message = outcome.output,
        }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/inspect/rollback")) {
        const body = try readBody(req, arena);
        const RollbackReq = struct { file: []const u8, agent_id: ?[]const u8 = null };
        const parsed = std.json.parseFromSliceLeaky(RollbackReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const ok = try harness.rollbackFile(user.db, state.io, agent_id, parsed.file, arena);
        if (ok) state.bump();
        try sendJson(req, if (ok) .ok else .bad_request, .{ .ok = ok }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/workspace")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const files = storage.listFilesMeta(state.io, agent_id, arena) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid agent_id" }, arena);
            return true;
        };
        var hits: []db_mod.WorkspaceHit = &.{};
        if (queryParam(query, "q")) |qr| {
            const decoded = try util.urlDecode(qr, arena);
            const trimmed = std.mem.trim(u8, decoded, " \t\r\n");
            if (trimmed.len > 0) {
                hits = user.db.searchWorkspaceForAgent(agent_id, trimmed, 50, arena) catch &.{};
            }
        }
        try sendJson(req, .ok, .{
            .agent_id = agent_id,
            .files = files,
            .hits = hits,
        }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/workspace/file")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const rel_raw = queryParam(query, "path") orelse {
            try sendJson(req, .bad_request, .{ .@"error" = "Missing path" }, arena);
            return true;
        };
        const rel_path = try util.urlDecode(rel_raw, arena);
        const content = storage.readRawFile(state.io, agent_id, rel_path, arena) catch |err| {
            const status: std.http.Status = if (err == error.FileNotFound) .not_found else .bad_request;
            try sendJson(req, status, .{ .@"error" = @errorName(err) }, arena);
            return true;
        };
        try sendJson(req, .ok, .{
            .agent_id = agent_id,
            .path = rel_path,
            .content = content,
            .size = content.len,
        }, arena);
        return true;
    }

    if (method == .PUT and std.mem.eql(u8, path, "/api/inspect/workspace/file")) {
        const body = try readBody(req, arena);
        const WriteReq = struct { agent_id: ?[]const u8 = null, path: []const u8, content: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(WriteReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        storage.writeFile(user.db, state.io, agent_id, parsed.path, parsed.content, arena) catch |err| {
            try sendJson(req, .bad_request, .{ .@"error" = @errorName(err) }, arena);
            return true;
        };
        state.bump();
        try sendJson(req, .ok, .{ .ok = true, .path = parsed.path, .size = parsed.content.len }, arena);
        return true;
    }

    if (method == .DELETE and std.mem.eql(u8, path, "/api/inspect/workspace/file")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const rel_raw = queryParam(query, "path") orelse {
            try sendJson(req, .bad_request, .{ .@"error" = "Missing path" }, arena);
            return true;
        };
        const rel_path = try util.urlDecode(rel_raw, arena);
        storage.deleteFile(user.db, state.io, agent_id, rel_path, arena) catch |err| {
            try sendJson(req, .bad_request, .{ .@"error" = @errorName(err) }, arena);
            return true;
        };
        state.bump();
        try sendJson(req, .ok, .{ .ok = true }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/kv")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const prefix_raw = queryParam(query, "prefix");
        const prefix: ?[]const u8 = if (prefix_raw) |p| try util.urlDecode(p, arena) else null;
        const entries = try user.db.listKvEntries(agent_id, prefix, arena);
        try sendJson(req, .ok, .{ .agent_id = agent_id, .entries = entries }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/kv/entry")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const key_raw = queryParam(query, "key") orelse {
            try sendJson(req, .bad_request, .{ .@"error" = "Missing key" }, arena);
            return true;
        };
        const key = try util.urlDecode(key_raw, arena);
        const val = (try user.db.kvGet(agent_id, key, arena)) orelse {
            try sendJson(req, .not_found, .{ .@"error" = "Key not found" }, arena);
            return true;
        };
        try sendJson(req, .ok, .{ .agent_id = agent_id, .key = key, .value_json = val }, arena);
        return true;
    }

    if (method == .PUT and std.mem.eql(u8, path, "/api/inspect/kv/entry")) {
        const body = try readBody(req, arena);
        const KvReq = struct { agent_id: ?[]const u8 = null, key: []const u8, value_json: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(KvReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        if (parsed.key.len == 0 or parsed.key.len > 256) {
            try sendJson(req, .bad_request, .{ .@"error" = "Key must be 1..256 bytes" }, arena);
            return true;
        }
        if (parsed.value_json.len > 512 * 1024) {
            try sendJson(req, .bad_request, .{ .@"error" = "value_json exceeds 512 KB limit" }, arena);
            return true;
        }
        // Validate that value_json is valid JSON
        _ = std.json.parseFromSliceLeaky(std.json.Value, arena, parsed.value_json, .{}) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "value_json must be valid JSON" }, arena);
            return true;
        };
        const agent_id = parsed.agent_id orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        try user.db.kvSet(agent_id, parsed.key, parsed.value_json);
        state.bump();
        try sendJson(req, .ok, .{ .ok = true }, arena);
        return true;
    }

    if (method == .DELETE and std.mem.eql(u8, path, "/api/inspect/kv/entry")) {
        const agent_id = queryParam(query, "agent_id") orelse try user.defaultAgentId(arena);
        if (!try user.db.agentExists(agent_id)) {
            try sendJson(req, .not_found, .{ .@"error" = "Agent not found" }, arena);
            return true;
        }
        const key_raw = queryParam(query, "key") orelse {
            try sendJson(req, .bad_request, .{ .@"error" = "Missing key" }, arena);
            return true;
        };
        const key = try util.urlDecode(key_raw, arena);
        const ok = try user.db.kvDelete(agent_id, key);
        if (ok) state.bump();
        try sendJson(req, .ok, .{ .ok = ok }, arena);
        return true;
    }

    if (method == .GET and std.mem.eql(u8, path, "/api/inspect/blobs")) {
        const q_raw = queryParam(query, "q");
        const q_decoded: ?[]const u8 = if (q_raw) |qr| try util.urlDecode(qr, arena) else null;
        const limit = parseQueryInt(query, "limit") orelse 60;
        const offset = parseQueryInt(query, "offset") orelse 0;
        const now_unix: i64 = @intCast(std.Io.Clock.real.now(state.io).toSeconds());
        const page = try user.db.listBlobs(limit, offset, q_decoded, now_unix, arena);
        try sendJson(req, .ok, page, arena);
        return true;
    }

    if (method == .GET and std.mem.startsWith(u8, path, "/api/inspect/blobs/") and std.mem.endsWith(u8, path, "/text")) {
        const inner = path["/api/inspect/blobs/".len .. path.len - "/text".len];
        const start_line: usize = @intCast(@max(1, parseQueryInt(query, "start_line") orelse 1));
        const end_line: usize = @intCast(@max(start_line, parseQueryInt(query, "end_line") orelse 250));
        const text = blobs.readText(user.db, state.io, inner, start_line, end_line, arena) catch |err| {
            try sendJson(req, .bad_request, .{ .@"error" = @errorName(err) }, arena);
            return true;
        };
        try sendJson(req, .ok, .{ .blob_id = inner, .text = text }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/inspect/schedules/cancel")) {
        const body = try readBody(req, arena);
        const CancelReq = struct { id: []const u8 };
        const parsed = std.json.parseFromSliceLeaky(CancelReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        const ok = try user.db.cancelScheduleById(parsed.id);
        if (ok) state.bump();
        try sendJson(req, .ok, .{ .ok = ok }, arena);
        return true;
    }

    if (method == .POST and std.mem.eql(u8, path, "/api/safemode")) {
        const body = try readBody(req, arena);
        const SafeReq = struct { enabled: bool };
        const parsed = std.json.parseFromSliceLeaky(SafeReq, arena, body, .{ .ignore_unknown_fields = true }) catch {
            try sendJson(req, .bad_request, .{ .@"error" = "Invalid JSON body" }, arena);
            return true;
        };
        state.setSafeMode(parsed.enabled);
        try sendJson(req, .ok, .{ .safe_mode = parsed.enabled }, arena);
        return true;
    }

    // Serve built Svelte app (`web/dist/`) for all non-API GET requests
    if (method == .GET and !std.mem.startsWith(u8, path, "/api/")) {
        try serveStatic(state.io, req, path, arena);
        return true;
    }

    try sendJson(req, .not_found, .{ .@"error" = "Not found" }, arena);
    return true;
}

fn runSchedulerLoop(state: *ServerState) void {
    while (true) {
        state.io.sleep(.fromMilliseconds(5000), .awake) catch return;

        var tick_arena = std.heap.ArenaAllocator.init(state.gpa);
        defer tick_arena.deinit();
        const alloc = tick_arena.allocator();

        const now_unix: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(state.io).nanoseconds, std.time.ns_per_s));
        const fired = state.db.claimDueSchedules(now_unix, alloc) catch |err| {
            std.debug.print("[schedule] tick error: {s}\n", .{@errorName(err)});
            continue;
        };
        if (fired.len > 0) {
            state.bump();
            for (fired) |item| {
                std.debug.print("[schedule] waking {s} ({s}): {s}\n", .{ item.agent_id, item.schedule_id, item.reason });
                spawnBackgroundTurn(state, item.agent_id);
            }
        }
    }
}

fn spawnBackgroundTurn(state: *ServerState, agent_id: []const u8) void {
    const group = state.tasks orelse return;

    // If a runner is already active for this agent, it will either steer mid-turn
    // or automatically loop on completion when it sees the newer inbound event id.
    {
        state.locks_mu.lockUncancelable(state.io);
        defer state.locks_mu.unlock(state.io);
        if (state.running_turns.contains(agent_id)) return;
        const key = state.gpa.dupe(u8, agent_id) catch return;
        state.running_turns.put(state.gpa, key, {}) catch {
            state.gpa.free(key);
            return;
        };
    }

    const aid_copy = state.gpa.dupe(u8, agent_id) catch {
        state.locks_mu.lockUncancelable(state.io);
        if (state.running_turns.fetchRemove(agent_id)) |kv| state.gpa.free(kv.key);
        state.locks_mu.unlock(state.io);
        return;
    };
    group.concurrent(state.io, runBackgroundTurn, .{ state, aid_copy }) catch |err| {
        std.debug.print("[bg-turn] spawn error: {s}\n", .{@errorName(err)});
        state.locks_mu.lockUncancelable(state.io);
        if (state.running_turns.fetchRemove(aid_copy)) |kv| state.gpa.free(kv.key);
        state.locks_mu.unlock(state.io);
        state.gpa.free(aid_copy);
    };
}

fn runBackgroundTurn(state: *ServerState, agent_id: []u8) void {
    defer state.gpa.free(agent_id);
    defer {
        state.locks_mu.lockUncancelable(state.io);
        if (state.running_turns.fetchRemove(agent_id)) |kv| state.gpa.free(kv.key);
        state.locks_mu.unlock(state.io);
    }

    const lock = state.getAgentLock(agent_id);
    lock.lockUncancelable(state.io);
    defer lock.unlock(state.io);

    state.setAgentWorking(agent_id, true);
    defer state.setAgentWorking(agent_id, false);

    var phase_ctx = AgentPhaseCtx{ .state = state, .agent_id = agent_id };

    // Loop if new inbound messages arrived right as the previous turn finished
    var consecutive: usize = 0;
    while (consecutive < 6) : (consecutive += 1) {
        var turn_arena = std.heap.ArenaAllocator.init(state.gpa);
        defer turn_arena.deinit();

        const safe_mode = state.isSafeMode();
        const result = loop.runTurn(
            state.db,
            state.client,
            state.io,
            state.api_key,
            agent_id,
            safe_mode,
            state.notifyHook(),
            phase_ctx.asHook(),
            state.wakeHook(),
            turn_arena.allocator(),
        ) catch |err| {
            const msg_err = loop.friendlyError(err);
            std.debug.print("[bg-turn] error on {s}: {s}\n", .{ agent_id, msg_err });
            state.setTurnError(agent_id, msg_err);
            return;
        };

        // Atomically check for newly arrived inbound events under `locks_mu` before releasing
        // `running_turns`, guaranteeing zero lost wakes under concurrent rapid-fire sends.
        state.locks_mu.lockUncancelable(state.io);
        const latest = state.db.latestInboundEventId(agent_id) catch 0;
        if (latest <= result.last_seen_event_id) {
            if (state.running_turns.fetchRemove(agent_id)) |kv| state.gpa.free(kv.key);
            state.locks_mu.unlock(state.io);
            return;
        }
        state.locks_mu.unlock(state.io);
    }
}

fn serveStatic(io: std.Io, req: *std.http.Server.Request, path: []const u8, arena: std.mem.Allocator) !void {
    const is_spa_route = std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/inspect");
    const rel = if (is_spa_route) "index.html" else std.mem.trimStart(u8, path, "/");

    if (rel.len == 0 or
        std.mem.find(u8, rel, "..") != null or
        std.mem.findScalar(u8, rel, '\\') != null or
        std.mem.findScalar(u8, rel, 0) != null)
    {
        try sendJson(req, .bad_request, .{ .@"error" = "Invalid path" }, arena);
        return;
    }

    const disk_path = try std.fmt.allocPrint(arena, "web/dist/{s}", .{rel});
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, disk_path, arena, .limited(8 * 1024 * 1024)) catch {
        try req.respond("Frontend not built yet. Run: cd web && pnpm build\n", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; charset=utf-8" }},
        });
        return;
    };

    const cache: []const u8 = if (std.mem.startsWith(u8, rel, "assets/"))
        "public, max-age=31536000, immutable"
    else
        "no-cache";

    try req.respond(bytes, .{
        .status = .ok,
        .extra_headers = &.{
            .{ .name = "content-type", .value = contentTypeFor(rel) },
            .{ .name = "cache-control", .value = cache },
        },
    });
}

fn contentTypeFor(path: []const u8) []const u8 {
    if (std.mem.endsWith(u8, path, ".html")) return "text/html; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".js")) return "application/javascript; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".css")) return "text/css; charset=utf-8";
    if (std.mem.endsWith(u8, path, ".svg")) return "image/svg+xml";
    if (std.mem.endsWith(u8, path, ".png")) return "image/png";
    if (std.mem.endsWith(u8, path, ".ico")) return "image/x-icon";
    if (std.mem.endsWith(u8, path, ".json")) return "application/json";
    return "application/octet-stream";
}

fn handleSse(state: *ServerState, req: *std.http.Server.Request) !void {
    var sse_buf: [1024]u8 = undefined;
    var body = try req.respondStreaming(&sse_buf, .{
        .respond_options = .{
            .status = .ok,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        },
    });

    var last_version: u64 = std.math.maxInt(u64);
    while (true) {
        var snap_arena = std.heap.ArenaAllocator.init(state.gpa);
        const snap = state.snapshot(snap_arena.allocator()) catch {
            snap_arena.deinit();
            return;
        };
        if (snap.version != last_version) {
            last_version = snap.version;
            const json = std.json.Stringify.valueAlloc(snap_arena.allocator(), .{
                .version = snap.version,
                .status = snap.status,
                .working_agent_id = snap.workingAgentId(),
                .working_phase = snap.working_phase,
                .working_agents = snap.working_agents,
                .safe_mode = snap.safe_mode,
                .last_error = snap.errorMessage(),
                .last_error_agent_id = snap.errorAgentId(),
            }, .{}) catch {
                snap_arena.deinit();
                return;
            };
            body.writer.writeAll("event: state\ndata: ") catch {
                snap_arena.deinit();
                return;
            };
            body.writer.writeAll(json) catch {
                snap_arena.deinit();
                return;
            };
            body.writer.writeAll("\n\n") catch {
                snap_arena.deinit();
                return;
            };
            body.writer.flush() catch {
                snap_arena.deinit();
                return;
            };
            body.flush() catch {
                snap_arena.deinit();
                return;
            };
        }
        snap_arena.deinit();

        // Sleep with 0% CPU until `cond.broadcast` or 20s heartbeat timeout
        state.state_mu.lockUncancelable(state.io);
        var timed_out = false;
        while (state.version == last_version) {
            state.cond.waitTimeout(state.io, &state.state_mu, .{
                .duration = .{ .raw = .fromSeconds(20), .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => {
                    timed_out = true;
                    break;
                },
                error.Canceled => {
                    state.state_mu.unlock(state.io);
                    return;
                },
            };
        }
        state.state_mu.unlock(state.io);

        if (timed_out) {
            body.writer.writeAll(": ping\n\n") catch return;
            body.writer.flush() catch return;
            body.flush() catch return;
        }
    }
}

fn readBody(req: *std.http.Server.Request, arena: std.mem.Allocator) ![]u8 {
    var buf: [4096]u8 = undefined;
    const reader = try req.readerExpectContinue(&buf);
    return try reader.allocRemaining(arena, .limited(2 * 1024 * 1024));
}

fn sendJson(req: *std.http.Server.Request, status: std.http.Status, val: anytype, arena: std.mem.Allocator) !void {
    const json = try std.json.Stringify.valueAlloc(arena, val, .{});
    try req.respond(json, .{
        .status = status,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "application/json" },
        },
    });
}

fn queryParam(query: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
    }
    return null;
}

fn parseQueryInt(query: []const u8, key: []const u8) ?i64 {
    const val = queryParam(query, key) orelse return null;
    return std.fmt.parseInt(i64, val, 10) catch null;
}
