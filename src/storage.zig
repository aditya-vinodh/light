const std = @import("std");
const Db = @import("db.zig").Db;

const workspace_root = "data/workspace";

/// Rejects absolute paths, backslashes, NUL bytes, and `..` traversal.
pub fn validateRelPath(rel_path: []const u8) !void {
    if (rel_path.len == 0) return error.InvalidPath;
    if (rel_path[0] == '/' or rel_path[0] == '\\') return error.InvalidPath;

    for (rel_path) |ch| {
        if (ch == 0 or ch == '\\') return error.InvalidPath;
    }

    var it = std.mem.splitScalar(u8, rel_path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return error.InvalidPath;
        }
    }
}

pub fn validateAgentId(agent_id: []const u8) !void {
    if (agent_id.len == 0 or agent_id.len > 64) return error.InvalidAgentId;
    for (agent_id) |ch| {
        const ok = (ch >= 'a' and ch <= 'z') or
            (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or
            ch == '-' or ch == '_';
        if (!ok) return error.InvalidAgentId;
    }
}

const ResolvedPath = struct {
    disk_path: []const u8,
    fts_key: []const u8,
};

/// Resolves a logical path for `agent_id`:
/// - `shared/...` -> `data/workspace/shared/...` (collaborative space across all agents)
/// - `<anything else>` -> `data/workspace/<agent_id>/<path>` (agent's private workspace)
fn resolvePath(agent_id: []const u8, rel_path: []const u8, arena: std.mem.Allocator) !ResolvedPath {
    try validateAgentId(agent_id);
    try validateRelPath(rel_path);
    if (std.mem.startsWith(u8, rel_path, "shared/")) {
        return .{
            .disk_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ workspace_root, rel_path }),
            .fts_key = try arena.dupe(u8, rel_path),
        };
    }
    return .{
        .disk_path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ workspace_root, agent_id, rel_path }),
        .fts_key = try std.fmt.allocPrint(arena, "{s}/{s}", .{ agent_id, rel_path }),
    };
}

/// One-time safe migration: moves legacy top-level files under `data/workspace/` (outside
/// known agent subdirectories and `shared/`) into `data/workspace/<default_agent_id>/`.
pub fn migrateLegacyWorkspace(
    db: *Db,
    io: std.Io,
    default_agent_id: []const u8,
    known_agent_ids: []const []const u8,
    arena: std.mem.Allocator,
) !void {
    try validateAgentId(default_agent_id);
    var dir = std.Io.Dir.cwd().openDir(io, workspace_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var to_move: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.eql(u8, entry.name, "shared")) continue;
        if (std.mem.eql(u8, entry.name, default_agent_id)) continue;
        var is_agent_dir = false;
        if (entry.kind == .directory) {
            for (known_agent_ids) |aid| {
                if (std.mem.eql(u8, entry.name, aid)) {
                    is_agent_dir = true;
                    break;
                }
            }
        }
        if (is_agent_dir) continue;
        try to_move.append(arena, try arena.dupe(u8, entry.name));
    }

    if (to_move.items.len == 0) return;

    const dest_root = try std.fmt.allocPrint(arena, "{s}/{s}", .{ workspace_root, default_agent_id });
    try std.Io.Dir.cwd().createDirPath(io, dest_root);

    for (to_move.items) |name| {
        const src = try std.fmt.allocPrint(arena, "{s}/{s}", .{ workspace_root, name });
        const dst = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ workspace_root, default_agent_id, name });
        std.Io.Dir.cwd().rename(src, std.Io.Dir.cwd(), dst, io) catch continue;
        // Re-index moved regular files in FTS5 under `<agent_id>/...`
        if (std.Io.Dir.cwd().readFileAlloc(io, dst, arena, .limited(2 * 1024 * 1024))) |bytes| {
            _ = db.deleteWorkspaceFts(name) catch {};
            const scoped = try std.fmt.allocPrint(arena, "{s}/{s}", .{ default_agent_id, name });
            _ = db.upsertWorkspaceFts(scoped, bytes) catch {};
        } else |_| {}
    }
}

pub fn writeFile(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    rel_path: []const u8,
    content: []const u8,
    arena: std.mem.Allocator,
) !void {
    const resolved = try resolvePath(agent_id, rel_path, arena);
    if (std.fs.path.dirname(resolved.disk_path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = resolved.disk_path, .data = content });
    try db.upsertWorkspaceFts(resolved.fts_key, content);
}

pub fn readFile(
    io: std.Io,
    agent_id: []const u8,
    rel_path: []const u8,
    start_line: usize,
    end_line: usize,
    arena: std.mem.Allocator,
) ![]const u8 {
    const resolved = try resolvePath(agent_id, rel_path, arena);
    const raw = try std.Io.Dir.cwd().readFileAlloc(io, resolved.disk_path, arena, .limited(2 * 1024 * 1024));
    const total_lines = std.mem.count(u8, raw, "\n") + 1;
    const clamped_start = @max(@as(usize, 1), start_line);
    const clamped_end = @min(@max(clamped_start, end_line), total_lines);

    var out: std.ArrayList(u8) = .empty;
    const header = try std.fmt.allocPrint(
        arena,
        "[lines {d}-{d} of {d}]\n",
        .{ @min(clamped_start, total_lines), clamped_end, total_lines },
    );
    try out.appendSlice(arena, header);

    var it = std.mem.splitScalar(u8, raw, '\n');
    var line_no: usize = 0;
    var truncated = false;
    while (it.next()) |line| {
        line_no += 1;
        if (line_no < clamped_start) continue;
        if (line_no > clamped_end) {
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
            .{clamped_end},
        );
        try out.appendSlice(arena, note);
    }
    return try out.toOwnedSlice(arena);
}

pub fn readRawFile(
    io: std.Io,
    agent_id: []const u8,
    rel_path: []const u8,
    arena: std.mem.Allocator,
) ![]const u8 {
    const resolved = try resolvePath(agent_id, rel_path, arena);
    return try std.Io.Dir.cwd().readFileAlloc(io, resolved.disk_path, arena, .limited(2 * 1024 * 1024));
}

pub fn deleteFile(
    db: *Db,
    io: std.Io,
    agent_id: []const u8,
    rel_path: []const u8,
    arena: std.mem.Allocator,
) !void {
    const resolved = try resolvePath(agent_id, rel_path, arena);
    std.Io.Dir.cwd().deleteFile(io, resolved.disk_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try db.deleteWorkspaceFts(resolved.fts_key);
}

pub const WorkspaceFileInfo = struct {
    path: []const u8,
    scope: []const u8, // "private" | "shared"
    size: u64,
    mtime: i64,
};

fn lessThanFileInfo(_: void, a: WorkspaceFileInfo, b: WorkspaceFileInfo) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn walkDirMeta(
    io: std.Io,
    disk_dir: []const u8,
    logical_prefix: []const u8,
    scope: []const u8,
    out: *std.ArrayList(WorkspaceFileInfo),
    arena: std.mem.Allocator,
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, disk_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const sub_disk = try std.fmt.allocPrint(arena, "{s}/{s}", .{ disk_dir, entry.name });
        const sub_logical = if (logical_prefix.len > 0)
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ logical_prefix, entry.name })
        else
            try arena.dupe(u8, entry.name);

        if (entry.kind == .directory) {
            try walkDirMeta(io, sub_disk, sub_logical, scope, out, arena);
        } else if (entry.kind == .file) {
            var size: u64 = 0;
            var mtime: i64 = 0;
            if (std.Io.Dir.cwd().statFile(io, sub_disk, .{})) |st| {
                size = st.size;
                mtime = st.mtime.toSeconds();
            } else |_| {}
            try out.append(arena, .{
                .path = sub_logical,
                .scope = scope,
                .size = size,
                .mtime = mtime,
            });
        }
    }
}

/// Lists files visible to `agent_id` with size and modification timestamps.
pub fn listFilesMeta(io: std.Io, agent_id: []const u8, arena: std.mem.Allocator) ![]WorkspaceFileInfo {
    try validateAgentId(agent_id);
    var out: std.ArrayList(WorkspaceFileInfo) = .empty;

    const priv_dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ workspace_root, agent_id });
    try walkDirMeta(io, priv_dir, "", "private", &out, arena);

    const shared_dir = workspace_root ++ "/shared";
    try walkDirMeta(io, shared_dir, "shared", "shared", &out, arena);

    std.mem.sort(WorkspaceFileInfo, out.items, {}, lessThanFileInfo);
    return try out.toOwnedSlice(arena);
}

/// Lists all files visible to `agent_id`: its private files (`notes.md`) and shared files (`shared/...`).
pub fn listFiles(io: std.Io, agent_id: []const u8, arena: std.mem.Allocator) ![][]const u8 {
    const metas = try listFilesMeta(io, agent_id, arena);
    const out = try arena.alloc([]const u8, metas.len);
    for (metas, 0..) |m, i| out[i] = m.path;
    return out;
}
