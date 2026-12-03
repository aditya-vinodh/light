const std = @import("std");
const c = @import("sqlite_c.zig");
const lua_vm = @import("lua_vm.zig");
const cron = @import("cron.zig");
const util = @import("util.zig");

const schema =
    \\PRAGMA journal_mode = WAL;
    \\PRAGMA foreign_keys = ON;
    \\PRAGMA busy_timeout = 5000;
    \\
    \\CREATE TABLE IF NOT EXISTS agents (
    \\    id                 TEXT PRIMARY KEY,
    \\    name               TEXT NOT NULL,
    \\    avatar             TEXT NOT NULL DEFAULT '',
    \\    pinned             INTEGER NOT NULL DEFAULT 0,
    \\    section_id         TEXT NOT NULL DEFAULT '',
    \\    sort_order         INTEGER NOT NULL DEFAULT 0,
    \\    parent_id          TEXT REFERENCES agents(id),
    \\    kind               TEXT NOT NULL DEFAULT 'peer',
    \\    status             TEXT NOT NULL DEFAULT 'idle',
    \\    last_read_event_id INTEGER NOT NULL DEFAULT 0,
    \\    archived           INTEGER NOT NULL DEFAULT 0,
    \\    created_at         INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS agent_sections (
    \\    id         TEXT PRIMARY KEY,
    \\    name       TEXT NOT NULL,
    \\    sort_order INTEGER NOT NULL DEFAULT 0
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS events (
    \\    id          INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    agent_id    TEXT NOT NULL REFERENCES agents(id),
    \\    kind        TEXT NOT NULL,
    \\    role        TEXT NOT NULL DEFAULT '',
    \\    content     TEXT NOT NULL,
    \\    reply_to_id INTEGER REFERENCES events(id),
    \\    quotes      TEXT NOT NULL DEFAULT '',
    \\    attachments TEXT NOT NULL DEFAULT '',
    \\    request_id  TEXT UNIQUE,
    \\    created_at  INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS blobs (
    \\    sha256     TEXT PRIMARY KEY,
    \\    name       TEXT NOT NULL,
    \\    mime       TEXT NOT NULL,
    \\    size       INTEGER NOT NULL,
    \\    created_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS blob_uploads (
    \\    sha256      TEXT PRIMARY KEY REFERENCES blobs(sha256),
    \\    gemini_uri  TEXT NOT NULL,
    \\    gemini_name TEXT NOT NULL DEFAULT '',
    \\    mime        TEXT NOT NULL,
    \\    expires_at  INTEGER NOT NULL
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS agent_kv (
    \\    agent_id   TEXT NOT NULL REFERENCES agents(id),
    \\    key        TEXT NOT NULL,
    \\    value_json TEXT NOT NULL,
    \\    updated_at INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    PRIMARY KEY (agent_id, key)
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS schedules (
    \\    id           TEXT PRIMARY KEY,
    \\    agent_id     TEXT NOT NULL REFERENCES agents(id),
    \\    kind         TEXT NOT NULL,
    \\    next_run_at  INTEGER NOT NULL,
    \\    interval_sec INTEGER NOT NULL DEFAULT 0,
    \\    cron_expr    TEXT NOT NULL DEFAULT '',
    \\    reason       TEXT NOT NULL,
    \\    payload      TEXT NOT NULL DEFAULT '',
    \\    enabled      INTEGER NOT NULL DEFAULT 1,
    \\    last_run_at  INTEGER NOT NULL DEFAULT 0,
    \\    created_at   INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS reactions (
    \\    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    agent_id   TEXT NOT NULL REFERENCES agents(id),
    \\    event_id   INTEGER NOT NULL REFERENCES events(id),
    \\    actor      TEXT NOT NULL,
    \\    emoji      TEXT NOT NULL,
    \\    created_at INTEGER NOT NULL DEFAULT (unixepoch()),
    \\    UNIQUE(event_id, actor, emoji)
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS question_answers (
    \\    question_id INTEGER PRIMARY KEY REFERENCES events(id),
    \\    agent_id    TEXT NOT NULL REFERENCES agents(id),
    \\    selected    TEXT NOT NULL,
    \\    other_text  TEXT NOT NULL DEFAULT '',
    \\    created_at  INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\
    \\CREATE TABLE IF NOT EXISTS harness_versions (
    \\    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    \\    agent_id   TEXT NOT NULL REFERENCES agents(id),
    \\    file_name  TEXT NOT NULL,
    \\    content    TEXT NOT NULL,
    \\    is_lkg     INTEGER NOT NULL DEFAULT 0,
    \\    created_at INTEGER NOT NULL DEFAULT (unixepoch())
    \\);
    \\
    \\CREATE VIRTUAL TABLE IF NOT EXISTS workspace_fts USING fts5(
    \\    path UNINDEXED,
    \\    content
    \\);
    \\
    \\CREATE VIRTUAL TABLE IF NOT EXISTS events_fts USING fts5(
    \\    content,
    \\    content='events',
    \\    content_rowid='id'
    \\);
    \\
    \\CREATE TRIGGER IF NOT EXISTS events_ai AFTER INSERT ON events BEGIN
    \\    INSERT INTO events_fts(rowid, content) VALUES (new.id, new.content);
    \\END;
    \\
    \\CREATE TRIGGER IF NOT EXISTS events_ad AFTER DELETE ON events BEGIN
    \\    INSERT INTO events_fts(events_fts, rowid, content) VALUES('delete', old.id, old.content);
    \\END;
    \\
    \\CREATE INDEX IF NOT EXISTS idx_events_agent_kind_id ON events (agent_id, kind, id);
    \\CREATE INDEX IF NOT EXISTS idx_reactions_event ON reactions (event_id);
    \\CREATE INDEX IF NOT EXISTS idx_reactions_agent_event ON reactions (agent_id, event_id);
    \\CREATE INDEX IF NOT EXISTS idx_question_answers_agent ON question_answers (agent_id, question_id);
    \\CREATE INDEX IF NOT EXISTS idx_schedules_due ON schedules (enabled, next_run_at);
;

pub const WorkspaceHit = struct {
    path: []const u8,
    snippet: []const u8,
};

pub const SectionRow = struct {
    id: []const u8,
    name: []const u8,
    sort_order: i64,
};

pub const AgentRow = struct {
    id: []const u8,
    name: []const u8,
    avatar: []const u8,
    pinned: bool,
    section_id: []const u8,
    sort_order: i64,
    last_message: []const u8,
    kind: []const u8,
    status: []const u8,
    parent_id: ?[]const u8 = null,
    archived: bool = false,
    unread_count: i64 = 0,
    last_read_event_id: i64 = 0,
    created_at: i64,
};

pub const ScheduleRow = struct {
    id: []const u8,
    agent_id: []const u8,
    kind: []const u8,
    next_run_at: i64,
    interval_sec: i64,
    cron_expr: []const u8,
    reason: []const u8,
    payload: []const u8,
    enabled: bool,
    last_run_at: i64,
    created_at: i64,
};

pub const FiredSchedule = struct {
    schedule_id: []const u8,
    agent_id: []const u8,
    reason: []const u8,
    payload: []const u8,
    request_id: []const u8,
    fired_at: i64,
};

pub const Quote = struct {
    event_id: ?i64 = null,
    text: []const u8,
    start: ?i64 = null,
    end: ?i64 = null,
};

pub const ReplyPreview = struct {
    id: i64,
    role: []const u8,
    text: []const u8,
};

pub const ReactionGroup = struct {
    emoji: []const u8,
    actors: []const []const u8,
};

pub const MessageReactions = struct {
    event_id: i64,
    reactions: []const ReactionGroup,
};

pub const QuestionSpec = struct {
    question: []const u8,
    options: []const []const u8,
    multi_select: bool = false,
    allow_other: bool = true,
};

pub const QuestionAnswer = struct {
    selected: []const []const u8,
    other_text: []const u8 = "",
    created_at: i64 = 0,
};

pub const QuestionCard = struct {
    question: []const u8,
    options: []const []const u8,
    multi_select: bool = false,
    allow_other: bool = true,
    answer: ?QuestionAnswer = null,
};

pub const QuestionAnswerItem = struct {
    question_id: i64,
    answer: QuestionAnswer,
};

pub const Attachment = struct {
    blob_id: []const u8,
    name: []const u8,
    mime: []const u8,
    size: i64,
};

pub const BlobRow = struct {
    blob_id: []const u8,
    name: []const u8,
    mime: []const u8,
    size: i64,
    created_at: i64 = 0,
};

pub const BlobUploadRow = struct {
    blob_id: []const u8,
    gemini_uri: []const u8,
    gemini_name: []const u8,
    mime: []const u8,
    expires_at: i64,
};

pub const InspectEventSummary = struct {
    id: i64,
    agent_id: []const u8,
    kind: []const u8,
    role: []const u8,
    preview: []const u8,
    content_bytes: i64,
    reply_to_id: ?i64 = null,
    has_attachments: bool = false,
    created_at: i64,
};

pub const InspectEventsOpts = struct {
    agent_id: ?[]const u8 = null,
    kind: ?[]const u8 = null,
    query: ?[]const u8 = null,
    before_id: ?i64 = null,
    after_id: ?i64 = null,
    limit: i64 = 100,
};

pub const InspectEventsPage = struct {
    events: []const InspectEventSummary,
    has_more: bool,
};

pub const InspectEventDetail = struct {
    id: i64,
    agent_id: []const u8,
    kind: []const u8,
    role: []const u8,
    content: []const u8,
    content_bytes: i64,
    reply_to_id: ?i64 = null,
    quotes: []const Quote = &.{},
    attachments: []const Attachment = &.{},
    request_id: ?[]const u8 = null,
    created_at: i64,
};

pub const AgentEventCount = struct {
    agent_id: []const u8,
    count: i64,
};

pub const InspectStats = struct {
    total_events: i64 = 0,
    turn_count: i64 = 0,
    total_input_tokens: i64 = 0,
    total_cached_tokens: i64 = 0,
    total_output_tokens: i64 = 0,
    avg_duration_ms: i64 = 0,
    agent_counts: []const AgentEventCount = &.{},
};

pub const KvEntryRow = struct {
    key: []const u8,
    preview: []const u8,
    value_bytes: i64,
    updated_at: i64,
};

pub const InspectBlobRow = struct {
    blob_id: []const u8,
    name: []const u8,
    mime: []const u8,
    size: i64,
    created_at: i64,
    gemini_cached: bool,
    gemini_expires_at: i64,
};

pub const InspectBlobsPage = struct {
    blobs: []const InspectBlobRow,
    total_count: i64,
    has_more: bool,
};

pub const HarnessVersionSummary = struct {
    id: i64,
    is_lkg: bool,
    content_bytes: i64,
    created_at: i64,
};

pub const HarnessVersionDetail = struct {
    id: i64,
    agent_id: []const u8,
    file_name: []const u8,
    content: []const u8,
    is_lkg: bool,
    created_at: i64,
};

pub const AgentSelfInfo = struct {
    agent_id: []const u8,
    name: []const u8,
    kind: []const u8,
};

pub const ChatMessage = struct {
    id: i64,
    kind: []const u8 = "text",
    role: []const u8,
    text: []const u8,
    created_at: i64,
    reply_to: ?ReplyPreview = null,
    quotes: []const Quote = &.{},
    attachments: []const Attachment = &.{},
    reactions: []const ReactionGroup = &.{},
    card: ?QuestionCard = null,
};

pub const ChatPageOpts = struct {
    agent_id: []const u8,
    before_id: ?i64 = null,
    after_id: ?i64 = null,
    around_id: ?i64 = null,
    limit: i64 = 40,
};

pub const ChatPage = struct {
    messages: []ChatMessage,
    has_more: bool,
    has_newer: bool = false,
};

pub const EventRow = struct {
    id: i64,
    agent_id: []const u8,
    kind: []const u8,
    role: []const u8,
    content: []const u8,
    created_at: i64,
};

pub const ReadEventsOpts = struct {
    agent_id: []const u8 = "main",
    after_id: ?i64 = null,
    before_id: ?i64 = null,
    since: ?i64 = null, // unix timestamp (inclusive)
    until: ?i64 = null, // unix timestamp (inclusive)
    kind: ?[]const u8 = null,
    limit: i64 = 50,
    newest_first: bool = false,
};

/// Wraps each word in double quotes so symbols like `.`, `-`, or `:` never cause FTS5 syntax errors.
/// When `prefix` is true, appends `*` so partial words match as the user types.
fn escapeFtsQuery(query: []const u8, prefix: bool, arena: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, query, " \t\r\n");
    while (it.next()) |tok| {
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.append(arena, '"');
        for (tok) |ch| {
            if (ch == '"') try out.append(arena, '"');
            try out.append(arena, ch);
        }
        try out.append(arena, '"');
        if (prefix) try out.append(arena, '*');
    }
    return try out.toOwnedSlice(arena);
}

pub const Db = struct {
    handle: *c.Sqlite3,
    io: std.Io,
    mu: std.Io.Mutex = .init,

    pub fn open(path: [*:0]const u8, io: std.Io) !Db {
        var handle: ?*c.Sqlite3 = null;
        if (c.sqlite3_open(path, &handle) != c.OK) {
            if (handle) |h| _ = c.sqlite3_close(h);
            return error.SqliteOpenFailed;
        }
        const db = handle.?;
        errdefer _ = c.sqlite3_close(db);

        try c.exec(db, schema);
        // Safe idempotent migrations for existing databases.
        _ = c.sqlite3_exec(db, "ALTER TABLE agents ADD COLUMN avatar TEXT NOT NULL DEFAULT '';", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE agents ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE agents ADD COLUMN section_id TEXT NOT NULL DEFAULT '';", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE agents ADD COLUMN sort_order INTEGER NOT NULL DEFAULT 0;", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE agents ADD COLUMN last_read_event_id INTEGER NOT NULL DEFAULT 0;", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE agents ADD COLUMN archived INTEGER NOT NULL DEFAULT 0;", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE events ADD COLUMN reply_to_id INTEGER REFERENCES events(id);", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE events ADD COLUMN quotes TEXT NOT NULL DEFAULT '';", null, null, null);
        _ = c.sqlite3_exec(db, "ALTER TABLE events ADD COLUMN attachments TEXT NOT NULL DEFAULT '';", null, null, null);
        return .{ .handle = db, .io = io };
    }

    pub fn close(self: *Db) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        _ = c.sqlite3_close(self.handle);
    }

    fn beginImmediateUnlocked(self: *Db) !void {
        try c.exec(self.handle, "BEGIN IMMEDIATE;");
    }

    fn commitUnlocked(self: *Db) !void {
        try c.exec(self.handle, "COMMIT;");
    }

    fn rollbackUnlocked(self: *Db) void {
        _ = c.sqlite3_exec(self.handle, "ROLLBACK;", null, null, null);
    }

    pub fn listAllAgentIds(self: *Db, arena: std.mem.Allocator) ![][]const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "SELECT id FROM agents ORDER BY created_at ASC");
        defer _ = c.sqlite3_finalize(stmt);

        var list: std.ArrayList([]const u8) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, try arena.dupe(u8, c.columnText(stmt, 0)));
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn ensureMainAgent(self: *Db) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const check = try c.prepare(self.handle, "SELECT COUNT(*) FROM agents WHERE kind = 'peer'");
        defer _ = c.sqlite3_finalize(check);
        if (c.sqlite3_step(check) == c.ROW and c.sqlite3_column_int64(check, 0) > 0) {
            return;
        }
        try c.exec(
            self.handle,
            "INSERT OR IGNORE INTO agents (id, name, kind) VALUES ('main', 'Nova', 'peer');",
        );
    }

    pub fn firstPeerAgentId(self: *Db, arena: std.mem.Allocator) !?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT id FROM agents WHERE kind = 'peer' ORDER BY sort_order ASC, created_at ASC, id ASC LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) == c.ROW) {
            return try arena.dupe(u8, c.columnText(stmt, 0));
        }
        return null;
    }

    pub fn latestTurnError(self: *Db, agent_id: []const u8, arena: std.mem.Allocator) !?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT kind, content FROM events WHERE agent_id = ?1 ORDER BY id DESC LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        if (c.sqlite3_step(stmt) == c.ROW) {
            if (std.mem.eql(u8, c.columnText(stmt, 0), "turn_error")) {
                return try arena.dupe(u8, c.columnText(stmt, 1));
            }
        }
        return null;
    }

    pub fn listPeerAgents(self: *Db, arena: std.mem.Allocator) ![]AgentRow {
        return self.listAgents("peer", false, arena);
    }

    pub fn listAgents(self: *Db, kind_filter: ?[]const u8, include_archived: bool, arena: std.mem.Allocator) ![]AgentRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            \\SELECT a.id, a.name, a.avatar, a.pinned, a.section_id, a.sort_order,
            \\       COALESCE((SELECT CASE WHEN e.kind = 'question' THEN COALESCE(json_extract(e.content, '$.question'), e.content) ELSE e.content END FROM events e WHERE e.agent_id = a.id AND e.kind IN ('user_msg', 'model_msg', 'question') ORDER BY e.id DESC LIMIT 1), ''),
            \\       a.kind, a.status, COALESCE(a.parent_id, ''), a.archived,
            \\       (SELECT COUNT(*) FROM events e WHERE e.agent_id = a.id AND e.kind IN ('model_msg', 'question') AND e.id > a.last_read_event_id),
            \\       a.last_read_event_id, a.created_at
            \\FROM agents a
            \\WHERE (?1 IS NULL OR a.kind = ?1)
            \\  AND (?2 = 1 OR a.archived = 0)
            \\ORDER BY a.sort_order ASC, a.created_at ASC, a.id ASC
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindOptText(stmt, 1, kind_filter);
        if (c.sqlite3_bind_int64(stmt, 2, if (include_archived) 1 else 0) != c.OK) return error.SqliteError;

        var list: std.ArrayList(AgentRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                const raw_parent = c.columnText(stmt, 9);
                try list.append(arena, .{
                    .id = try arena.dupe(u8, c.columnText(stmt, 0)),
                    .name = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .avatar = try arena.dupe(u8, c.columnText(stmt, 2)),
                    .pinned = c.sqlite3_column_int64(stmt, 3) != 0,
                    .section_id = try arena.dupe(u8, c.columnText(stmt, 4)),
                    .sort_order = c.sqlite3_column_int64(stmt, 5),
                    .last_message = try arena.dupe(u8, c.columnText(stmt, 6)),
                    .kind = try arena.dupe(u8, c.columnText(stmt, 7)),
                    .status = try arena.dupe(u8, c.columnText(stmt, 8)),
                    .parent_id = if (raw_parent.len > 0) try arena.dupe(u8, raw_parent) else null,
                    .archived = c.sqlite3_column_int64(stmt, 10) != 0,
                    .unread_count = c.sqlite3_column_int64(stmt, 11),
                    .last_read_event_id = c.sqlite3_column_int64(stmt, 12),
                    .created_at = c.sqlite3_column_int64(stmt, 13),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn createAgent(
        self: *Db,
        id: []const u8,
        name: []const u8,
        kind: []const u8,
        parent_id: ?[]const u8,
        section_id: []const u8,
    ) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "INSERT INTO agents (id, name, kind, parent_id, section_id, sort_order) VALUES (?1, ?2, ?3, ?4, ?5, (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM agents))",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, id);
        try c.bindText(stmt, 2, name);
        try c.bindText(stmt, 3, kind);
        try c.bindOptText(stmt, 4, parent_id);
        try c.bindText(stmt, 5, section_id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn archiveAgent(self: *Db, id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "UPDATE agents SET archived = 1 WHERE id = ?1 AND kind = 'worker'");
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    pub fn markAgentRead(self: *Db, agent_id: []const u8, up_to_event_id: ?i64) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            \\UPDATE agents
            \\SET last_read_event_id = MAX(
            \\  last_read_event_id,
            \\  COALESCE(?2, (SELECT COALESCE(MAX(id), 0) FROM events WHERE agent_id = ?1 AND kind IN ('model_msg', 'question')), 0)
            \\)
            \\WHERE id = ?1
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        try c.bindOptInt(stmt, 2, up_to_event_id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    pub fn listSections(self: *Db, arena: std.mem.Allocator) ![]SectionRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT id, name, sort_order FROM agent_sections ORDER BY sort_order ASC, id ASC",
        );
        defer _ = c.sqlite3_finalize(stmt);

        var list: std.ArrayList(SectionRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .id = try arena.dupe(u8, c.columnText(stmt, 0)),
                    .name = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .sort_order = c.sqlite3_column_int64(stmt, 2),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn createSection(self: *Db, id: []const u8, name: []const u8) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "INSERT INTO agent_sections (id, name, sort_order) VALUES (?1, ?2, (SELECT COALESCE(MAX(sort_order), -1) + 1 FROM agent_sections))",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, id);
        try c.bindText(stmt, 2, name);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn renameSection(self: *Db, id: []const u8, name: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "UPDATE agent_sections SET name = ?1 WHERE id = ?2");
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, name);
        try c.bindText(stmt, 2, id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    pub fn deleteSection(self: *Db, id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.beginImmediateUnlocked();
        errdefer self.rollbackUnlocked();
        {
            const clear_stmt = try c.prepare(self.handle, "UPDATE agents SET section_id = '' WHERE section_id = ?1");
            defer _ = c.sqlite3_finalize(clear_stmt);
            try c.bindText(clear_stmt, 1, id);
            if (c.sqlite3_step(clear_stmt) != c.DONE) return error.SqliteError;
        }
        const deleted = blk: {
            const stmt = try c.prepare(self.handle, "DELETE FROM agent_sections WHERE id = ?1");
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindText(stmt, 1, id);
            if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
            break :blk c.sqlite3_changes(self.handle) > 0;
        };
        try self.commitUnlocked();
        return deleted;
    }

    pub fn updateSectionOrder(self: *Db, id: []const u8, sort_order: i64) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "UPDATE agent_sections SET sort_order = ?1 WHERE id = ?2");
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, sort_order) != c.OK) return error.SqliteError;
        try c.bindText(stmt, 2, id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn agentExists(self: *Db, id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "SELECT 1 FROM agents WHERE id = ?1 LIMIT 1");
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, id);
        return c.sqlite3_step(stmt) == c.ROW;
    }

    pub fn renameAgent(self: *Db, id: []const u8, name: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "UPDATE agents SET name = ?1 WHERE id = ?2");
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, name);
        try c.bindText(stmt, 2, id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    pub fn updateAgentAvatar(self: *Db, id: []const u8, avatar: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "UPDATE agents SET avatar = ?1 WHERE id = ?2");
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, avatar);
        try c.bindText(stmt, 2, id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    pub fn deleteAgent(self: *Db, id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.beginImmediateUnlocked();
        errdefer self.rollbackUnlocked();

        // Determine the agent's kind; keep at least one peer agent so the app always has a conversation.
        const is_peer = blk: {
            const kstmt = try c.prepare(self.handle, "SELECT kind FROM agents WHERE id = ?1 LIMIT 1");
            defer _ = c.sqlite3_finalize(kstmt);
            try c.bindText(kstmt, 1, id);
            if (c.sqlite3_step(kstmt) != c.ROW) {
                self.rollbackUnlocked();
                return false;
            }
            break :blk std.mem.eql(u8, c.columnText(kstmt, 0), "peer");
        };

        if (is_peer) {
            const cnt = try c.prepare(self.handle, "SELECT COUNT(*) FROM agents WHERE kind = 'peer'");
            defer _ = c.sqlite3_finalize(cnt);
            if (c.sqlite3_step(cnt) == c.ROW and c.sqlite3_column_int64(cnt, 0) <= 1) {
                self.rollbackUnlocked();
                return false;
            }
        }

        inline for (.{
            "DELETE FROM question_answers WHERE agent_id = ?1",
            "DELETE FROM reactions WHERE agent_id = ?1",
            "DELETE FROM harness_versions WHERE agent_id = ?1",
            "DELETE FROM agent_kv WHERE agent_id = ?1",
            "DELETE FROM schedules WHERE agent_id = ?1",
            "UPDATE agents SET parent_id = NULL WHERE parent_id = ?1",
            "DELETE FROM events WHERE agent_id = ?1",
        }) |sql| {
            const stmt = try c.prepare(self.handle, sql);
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindText(stmt, 1, id);
            if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        }

        // Remove private workspace FTS entries (`<agent_id>/...`)
        {
            var pat_buf: [80]u8 = undefined;
            if (std.fmt.bufPrint(&pat_buf, "{s}/%", .{id})) |pat| {
                const fts_stmt = try c.prepare(self.handle, "DELETE FROM workspace_fts WHERE path LIKE ?1");
                defer _ = c.sqlite3_finalize(fts_stmt);
                try c.bindText(fts_stmt, 1, pat);
                if (c.sqlite3_step(fts_stmt) != c.DONE) return error.SqliteError;
            } else |_| {}
        }

        const deleted = blk: {
            const stmt = try c.prepare(self.handle, "DELETE FROM agents WHERE id = ?1");
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindText(stmt, 1, id);
            if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
            break :blk c.sqlite3_changes(self.handle) > 0;
        };

        try self.commitUnlocked();
        return deleted;
    }

    pub fn updateAgentPlacement(
        self: *Db,
        id: []const u8,
        pinned: ?bool,
        section_id: ?[]const u8,
        sort_order: ?i64,
    ) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (pinned) |p| {
            const stmt = try c.prepare(self.handle, "UPDATE agents SET pinned = ?1 WHERE id = ?2");
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_bind_int64(stmt, 1, if (p) 1 else 0) != c.OK) return error.SqliteError;
            try c.bindText(stmt, 2, id);
            if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        }
        if (section_id) |sid| {
            const stmt = try c.prepare(self.handle, "UPDATE agents SET section_id = ?1 WHERE id = ?2");
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindText(stmt, 1, sid);
            try c.bindText(stmt, 2, id);
            if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        }
        if (sort_order) |ord| {
            const stmt = try c.prepare(self.handle, "UPDATE agents SET sort_order = ?1 WHERE id = ?2");
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_bind_int64(stmt, 1, ord) != c.OK) return error.SqliteError;
            try c.bindText(stmt, 2, id);
            if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        }
    }

    fn parseQuotes(raw: []const u8, arena: std.mem.Allocator) []const Quote {
        if (raw.len == 0) return &.{};
        return std.json.parseFromSliceLeaky([]const Quote, arena, raw, .{
            .ignore_unknown_fields = true,
        }) catch &.{};
    }

    fn parseAttachments(raw: []const u8, arena: std.mem.Allocator) []const Attachment {
        if (raw.len == 0) return &.{};
        return std.json.parseFromSliceLeaky([]const Attachment, arena, raw, .{
            .ignore_unknown_fields = true,
        }) catch &.{};
    }

    fn parseStringSlice(raw: []const u8, arena: std.mem.Allocator) []const []const u8 {
        if (raw.len == 0) return &.{};
        return std.json.parseFromSliceLeaky([]const []const u8, arena, raw, .{}) catch &.{};
    }

    fn readChatMessageRow(stmt: *c.Stmt, arena: std.mem.Allocator) !ChatMessage {
        const id = c.sqlite3_column_int64(stmt, 0);
        const kind = try arena.dupe(u8, c.columnText(stmt, 1));
        const role = try arena.dupe(u8, c.columnText(stmt, 2));
        const raw_content = try arena.dupe(u8, c.columnText(stmt, 3));
        const created_at = c.sqlite3_column_int64(stmt, 4);

        const reply_id = c.columnOptInt(stmt, 5);
        const reply_to: ?ReplyPreview = if (reply_id) |rid| .{
            .id = rid,
            .role = try arena.dupe(u8, c.columnText(stmt, 6)),
            .text = try arena.dupe(u8, c.columnText(stmt, 7)),
        } else null;
        const quotes_raw = c.columnText(stmt, 8);
        const quotes = if (quotes_raw.len > 0) parseQuotes(try arena.dupe(u8, quotes_raw), arena) else &.{};

        var card: ?QuestionCard = null;
        var text: []const u8 = raw_content;
        if (std.mem.eql(u8, kind, "question")) {
            if (std.json.parseFromSliceLeaky(QuestionSpec, arena, raw_content, .{
                .ignore_unknown_fields = true,
            })) |spec| {
                const answered_qid = c.columnOptInt(stmt, 9);
                const answer: ?QuestionAnswer = if (answered_qid != null) .{
                    .selected = parseStringSlice(try arena.dupe(u8, c.columnText(stmt, 10)), arena),
                    .other_text = try arena.dupe(u8, c.columnText(stmt, 11)),
                    .created_at = c.sqlite3_column_int64(stmt, 12),
                } else null;
                card = .{
                    .question = spec.question,
                    .options = spec.options,
                    .multi_select = spec.multi_select,
                    .allow_other = spec.allow_other,
                    .answer = answer,
                };
                text = spec.question;
            } else |_| {}
        }

        const att_raw = c.columnText(stmt, 13);
        const attachments = if (att_raw.len > 0) parseAttachments(try arena.dupe(u8, att_raw), arena) else &.{};

        return .{
            .id = id,
            .kind = kind,
            .role = role,
            .text = text,
            .created_at = created_at,
            .reply_to = reply_to,
            .quotes = quotes,
            .attachments = attachments,
            .card = card,
        };
    }

    pub fn loadQuestionAnswersForRange(
        self: *Db,
        agent_id: []const u8,
        min_id: i64,
        max_id: i64,
        arena: std.mem.Allocator,
    ) ![]QuestionAnswerItem {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT question_id, selected, other_text, created_at FROM question_answers WHERE agent_id = ?1 AND question_id >= ?2 AND question_id <= ?3 ORDER BY question_id ASC",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        if (c.sqlite3_bind_int64(stmt, 2, min_id) != c.OK) return error.SqliteError;
        if (c.sqlite3_bind_int64(stmt, 3, max_id) != c.OK) return error.SqliteError;

        var list: std.ArrayList(QuestionAnswerItem) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .question_id = c.sqlite3_column_int64(stmt, 0),
                    .answer = .{
                        .selected = parseStringSlice(try arena.dupe(u8, c.columnText(stmt, 1)), arena),
                        .other_text = try arena.dupe(u8, c.columnText(stmt, 2)),
                        .created_at = c.sqlite3_column_int64(stmt, 3),
                    },
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn loadReactionsForRange(
        self: *Db,
        agent_id: []const u8,
        min_id: i64,
        max_id: i64,
        arena: std.mem.Allocator,
    ) ![]MessageReactions {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.loadReactionsForRangeUnlocked(agent_id, min_id, max_id, arena);
    }

    fn loadReactionsForRangeUnlocked(
        self: *Db,
        agent_id: []const u8,
        min_id: i64,
        max_id: i64,
        arena: std.mem.Allocator,
    ) ![]MessageReactions {
        const stmt = try c.prepare(
            self.handle,
            "SELECT event_id, emoji, actor FROM reactions WHERE agent_id = ?1 AND event_id >= ?2 AND event_id <= ?3 ORDER BY event_id ASC, id ASC",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        if (c.sqlite3_bind_int64(stmt, 2, min_id) != c.OK) return error.SqliteError;
        if (c.sqlite3_bind_int64(stmt, 3, max_id) != c.OK) return error.SqliteError;

        const GroupBuilder = struct {
            emoji: []const u8,
            actors: std.ArrayList([]const u8),
        };
        const MsgBuilder = struct {
            event_id: i64,
            groups: std.ArrayList(GroupBuilder),
        };

        var builders: std.ArrayList(MsgBuilder) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                const eid = c.sqlite3_column_int64(stmt, 0);
                const emoji = try arena.dupe(u8, c.columnText(stmt, 1));
                const actor = try arena.dupe(u8, c.columnText(stmt, 2));

                if (builders.items.len == 0 or builders.items[builders.items.len - 1].event_id != eid) {
                    try builders.append(arena, .{ .event_id = eid, .groups = .empty });
                }
                var mb = &builders.items[builders.items.len - 1];

                var found = false;
                for (mb.groups.items) |*g| {
                    if (std.mem.eql(u8, g.emoji, emoji)) {
                        try g.actors.append(arena, actor);
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    var actors: std.ArrayList([]const u8) = .empty;
                    try actors.append(arena, actor);
                    try mb.groups.append(arena, .{ .emoji = emoji, .actors = actors });
                }
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }

        const out = try arena.alloc(MessageReactions, builders.items.len);
        for (builders.items, 0..) |*mb, i| {
            const groups = try arena.alloc(ReactionGroup, mb.groups.items.len);
            for (mb.groups.items, 0..) |*g, j| {
                groups[j] = .{
                    .emoji = g.emoji,
                    .actors = try g.actors.toOwnedSlice(arena),
                };
            }
            out[i] = .{ .event_id = mb.event_id, .reactions = groups };
        }
        return out;
    }

    fn attachReactionsUnlocked(self: *Db, agent_id: []const u8, msgs: []ChatMessage, arena: std.mem.Allocator) !void {
        if (msgs.len == 0) return;
        const min_id = msgs[0].id;
        const max_id = msgs[msgs.len - 1].id;
        const rx_list = try self.loadReactionsForRangeUnlocked(agent_id, min_id, max_id, arena);
        if (rx_list.len == 0) return;

        var rx_idx: usize = 0;
        for (msgs) |*m| {
            while (rx_idx < rx_list.len and rx_list[rx_idx].event_id < m.id) : (rx_idx += 1) {}
            if (rx_idx < rx_list.len and rx_list[rx_idx].event_id == m.id) {
                m.reactions = rx_list[rx_idx].reactions;
                rx_idx += 1;
            }
        }
    }

    pub fn loadChatPage(self: *Db, opts: ChatPageOpts, arena: std.mem.Allocator) !ChatPage {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const select_cols =
            "SELECT e.id, e.kind, e.role, e.content, e.created_at, e.reply_to_id, COALESCE(r.role, ''), COALESCE(CASE WHEN r.kind = 'question' THEN COALESCE(json_extract(r.content, '$.question'), r.content) ELSE r.content END, ''), e.quotes, qa.question_id, COALESCE(qa.selected, ''), COALESCE(qa.other_text, ''), COALESCE(qa.created_at, 0), e.attachments FROM events e LEFT JOIN events r ON r.id = e.reply_to_id LEFT JOIN question_answers qa ON qa.question_id = e.id ";

        // 1. Centered window around a target message (`around_id`) for jump-to-search / jump-to-reply
        if (opts.around_id) |around_id| {
            const half: i64 = @max(1, @divTrunc(opts.limit, 2));
            const half_usize: usize = @intCast(half);

            var older_list: std.ArrayList(ChatMessage) = .empty;
            {
                const stmt = try c.prepare(
                    self.handle,
                    select_cols ++ "WHERE e.agent_id = ?1 AND e.kind IN ('user_msg', 'model_msg', 'question') AND e.id <= ?2 ORDER BY e.id DESC LIMIT ?3",
                );
                defer _ = c.sqlite3_finalize(stmt);
                try c.bindText(stmt, 1, opts.agent_id);
                if (c.sqlite3_bind_int64(stmt, 2, around_id) != c.OK) return error.SqliteError;
                if (c.sqlite3_bind_int64(stmt, 3, half + 1) != c.OK) return error.SqliteError;

                while (true) {
                    const rc = c.sqlite3_step(stmt);
                    if (rc == c.ROW) {
                        try older_list.append(arena, try readChatMessageRow(stmt, arena));
                    } else if (rc == c.DONE) {
                        break;
                    } else {
                        return error.SqliteError;
                    }
                }
            }
            const has_more = older_list.items.len > half_usize;
            if (has_more) _ = older_list.pop();
            std.mem.reverse(ChatMessage, older_list.items);

            var newer_list: std.ArrayList(ChatMessage) = .empty;
            {
                const stmt = try c.prepare(
                    self.handle,
                    select_cols ++ "WHERE e.agent_id = ?1 AND e.kind IN ('user_msg', 'model_msg', 'question') AND e.id > ?2 ORDER BY e.id ASC LIMIT ?3",
                );
                defer _ = c.sqlite3_finalize(stmt);
                try c.bindText(stmt, 1, opts.agent_id);
                if (c.sqlite3_bind_int64(stmt, 2, around_id) != c.OK) return error.SqliteError;
                if (c.sqlite3_bind_int64(stmt, 3, half + 1) != c.OK) return error.SqliteError;

                while (true) {
                    const rc = c.sqlite3_step(stmt);
                    if (rc == c.ROW) {
                        try newer_list.append(arena, try readChatMessageRow(stmt, arena));
                    } else if (rc == c.DONE) {
                        break;
                    } else {
                        return error.SqliteError;
                    }
                }
            }
            const has_newer = newer_list.items.len > half_usize;
            if (has_newer) _ = newer_list.pop();

            try older_list.appendSlice(arena, newer_list.items);
            const slice = try older_list.toOwnedSlice(arena);
            try self.attachReactionsUnlocked(opts.agent_id, slice, arena);
            return .{
                .messages = slice,
                .has_more = has_more,
                .has_newer = has_newer,
            };
        }

        // 2. Forward pagination / live append (`after_id`)
        if (opts.after_id) |after_id| {
            const stmt = try c.prepare(
                self.handle,
                select_cols ++ "WHERE e.agent_id = ?1 AND e.kind IN ('user_msg', 'model_msg', 'question') AND e.id > ?2 ORDER BY e.id ASC LIMIT ?3",
            );
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindText(stmt, 1, opts.agent_id);
            if (c.sqlite3_bind_int64(stmt, 2, after_id) != c.OK) return error.SqliteError;
            if (c.sqlite3_bind_int64(stmt, 3, opts.limit + 1) != c.OK) return error.SqliteError;

            var list: std.ArrayList(ChatMessage) = .empty;
            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.ROW) {
                    try list.append(arena, try readChatMessageRow(stmt, arena));
                } else if (rc == c.DONE) {
                    break;
                } else {
                    return error.SqliteError;
                }
            }
            const has_newer = list.items.len > @as(usize, @intCast(opts.limit));
            if (has_newer) _ = list.pop();
            const slice = try list.toOwnedSlice(arena);
            try self.attachReactionsUnlocked(opts.agent_id, slice, arena);
            return .{
                .messages = slice,
                .has_more = false,
                .has_newer = has_newer,
            };
        }

        // 3. Initial load or backward pagination (`before_id`)
        const stmt = try c.prepare(
            self.handle,
            select_cols ++ "WHERE e.agent_id = ?1 AND e.kind IN ('user_msg', 'model_msg', 'question') AND (?2 IS NULL OR e.id < ?2) ORDER BY e.id DESC LIMIT ?3",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, opts.agent_id);
        try c.bindOptInt(stmt, 2, opts.before_id);
        if (c.sqlite3_bind_int64(stmt, 3, opts.limit + 1) != c.OK) return error.SqliteError;

        var list: std.ArrayList(ChatMessage) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, try readChatMessageRow(stmt, arena));
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }

        const has_more = list.items.len > @as(usize, @intCast(opts.limit));
        if (has_more) _ = list.pop();

        std.mem.reverse(ChatMessage, list.items);
        const slice = try list.toOwnedSlice(arena);
        try self.attachReactionsUnlocked(opts.agent_id, slice, arena);
        return .{
            .messages = slice,
            .has_more = has_more,
            .has_newer = false,
        };
    }

    pub fn messageBelongsToAgent(self: *Db, event_id: i64, agent_id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT 1 FROM events WHERE id = ?1 AND agent_id = ?2 AND kind IN ('user_msg', 'model_msg', 'question') LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, event_id) != c.OK) return error.SqliteError;
        try c.bindText(stmt, 2, agent_id);
        return c.sqlite3_step(stmt) == c.ROW;
    }

    pub fn getQuestionSpec(self: *Db, question_id: i64, agent_id: []const u8, arena: std.mem.Allocator) !?QuestionSpec {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT content FROM events WHERE id = ?1 AND agent_id = ?2 AND kind = 'question' LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, question_id) != c.OK) return error.SqliteError;
        try c.bindText(stmt, 2, agent_id);
        if (c.sqlite3_step(stmt) != c.ROW) return null;
        const raw = try arena.dupe(u8, c.columnText(stmt, 0));
        return std.json.parseFromSliceLeaky(QuestionSpec, arena, raw, .{
            .ignore_unknown_fields = true,
        }) catch null;
    }

    /// Atomically saves a user's answer to `question_id` and appends a `question_answer` event.
    /// Returns `true` if newly recorded, `false` if this question was already answered (idempotent).
    pub fn saveQuestionAnswer(
        self: *Db,
        agent_id: []const u8,
        question_id: i64,
        question_text: []const u8,
        selected: []const []const u8,
        other_text: []const u8,
        arena: std.mem.Allocator,
    ) !bool {
        const selected_json = try std.json.Stringify.valueAlloc(arena, selected, .{});
        const event_payload = try std.json.Stringify.valueAlloc(arena, .{
            .question_id = question_id,
            .question = question_text,
            .selected = selected,
            .other_text = other_text,
        }, .{});

        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.beginImmediateUnlocked();
        errdefer self.rollbackUnlocked();

        const inserted = blk: {
            const stmt = try c.prepare(
                self.handle,
                "INSERT OR IGNORE INTO question_answers (question_id, agent_id, selected, other_text) VALUES (?1, ?2, ?3, ?4)",
            );
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_bind_int64(stmt, 1, question_id) != c.OK) return error.SqliteError;
            try c.bindText(stmt, 2, agent_id);
            try c.bindText(stmt, 3, selected_json);
            try c.bindText(stmt, 4, other_text);
            if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
            break :blk c.sqlite3_changes(self.handle) > 0;
        };

        if (inserted) {
            _ = try self.appendMessageUnlocked(agent_id, "question_answer", "user", event_payload);
        }

        try self.commitUnlocked();
        return inserted;
    }

    /// Atomically toggles a user reaction and appends the `user_reaction` timeline event.
    pub fn toggleReactionAndLog(
        self: *Db,
        agent_id: []const u8,
        event_id: i64,
        emoji: []const u8,
        arena: std.mem.Allocator,
    ) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const preview = try self.getMessagePreviewUnlocked(event_id, arena);
        try self.beginImmediateUnlocked();
        errdefer self.rollbackUnlocked();

        const added = try self.toggleReactionUnlocked(agent_id, event_id, "user", emoji);
        const event_payload = try std.json.Stringify.valueAlloc(arena, .{
            .event_id = event_id,
            .emoji = emoji,
            .action = if (added) "add" else "remove",
            .target_text = if (preview) |p| p.text else "",
        }, .{});
        _ = try self.appendMessageUnlocked(agent_id, "user_reaction", "user", event_payload);

        try self.commitUnlocked();
        return added;
    }

    pub fn getMessagePreview(self: *Db, event_id: i64, arena: std.mem.Allocator) !?ReplyPreview {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.getMessagePreviewUnlocked(event_id, arena);
    }

    fn getMessagePreviewUnlocked(self: *Db, event_id: i64, arena: std.mem.Allocator) !?ReplyPreview {
        const stmt = try c.prepare(
            self.handle,
            "SELECT id, role, CASE WHEN kind = 'question' THEN COALESCE(json_extract(content, '$.question'), content) ELSE content END FROM events WHERE id = ?1 AND kind IN ('user_msg', 'model_msg', 'question') LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, event_id) != c.OK) return error.SqliteError;
        if (c.sqlite3_step(stmt) == c.ROW) {
            return .{
                .id = c.sqlite3_column_int64(stmt, 0),
                .role = try arena.dupe(u8, c.columnText(stmt, 1)),
                .text = try arena.dupe(u8, c.columnText(stmt, 2)),
            };
        }
        return null;
    }

    /// Toggles a reaction `(event_id, actor, emoji)`. Returns `true` if added, `false` if removed.
    pub fn toggleReaction(
        self: *Db,
        agent_id: []const u8,
        event_id: i64,
        actor: []const u8,
        emoji: []const u8,
    ) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.toggleReactionUnlocked(agent_id, event_id, actor, emoji);
    }

    fn toggleReactionUnlocked(
        self: *Db,
        agent_id: []const u8,
        event_id: i64,
        actor: []const u8,
        emoji: []const u8,
    ) !bool {
        {
            const del = try c.prepare(
                self.handle,
                "DELETE FROM reactions WHERE agent_id = ?1 AND event_id = ?2 AND actor = ?3 AND emoji = ?4",
            );
            defer _ = c.sqlite3_finalize(del);
            try c.bindText(del, 1, agent_id);
            if (c.sqlite3_bind_int64(del, 2, event_id) != c.OK) return error.SqliteError;
            try c.bindText(del, 3, actor);
            try c.bindText(del, 4, emoji);
            if (c.sqlite3_step(del) != c.DONE) return error.SqliteError;
            if (c.sqlite3_changes(self.handle) > 0) return false;
        }
        {
            const ins = try c.prepare(
                self.handle,
                "INSERT OR IGNORE INTO reactions (agent_id, event_id, actor, emoji) VALUES (?1, ?2, ?3, ?4)",
            );
            defer _ = c.sqlite3_finalize(ins);
            try c.bindText(ins, 1, agent_id);
            if (c.sqlite3_bind_int64(ins, 2, event_id) != c.OK) return error.SqliteError;
            try c.bindText(ins, 3, actor);
            try c.bindText(ins, 4, emoji);
            if (c.sqlite3_step(ins) != c.DONE) return error.SqliteError;
            return true;
        }
    }

    /// Explicitly adds (`remove = false`) or removes (`remove = true`) a reaction. Returns `true` if a row changed.
    pub fn setReaction(
        self: *Db,
        agent_id: []const u8,
        event_id: i64,
        actor: []const u8,
        emoji: []const u8,
        remove: bool,
    ) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (remove) {
            const del = try c.prepare(
                self.handle,
                "DELETE FROM reactions WHERE agent_id = ?1 AND event_id = ?2 AND actor = ?3 AND emoji = ?4",
            );
            defer _ = c.sqlite3_finalize(del);
            try c.bindText(del, 1, agent_id);
            if (c.sqlite3_bind_int64(del, 2, event_id) != c.OK) return error.SqliteError;
            try c.bindText(del, 3, actor);
            try c.bindText(del, 4, emoji);
            if (c.sqlite3_step(del) != c.DONE) return error.SqliteError;
            return c.sqlite3_changes(self.handle) > 0;
        }
        const ins = try c.prepare(
            self.handle,
            "INSERT OR IGNORE INTO reactions (agent_id, event_id, actor, emoji) VALUES (?1, ?2, ?3, ?4)",
        );
        defer _ = c.sqlite3_finalize(ins);
        try c.bindText(ins, 1, agent_id);
        if (c.sqlite3_bind_int64(ins, 2, event_id) != c.OK) return error.SqliteError;
        try c.bindText(ins, 3, actor);
        try c.bindText(ins, 4, emoji);
        if (c.sqlite3_step(ins) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    pub fn appendMessage(
        self: *Db,
        agent_id: []const u8,
        kind: []const u8,
        role: []const u8,
        content: []const u8,
    ) !i64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.appendMessageUnlocked(agent_id, kind, role, content);
    }

    fn appendMessageUnlocked(
        self: *Db,
        agent_id: []const u8,
        kind: []const u8,
        role: []const u8,
        content: []const u8,
    ) !i64 {
        const stmt = try c.prepare(
            self.handle,
            "INSERT INTO events (agent_id, kind, role, content) VALUES (?1, ?2, ?3, ?4) RETURNING id",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, kind);
        try c.bindText(stmt, 3, role);
        try c.bindText(stmt, 4, content);

        if (c.sqlite3_step(stmt) != c.ROW) return error.SqliteError;
        return c.sqlite3_column_int64(stmt, 0);
    }

    pub fn appendChatMessage(
        self: *Db,
        agent_id: []const u8,
        kind: []const u8,
        role: []const u8,
        content: []const u8,
        reply_to_id: ?i64,
        quotes_json: []const u8,
    ) !i64 {
        return self.appendChatMessageWithAttachments(agent_id, kind, role, content, reply_to_id, quotes_json, "");
    }

    pub fn appendChatMessageWithAttachments(
        self: *Db,
        agent_id: []const u8,
        kind: []const u8,
        role: []const u8,
        content: []const u8,
        reply_to_id: ?i64,
        quotes_json: []const u8,
        attachments_json: []const u8,
    ) !i64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "INSERT INTO events (agent_id, kind, role, content, reply_to_id, quotes, attachments) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7) RETURNING id",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, kind);
        try c.bindText(stmt, 3, role);
        try c.bindText(stmt, 4, content);
        try c.bindOptInt(stmt, 5, reply_to_id);
        try c.bindText(stmt, 6, quotes_json);
        try c.bindText(stmt, 7, attachments_json);

        if (c.sqlite3_step(stmt) != c.ROW) return error.SqliteError;
        return c.sqlite3_column_int64(stmt, 0);
    }

    /// Atomically inserts a `user_msg` unless `request_id` was already processed.
    /// Returns the new event id, or null if deduplicated.
    pub fn appendUserMessageIfNew(
        self: *Db,
        agent_id: []const u8,
        content: []const u8,
        request_id: ?[]const u8,
        reply_to_id: ?i64,
        quotes_json: []const u8,
        attachments_json: []const u8,
    ) !?i64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "INSERT OR IGNORE INTO events (agent_id, kind, role, content, request_id, reply_to_id, quotes, attachments) VALUES (?1, 'user_msg', 'user', ?2, ?3, ?4, ?5, ?6) RETURNING id",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, content);
        try c.bindOptText(stmt, 3, request_id);
        try c.bindOptInt(stmt, 4, reply_to_id);
        try c.bindText(stmt, 5, quotes_json);
        try c.bindText(stmt, 6, attachments_json);

        const rc = c.sqlite3_step(stmt);
        if (rc == c.ROW) return c.sqlite3_column_int64(stmt, 0);
        if (rc == c.DONE) return null;
        return error.SqliteError;
    }

    pub fn latestInboundEventId(self: *Db, agent_id: []const u8) !i64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT COALESCE(MAX(id), 0) FROM events WHERE agent_id = ?1 AND kind IN ('user_msg', 'user_reaction', 'question_answer', 'agent_msg', 'schedule_wake')",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        if (c.sqlite3_step(stmt) != c.ROW) return 0;
        return c.sqlite3_column_int64(stmt, 0);
    }

    pub fn loadMessages(self: *Db, agent_id: []const u8, arena: std.mem.Allocator) ![]lua_vm.Message {
        return self.loadMessagesAfterId(agent_id, 0, arena);
    }

    pub fn loadMessagesAfterId(self: *Db, agent_id: []const u8, after_id: i64, arena: std.mem.Allocator) ![]lua_vm.Message {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            \\SELECT e.id, e.kind, e.role, e.content, e.reply_to_id,
            \\       COALESCE(CASE WHEN r.kind = 'question' THEN COALESCE(json_extract(r.content, '$.question'), r.content) ELSE r.content END, ''),
            \\       e.quotes, e.attachments, e.created_at
            \\FROM events e
            \\LEFT JOIN events r ON r.id = e.reply_to_id
            \\WHERE e.agent_id = ?1 AND e.id > ?2 AND e.kind IN ('user_msg', 'model_msg', 'user_reaction', 'model_reaction', 'question', 'question_answer', 'agent_msg', 'schedule_wake')
            \\ORDER BY e.id ASC
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        if (c.sqlite3_bind_int64(stmt, 2, after_id) != c.OK) return error.SqliteError;

        const ReactionPayload = struct {
            event_id: i64,
            emoji: []const u8,
            action: []const u8,
            target_text: []const u8 = "",
        };
        const AnswerPayload = struct {
            question_id: i64,
            question: []const u8 = "",
            selected: []const []const u8 = &.{},
            other_text: []const u8 = "",
        };

        var list: std.ArrayList(lua_vm.Message) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                const id = c.sqlite3_column_int64(stmt, 0);
                const kind = c.columnText(stmt, 1);
                const role = try arena.dupe(u8, c.columnText(stmt, 2));
                const raw_content = c.columnText(stmt, 3);
                const reply_id = c.columnOptInt(stmt, 4);
                const reply_text = c.columnText(stmt, 5);
                const quotes_raw = c.columnText(stmt, 6);
                const attachments_raw = c.columnText(stmt, 7);
                const created_at = c.sqlite3_column_int64(stmt, 8);

                if (std.mem.eql(u8, kind, "question")) {
                    const spec = std.json.parseFromSliceLeaky(QuestionSpec, arena, try arena.dupe(u8, raw_content), .{
                        .ignore_unknown_fields = true,
                    }) catch continue;
                    var qbuf: std.ArrayList(u8) = .empty;
                    try qbuf.appendSlice(arena, try std.fmt.allocPrint(arena, "[#{d} Question] {s} (", .{ id, spec.question }));
                    for (spec.options, 0..) |opt, idx| {
                        if (idx > 0) try qbuf.appendSlice(arena, " | ");
                        const letter: u8 = 'A' + @as(u8, @intCast(@min(idx, 25)));
                        try qbuf.appendSlice(arena, try std.fmt.allocPrint(arena, "{c}: {s}", .{ letter, opt }));
                    }
                    try qbuf.append(arena, ')');
                    try list.append(arena, .{ .id = id, .role = role, .text = try qbuf.toOwnedSlice(arena), .created_at = created_at });
                    continue;
                }

                if (std.mem.eql(u8, kind, "question_answer")) {
                    const ans = std.json.parseFromSliceLeaky(AnswerPayload, arena, try arena.dupe(u8, raw_content), .{
                        .ignore_unknown_fields = true,
                    }) catch continue;
                    var abuf: std.ArrayList(u8) = .empty;
                    if (ans.question.len > 0) {
                        try abuf.appendSlice(arena, try std.fmt.allocPrint(
                            arena,
                            "[User answered question #{d} (\"{s}\"): ",
                            .{ ans.question_id, util.trimUtf8(ans.question, 80) },
                        ));
                    } else {
                        try abuf.appendSlice(arena, try std.fmt.allocPrint(
                            arena,
                            "[User answered question #{d}: ",
                            .{ans.question_id},
                        ));
                    }
                    var wrote_any = false;
                    for (ans.selected) |item| {
                        if (wrote_any) try abuf.appendSlice(arena, ", ");
                        try abuf.appendSlice(arena, try std.fmt.allocPrint(arena, "\"{s}\"", .{item}));
                        wrote_any = true;
                    }
                    if (ans.other_text.len > 0) {
                        if (wrote_any) try abuf.appendSlice(arena, ", ");
                        try abuf.appendSlice(arena, try std.fmt.allocPrint(arena, "\"{s}\"", .{ans.other_text}));
                    }
                    try abuf.append(arena, ']');
                    try list.append(arena, .{ .id = id, .role = role, .text = try abuf.toOwnedSlice(arena), .created_at = created_at });
                    continue;
                }

                if (std.mem.eql(u8, kind, "user_reaction") or std.mem.eql(u8, kind, "model_reaction")) {
                    const parsed = std.json.parseFromSliceLeaky(ReactionPayload, arena, raw_content, .{
                        .ignore_unknown_fields = true,
                    }) catch continue;
                    const who: []const u8 = if (std.mem.eql(u8, kind, "user_reaction")) "User" else "You";
                    const verb: []const u8 = if (std.mem.eql(u8, parsed.action, "remove")) "removed" else "reacted";
                    const prep: []const u8 = if (std.mem.eql(u8, parsed.action, "remove")) "from" else "to";
                    const formatted = if (parsed.target_text.len > 0)
                        try std.fmt.allocPrint(
                            arena,
                            "[{s} {s} {s} {s} message #{d}: \"{s}\"]",
                            .{ who, verb, parsed.emoji, prep, parsed.event_id, util.trimUtf8(parsed.target_text, 80) },
                        )
                    else
                        try std.fmt.allocPrint(
                            arena,
                            "[{s} {s} {s} {s} message #{d}]",
                            .{ who, verb, parsed.emoji, prep, parsed.event_id },
                        );
                    try list.append(arena, .{ .id = id, .role = role, .text = formatted, .created_at = created_at });
                    continue;
                }

                if (std.mem.eql(u8, kind, "agent_msg")) {
                    const AgentMsgPayload = struct {
                        from_agent_id: []const u8 = "",
                        from_name: []const u8 = "",
                        from_kind: []const u8 = "agent",
                        text: []const u8 = "",
                    };
                    var buf: std.ArrayList(u8) = .empty;
                    if (std.json.parseFromSliceLeaky(AgentMsgPayload, arena, try arena.dupe(u8, raw_content), .{
                        .ignore_unknown_fields = true,
                    })) |am| {
                        try buf.appendSlice(arena, try std.fmt.allocPrint(
                            arena,
                            "[#{d} Message from {s} {s} ({s})]\n{s}",
                            .{ id, am.from_kind, am.from_name, am.from_agent_id, am.text },
                        ));
                    } else |_| {
                        try buf.appendSlice(arena, try std.fmt.allocPrint(arena, "[#{d} Agent message]\n{s}", .{ id, raw_content }));
                    }
                    if (attachments_raw.len > 0) {
                        const atts = parseAttachments(try arena.dupe(u8, attachments_raw), arena);
                        for (atts) |att| {
                            const sz = try util.formatSize(att.size, arena);
                            try buf.appendSlice(arena, try std.fmt.allocPrint(
                                arena,
                                "\n[Attached: {s} ({s}, {s}, blob:{s})]",
                                .{ att.name, att.mime, sz, att.blob_id },
                            ));
                        }
                    }
                    try list.append(arena, .{ .id = id, .role = "user", .text = try buf.toOwnedSlice(arena), .created_at = created_at });
                    continue;
                }

                if (std.mem.eql(u8, kind, "schedule_wake")) {
                    const WakePayload = struct {
                        schedule_id: []const u8 = "",
                        reason: []const u8 = "",
                        payload: []const u8 = "",
                    };
                    const formatted = if (std.json.parseFromSliceLeaky(WakePayload, arena, try arena.dupe(u8, raw_content), .{
                        .ignore_unknown_fields = true,
                    })) |wk|
                        (if (wk.payload.len > 0)
                            try std.fmt.allocPrint(arena, "[#{d} Scheduled wake ({s}): {s}]\n{s}", .{ id, wk.schedule_id, wk.reason, wk.payload })
                        else
                            try std.fmt.allocPrint(arena, "[#{d} Scheduled wake ({s}): {s}]", .{ id, wk.schedule_id, wk.reason }))
                    else |_|
                        try std.fmt.allocPrint(arena, "[#{d} Scheduled wake] {s}", .{ id, raw_content });
                    try list.append(arena, .{ .id = id, .role = "user", .text = formatted, .created_at = created_at });
                    continue;
                }

                // Regular user_msg / model_msg: prefix with [#id] + optional reply/quote/attachment refs
                var buf: std.ArrayList(u8) = .empty;
                if (reply_id) |rid| {
                    const hdr = if (reply_text.len > 0)
                        try std.fmt.allocPrint(arena, "[#{d} replying to #{d}: \"{s}\"]\n", .{
                            id,
                            rid,
                            util.trimUtf8(reply_text, 90),
                        })
                    else
                        try std.fmt.allocPrint(arena, "[#{d} replying to #{d}]\n", .{ id, rid });
                    try buf.appendSlice(arena, hdr);
                } else {
                    const hdr = try std.fmt.allocPrint(arena, "[#{d}] ", .{id});
                    try buf.appendSlice(arena, hdr);
                }

                const parsed_quotes = if (quotes_raw.len > 0)
                    parseQuotes(try arena.dupe(u8, quotes_raw), arena)
                else
                    &.{};

                var has_inline_quotes = false;
                for (parsed_quotes) |q| {
                    if (q.start != null and q.end != null) {
                        has_inline_quotes = true;
                        break;
                    }
                }

                if (parsed_quotes.len > 0 and !has_inline_quotes) {
                    for (parsed_quotes) |q| {
                        const qline = if (q.event_id) |qid|
                            try std.fmt.allocPrint(arena, "> (from #{d}) \"{s}\"\n", .{ qid, q.text })
                        else
                            try std.fmt.allocPrint(arena, "> \"{s}\"\n", .{q.text});
                        try buf.appendSlice(arena, qline);
                    }
                }
                try buf.appendSlice(arena, raw_content);

                if (has_inline_quotes) {
                    var wrote_src = false;
                    for (parsed_quotes) |q| {
                        const qid = q.event_id orelse continue;
                        if (!wrote_src) {
                            try buf.appendSlice(arena, "\n[Quoted sources: ");
                            wrote_src = true;
                        } else {
                            try buf.appendSlice(arena, "; ");
                        }
                        const ref = try std.fmt.allocPrint(arena, "\"{s}\" from #{d}", .{
                            util.trimUtf8(q.text, 60),
                            qid,
                        });
                        try buf.appendSlice(arena, ref);
                    }
                    if (wrote_src) try buf.append(arena, ']');
                }

                // Append lightweight blob references (raw bytes are NEVER injected into history!)
                if (attachments_raw.len > 0) {
                    const atts = parseAttachments(try arena.dupe(u8, attachments_raw), arena);
                    for (atts) |att| {
                        const sz = try util.formatSize(att.size, arena);
                        const line = try std.fmt.allocPrint(
                            arena,
                            "\n[Attached: {s} ({s}, {s}, blob:{s})]",
                            .{ att.name, att.mime, sz, att.blob_id },
                        );
                        try buf.appendSlice(arena, line);
                    }
                }

                try list.append(arena, .{ .id = id, .role = role, .text = try buf.toOwnedSlice(arena), .created_at = created_at });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn saveHarnessVersion(
        self: *Db,
        agent_id: []const u8,
        file_name: []const u8,
        content: []const u8,
        is_lkg: bool,
    ) !i64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "INSERT INTO harness_versions (agent_id, file_name, content, is_lkg) VALUES (?1, ?2, ?3, ?4) RETURNING id",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, file_name);
        try c.bindText(stmt, 3, content);
        if (c.sqlite3_bind_int64(stmt, 4, if (is_lkg) 1 else 0) != c.OK) {
            return error.SqliteError;
        }

        if (c.sqlite3_step(stmt) != c.ROW) return error.SqliteError;
        return c.sqlite3_column_int64(stmt, 0);
    }

    pub fn loadLatestLkg(
        self: *Db,
        agent_id: []const u8,
        file_name: []const u8,
        arena: std.mem.Allocator,
    ) !?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT content FROM harness_versions WHERE agent_id = ?1 AND file_name = ?2 AND is_lkg = 1 ORDER BY id DESC LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, file_name);

        const rc = c.sqlite3_step(stmt);
        if (rc == c.ROW) {
            return try arena.dupe(u8, c.columnText(stmt, 0));
        } else if (rc == c.DONE) {
            return null;
        } else {
            return error.SqliteError;
        }
    }

    pub fn markLatestLkg(self: *Db, agent_id: []const u8, file_name: []const u8) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "UPDATE harness_versions SET is_lkg = 1 WHERE id = (SELECT id FROM harness_versions WHERE agent_id = ?1 AND file_name = ?2 ORDER BY id DESC LIMIT 1)",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, file_name);

        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn lastEventKind(self: *Db, agent_id: []const u8, arena: std.mem.Allocator) !?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT kind FROM events WHERE agent_id = ?1 ORDER BY id DESC LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, agent_id);

        const rc = c.sqlite3_step(stmt);
        if (rc == c.ROW) {
            return try arena.dupe(u8, c.columnText(stmt, 0));
        } else if (rc == c.DONE) {
            return null;
        } else {
            return error.SqliteError;
        }
    }

    pub fn upsertWorkspaceFts(self: *Db, path: []const u8, content: []const u8) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.beginImmediateUnlocked();
        errdefer self.rollbackUnlocked();
        try self.deleteWorkspaceFtsUnlocked(path);
        const stmt = try c.prepare(self.handle, "INSERT INTO workspace_fts (path, content) VALUES (?1, ?2)");
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, path);
        try c.bindText(stmt, 2, content);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        try self.commitUnlocked();
    }

    pub fn deleteWorkspaceFts(self: *Db, path: []const u8) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.deleteWorkspaceFtsUnlocked(path);
    }

    fn deleteWorkspaceFtsUnlocked(self: *Db, path: []const u8) !void {
        const stmt = try c.prepare(self.handle, "DELETE FROM workspace_fts WHERE path = ?1");
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, path);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn searchWorkspace(
        self: *Db,
        query: []const u8,
        limit: i64,
        arena: std.mem.Allocator,
    ) ![]WorkspaceHit {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.searchWorkspaceUnlocked(query, limit, arena);
    }

    fn searchWorkspaceUnlocked(
        self: *Db,
        query: []const u8,
        limit: i64,
        arena: std.mem.Allocator,
    ) ![]WorkspaceHit {
        const escaped = try escapeFtsQuery(query, false, arena);
        if (escaped.len == 0) return &.{};

        const stmt = try c.prepare(
            self.handle,
            "SELECT path, snippet(workspace_fts, 1, '>>>', '<<<', '...', 24) FROM workspace_fts WHERE workspace_fts MATCH ?1 ORDER BY rank LIMIT ?2",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, escaped);
        if (c.sqlite3_bind_int64(stmt, 2, limit) != c.OK) return error.SqliteError;

        var list: std.ArrayList(WorkspaceHit) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .path = try arena.dupe(u8, c.columnText(stmt, 0)),
                    .snippet = try arena.dupe(u8, c.columnText(stmt, 1)),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    /// Prefix-friendly workspace search (matches both file content via FTS5 and file paths).
    pub fn searchWorkspacePrefix(
        self: *Db,
        query: []const u8,
        limit: i64,
        arena: std.mem.Allocator,
    ) ![]WorkspaceHit {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const escaped = try escapeFtsQuery(query, true, arena);
        if (escaped.len == 0) return &.{};

        var list: std.ArrayList(WorkspaceHit) = .empty;

        // 1. FTS5 content matches
        {
            const stmt = try c.prepare(
                self.handle,
                "SELECT path, snippet(workspace_fts, 1, '>>>', '<<<', '...', 20) FROM workspace_fts WHERE workspace_fts MATCH ?1 ORDER BY rank LIMIT ?2",
            );
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindText(stmt, 1, escaped);
            if (c.sqlite3_bind_int64(stmt, 2, limit) != c.OK) return error.SqliteError;

            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.ROW) {
                    try list.append(arena, .{
                        .path = try arena.dupe(u8, c.columnText(stmt, 0)),
                        .snippet = try arena.dupe(u8, c.columnText(stmt, 1)),
                    });
                } else if (rc == c.DONE) {
                    break;
                } else {
                    return error.SqliteError;
                }
            }
        }

        // 2. Also match by filename/path if room remains
        if (list.items.len < @as(usize, @intCast(limit))) {
            const like_pat = try std.fmt.allocPrint(arena, "%{s}%", .{query});
            const stmt = try c.prepare(
                self.handle,
                "SELECT path, substr(content, 1, 140) FROM workspace_fts WHERE path LIKE ?1 LIMIT ?2",
            );
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindText(stmt, 1, like_pat);
            if (c.sqlite3_bind_int64(stmt, 2, limit) != c.OK) return error.SqliteError;

            while (list.items.len < @as(usize, @intCast(limit))) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.ROW) {
                    const p = c.columnText(stmt, 0);
                    var dup = false;
                    for (list.items) |existing| {
                        if (std.mem.eql(u8, existing.path, p)) {
                            dup = true;
                            break;
                        }
                    }
                    if (!dup) {
                        try list.append(arena, .{
                            .path = try arena.dupe(u8, p),
                            .snippet = try arena.dupe(u8, c.columnText(stmt, 1)),
                        });
                    }
                } else if (rc == c.DONE) {
                    break;
                } else {
                    return error.SqliteError;
                }
            }
        }

        return try list.toOwnedSlice(arena);
    }

    pub fn searchWorkspaceForAgent(
        self: *Db,
        agent_id: []const u8,
        query: []const u8,
        limit: i64,
        arena: std.mem.Allocator,
    ) ![]WorkspaceHit {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const all = try self.searchWorkspaceUnlocked(query, @max(limit * 4, 40), arena);
        const priv_prefix = try std.fmt.allocPrint(arena, "{s}/", .{agent_id});
        var out: std.ArrayList(WorkspaceHit) = .empty;
        for (all) |hit| {
            if (out.items.len >= @as(usize, @intCast(@max(1, limit)))) break;
            if (std.mem.startsWith(u8, hit.path, priv_prefix)) {
                try out.append(arena, .{
                    .path = hit.path[priv_prefix.len..],
                    .snippet = hit.snippet,
                });
            } else if (std.mem.startsWith(u8, hit.path, "shared/")) {
                try out.append(arena, hit);
            }
        }
        return try out.toOwnedSlice(arena);
    }

    /// Prefix-friendly chat message search across all agents (excludes tool_call/tool_result noise).
    pub fn searchChatMessages(
        self: *Db,
        query: []const u8,
        limit: i64,
        arena: std.mem.Allocator,
    ) ![]EventRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const escaped = try escapeFtsQuery(query, true, arena);
        if (escaped.len == 0) return &.{};

        const stmt = try c.prepare(
            self.handle,
            "SELECT e.id, e.agent_id, e.kind, e.role, snippet(events_fts, 0, '>>>', '<<<', '...', 20), e.created_at FROM events_fts f JOIN events e ON e.id = f.rowid WHERE events_fts MATCH ?1 AND e.kind IN ('user_msg', 'model_msg') ORDER BY rank, e.id DESC LIMIT ?2",
        );
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, escaped);
        if (c.sqlite3_bind_int64(stmt, 2, limit) != c.OK) return error.SqliteError;

        var list: std.ArrayList(EventRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .id = c.sqlite3_column_int64(stmt, 0),
                    .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
                    .role = try arena.dupe(u8, c.columnText(stmt, 3)),
                    .content = try arena.dupe(u8, c.columnText(stmt, 4)),
                    .created_at = c.sqlite3_column_int64(stmt, 5),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn searchEvents(
        self: *Db,
        query: []const u8,
        agent_id: ?[]const u8,
        limit: i64,
        arena: std.mem.Allocator,
    ) ![]EventRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const escaped = try escapeFtsQuery(query, false, arena);
        if (escaped.len == 0) return &.{};

        const sql: []const u8 = if (agent_id != null)
            "SELECT e.id, e.agent_id, e.kind, e.role, snippet(events_fts, 0, '>>>', '<<<', '...', 24), e.created_at FROM events_fts f JOIN events e ON e.id = f.rowid WHERE events_fts MATCH ?1 AND e.agent_id = ?2 ORDER BY rank LIMIT ?3"
        else
            "SELECT e.id, e.agent_id, e.kind, e.role, snippet(events_fts, 0, '>>>', '<<<', '...', 24), e.created_at FROM events_fts f JOIN events e ON e.id = f.rowid WHERE events_fts MATCH ?1 ORDER BY rank LIMIT ?2";

        const stmt = try c.prepare(self.handle, sql);
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, escaped);
        if (agent_id) |aid| {
            try c.bindText(stmt, 2, aid);
            if (c.sqlite3_bind_int64(stmt, 3, limit) != c.OK) return error.SqliteError;
        } else {
            if (c.sqlite3_bind_int64(stmt, 2, limit) != c.OK) return error.SqliteError;
        }

        var list: std.ArrayList(EventRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .id = c.sqlite3_column_int64(stmt, 0),
                    .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
                    .role = try arena.dupe(u8, c.columnText(stmt, 3)),
                    .content = try arena.dupe(u8, c.columnText(stmt, 4)),
                    .created_at = c.sqlite3_column_int64(stmt, 5),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn readEvents(
        self: *Db,
        opts: ReadEventsOpts,
        arena: std.mem.Allocator,
    ) ![]EventRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const sql: []const u8 = if (opts.newest_first)
            "SELECT id, agent_id, kind, role, content, created_at FROM events WHERE agent_id = ?1 AND (?2 IS NULL OR id > ?2) AND (?3 IS NULL OR id < ?3) AND (?4 IS NULL OR created_at >= ?4) AND (?5 IS NULL OR created_at <= ?5) AND (?6 IS NULL OR kind = ?6) ORDER BY id DESC LIMIT ?7"
        else
            "SELECT id, agent_id, kind, role, content, created_at FROM events WHERE agent_id = ?1 AND (?2 IS NULL OR id > ?2) AND (?3 IS NULL OR id < ?3) AND (?4 IS NULL OR created_at >= ?4) AND (?5 IS NULL OR created_at <= ?5) AND (?6 IS NULL OR kind = ?6) ORDER BY id ASC LIMIT ?7";

        const stmt = try c.prepare(self.handle, sql);
        defer _ = c.sqlite3_finalize(stmt);

        try c.bindText(stmt, 1, opts.agent_id);
        try c.bindOptInt(stmt, 2, opts.after_id);
        try c.bindOptInt(stmt, 3, opts.before_id);
        try c.bindOptInt(stmt, 4, opts.since);
        try c.bindOptInt(stmt, 5, opts.until);
        try c.bindOptText(stmt, 6, opts.kind);
        if (c.sqlite3_bind_int64(stmt, 7, opts.limit) != c.OK) return error.SqliteError;

        var list: std.ArrayList(EventRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .id = c.sqlite3_column_int64(stmt, 0),
                    .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
                    .role = try arena.dupe(u8, c.columnText(stmt, 3)),
                    .content = try arena.dupe(u8, c.columnText(stmt, 4)),
                    .created_at = c.sqlite3_column_int64(stmt, 5),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn getAgentSelfInfo(self: *Db, agent_id: []const u8, arena: std.mem.Allocator) !?AgentSelfInfo {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(self.handle, "SELECT id, name, kind FROM agents WHERE id = ?1 LIMIT 1");
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        if (c.sqlite3_step(stmt) != c.ROW) return null;
        return .{
            .agent_id = try arena.dupe(u8, c.columnText(stmt, 0)),
            .name = try arena.dupe(u8, c.columnText(stmt, 1)),
            .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
        };
    }

    pub fn upsertBlob(self: *Db, sha256: []const u8, name: []const u8, mime: []const u8, size: i64) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            \\INSERT INTO blobs (sha256, name, mime, size) VALUES (?1, ?2, ?3, ?4)
            \\ON CONFLICT(sha256) DO UPDATE SET
            \\  name = CASE WHEN excluded.name != '' AND excluded.name != 'file' THEN excluded.name ELSE blobs.name END,
            \\  mime = CASE WHEN excluded.mime != '' AND excluded.mime != 'application/octet-stream' THEN excluded.mime ELSE blobs.mime END
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, sha256);
        try c.bindText(stmt, 2, name);
        try c.bindText(stmt, 3, mime);
        if (c.sqlite3_bind_int64(stmt, 4, size) != c.OK) return error.SqliteError;
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn getBlob(self: *Db, sha256: []const u8, arena: std.mem.Allocator) !?BlobRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT sha256, name, mime, size, created_at FROM blobs WHERE sha256 = ?1 LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, sha256);
        if (c.sqlite3_step(stmt) != c.ROW) return null;
        return .{
            .blob_id = try arena.dupe(u8, c.columnText(stmt, 0)),
            .name = try arena.dupe(u8, c.columnText(stmt, 1)),
            .mime = try arena.dupe(u8, c.columnText(stmt, 2)),
            .size = c.sqlite3_column_int64(stmt, 3),
            .created_at = c.sqlite3_column_int64(stmt, 4),
        };
    }

    pub fn getCachedUpload(self: *Db, sha256: []const u8, now_unix: i64, arena: std.mem.Allocator) !?BlobUploadRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT sha256, gemini_uri, gemini_name, mime, expires_at FROM blob_uploads WHERE sha256 = ?1 AND expires_at > ?2 LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, sha256);
        if (c.sqlite3_bind_int64(stmt, 2, now_unix + 300) != c.OK) return error.SqliteError;
        if (c.sqlite3_step(stmt) != c.ROW) return null;
        return .{
            .blob_id = try arena.dupe(u8, c.columnText(stmt, 0)),
            .gemini_uri = try arena.dupe(u8, c.columnText(stmt, 1)),
            .gemini_name = try arena.dupe(u8, c.columnText(stmt, 2)),
            .mime = try arena.dupe(u8, c.columnText(stmt, 3)),
            .expires_at = c.sqlite3_column_int64(stmt, 4),
        };
    }

    pub fn saveCachedUpload(
        self: *Db,
        sha256: []const u8,
        gemini_uri: []const u8,
        gemini_name: []const u8,
        mime: []const u8,
        expires_at: i64,
    ) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            \\INSERT INTO blob_uploads (sha256, gemini_uri, gemini_name, mime, expires_at)
            \\VALUES (?1, ?2, ?3, ?4, ?5)
            \\ON CONFLICT(sha256) DO UPDATE SET
            \\  gemini_uri = excluded.gemini_uri,
            \\  gemini_name = excluded.gemini_name,
            \\  mime = excluded.mime,
            \\  expires_at = excluded.expires_at
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, sha256);
        try c.bindText(stmt, 2, gemini_uri);
        try c.bindText(stmt, 3, gemini_name);
        try c.bindText(stmt, 4, mime);
        if (c.sqlite3_bind_int64(stmt, 5, expires_at) != c.OK) return error.SqliteError;
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn kvGet(self: *Db, agent_id: []const u8, key: []const u8, arena: std.mem.Allocator) !?[]u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT value_json FROM agent_kv WHERE agent_id = ?1 AND key = ?2 LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, key);
        if (c.sqlite3_step(stmt) != c.ROW) return null;
        return try arena.dupe(u8, c.columnText(stmt, 0));
    }

    pub fn kvSet(self: *Db, agent_id: []const u8, key: []const u8, value_json: []const u8) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            \\INSERT INTO agent_kv (agent_id, key, value_json, updated_at)
            \\VALUES (?1, ?2, ?3, unixepoch())
            \\ON CONFLICT(agent_id, key) DO UPDATE SET
            \\  value_json = excluded.value_json,
            \\  updated_at = unixepoch()
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, key);
        try c.bindText(stmt, 3, value_json);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn kvDelete(self: *Db, agent_id: []const u8, key: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "DELETE FROM agent_kv WHERE agent_id = ?1 AND key = ?2",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, key);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    pub fn kvList(self: *Db, agent_id: []const u8, prefix: ?[]const u8, arena: std.mem.Allocator) ![][]const u8 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const has_prefix = prefix != null and prefix.?.len > 0;
        const sql: []const u8 = if (has_prefix)
            "SELECT key FROM agent_kv WHERE agent_id = ?1 AND key >= ?2 AND key < ?3 ORDER BY key ASC LIMIT 500"
        else
            "SELECT key FROM agent_kv WHERE agent_id = ?1 ORDER BY key ASC LIMIT 500";
        const stmt = try c.prepare(self.handle, sql);
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        if (has_prefix) {
            const p = prefix.?;
            const hi = try std.fmt.allocPrint(arena, "{s}\xff", .{p});
            try c.bindText(stmt, 2, p);
            try c.bindText(stmt, 3, hi);
        }

        var list: std.ArrayList([]const u8) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, try arena.dupe(u8, c.columnText(stmt, 0)));
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn appendEventIfNew(
        self: *Db,
        agent_id: []const u8,
        kind: []const u8,
        role: []const u8,
        content: []const u8,
        request_id: []const u8,
        attachments_json: []const u8,
    ) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.appendEventIfNewUnlocked(agent_id, kind, role, content, request_id, attachments_json);
    }

    fn appendEventIfNewUnlocked(
        self: *Db,
        agent_id: []const u8,
        kind: []const u8,
        role: []const u8,
        content: []const u8,
        request_id: []const u8,
        attachments_json: []const u8,
    ) !bool {
        const stmt = try c.prepare(
            self.handle,
            "INSERT OR IGNORE INTO events (agent_id, kind, role, content, request_id, attachments) VALUES (?1, ?2, ?3, ?4, ?5, ?6) RETURNING id",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, kind);
        try c.bindText(stmt, 3, role);
        try c.bindText(stmt, 4, content);
        try c.bindText(stmt, 5, request_id);
        try c.bindText(stmt, 6, attachments_json);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.ROW) return true;
        if (rc == c.DONE) return false;
        return error.SqliteError;
    }

    pub fn createSchedule(
        self: *Db,
        id: []const u8,
        agent_id: []const u8,
        kind: []const u8,
        next_run_at: i64,
        interval_sec: i64,
        cron_expr: []const u8,
        reason: []const u8,
        payload: []const u8,
    ) !void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "INSERT INTO schedules (id, agent_id, kind, next_run_at, interval_sec, cron_expr, reason, payload) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, id);
        try c.bindText(stmt, 2, agent_id);
        try c.bindText(stmt, 3, kind);
        if (c.sqlite3_bind_int64(stmt, 4, next_run_at) != c.OK) return error.SqliteError;
        if (c.sqlite3_bind_int64(stmt, 5, interval_sec) != c.OK) return error.SqliteError;
        try c.bindText(stmt, 6, cron_expr);
        try c.bindText(stmt, 7, reason);
        try c.bindText(stmt, 8, payload);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
    }

    pub fn listSchedules(
        self: *Db,
        agent_id: ?[]const u8,
        include_disabled: bool,
        arena: std.mem.Allocator,
    ) ![]ScheduleRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT id, agent_id, kind, next_run_at, interval_sec, cron_expr, reason, payload, enabled, last_run_at, created_at FROM schedules WHERE (?1 IS NULL OR agent_id = ?1) AND (?2 = 1 OR enabled = 1) ORDER BY enabled DESC, next_run_at ASC",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindOptText(stmt, 1, agent_id);
        if (c.sqlite3_bind_int64(stmt, 2, if (include_disabled) 1 else 0) != c.OK) return error.SqliteError;

        var list: std.ArrayList(ScheduleRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .id = try arena.dupe(u8, c.columnText(stmt, 0)),
                    .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
                    .next_run_at = c.sqlite3_column_int64(stmt, 3),
                    .interval_sec = c.sqlite3_column_int64(stmt, 4),
                    .cron_expr = try arena.dupe(u8, c.columnText(stmt, 5)),
                    .reason = try arena.dupe(u8, c.columnText(stmt, 6)),
                    .payload = try arena.dupe(u8, c.columnText(stmt, 7)),
                    .enabled = c.sqlite3_column_int64(stmt, 8) != 0,
                    .last_run_at = c.sqlite3_column_int64(stmt, 9),
                    .created_at = c.sqlite3_column_int64(stmt, 10),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn cancelSchedule(self: *Db, agent_id: []const u8, id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "UPDATE schedules SET enabled = 0 WHERE id = ?1 AND agent_id = ?2 AND enabled = 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, id);
        try c.bindText(stmt, 2, agent_id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    /// Atomically claims all due schedules (`next_run_at <= now_unix`), disables one-shot entries,
    /// advances interval/cron entries to their next future timestamp, and appends deduplicated
    /// `schedule_wake` events.
    pub fn claimDueSchedules(self: *Db, now_unix: i64, arena: std.mem.Allocator) ![]FiredSchedule {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.beginImmediateUnlocked();
        errdefer self.rollbackUnlocked();

        var due: std.ArrayList(ScheduleRow) = .empty;
        {
            const stmt = try c.prepare(
                self.handle,
                "SELECT id, agent_id, kind, next_run_at, interval_sec, cron_expr, reason, payload, enabled, last_run_at, created_at FROM schedules WHERE enabled = 1 AND next_run_at <= ?1 ORDER BY next_run_at ASC LIMIT 32",
            );
            defer _ = c.sqlite3_finalize(stmt);
            if (c.sqlite3_bind_int64(stmt, 1, now_unix) != c.OK) return error.SqliteError;

            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.ROW) {
                    try due.append(arena, .{
                        .id = try arena.dupe(u8, c.columnText(stmt, 0)),
                        .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
                        .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
                        .next_run_at = c.sqlite3_column_int64(stmt, 3),
                        .interval_sec = c.sqlite3_column_int64(stmt, 4),
                        .cron_expr = try arena.dupe(u8, c.columnText(stmt, 5)),
                        .reason = try arena.dupe(u8, c.columnText(stmt, 6)),
                        .payload = try arena.dupe(u8, c.columnText(stmt, 7)),
                        .enabled = true,
                        .last_run_at = c.sqlite3_column_int64(stmt, 9),
                        .created_at = c.sqlite3_column_int64(stmt, 10),
                    });
                } else if (rc == c.DONE) {
                    break;
                } else {
                    return error.SqliteError;
                }
            }
        }

        var fired: std.ArrayList(FiredSchedule) = .empty;
        for (due.items) |s| {
            var next_enabled: i64 = 0;
            var next_run: i64 = s.next_run_at;
            if (std.mem.eql(u8, s.kind, "interval") and s.interval_sec > 0) {
                next_enabled = 1;
                next_run = now_unix + s.interval_sec;
            } else if (std.mem.eql(u8, s.kind, "cron") and s.cron_expr.len > 0) {
                if (cron.CronSpec.parse(s.cron_expr)) |spec| {
                    if (spec.nextAfter(now_unix)) |nr| {
                        next_enabled = 1;
                        next_run = nr;
                    } else |_| {}
                } else |_| {}
            }

            {
                const upd = try c.prepare(
                    self.handle,
                    "UPDATE schedules SET enabled = ?1, next_run_at = ?2, last_run_at = ?3 WHERE id = ?4",
                );
                defer _ = c.sqlite3_finalize(upd);
                if (c.sqlite3_bind_int64(upd, 1, next_enabled) != c.OK) return error.SqliteError;
                if (c.sqlite3_bind_int64(upd, 2, next_run) != c.OK) return error.SqliteError;
                if (c.sqlite3_bind_int64(upd, 3, now_unix) != c.OK) return error.SqliteError;
                try c.bindText(upd, 4, s.id);
                if (c.sqlite3_step(upd) != c.DONE) return error.SqliteError;
            }

            const req_id = try std.fmt.allocPrint(arena, "sched:{s}:{d}", .{ s.id, s.next_run_at });
            const wake_json = try std.json.Stringify.valueAlloc(arena, .{
                .schedule_id = s.id,
                .reason = s.reason,
                .payload = s.payload,
            }, .{});
            const inserted = try self.appendEventIfNewUnlocked(s.agent_id, "schedule_wake", "system", wake_json, req_id, "");
            if (inserted) {
                try fired.append(arena, .{
                    .schedule_id = s.id,
                    .agent_id = s.agent_id,
                    .reason = s.reason,
                    .payload = s.payload,
                    .request_id = req_id,
                    .fired_at = now_unix,
                });
            }
        }

        try self.commitUnlocked();
        return try fired.toOwnedSlice(arena);
    }

    pub fn cancelScheduleById(self: *Db, id: []const u8) !bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "UPDATE schedules SET enabled = 0 WHERE id = ?1 AND enabled = 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, id);
        if (c.sqlite3_step(stmt) != c.DONE) return error.SqliteError;
        return c.sqlite3_changes(self.handle) > 0;
    }

    /// Summary-first, cursor-paginated event explorer query for `/inspect`.
    /// Transfers only the first 240 characters + byte length per row so megabyte tool payloads
    /// never bloat list responses. Supports optional `agent_id` (null = all agents), `kind`,
    /// `query` (FTS5), `before_id` (older pages), and `after_id` (incremental live tail).
    pub fn listInspectEvents(
        self: *Db,
        opts: InspectEventsOpts,
        arena: std.mem.Allocator,
    ) !InspectEventsPage {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const limit: i64 = @max(1, @min(opts.limit, 500));
        const fetch_limit: i64 = limit + 1;

        var escaped_q: []const u8 = "";
        if (opts.query) |raw_q| {
            const trimmed = std.mem.trim(u8, raw_q, " \t\r\n");
            if (trimmed.len > 0) {
                escaped_q = try escapeFtsQuery(trimmed, true, arena);
            }
        }
        const use_fts = escaped_q.len > 0;

        const sql: []const u8 = if (use_fts)
            \\SELECT e.id, e.agent_id, e.kind, e.role,
            \\       substr(e.content, 1, 240),
            \\       length(CAST(e.content AS BLOB)),
            \\       e.reply_to_id,
            \\       CASE WHEN e.attachments != '' THEN 1 ELSE 0 END,
            \\       e.created_at
            \\FROM events_fts f
            \\JOIN events e ON e.id = f.rowid
            \\WHERE events_fts MATCH ?1
            \\  AND (?2 IS NULL OR e.agent_id = ?2)
            \\  AND (?3 IS NULL OR e.kind = ?3)
            \\  AND (?4 IS NULL OR e.id < ?4)
            \\  AND (?5 IS NULL OR e.id > ?5)
            \\ORDER BY e.id DESC
            \\LIMIT ?6
        else
            \\SELECT id, agent_id, kind, role,
            \\       substr(content, 1, 240),
            \\       length(CAST(content AS BLOB)),
            \\       reply_to_id,
            \\       CASE WHEN attachments != '' THEN 1 ELSE 0 END,
            \\       created_at
            \\FROM events
            \\WHERE (?2 IS NULL OR agent_id = ?2)
            \\  AND (?3 IS NULL OR kind = ?3)
            \\  AND (?4 IS NULL OR id < ?4)
            \\  AND (?5 IS NULL OR id > ?5)
            \\ORDER BY id DESC
            \\LIMIT ?6
        ;

        const stmt = try c.prepare(self.handle, sql);
        defer _ = c.sqlite3_finalize(stmt);

        if (use_fts) {
            try c.bindText(stmt, 1, escaped_q);
        }
        try c.bindOptText(stmt, 2, opts.agent_id);
        try c.bindOptText(stmt, 3, opts.kind);
        try c.bindOptInt(stmt, 4, opts.before_id);
        try c.bindOptInt(stmt, 5, opts.after_id);
        if (c.sqlite3_bind_int64(stmt, 6, fetch_limit) != c.OK) return error.SqliteError;

        var list: std.ArrayList(InspectEventSummary) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .id = c.sqlite3_column_int64(stmt, 0),
                    .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
                    .role = try arena.dupe(u8, c.columnText(stmt, 3)),
                    .preview = try arena.dupe(u8, c.columnText(stmt, 4)),
                    .content_bytes = c.sqlite3_column_int64(stmt, 5),
                    .reply_to_id = c.columnOptInt(stmt, 6),
                    .has_attachments = c.sqlite3_column_int64(stmt, 7) != 0,
                    .created_at = c.sqlite3_column_int64(stmt, 8),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }

        const has_more = list.items.len > @as(usize, @intCast(limit));
        if (has_more) {
            list.items.len = @intCast(limit);
        }
        return .{
            .events = try list.toOwnedSlice(arena),
            .has_more = has_more,
        };
    }

    pub fn getInspectEvent(self: *Db, id: i64, arena: std.mem.Allocator) !?InspectEventDetail {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            \\SELECT id, agent_id, kind, role, content, length(CAST(content AS BLOB)),
            \\       reply_to_id, quotes, attachments, request_id, created_at
            \\FROM events WHERE id = ?1 LIMIT 1
        );
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, id) != c.OK) return error.SqliteError;

        if (c.sqlite3_step(stmt) != c.ROW) return null;
        const quotes_raw = c.columnText(stmt, 7);
        const att_raw = c.columnText(stmt, 8);
        const req_id: ?[]const u8 = if (c.sqlite3_column_type(stmt, 9) == c.NULL)
            null
        else
            try arena.dupe(u8, c.columnText(stmt, 9));

        return .{
            .id = c.sqlite3_column_int64(stmt, 0),
            .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
            .kind = try arena.dupe(u8, c.columnText(stmt, 2)),
            .role = try arena.dupe(u8, c.columnText(stmt, 3)),
            .content = try arena.dupe(u8, c.columnText(stmt, 4)),
            .content_bytes = c.sqlite3_column_int64(stmt, 5),
            .reply_to_id = c.columnOptInt(stmt, 6),
            .quotes = if (quotes_raw.len > 0) parseQuotes(try arena.dupe(u8, quotes_raw), arena) else &.{},
            .attachments = if (att_raw.len > 0) parseAttachments(try arena.dupe(u8, att_raw), arena) else &.{},
            .request_id = req_id,
            .created_at = c.sqlite3_column_int64(stmt, 10),
        };
    }

    pub fn getInspectStats(self: *Db, agent_id: ?[]const u8, arena: std.mem.Allocator) !InspectStats {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var stats: InspectStats = .{};

        // Per-agent event counts (for sidebar badges)
        {
            const stmt = try c.prepare(
                self.handle,
                "SELECT agent_id, COUNT(*) FROM events GROUP BY agent_id",
            );
            defer _ = c.sqlite3_finalize(stmt);
            var counts: std.ArrayList(AgentEventCount) = .empty;
            var all_total: i64 = 0;
            while (true) {
                const rc = c.sqlite3_step(stmt);
                if (rc == c.ROW) {
                    const aid = try arena.dupe(u8, c.columnText(stmt, 0));
                    const cnt = c.sqlite3_column_int64(stmt, 1);
                    all_total += cnt;
                    if (agent_id) |target| {
                        if (std.mem.eql(u8, aid, target)) stats.total_events = cnt;
                    }
                    try counts.append(arena, .{ .agent_id = aid, .count = cnt });
                } else if (rc == c.DONE) {
                    break;
                } else {
                    return error.SqliteError;
                }
            }
            if (agent_id == null) stats.total_events = all_total;
            stats.agent_counts = try counts.toOwnedSlice(arena);
        }

        // Token, cache, and latency telemetry aggregated from `turn_usage` events
        {
            const stmt = try c.prepare(
                self.handle,
                \\SELECT COUNT(*),
                \\       COALESCE(SUM(CAST(json_extract(content, '$.input_tokens') AS INTEGER)), 0),
                \\       COALESCE(SUM(CAST(json_extract(content, '$.cached_tokens') AS INTEGER)), 0),
                \\       COALESCE(SUM(CAST(json_extract(content, '$.output_tokens') AS INTEGER)), 0),
                \\       COALESCE(CAST(AVG(CAST(json_extract(content, '$.duration_ms') AS REAL)) AS INTEGER), 0)
                \\FROM events
                \\WHERE kind = 'turn_usage' AND (?1 IS NULL OR agent_id = ?1)
            );
            defer _ = c.sqlite3_finalize(stmt);
            try c.bindOptText(stmt, 1, agent_id);
            if (c.sqlite3_step(stmt) == c.ROW) {
                stats.turn_count = c.sqlite3_column_int64(stmt, 0);
                stats.total_input_tokens = c.sqlite3_column_int64(stmt, 1);
                stats.total_cached_tokens = c.sqlite3_column_int64(stmt, 2);
                stats.total_output_tokens = c.sqlite3_column_int64(stmt, 3);
                stats.avg_duration_ms = c.sqlite3_column_int64(stmt, 4);
            }
        }

        return stats;
    }

    pub fn listKvEntries(
        self: *Db,
        agent_id: []const u8,
        prefix: ?[]const u8,
        arena: std.mem.Allocator,
    ) ![]KvEntryRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const has_prefix = prefix != null and prefix.?.len > 0;
        const sql: []const u8 = if (has_prefix)
            "SELECT key, substr(value_json, 1, 160), length(CAST(value_json AS BLOB)), updated_at FROM agent_kv WHERE agent_id = ?1 AND key >= ?2 AND key < ?3 ORDER BY updated_at DESC, key ASC LIMIT 500"
        else
            "SELECT key, substr(value_json, 1, 160), length(CAST(value_json AS BLOB)), updated_at FROM agent_kv WHERE agent_id = ?1 ORDER BY updated_at DESC, key ASC LIMIT 500";
        const stmt = try c.prepare(self.handle, sql);
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        if (has_prefix) {
            const p = prefix.?;
            const hi = try std.fmt.allocPrint(arena, "{s}\xff", .{p});
            try c.bindText(stmt, 2, p);
            try c.bindText(stmt, 3, hi);
        }

        var list: std.ArrayList(KvEntryRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .key = try arena.dupe(u8, c.columnText(stmt, 0)),
                    .preview = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .value_bytes = c.sqlite3_column_int64(stmt, 2),
                    .updated_at = c.sqlite3_column_int64(stmt, 3),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn listBlobs(
        self: *Db,
        limit_in: i64,
        offset_in: i64,
        query: ?[]const u8,
        now_unix: i64,
        arena: std.mem.Allocator,
    ) !InspectBlobsPage {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const limit: i64 = @max(1, @min(limit_in, 200));
        const offset: i64 = @max(0, offset_in);
        const fetch_limit: i64 = limit + 1;

        var like_pat: ?[]const u8 = null;
        if (query) |q| {
            const trimmed = std.mem.trim(u8, q, " \t\r\n");
            if (trimmed.len > 0) {
                like_pat = try std.fmt.allocPrint(arena, "%{s}%", .{trimmed});
            }
        }

        var total_count: i64 = 0;
        {
            const cnt_stmt = try c.prepare(
                self.handle,
                "SELECT COUNT(*) FROM blobs WHERE (?1 IS NULL OR name LIKE ?1 OR mime LIKE ?1 OR sha256 LIKE ?1)",
            );
            defer _ = c.sqlite3_finalize(cnt_stmt);
            try c.bindOptText(cnt_stmt, 1, like_pat);
            if (c.sqlite3_step(cnt_stmt) == c.ROW) {
                total_count = c.sqlite3_column_int64(cnt_stmt, 0);
            }
        }

        const stmt = try c.prepare(
            self.handle,
            \\SELECT b.sha256, b.name, b.mime, b.size, b.created_at, COALESCE(u.expires_at, 0)
            \\FROM blobs b
            \\LEFT JOIN blob_uploads u ON u.sha256 = b.sha256
            \\WHERE (?1 IS NULL OR b.name LIKE ?1 OR b.mime LIKE ?1 OR b.sha256 LIKE ?1)
            \\ORDER BY b.created_at DESC, b.sha256 ASC
            \\LIMIT ?2 OFFSET ?3
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindOptText(stmt, 1, like_pat);
        if (c.sqlite3_bind_int64(stmt, 2, fetch_limit) != c.OK) return error.SqliteError;
        if (c.sqlite3_bind_int64(stmt, 3, offset) != c.OK) return error.SqliteError;

        var list: std.ArrayList(InspectBlobRow) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                const exp = c.sqlite3_column_int64(stmt, 5);
                try list.append(arena, .{
                    .blob_id = try arena.dupe(u8, c.columnText(stmt, 0)),
                    .name = try arena.dupe(u8, c.columnText(stmt, 1)),
                    .mime = try arena.dupe(u8, c.columnText(stmt, 2)),
                    .size = c.sqlite3_column_int64(stmt, 3),
                    .created_at = c.sqlite3_column_int64(stmt, 4),
                    .gemini_cached = exp > now_unix + 300,
                    .gemini_expires_at = exp,
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }

        const has_more = list.items.len > @as(usize, @intCast(limit));
        if (has_more) list.items.len = @intCast(limit);
        return .{
            .blobs = try list.toOwnedSlice(arena),
            .total_count = total_count,
            .has_more = has_more,
        };
    }

    pub fn listHarnessVersions(
        self: *Db,
        agent_id: []const u8,
        file_name: []const u8,
        limit_in: i64,
        arena: std.mem.Allocator,
    ) ![]HarnessVersionSummary {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const limit: i64 = @max(1, @min(limit_in, 100));
        const stmt = try c.prepare(
            self.handle,
            \\SELECT id, is_lkg, length(CAST(content AS BLOB)), created_at
            \\FROM harness_versions
            \\WHERE agent_id = ?1 AND file_name = ?2
            \\ORDER BY id DESC
            \\LIMIT ?3
        );
        defer _ = c.sqlite3_finalize(stmt);
        try c.bindText(stmt, 1, agent_id);
        try c.bindText(stmt, 2, file_name);
        if (c.sqlite3_bind_int64(stmt, 3, limit) != c.OK) return error.SqliteError;

        var list: std.ArrayList(HarnessVersionSummary) = .empty;
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.ROW) {
                try list.append(arena, .{
                    .id = c.sqlite3_column_int64(stmt, 0),
                    .is_lkg = c.sqlite3_column_int64(stmt, 1) != 0,
                    .content_bytes = c.sqlite3_column_int64(stmt, 2),
                    .created_at = c.sqlite3_column_int64(stmt, 3),
                });
            } else if (rc == c.DONE) {
                break;
            } else {
                return error.SqliteError;
            }
        }
        return try list.toOwnedSlice(arena);
    }

    pub fn getHarnessVersion(
        self: *Db,
        id: i64,
        arena: std.mem.Allocator,
    ) !?HarnessVersionDetail {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const stmt = try c.prepare(
            self.handle,
            "SELECT id, agent_id, file_name, content, is_lkg, created_at FROM harness_versions WHERE id = ?1 LIMIT 1",
        );
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_bind_int64(stmt, 1, id) != c.OK) return error.SqliteError;

        if (c.sqlite3_step(stmt) != c.ROW) return null;
        return .{
            .id = c.sqlite3_column_int64(stmt, 0),
            .agent_id = try arena.dupe(u8, c.columnText(stmt, 1)),
            .file_name = try arena.dupe(u8, c.columnText(stmt, 2)),
            .content = try arena.dupe(u8, c.columnText(stmt, 3)),
            .is_lkg = c.sqlite3_column_int64(stmt, 4) != 0,
            .created_at = c.sqlite3_column_int64(stmt, 5),
        };
    }
};

test "reactions, replies, quotes, and LLM context formatting" {
    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const m1 = try db.appendChatMessage("main", "user_msg", "user", "Morning gym today?", null, "");
    const m2 = try db.appendChatMessage(
        "main",
        "model_msg",
        "model",
        "Yes, gym then breakfast before class.",
        m1,
        "",
    );
    const quotes_json = try std.json.Stringify.valueAlloc(arena, &[_]Quote{
        .{ .event_id = m2, .text = "breakfast before class" },
    }, .{});
    const m3 = try db.appendChatMessage("main", "user_msg", "user", "Sounds good!", m2, quotes_json);

    // Toggle user reaction on m2 + model reaction on m2 and m3
    try std.testing.expect(try db.toggleReaction("main", m2, "user", "❤️"));
    try std.testing.expect(try db.setReaction("main", m2, "model", "❤️", false));
    try std.testing.expect(try db.setReaction("main", m3, "model", "👍", false));

    const page = try db.loadChatPage(.{ .agent_id = "main", .limit = 10 }, arena);
    try std.testing.expectEqual(@as(usize, 3), page.messages.len);

    // Verify reply_to and reactions on m2
    try std.testing.expect(page.messages[1].reply_to != null);
    try std.testing.expectEqual(m1, page.messages[1].reply_to.?.id);
    try std.testing.expectEqual(@as(usize, 1), page.messages[1].reactions.len);
    try std.testing.expectEqualStrings("❤️", page.messages[1].reactions[0].emoji);
    try std.testing.expectEqual(@as(usize, 2), page.messages[1].reactions[0].actors.len);

    // Verify quotes on m3
    try std.testing.expectEqual(@as(usize, 1), page.messages[2].quotes.len);
    try std.testing.expectEqualStrings("breakfast before class", page.messages[2].quotes[0].text);

    // Toggle user reaction off -> only model's ❤️ remains
    try std.testing.expect(!(try db.toggleReaction("main", m2, "user", "❤️")));
    const rx_after = try db.loadReactionsForRange("main", m1, m3, arena);
    try std.testing.expectEqual(@as(usize, 2), rx_after.len);
    try std.testing.expectEqual(@as(usize, 1), rx_after[0].reactions[0].actors.len);
    try std.testing.expectEqualStrings("model", rx_after[0].reactions[0].actors[0]);

    // Verify loadMessages includes #id, reply preview, quote, and user_reaction
    _ = try db.appendMessage(
        "main",
        "user_reaction",
        "user",
        "{\"event_id\":2,\"emoji\":\"🔥\",\"action\":\"add\",\"target_text\":\"Yes, gym then breakfast\"}",
    );
    const llm_msgs = try db.loadMessages("main", arena);
    try std.testing.expectEqual(@as(usize, 4), llm_msgs.len);
    try std.testing.expect(std.mem.find(u8, llm_msgs[0].text, "[#1]") != null);
    try std.testing.expect(std.mem.find(u8, llm_msgs[2].text, "breakfast before class") != null);
    try std.testing.expect(std.mem.find(u8, llm_msgs[3].text, "User reacted 🔥") != null);
}

test "question cards, idempotent answers, and LLM context" {
    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const q_json = try std.json.Stringify.valueAlloc(arena, QuestionSpec{
        .question = "What do you want to do about the 11:00am call?",
        .options = &.{ "Go to Macro", "Stay on the call", "Join until 11:10" },
        .multi_select = false,
        .allow_other = true,
    }, .{});
    const qid = try db.appendMessage("main", "question", "model", q_json);

    // Unanswered card in chat page
    const page1 = try db.loadChatPage(.{ .agent_id = "main", .limit = 10 }, arena);
    try std.testing.expectEqual(@as(usize, 1), page1.messages.len);
    try std.testing.expectEqualStrings("question", page1.messages[0].kind);
    try std.testing.expect(page1.messages[0].card != null);
    try std.testing.expect(page1.messages[0].card.?.answer == null);

    // Answer once -> inserted; answer second time -> idempotent false
    const sel = &[_][]const u8{"Join until 11:10"};
    try std.testing.expect(try db.saveQuestionAnswer("main", qid, "What do you want to do about the 11:00am call?", sel, "", arena));
    try std.testing.expect(!(try db.saveQuestionAnswer("main", qid, "What do you want to do about the 11:00am call?", sel, "", arena)));

    // Answered card reloads cleanly with answer attached
    const page2 = try db.loadChatPage(.{ .agent_id = "main", .limit = 10 }, arena);
    try std.testing.expect(page2.messages[0].card.?.answer != null);
    try std.testing.expectEqualStrings("Join until 11:10", page2.messages[0].card.?.answer.?.selected[0]);

    // LLM context sees both the question and the answer linked by #id
    const llm = try db.loadMessages("main", arena);
    try std.testing.expectEqual(@as(usize, 2), llm.len);
    try std.testing.expect(std.mem.find(u8, llm[0].text, "Question]") != null);
    try std.testing.expect(std.mem.find(u8, llm[1].text, "User answered question #1") != null);
    try std.testing.expect(std.mem.find(u8, llm[1].text, "Join until 11:10") != null);
}

test "inspect summary pagination, live tail, FTS, stats, kv, blobs, and harness versions" {
    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const e1 = try db.appendMessage("main", "user_msg", "user", "alpha hello");
    const e2 = try db.appendMessage("main", "tool_call", "model", "{\"name\":\"read_file\",\"arguments\":{\"path\":\"notes.md\"}}");
    const big: [400]u8 = @splat('x');
    const e3 = try db.appendMessage("main", "tool_result", "tool", &big);
    _ = try db.appendMessage("main", "turn_usage", "system", "{\"input_tokens\":1000,\"cached_tokens\":800,\"output_tokens\":50,\"duration_ms\":420}");

    // Page 1 (limit 2, newest first)
    const p1 = try db.listInspectEvents(.{ .agent_id = "main", .limit = 2 }, arena);
    try std.testing.expectEqual(@as(usize, 2), p1.events.len);
    try std.testing.expect(p1.has_more);
    try std.testing.expectEqualStrings("turn_usage", p1.events[0].kind);
    try std.testing.expectEqual(e3, p1.events[1].id);
    try std.testing.expectEqual(@as(i64, 400), p1.events[1].content_bytes);
    try std.testing.expectEqual(@as(usize, 240), p1.events[1].preview.len);

    // Page 2 using before_id
    const p2 = try db.listInspectEvents(.{ .agent_id = "main", .before_id = e3, .limit = 10 }, arena);
    try std.testing.expectEqual(@as(usize, 2), p2.events.len);
    try std.testing.expect(!p2.has_more);
    try std.testing.expectEqual(e2, p2.events[0].id);
    try std.testing.expectEqual(e1, p2.events[1].id);

    // Incremental live tail using after_id
    const e5 = try db.appendMessage("main", "model_msg", "model", "done!");
    const tail = try db.listInspectEvents(.{ .agent_id = "main", .after_id = e3, .limit = 10 }, arena);
    try std.testing.expectEqual(@as(usize, 2), tail.events.len);
    try std.testing.expectEqual(e5, tail.events[0].id);

    // Kind filter + FTS search
    const searched = try db.listInspectEvents(.{ .agent_id = "main", .query = "notes" }, arena);
    try std.testing.expectEqual(@as(usize, 1), searched.events.len);
    try std.testing.expectEqual(e2, searched.events[0].id);

    // Detail fetch
    const det = (try db.getInspectEvent(e3, arena)).?;
    try std.testing.expectEqual(@as(usize, 400), det.content.len);

    // Stats aggregation
    const stats = try db.getInspectStats("main", arena);
    try std.testing.expectEqual(@as(i64, 5), stats.total_events);
    try std.testing.expectEqual(@as(i64, 1), stats.turn_count);
    try std.testing.expectEqual(@as(i64, 1000), stats.total_input_tokens);
    try std.testing.expectEqual(@as(i64, 800), stats.total_cached_tokens);
    try std.testing.expectEqual(@as(i64, 420), stats.avg_duration_ms);

    // KV entries
    try db.kvSet("main", "memory:summary", "{\"text\":\"compact\"}");
    const kvs = try db.listKvEntries("main", null, arena);
    try std.testing.expectEqual(@as(usize, 1), kvs.len);
    try std.testing.expectEqualStrings("memory:summary", kvs[0].key);

    // Blobs + upload cache join
    const sha: [64]u8 = @splat('a');
    try db.upsertBlob(&sha, "report.pdf", "application/pdf", 2048);
    try db.saveCachedUpload(&sha, "https://example.com/f1", "files/1", "application/pdf", 2000);
    const blobs_page = try db.listBlobs(10, 0, "report", 1000, arena);
    try std.testing.expectEqual(@as(i64, 1), blobs_page.total_count);
    try std.testing.expect(blobs_page.blobs[0].gemini_cached);

    // Harness versions
    const v1 = try db.saveHarnessVersion("main", "tools.lua", "return {}", true);
    const v2 = try db.saveHarnessVersion("main", "tools.lua", "return { tools = {} }", false);
    const versions = try db.listHarnessVersions("main", "tools.lua", 10, arena);
    try std.testing.expectEqual(@as(usize, 2), versions.len);
    try std.testing.expectEqual(v2, versions[0].id);
    try std.testing.expect(!versions[0].is_lkg);
    try std.testing.expectEqual(v1, versions[1].id);
    try std.testing.expect(versions[1].is_lkg);
    const vd = (try db.getHarnessVersion(v1, arena)).?;
    try std.testing.expectEqualStrings("return {}", vd.content);
}

test "worker deletion with single peer, FTS cleanup, atomic dedup, and disabled schedules" {
    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Create a worker and index private + shared workspace entries
    try db.createAgent("worker-1", "Helper", "worker", "main", "");
    try db.upsertWorkspaceFts("worker-1/notes.md", "secret worker research");
    try db.upsertWorkspaceFts("shared/team.md", "shared team notes");

    // Deleting the sole peer is rejected, while deleting a worker succeeds
    try std.testing.expect(!(try db.deleteAgent("main")));
    try std.testing.expect(try db.deleteAgent("worker-1"));
    try std.testing.expect(!(try db.agentExists("worker-1")));

    // Private FTS entries for worker-1 are removed; shared entries remain
    const hits_worker = try db.searchWorkspace("research", 10, arena);
    try std.testing.expectEqual(@as(usize, 0), hits_worker.len);
    const hits_shared = try db.searchWorkspace("shared", 10, arena);
    try std.testing.expectEqual(@as(usize, 1), hits_shared.len);

    // Atomic request_id deduplication
    const first_id = try db.appendUserMessageIfNew("main", "hello", "req-dup-1", null, "", "");
    try std.testing.expect(first_id != null);
    const dup_id = try db.appendUserMessageIfNew("main", "hello", "req-dup-1", null, "", "");
    try std.testing.expectEqual(@as(?i64, null), dup_id);
    try std.testing.expect(try db.appendEventIfNew("main", "schedule_wake", "system", "{}", "req-ev-1", ""));
    try std.testing.expect(!(try db.appendEventIfNew("main", "schedule_wake", "system", "{}", "req-ev-1", "")));

    // loadMessages populates real event IDs
    const msgs = try db.loadMessages("main", arena);
    try std.testing.expectEqual(@as(usize, 2), msgs.len);
    try std.testing.expectEqual(first_id.?, msgs[0].id);

    // listSchedules respects include_disabled
    try db.createSchedule("s-active", "main", "once", 9_999_999_999, 0, "", "active wake", "");
    try db.createSchedule("s-off", "main", "once", 9_999_999_999, 0, "", "canceled wake", "");
    try std.testing.expect(try db.cancelScheduleById("s-off"));

    const only_active = try db.listSchedules(null, false, arena);
    try std.testing.expectEqual(@as(usize, 1), only_active.len);
    const with_disabled = try db.listSchedules(null, true, arena);
    try std.testing.expectEqual(@as(usize, 2), with_disabled.len);
}

test "concurrent Db transactions serialize cleanly without interleaving errors" {
    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    const m1 = try db.appendChatMessage("main", "user_msg", "user", "race test", null, "");
    try db.createSchedule("s-race", "main", "interval", 100, 30, "", "tick", "");

    const Worker = struct {
        fn runReactions(d: *Db, eid: i64, had_err: *std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (i < 25) : (i += 1) {
                var a = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer a.deinit();
                _ = d.toggleReactionAndLog("main", eid, "🔥", a.allocator()) catch {
                    had_err.store(true, .seq_cst);
                    return;
                };
            }
        }
        fn runSchedules(d: *Db, had_err: *std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (i < 25) : (i += 1) {
                var a = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer a.deinit();
                _ = d.claimDueSchedules(@intCast(100 + i * 60), a.allocator()) catch {
                    had_err.store(true, .seq_cst);
                    return;
                };
            }
        }
        fn runFts(d: *Db, had_err: *std.atomic.Value(bool)) void {
            var i: usize = 0;
            while (i < 25) : (i += 1) {
                d.upsertWorkspaceFts("main/race.md", "concurrent update content") catch {
                    had_err.store(true, .seq_cst);
                    return;
                };
            }
        }
    };

    var had_err = std.atomic.Value(bool).init(false);
    var group: std.Io.Group = .init;
    try group.concurrent(std.testing.io, Worker.runReactions, .{ &db, m1, &had_err });
    try group.concurrent(std.testing.io, Worker.runSchedules, .{ &db, &had_err });
    try group.concurrent(std.testing.io, Worker.runFts, .{ &db, &had_err });
    try group.await(std.testing.io);

    try std.testing.expect(!had_err.load(.seq_cst));
}
