const std = @import("std");
const Db = @import("db.zig").Db;
const harness = @import("harness.zig");
const storage = @import("storage.zig");
const loop = @import("loop.zig");
const server = @import("server.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const api_key = init.environ_map.get("GEMINI_API_KEY") orelse {
        std.debug.print("Error: set GEMINI_API_KEY in your environment first.\n", .{});
        return;
    };

    var db = try Db.open("light.db", io);
    defer db.close();
    try db.ensureMainAgent();

    // Boot tasks (migrate legacy workspace, seed per-agent harnesses/LKG + crash recovery)
    var default_agent_buf: [64]u8 = undefined;
    var default_agent_len: usize = 0;
    {
        var boot_arena = std.heap.ArenaAllocator.init(gpa);
        defer boot_arena.deinit();
        const alloc = boot_arena.allocator();
        const agent_ids = try db.listAllAgentIds(alloc);
        const first_peer = (try db.firstPeerAgentId(alloc)) orelse "main";
        const n = @min(first_peer.len, default_agent_buf.len);
        @memcpy(default_agent_buf[0..n], first_peer[0..n]);
        default_agent_len = n;
        storage.migrateLegacyWorkspace(&db, io, first_peer, agent_ids, alloc) catch |err| {
            std.debug.print("[boot] legacy workspace migration note: {s}\n", .{@errorName(err)});
        };
        for (agent_ids) |aid| {
            try harness.seedLkg(&db, io, aid, alloc);
            _ = try loop.recoverIfCrashed(&db, aid, alloc);
        }
    }
    const repl_agent_id = default_agent_buf[0..default_agent_len];

    // One long-lived HTTP client across turns for TCP/TLS keep-alive
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();

    // Check CLI subcommand: `light serve` -> HTTP/SSE server; default -> terminal REPL
    var args = init.minimal.args.iterate();
    _ = args.next(); // skip executable path
    if (args.next()) |cmd| {
        if (std.mem.eql(u8, cmd, "serve")) {
            var state: server.ServerState = .{
                .gpa = gpa,
                .io = io,
                .db = &db,
                .client = &client,
                .api_key = api_key,
            };
            try server.serve(&state, 8080);
            return;
        }
    }

    var in_buf: [4096]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &in_buf);
    var safe_mode = false;

    std.debug.print("Light ready. Commands: /safemode, /rollback, exit\n\n", .{});

    while (true) {
        if (safe_mode) {
            std.debug.print("you [SAFE]> ", .{});
        } else {
            std.debug.print("you> ", .{});
        }

        const raw_line = (try stdin.interface.takeDelimiter('\n')) orelse break;
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "exit")) break;

        // Ring 0 escape hatches (intercepted BEFORE Lua ever runs)
        if (std.mem.eql(u8, line, "/safemode")) {
            safe_mode = !safe_mode;
            const status: []const u8 = if (safe_mode) "ON (Lua bypassed)" else "OFF";
            std.debug.print("[ring0] Safe mode: {s}\n\n", .{status});
            continue;
        }
        if (std.mem.eql(u8, line, "/rollback")) {
            var tmp = std.heap.ArenaAllocator.init(gpa);
            defer tmp.deinit();
            for (harness.managed_files) |file| {
                const ok = try harness.rollbackFile(&db, io, repl_agent_id, file, tmp.allocator());
                const status: []const u8 = if (ok) "restored LKG" else "no LKG found";
                std.debug.print("[ring0] rollback {s}: {s}\n", .{ file, status });
            }
            std.debug.print("\n", .{});
            continue;
        }

        _ = try db.appendMessage(repl_agent_id, "user_msg", "user", line);

        var turn_arena = std.heap.ArenaAllocator.init(gpa);
        defer turn_arena.deinit();

        const result = loop.runTurn(&db, &client, io, api_key, repl_agent_id, safe_mode, null, null, null, turn_arena.allocator()) catch |err| {
            std.debug.print("Turn failed: {s}\n\n", .{@errorName(err)});
            continue;
        };

        if (result.text.len > 0) {
            std.debug.print("\nlight> {s}\n", .{result.text});
        } else if (result.reacted) {
            std.debug.print("\nlight> [reacted]\n", .{});
        } else {
            std.debug.print("\nlight> [went back to sleep]\n", .{});
        }
        std.debug.print("       [tokens: in={d} (cached={d}), out={d}, tool_rounds={d}]\n\n", .{
            result.usage.total_input_tokens,
            result.usage.total_cached_tokens,
            result.usage.total_output_tokens,
            result.tool_rounds,
        });
    }
}

test {
    _ = @import("util.zig");
    _ = @import("db.zig");
    _ = @import("gemini.zig");
    _ = @import("blobs.zig");
    _ = @import("cron.zig");
    _ = @import("lua_vm.zig");
}
