const std = @import("std");
const c = @import("lua_c.zig");
const db_mod = @import("db.zig");
const Db = db_mod.Db;
const storage = @import("storage.zig");
const blobs = @import("blobs.zig");
const cron = @import("cron.zig");
const harness = @import("harness.zig");
const gemini = @import("gemini.zig");
const util = @import("util.zig");

pub const WakeHook = struct {
    ctx: *anyopaque,
    func: *const fn (*anyopaque, []const u8) void,

    pub fn wake(self: WakeHook, target_agent_id: []const u8) void {
        self.func(self.ctx, target_agent_id);
    }
};

pub const HostCtx = struct {
    db: *Db,
    io: std.Io,
    client: ?*std.http.Client = null,
    api_key: []const u8 = "",
    wake_hook: ?WakeHook = null,
    notify_hook: ?harness.NotifyHook = null,
    arena: std.mem.Allocator,
    agent_id: []const u8,
};

pub const Message = struct {
    id: i64 = 0,
    role: []const u8,
    text: []const u8,
    created_at: i64 = 0,
};

pub const BuildState = struct {
    system_md: []const u8,
    messages: []const Message,
};

pub const BuildResult = struct {
    model: []const u8 = "gemini-4-hydrogen",
    thinking_level: []const u8 = "low",
    system: []const u8,
    messages: []const Message,
};

pub const ToolExecResult = struct {
    output: []const u8,
    is_error: bool = false,
    blobs: []const []const u8 = &.{},
};

const LuaToolDecl = struct {
    name: []const u8,
    description: []const u8,
    parameters: std.json.Value,
};

const weekday_names = [_][]const u8{
    "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
};

const TimeInfo = struct {
    unix: i64,
    ms: i64,
    iso: []const u8,
    local_iso: []const u8,
    tz_offset: i64,
    tz_name: []const u8,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    min: i32,
    sec: i32,
    weekday: []const u8,
};

// Bounded to years 0001..9999 so tm_year + 1900 is always non-negative and ISO formatting never overflows.
const min_valid_unix: i64 = -62_135_596_800; // 0001-01-01T00:00:00Z
const max_valid_unix: i64 = 253_402_300_799; // 9999-12-31T23:59:59Z

fn buildTimeInfo(unix_sec: i64, ms_total: i64, arena: std.mem.Allocator) !TimeInfo {
    if (unix_sec < min_valid_unix or unix_sec > max_valid_unix) return error.InvalidTimestamp;
    var t_sec = unix_sec;
    var local_tm: util.CTm = std.mem.zeroes(util.CTm);
    var utc_tm: util.CTm = std.mem.zeroes(util.CTm);
    if (util.localtime_r(&t_sec, &local_tm) == null) return error.InvalidTimestamp;
    if (util.gmtime_r(&t_sec, &utc_tm) == null) return error.InvalidTimestamp;

    const utc_year = utc_tm.tm_year + 1900;
    const local_year = local_tm.tm_year + 1900;
    if (utc_year < 0 or local_year < 0) return error.InvalidTimestamp;

    const iso = try std.fmt.allocPrint(
        arena,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z",
        .{
            @as(u32, @intCast(utc_year)),
            @as(u32, @intCast(@max(1, utc_tm.tm_mon + 1))),
            @as(u32, @intCast(@max(1, utc_tm.tm_mday))),
            @as(u32, @intCast(@max(0, utc_tm.tm_hour))),
            @as(u32, @intCast(@max(0, utc_tm.tm_min))),
            @as(u32, @intCast(@max(0, utc_tm.tm_sec))),
        },
    );

    const off: i64 = @intCast(local_tm.tm_gmtoff);
    const sign: u8 = if (off >= 0) '+' else '-';
    const abs_off: u64 = @intCast(if (off >= 0) off else -off);
    const off_h: u32 = @intCast(abs_off / 3600);
    const off_m: u32 = @intCast((abs_off % 3600) / 60);

    const local_iso = try std.fmt.allocPrint(
        arena,
        "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}",
        .{
            @as(u32, @intCast(local_year)),
            @as(u32, @intCast(@max(1, local_tm.tm_mon + 1))),
            @as(u32, @intCast(@max(1, local_tm.tm_mday))),
            @as(u32, @intCast(@max(0, local_tm.tm_hour))),
            @as(u32, @intCast(@max(0, local_tm.tm_min))),
            @as(u32, @intCast(@max(0, local_tm.tm_sec))),
            sign,
            off_h,
            off_m,
        },
    );

    const tz_name: []const u8 = if (local_tm.tm_zone) |z| std.mem.span(z) else "UTC";
    const wday_idx: usize = if (local_tm.tm_wday >= 0 and local_tm.tm_wday < 7) @intCast(local_tm.tm_wday) else 0;

    return .{
        .unix = unix_sec,
        .ms = ms_total,
        .iso = iso,
        .local_iso = local_iso,
        .tz_offset = off,
        .tz_name = try arena.dupe(u8, tz_name),
        .year = local_year,
        .month = local_tm.tm_mon + 1,
        .day = local_tm.tm_mday,
        .hour = local_tm.tm_hour,
        .min = local_tm.tm_min,
        .sec = local_tm.tm_sec,
        .weekday = weekday_names[wday_idx],
    };
}

// --- Lua C callbacks (zero globals: HostCtx is passed via Lua upvalue #1) ---

fn timeoutHook(L_opt: ?*c.State, _: ?*c.Debug) callconv(.c) void {
    _ = c.luaL_error(L_opt.?, "Ring 0 sandbox: instruction limit exceeded");
}

fn getCtx(L: *c.State) ?*HostCtx {
    const ptr = c.lua_touserdata(L, c.upvalueIndex(1)) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

fn pushStr(L: *c.State, s: []const u8) void {
    _ = c.lua_pushlstring(L, s.ptr, s.len);
}

/// Idiomatic Lua error return: `return nil, "error message"`
fn pushErr(L: *c.State, msg: []const u8) c_int {
    c.lua_pushnil(L);
    pushStr(L, msg);
    return 2;
}

fn hostLog(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    if (c.toSlice(L, 1)) |msg| {
        std.debug.print("[lua] {s}\n", .{msg});
    }
    return 0;
}

fn hostSelf(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const info = (ctx.db.getAgentSelfInfo(ctx.agent_id, ctx.arena) catch |err|
        return pushErr(L, @errorName(err))) orelse db_mod.AgentSelfInfo{
        .agent_id = ctx.agent_id,
        .name = "Nova",
        .kind = "peer",
    };
    c.pushValue(L, ctx.arena, info) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

// --- host.storage.* ---

fn hostStorageRead(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const path = c.toSlice(L, 1) orelse return pushErr(L, "path must be a string");
    const start_raw = c.toInt(L, 2) orelse 1;
    const start: usize = if (start_raw >= 1) @intCast(start_raw) else 1;
    const end: usize = if (c.toInt(L, 3)) |e| (if (e >= 1) @intCast(e) else start + 399) else start + 399;

    const text = storage.readFile(ctx.io, ctx.agent_id, path, start, end, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    pushStr(L, text);
    return 1;
}

fn hostStorageWrite(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const path = c.toSlice(L, 1) orelse return pushErr(L, "path must be a string");
    const content = c.toSlice(L, 2) orelse return pushErr(L, "content must be a string");

    storage.writeFile(ctx.db, ctx.io, ctx.agent_id, path, content, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.lua_pushboolean(L, 1);
    return 1;
}

fn hostStorageDelete(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const path = c.toSlice(L, 1) orelse return pushErr(L, "path must be a string");

    storage.deleteFile(ctx.db, ctx.io, ctx.agent_id, path, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.lua_pushboolean(L, 1);
    return 1;
}

fn hostStorageList(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");

    const files = storage.listFiles(ctx.io, ctx.agent_id, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, files) catch |err|
        return pushErr(L, @errorName(err));
    return 1;
}

fn hostStorageSearch(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const query = c.toSlice(L, 1) orelse return pushErr(L, "query must be a string");
    const limit = c.toInt(L, 2) orelse 20;

    const hits = ctx.db.searchWorkspaceForAgent(ctx.agent_id, query, limit, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, hits) catch |err|
        return pushErr(L, @errorName(err));
    return 1;
}

// --- host.events.* ---

fn hostEventsSearch(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const query = c.toSlice(L, 1) orelse return pushErr(L, "query must be a string");
    const agent_id: ?[]const u8 = if (c.lua_type(L, 2) == c.TSTRING) c.toSlice(L, 2) else null;
    const limit = c.toInt(L, 3) orelse 20;

    const rows = ctx.db.searchEvents(query, agent_id, limit, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, rows) catch |err|
        return pushErr(L, @errorName(err));
    return 1;
}

fn hostEventsRead(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");

    var opts: db_mod.ReadEventsOpts = .{ .agent_id = ctx.agent_id };
    if (c.lua_type(L, 1) == c.TTABLE) {
        const parsed = c.readValue(db_mod.ReadEventsOpts, L, 1, ctx.arena) catch |err|
            return pushErr(L, @errorName(err));
        opts = parsed.value;
    }

    const rows = ctx.db.readEvents(opts, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, rows) catch |err|
        return pushErr(L, @errorName(err));
    return 1;
}

// --- host.blobs.* ---

fn hostBlobsInfo(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const blob_id = c.toSlice(L, 1) orelse return pushErr(L, "blob_id must be a string");
    blobs.validateBlobId(blob_id) catch return pushErr(L, "invalid blob_id");

    const meta = (ctx.db.getBlob(blob_id, ctx.arena) catch |err|
        return pushErr(L, @errorName(err))) orelse return pushErr(L, "blob not found");
    c.pushValue(L, ctx.arena, meta) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostBlobsReadText(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const blob_id = c.toSlice(L, 1) orelse return pushErr(L, "blob_id must be a string");
    const start_raw = c.toInt(L, 2) orelse 1;
    const start: usize = if (start_raw >= 1) @intCast(start_raw) else 1;
    const end: usize = if (c.toInt(L, 3)) |e| (if (e >= 1) @intCast(e) else start + 199) else start + 199;

    const text = blobs.readText(ctx.db, ctx.io, blob_id, start, end, ctx.arena) catch |err| switch (err) {
        error.BinaryBlob => return pushErr(L, "binary file cannot be read as UTF-8 text"),
        error.TextBlobTooLargeForDirectScan => return pushErr(L, "text file exceeds 16 MB direct scan limit"),
        error.BlobNotFound => return pushErr(L, "blob not found"),
        error.InvalidBlobId => return pushErr(L, "invalid blob_id"),
        else => return pushErr(L, @errorName(err)),
    };
    pushStr(L, text);
    return 1;
}

fn hostBlobsCreate(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const content = c.toSlice(L, 1) orelse return pushErr(L, "content must be a string");
    const name: []const u8 = if (c.lua_type(L, 2) == c.TSTRING) (c.toSlice(L, 2) orelse "file.txt") else "file.txt";
    const mime: []const u8 = if (c.lua_type(L, 3) == c.TSTRING) (c.toSlice(L, 3) orelse "") else "";

    const meta = blobs.store(ctx.db, ctx.io, content, name, mime, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, meta) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

// --- host.time.* ---

fn hostTimeNow(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const ns = std.Io.Clock.real.now(ctx.io).nanoseconds;
    const unix_sec: i64 = @intCast(@divTrunc(ns, std.time.ns_per_s));
    const ms_total: i64 = @intCast(@divTrunc(ns, std.time.ns_per_ms));

    const info = buildTimeInfo(unix_sec, ms_total, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, info) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostTimeFormat(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const unix_sec = c.toInt(L, 1) orelse return pushErr(L, "unix timestamp must be an integer");
    const ms_total = std.math.mul(i64, unix_sec, 1000) catch return pushErr(L, "InvalidTimestamp");
    const info = buildTimeInfo(unix_sec, ms_total, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, info) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

// --- host.json.* ---

fn hostJsonEncode(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const val = c.readJsonValue(L, 1, ctx.arena, 0) catch |err|
        return pushErr(L, @errorName(err));
    const encoded = std.json.Stringify.valueAlloc(ctx.arena, val, .{}) catch |err|
        return pushErr(L, @errorName(err));
    pushStr(L, encoded);
    return 1;
}

fn hostJsonDecode(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const raw = c.toSlice(L, 1) orelse return pushErr(L, "input must be a JSON string");
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, raw, .{}) catch |err|
        return pushErr(L, @errorName(err));
    c.pushJsonValue(L, parsed);
    return 1;
}

// --- host.kv.* ---

fn hostKvGet(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const key = c.toSlice(L, 1) orelse return pushErr(L, "key must be a string");
    const raw = (ctx.db.kvGet(ctx.agent_id, key, ctx.arena) catch |err|
        return pushErr(L, @errorName(err))) orelse {
        c.lua_pushnil(L);
        return 1;
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, raw, .{}) catch {
        pushStr(L, raw);
        return 1;
    };
    c.pushJsonValue(L, parsed);
    return 1;
}

fn hostKvSet(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const key = c.toSlice(L, 1) orelse return pushErr(L, "key must be a string");
    if (key.len == 0 or key.len > 256) return pushErr(L, "key must be 1..256 bytes");
    if (c.lua_type(L, 2) == c.TNIL or c.lua_type(L, 2) == c.TNONE) {
        _ = ctx.db.kvDelete(ctx.agent_id, key) catch |err| return pushErr(L, @errorName(err));
        c.lua_pushboolean(L, 1);
        return 1;
    }
    const val = c.readJsonValue(L, 2, ctx.arena, 0) catch |err|
        return pushErr(L, @errorName(err));
    const encoded = std.json.Stringify.valueAlloc(ctx.arena, val, .{}) catch |err|
        return pushErr(L, @errorName(err));
    if (encoded.len > 512 * 1024) return pushErr(L, "value exceeds 512 KB limit");
    ctx.db.kvSet(ctx.agent_id, key, encoded) catch |err|
        return pushErr(L, @errorName(err));
    c.lua_pushboolean(L, 1);
    return 1;
}

fn hostKvDelete(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const key = c.toSlice(L, 1) orelse return pushErr(L, "key must be a string");
    const deleted = ctx.db.kvDelete(ctx.agent_id, key) catch |err|
        return pushErr(L, @errorName(err));
    c.lua_pushboolean(L, if (deleted) 1 else 0);
    return 1;
}

fn hostKvList(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const prefix: ?[]const u8 = if (c.lua_type(L, 1) == c.TSTRING) c.toSlice(L, 1) else null;
    const keys = ctx.db.kvList(ctx.agent_id, prefix, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, keys) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

// --- host.crypto.* ---

fn hostCryptoSha256(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const input = c.toSlice(L, 1) orelse return pushErr(L, "input must be a string");
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(input, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    pushStr(L, &hex);
    return 1;
}

fn hostCryptoHmacSha256(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const key = c.toSlice(L, 1) orelse return pushErr(L, "key must be a string");
    const msg = c.toSlice(L, 2) orelse return pushErr(L, "message must be a string");
    var mac: [std.crypto.auth.hmac.sha2.HmacSha256.mac_length]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, msg, key);
    const hex = std.fmt.bytesToHex(mac, .lower);
    pushStr(L, &hex);
    return 1;
}

fn hostCryptoUuid(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    var b: [16]u8 = undefined;
    ctx.io.random(&b);
    b[6] = (b[6] & 0x0f) | 0x40; // version 4
    b[8] = (b[8] & 0x3f) | 0x80; // variant RFC 4122
    const hex = std.fmt.bytesToHex(b, .lower);
    var out: [36]u8 = undefined;
    @memcpy(out[0..8], hex[0..8]);
    out[8] = '-';
    @memcpy(out[9..13], hex[8..12]);
    out[13] = '-';
    @memcpy(out[14..18], hex[12..16]);
    out[18] = '-';
    @memcpy(out[19..23], hex[16..20]);
    out[23] = '-';
    @memcpy(out[24..36], hex[20..32]);
    pushStr(L, &out);
    return 1;
}

fn hostCryptoRandomHex(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const n_raw = c.toInt(L, 1) orelse 16;
    if (n_raw < 1 or n_raw > 256) return pushErr(L, "byte count must be 1..256");
    const n: usize = @intCast(n_raw);
    var raw_buf: [256]u8 = undefined;
    ctx.io.random(raw_buf[0..n]);
    const out = ctx.arena.alloc(u8, n * 2) catch return pushErr(L, "OutOfMemory");
    const alphabet = "0123456789abcdef";
    for (raw_buf[0..n], 0..) |byte, i| {
        out[i * 2] = alphabet[byte >> 4];
        out[i * 2 + 1] = alphabet[byte & 0x0f];
    }
    pushStr(L, out);
    return 1;
}

// --- host.encoding.* ---

fn hostBase64Encode(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const input = c.toSlice(L, 1) orelse return pushErr(L, "input must be a string");
    const enc_len = std.base64.standard.Encoder.calcSize(input.len);
    const buf = ctx.arena.alloc(u8, enc_len) catch return pushErr(L, "OutOfMemory");
    const out = std.base64.standard.Encoder.encode(buf, input);
    pushStr(L, out);
    return 1;
}

fn hostBase64Decode(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const input = c.toSlice(L, 1) orelse return pushErr(L, "input must be a string");
    const dec_len = std.base64.standard.Decoder.calcSizeForSlice(input) catch |err|
        return pushErr(L, @errorName(err));
    const buf = ctx.arena.alloc(u8, dec_len) catch return pushErr(L, "OutOfMemory");
    std.base64.standard.Decoder.decode(buf, input) catch |err|
        return pushErr(L, @errorName(err));
    pushStr(L, buf);
    return 1;
}

fn hostUrlEncode(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const input = c.toSlice(L, 1) orelse return pushErr(L, "input must be a string");
    var out: std.ArrayList(u8) = .empty;
    const hex = "0123456789ABCDEF";
    for (input) |ch| {
        const unreserved = (ch >= 'A' and ch <= 'Z') or
            (ch >= 'a' and ch <= 'z') or
            (ch >= '0' and ch <= '9') or
            ch == '-' or ch == '_' or ch == '.' or ch == '~';
        if (unreserved) {
            out.append(ctx.arena, ch) catch return pushErr(L, "OutOfMemory");
        } else {
            out.appendSlice(ctx.arena, &[_]u8{ '%', hex[ch >> 4], hex[ch & 0x0f] }) catch
                return pushErr(L, "OutOfMemory");
        }
    }
    pushStr(L, out.items);
    return 1;
}

fn hostUrlDecode(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const input = c.toSlice(L, 1) orelse return pushErr(L, "input must be a string");
    const out = util.urlDecode(input, ctx.arena) catch return pushErr(L, "OutOfMemory");
    pushStr(L, out);
    return 1;
}

// --- host.text.* ---

pub fn htmlToText(html: []const u8, arena: std.mem.Allocator) ![]u8 {
    var raw_out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var skip_tag: ?[]const u8 = null;

    while (i < html.len) {
        if (html[i] == '<') {
            const close_idx = std.mem.findScalarPos(u8, html, i + 1, '>') orelse break;
            const inner = std.mem.trim(u8, html[i + 1 .. close_idx], " \t\r\n");
            const is_closing = inner.len > 0 and inner[0] == '/';
            const name_start: usize = if (is_closing) 1 else 0;
            var name_end = name_start;
            while (name_end < inner.len and !std.ascii.isWhitespace(inner[name_end]) and inner[name_end] != '/') : (name_end += 1) {}
            const tag = inner[name_start..name_end];

            if (skip_tag) |sk| {
                if (is_closing and std.ascii.eqlIgnoreCase(tag, sk)) {
                    skip_tag = null;
                }
            } else {
                if (!is_closing and (std.ascii.eqlIgnoreCase(tag, "script") or
                    std.ascii.eqlIgnoreCase(tag, "style") or
                    std.ascii.eqlIgnoreCase(tag, "noscript") or
                    std.ascii.eqlIgnoreCase(tag, "svg")))
                {
                    skip_tag = tag;
                } else if (std.ascii.eqlIgnoreCase(tag, "p") or
                    std.ascii.eqlIgnoreCase(tag, "div") or
                    std.ascii.eqlIgnoreCase(tag, "br") or
                    std.ascii.eqlIgnoreCase(tag, "li") or
                    std.ascii.eqlIgnoreCase(tag, "tr") or
                    std.ascii.eqlIgnoreCase(tag, "h1") or
                    std.ascii.eqlIgnoreCase(tag, "h2") or
                    std.ascii.eqlIgnoreCase(tag, "h3") or
                    std.ascii.eqlIgnoreCase(tag, "h4") or
                    std.ascii.eqlIgnoreCase(tag, "h5") or
                    std.ascii.eqlIgnoreCase(tag, "h6") or
                    std.ascii.eqlIgnoreCase(tag, "section") or
                    std.ascii.eqlIgnoreCase(tag, "article") or
                    std.ascii.eqlIgnoreCase(tag, "blockquote") or
                    std.ascii.eqlIgnoreCase(tag, "pre") or
                    std.ascii.eqlIgnoreCase(tag, "hr"))
                {
                    try raw_out.append(arena, '\n');
                } else if (std.ascii.eqlIgnoreCase(tag, "td") or std.ascii.eqlIgnoreCase(tag, "th")) {
                    try raw_out.append(arena, ' ');
                }
            }
            i = close_idx + 1;
            continue;
        }

        if (skip_tag != null) {
            i += 1;
            continue;
        }

        if (html[i] == '&') {
            if (std.mem.findScalarPos(u8, html, i + 1, ';')) |semi| {
                if (semi - i <= 10) {
                    const ent = html[i + 1 .. semi];
                    if (std.mem.eql(u8, ent, "amp")) {
                        try raw_out.append(arena, '&');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "lt")) {
                        try raw_out.append(arena, '<');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "gt")) {
                        try raw_out.append(arena, '>');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "quot")) {
                        try raw_out.append(arena, '"');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "apos") or std.mem.eql(u8, ent, "#39") or std.mem.eql(u8, ent, "#x27")) {
                        try raw_out.append(arena, '\'');
                        i = semi + 1;
                        continue;
                    } else if (std.mem.eql(u8, ent, "nbsp") or std.mem.eql(u8, ent, "#160")) {
                        try raw_out.append(arena, ' ');
                        i = semi + 1;
                        continue;
                    }
                }
            }
        }

        try raw_out.append(arena, html[i]);
        i += 1;
    }

    // Collapse runs of horizontal whitespace and >2 consecutive newlines
    var out: std.ArrayList(u8) = .empty;
    var last_space = false;
    var newline_run: usize = 0;
    for (raw_out.items) |ch| {
        if (ch == '\r') continue;
        if (ch == '\n') {
            if (out.items.len == 0) continue;
            if (out.items[out.items.len - 1] == ' ') _ = out.pop();
            if (newline_run < 2) {
                try out.append(arena, '\n');
                newline_run += 1;
            }
            last_space = false;
        } else if (ch == ' ' or ch == '\t') {
            if (!last_space and out.items.len > 0 and newline_run == 0) {
                try out.append(arena, ' ');
                last_space = true;
            }
        } else {
            try out.append(arena, ch);
            last_space = false;
            newline_run = 0;
        }
    }
    const trimmed = std.mem.trim(u8, out.items, " \t\r\n");
    return try arena.dupe(u8, trimmed);
}

fn hostTextHtmlToText(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const html = c.toSlice(L, 1) orelse return pushErr(L, "html must be a string");
    const text = htmlToText(html, ctx.arena) catch |err| return pushErr(L, @errorName(err));
    pushStr(L, text);
    return 1;
}

// --- host.http.* ---

fn parseHttpMethod(raw: []const u8) ?std.http.Method {
    if (std.ascii.eqlIgnoreCase(raw, "GET")) return .GET;
    if (std.ascii.eqlIgnoreCase(raw, "POST")) return .POST;
    if (std.ascii.eqlIgnoreCase(raw, "PUT")) return .PUT;
    if (std.ascii.eqlIgnoreCase(raw, "PATCH")) return .PATCH;
    if (std.ascii.eqlIgnoreCase(raw, "DELETE")) return .DELETE;
    if (std.ascii.eqlIgnoreCase(raw, "HEAD")) return .HEAD;
    if (std.ascii.eqlIgnoreCase(raw, "OPTIONS")) return .OPTIONS;
    return null;
}

fn filenameFromUrl(url: []const u8) []const u8 {
    const q = std.mem.findScalar(u8, url, '?') orelse url.len;
    const base = url[0..q];
    if (std.mem.lastIndexOfScalar(u8, base, '/')) |idx| {
        const tail = base[idx + 1 ..];
        if (tail.len > 0) return tail;
    }
    return "download";
}

fn hostHttpRequest(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const client = ctx.client orelse return pushErr(L, "http client unavailable in this context");
    if (c.lua_type(L, 1) != c.TTABLE) return pushErr(L, "opts must be a table { url = ... }");

    const raw_opts = c.readJsonValue(L, 1, ctx.arena, 0) catch |err|
        return pushErr(L, @errorName(err));
    if (raw_opts != .object) return pushErr(L, "opts must be a table");

    const url_val = raw_opts.object.get("url") orelse return pushErr(L, "missing opts.url");
    if (url_val != .string or url_val.string.len == 0) return pushErr(L, "opts.url must be a non-empty string");
    const url = url_val.string;

    const method_str = if (raw_opts.object.get("method")) |m|
        (if (m == .string) m.string else "GET")
    else
        "GET";
    const method = parseHttpMethod(method_str) orelse return pushErr(L, "unsupported HTTP method");

    const req_body: ?[]const u8 = if (raw_opts.object.get("body")) |b|
        (if (b == .string) b.string else null)
    else
        null;

    const response_as_blob = if (raw_opts.object.get("response_as_blob")) |v|
        (v == .bool and v.bool)
    else
        false;

    const custom_filename: ?[]const u8 = if (raw_opts.object.get("filename")) |v|
        (if (v == .string and v.string.len > 0) v.string else null)
    else
        null;

    var max_bytes: usize = if (response_as_blob) 50 * 1024 * 1024 else 2 * 1024 * 1024;
    if (raw_opts.object.get("max_bytes")) |mb| {
        if (mb == .integer and mb.integer > 0) {
            const cap: usize = if (response_as_blob) blobs.max_blob_bytes else 8 * 1024 * 1024;
            max_bytes = @min(@as(usize, @intCast(mb.integer)), cap);
        }
    }

    var extra_headers: std.ArrayList(std.http.Header) = .empty;
    var has_ua = false;
    var custom_ct: ?[]const u8 = null;
    if (raw_opts.object.get("headers")) |hdr_val| {
        if (hdr_val == .object) {
            var it = hdr_val.object.iterator();
            while (it.next()) |entry| {
                const val_str = switch (entry.value_ptr.*) {
                    .string => |s| s,
                    else => continue,
                };
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "user-agent")) has_ua = true;
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "content-type")) {
                    custom_ct = val_str;
                    continue;
                }
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "accept-encoding")) continue;
                extra_headers.append(ctx.arena, .{ .name = entry.key_ptr.*, .value = val_str }) catch
                    return pushErr(L, "OutOfMemory");
            }
        }
    }
    if (!has_ua) {
        extra_headers.append(ctx.arena, .{ .name = "User-Agent", .value = "Light/0.1" }) catch
            return pushErr(L, "OutOfMemory");
    }

    const uri = std.Uri.parse(url) catch return pushErr(L, "invalid URL");
    var req = client.request(method, uri, .{
        .redirect_behavior = .init(5),
        .headers = .{
            .content_type = if (custom_ct) |ct| .{ .override = ct } else .default,
        },
        .extra_headers = extra_headers.items,
    }) catch |err| return pushErr(L, @errorName(err));
    defer req.deinit();

    if (req_body) |b| {
        req.transfer_encoding = .{ .content_length = b.len };
        var sb = req.sendBodyUnflushed(&.{}) catch |err| return pushErr(L, @errorName(err));
        sb.writer.writeAll(b) catch |err| return pushErr(L, @errorName(err));
        sb.end() catch |err| return pushErr(L, @errorName(err));
        req.connection.?.flush() catch |err| return pushErr(L, @errorName(err));
    } else {
        req.sendBodiless() catch |err| return pushErr(L, @errorName(err));
    }

    var redirect_buf: [8 * 1024]u8 = undefined;
    var resp = req.receiveHead(&redirect_buf) catch |err| return pushErr(L, @errorName(err));
    const status_code: i64 = @intCast(@backingInt(resp.head.status));
    const ok = status_code >= 200 and status_code < 300;

    // Collect response headers into a lowercase-keyed map
    var resp_headers: std.json.ObjectMap = .empty;
    var resp_ct: []const u8 = "";
    var hit = resp.head.iterateHeaders();
    while (hit.next()) |h| {
        const lower = std.ascii.allocLowerString(ctx.arena, h.name) catch return pushErr(L, "OutOfMemory");
        const val = ctx.arena.dupe(u8, h.value) catch return pushErr(L, "OutOfMemory");
        if (std.mem.eql(u8, lower, "content-type")) resp_ct = val;
        resp_headers.put(ctx.arena, lower, .{ .string = val }) catch return pushErr(L, "OutOfMemory");
    }

    const decompress_buffer: []u8 = switch (resp.head.content_encoding) {
        .identity => &.{},
        .zstd => ctx.arena.alloc(u8, std.compress.zstd.default_window_len) catch return pushErr(L, "OutOfMemory"),
        .deflate, .gzip => ctx.arena.alloc(u8, std.compress.flate.max_window_len) catch return pushErr(L, "OutOfMemory"),
        .compress => return pushErr(L, "UnsupportedCompressionMethod"),
    };
    var transfer_buf: [8 * 1024]u8 = undefined;
    var decomp: std.http.Decompress = undefined;
    const reader = resp.readerDecompressing(&transfer_buf, &decomp, decompress_buffer);

    const body_bytes = if (method == .HEAD)
        ""
    else
        reader.allocRemaining(ctx.arena, .limited(max_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return pushErr(L, "response exceeded max_bytes limit (use response_as_blob = true for large downloads)"),
            else => return pushErr(L, @errorName(err)),
        };

    var result_obj: std.json.ObjectMap = .empty;
    result_obj.put(ctx.arena, "status", .{ .integer = status_code }) catch return pushErr(L, "OutOfMemory");
    result_obj.put(ctx.arena, "ok", .{ .bool = ok }) catch return pushErr(L, "OutOfMemory");
    result_obj.put(ctx.arena, "headers", .{ .object = resp_headers }) catch return pushErr(L, "OutOfMemory");

    if (response_as_blob and body_bytes.len > 0) {
        const fname = custom_filename orelse filenameFromUrl(url);
        const meta = blobs.store(ctx.db, ctx.io, body_bytes, fname, resp_ct, ctx.arena) catch |err|
            return pushErr(L, @errorName(err));
        result_obj.put(ctx.arena, "blob_id", .{ .string = meta.blob_id }) catch return pushErr(L, "OutOfMemory");
        result_obj.put(ctx.arena, "name", .{ .string = meta.name }) catch return pushErr(L, "OutOfMemory");
        result_obj.put(ctx.arena, "mime", .{ .string = meta.mime }) catch return pushErr(L, "OutOfMemory");
        result_obj.put(ctx.arena, "size", .{ .integer = meta.size }) catch return pushErr(L, "OutOfMemory");
    } else {
        result_obj.put(ctx.arena, "body", .{ .string = body_bytes }) catch return pushErr(L, "OutOfMemory");
    }

    c.pushJsonValue(L, .{ .object = result_obj });
    return 1;
}

// --- host.agent.* ---

fn hostAgentCreate(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    if (c.lua_type(L, 1) != c.TTABLE) return pushErr(L, "opts must be a table { name = ..., kind = 'worker'|'peer' }");

    const CreateOpts = struct {
        name: []const u8,
        kind: []const u8 = "worker",
        system_md: ?[]const u8 = null,
        section_id: []const u8 = "",
    };
    const parsed = c.readValue(CreateOpts, L, 1, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    const opts = parsed.value;

    const name = std.mem.trim(u8, opts.name, " \t\r\n");
    if (name.len == 0 or name.len > 48) return pushErr(L, "name must be 1..48 characters");

    const kind: []const u8 = if (std.mem.eql(u8, opts.kind, "peer"))
        "peer"
    else if (std.mem.eql(u8, opts.kind, "worker"))
        "worker"
    else
        return pushErr(L, "kind must be 'peer' or 'worker'");

    var raw: [6]u8 = undefined;
    ctx.io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const prefix: []const u8 = if (std.mem.eql(u8, kind, "peer")) "agent" else "worker";
    const new_id = std.fmt.allocPrint(ctx.arena, "{s}-{s}", .{ prefix, hex }) catch
        return pushErr(L, "OutOfMemory");

    ctx.db.createAgent(new_id, name, kind, ctx.agent_id, opts.section_id) catch |err|
        return pushErr(L, @errorName(err));
    harness.seedAgentHarness(ctx.db, ctx.io, new_id, opts.system_md, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    if (ctx.notify_hook) |n| n.notify();

    c.pushValue(L, ctx.arena, .{
        .id = new_id,
        .name = name,
        .kind = kind,
        .parent_id = ctx.agent_id,
    }) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostAgentList(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const kind_filter: ?[]const u8 = if (c.lua_type(L, 1) == c.TSTRING) c.toSlice(L, 1) else null;
    const include_archived = if (c.lua_type(L, 2) == c.TBOOLEAN) (c.lua_toboolean(L, 2) != 0) else false;

    const rows = ctx.db.listAgents(kind_filter, include_archived, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, rows) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostAgentSend(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const target_id = c.toSlice(L, 1) orelse return pushErr(L, "target_agent_id must be a string");
    const raw_text = c.toSlice(L, 2) orelse return pushErr(L, "text must be a string");
    const text = std.mem.trim(u8, raw_text, " \t\r\n");

    const exists = ctx.db.agentExists(target_id) catch |err| return pushErr(L, @errorName(err));
    if (!exists) return pushErr(L, "target agent not found");

    var att_list: std.ArrayList(db_mod.Attachment) = .empty;
    if (c.lua_type(L, 3) == c.TTABLE) {
        const SendOpts = struct {
            attachments: []const []const u8 = &.{},
        };
        const parsed = c.readValue(SendOpts, L, 3, ctx.arena) catch |err|
            return pushErr(L, @errorName(err));
        for (parsed.value.attachments) |raw_bid| {
            const bid = std.mem.trim(u8, raw_bid, " \t\r\n");
            if (bid.len == 0) continue;
            const meta = (ctx.db.getBlob(bid, ctx.arena) catch |err|
                return pushErr(L, @errorName(err))) orelse
                return pushErr(L, "unknown attachment blob_id");
            att_list.append(ctx.arena, .{
                .blob_id = meta.blob_id,
                .name = meta.name,
                .mime = meta.mime,
                .size = meta.size,
            }) catch return pushErr(L, "OutOfMemory");
        }
    }

    if (text.len == 0 and att_list.items.len == 0) {
        return pushErr(L, "text cannot be empty unless attachments are provided");
    }

    const sender = (ctx.db.getAgentSelfInfo(ctx.agent_id, ctx.arena) catch |err|
        return pushErr(L, @errorName(err))) orelse db_mod.AgentSelfInfo{
        .agent_id = ctx.agent_id,
        .name = ctx.agent_id,
        .kind = "agent",
    };

    const payload = std.json.Stringify.valueAlloc(ctx.arena, .{
        .from_agent_id = sender.agent_id,
        .from_name = sender.name,
        .from_kind = sender.kind,
        .text = text,
    }, .{}) catch return pushErr(L, "OutOfMemory");

    const att_json = if (att_list.items.len > 0)
        std.json.Stringify.valueAlloc(ctx.arena, att_list.items, .{}) catch return pushErr(L, "OutOfMemory")
    else
        "";

    const eid = ctx.db.appendChatMessageWithAttachments(
        target_id,
        "agent_msg",
        "user",
        payload,
        null,
        "",
        att_json,
    ) catch |err| return pushErr(L, @errorName(err));

    if (ctx.notify_hook) |n| n.notify();
    if (ctx.wake_hook) |w| w.wake(target_id);

    c.pushValue(L, ctx.arena, .{
        .ok = true,
        .event_id = eid,
        .target_agent_id = target_id,
    }) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostAgentPeek(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const target_id = c.toSlice(L, 1) orelse return pushErr(L, "target_agent_id must be a string");
    const limit = @min(@max(c.toInt(L, 2) orelse 20, 1), 100);

    const rows = ctx.db.readEvents(.{
        .agent_id = target_id,
        .limit = limit,
        .newest_first = true,
    }, ctx.arena) catch |err| return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, rows) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostAgentArchive(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const target_id = c.toSlice(L, 1) orelse return pushErr(L, "target_agent_id must be a string");
    const archived = ctx.db.archiveAgent(target_id) catch |err| return pushErr(L, @errorName(err));
    if (archived) {
        if (ctx.notify_hook) |n| n.notify();
    }
    c.lua_pushboolean(L, if (archived) 1 else 0);
    return 1;
}

// --- host.schedule.* ---

fn hostScheduleCreate(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    if (c.lua_type(L, 1) != c.TTABLE) return pushErr(L, "opts must be a table { reason = ..., in_seconds|run_at|interval_seconds|cron = ... }");

    const SchedOpts = struct {
        reason: []const u8,
        payload: []const u8 = "",
        in_seconds: ?i64 = null,
        run_at: ?i64 = null,
        interval_seconds: ?i64 = null,
        cron: ?[]const u8 = null,
    };
    const parsed = c.readValue(SchedOpts, L, 1, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    const opts = parsed.value;

    const reason = std.mem.trim(u8, opts.reason, " \t\r\n");
    if (reason.len == 0 or reason.len > 400) return pushErr(L, "reason must be 1..400 characters");

    const now_unix: i64 = @intCast(@divTrunc(std.Io.Clock.real.now(ctx.io).nanoseconds, std.time.ns_per_s));

    var kind: []const u8 = "once";
    var next_run_at: i64 = 0;
    var interval_sec: i64 = 0;
    var cron_expr: []const u8 = "";

    if (opts.cron) |raw_cron| {
        const expr = std.mem.trim(u8, raw_cron, " \t\r\n");
        const spec = cron.CronSpec.parse(expr) catch return pushErr(L, "invalid 5-field cron expression");
        next_run_at = spec.nextAfter(now_unix) catch return pushErr(L, "could not compute next cron time");
        kind = "cron";
        cron_expr = expr;
    } else if (opts.interval_seconds) |iv| {
        if (iv < 30) return pushErr(L, "interval_seconds must be at least 30");
        kind = "interval";
        interval_sec = iv;
        next_run_at = now_unix + iv;
    } else if (opts.run_at) |ts| {
        if (ts < now_unix + 5) return pushErr(L, "run_at must be at least 5 seconds in the future");
        kind = "once";
        next_run_at = ts;
    } else if (opts.in_seconds) |sec| {
        if (sec < 5) return pushErr(L, "in_seconds must be at least 5");
        kind = "once";
        next_run_at = now_unix + sec;
    } else {
        return pushErr(L, "provide one of: in_seconds, run_at, interval_seconds, or cron");
    }

    var raw: [6]u8 = undefined;
    ctx.io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const id = std.fmt.allocPrint(ctx.arena, "sched-{s}", .{hex}) catch
        return pushErr(L, "OutOfMemory");

    ctx.db.createSchedule(id, ctx.agent_id, kind, next_run_at, interval_sec, cron_expr, reason, opts.payload) catch |err|
        return pushErr(L, @errorName(err));
    if (ctx.notify_hook) |n| n.notify();

    c.pushValue(L, ctx.arena, .{
        .id = id,
        .agent_id = ctx.agent_id,
        .kind = kind,
        .next_run_at = next_run_at,
        .interval_sec = interval_sec,
        .cron_expr = cron_expr,
        .reason = reason,
    }) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostScheduleList(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const rows = ctx.db.listSchedules(ctx.agent_id, false, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    c.pushValue(L, ctx.arena, rows) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

fn hostScheduleCancel(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const id = c.toSlice(L, 1) orelse return pushErr(L, "schedule id must be a string");
    const ok = ctx.db.cancelSchedule(ctx.agent_id, id) catch |err|
        return pushErr(L, @errorName(err));
    if (ok) {
        if (ctx.notify_hook) |n| n.notify();
    }
    c.lua_pushboolean(L, if (ok) 1 else 0);
    return 1;
}

// --- host.llm.* ---

fn hostLlmCall(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const ctx = getCtx(L) orelse return pushErr(L, "host disabled in dry-run");
    const client = ctx.client orelse return pushErr(L, "http client unavailable in this context");
    if (ctx.api_key.len == 0) return pushErr(L, "GEMINI_API_KEY unavailable in this context");
    if (c.lua_type(L, 1) != c.TTABLE) return pushErr(L, "opts must be a table { prompt = ... }");

    const LlmOpts = struct {
        model: []const u8 = "gemini-4-hydrogen",
        thinking_level: []const u8 = "low",
        system: []const u8 = "You are a concise, accurate assistant.",
        prompt: ?[]const u8 = null,
        messages: []const Message = &.{},
        blobs: []const []const u8 = &.{},
    };
    const parsed = c.readValue(LlmOpts, L, 1, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));
    const opts = parsed.value;

    var msgs: std.ArrayList(Message) = .empty;
    for (opts.messages) |m| {
        msgs.append(ctx.arena, m) catch return pushErr(L, "OutOfMemory");
    }
    if (opts.prompt) |p| {
        const trimmed = std.mem.trim(u8, p, " \t\r\n");
        if (trimmed.len > 0) {
            msgs.append(ctx.arena, .{ .role = "user", .text = trimmed }) catch return pushErr(L, "OutOfMemory");
        }
    }
    if (msgs.items.len == 0) return pushErr(L, "provide non-empty opts.prompt or opts.messages");

    var steps = gemini.buildMessageSteps(msgs.items, ctx.arena) catch |err|
        return pushErr(L, @errorName(err));

    // Optional multimodal blobs attached to a final user_input step
    if (opts.blobs.len > 0) {
        var media_parts: std.ArrayList(std.json.Value) = .empty;
        for (opts.blobs) |bid| {
            const up = gemini.ensureFileUploaded(client, ctx.io, ctx.db, ctx.api_key, bid, ctx.arena) catch |err|
                return pushErr(L, @errorName(err));
            switch (up) {
                .ok => |mp| {
                    const part_json = std.json.Stringify.valueAlloc(ctx.arena, .{
                        .type = mp.content_type,
                        .uri = mp.uri,
                        .mime_type = mp.mime_type,
                    }, .{}) catch return pushErr(L, "OutOfMemory");
                    const part_val = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, part_json, .{}) catch
                        return pushErr(L, "OutOfMemory");
                    media_parts.append(ctx.arena, part_val) catch return pushErr(L, "OutOfMemory");
                },
                .err => |emsg| return pushErr(L, emsg),
            }
        }
        if (media_parts.items.len > 0) {
            const media_step_json = std.json.Stringify.valueAlloc(ctx.arena, .{
                .type = "user_input",
                .content = media_parts.items,
            }, .{}) catch return pushErr(L, "OutOfMemory");
            const media_step = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, media_step_json, .{}) catch
                return pushErr(L, "OutOfMemory");
            steps.append(ctx.arena, media_step) catch return pushErr(L, "OutOfMemory");
        }
    }

    var err_detail: []const u8 = "";
    const reply = gemini.call(client, ctx.io, ctx.api_key, .{
        .model = opts.model,
        .thinking_level = opts.thinking_level,
        .system = opts.system,
        .steps = steps.items,
        .error_detail = &err_detail,
    }, ctx.arena) catch |err| {
        if (err_detail.len > 0) return pushErr(L, err_detail);
        return pushErr(L, @errorName(err));
    };

    c.pushValue(L, ctx.arena, .{
        .text = reply.text,
        .usage = reply.usage,
    }) catch |err| return pushErr(L, @errorName(err));
    return 1;
}

/// Text-only replacement for Lua's global `load`, rejecting binary bytecode chunks.
fn safeLoad(L_opt: ?*c.State) callconv(.c) c_int {
    const L = L_opt.?;
    const chunk = c.toSlice(L, 1) orelse return pushErr(L, "load: chunk must be a string");
    if (c.lua_type(L, 3) == c.TSTRING) {
        const mode = c.toSlice(L, 3) orelse "t";
        if (!std.mem.eql(u8, mode, "t")) {
            return pushErr(L, "load: binary chunks are disabled in sandbox");
        }
    }
    if (c.luaL_loadbufferx(L, chunk.ptr, chunk.len, "=(load)", "t") != c.OK) {
        // Error string is on top of stack; return nil, err
        const err_str = c.toSlice(L, -1) orelse "load failed";
        c.lua_pushnil(L);
        pushStr(L, err_str);
        return 2;
    }
    return 1;
}

// --- Sandboxed Lua 5.5 VM ---

pub const default_memory_limit_bytes: usize = 16 * 1024 * 1024; // 16 MB per sandbox VM

pub const Sandbox = struct {
    L: *c.State,
    budget: *c.MemBudget,

    pub fn init(ctx: ?*HostCtx) !Sandbox {
        const state = c.newCappedState(default_memory_limit_bytes) orelse return error.OutOfMemory;
        const L = state.L;

        c.luaL_openselectedlibs(L, c.SAFE_LIBS, 0);
        c.removeGlobal(L, "dofile");
        c.removeGlobal(L, "loadfile");
        // Replace `load` with a text-only wrapper so binary bytecode cannot bypass the sandbox
        c.lua_pushcclosure(L, safeLoad, 0);
        c.lua_setglobal(L, "load");

        const raw_ctx: ?*anyopaque = if (ctx) |p| @ptrCast(p) else null;

        // Build global `host` table
        c.lua_createtable(L, 0, 12);

        c.lua_pushcclosure(L, hostLog, 0);
        c.lua_setfield(L, -2, "log");
        c.setMethod(L, "self", hostSelf, raw_ctx);

        // host.storage
        c.lua_createtable(L, 0, 5);
        c.setMethod(L, "read", hostStorageRead, raw_ctx);
        c.setMethod(L, "write", hostStorageWrite, raw_ctx);
        c.setMethod(L, "delete", hostStorageDelete, raw_ctx);
        c.setMethod(L, "list", hostStorageList, raw_ctx);
        c.setMethod(L, "search", hostStorageSearch, raw_ctx);
        c.lua_setfield(L, -2, "storage");

        // host.events
        c.lua_createtable(L, 0, 2);
        c.setMethod(L, "search", hostEventsSearch, raw_ctx);
        c.setMethod(L, "read", hostEventsRead, raw_ctx);
        c.lua_setfield(L, -2, "events");

        // host.blobs
        c.lua_createtable(L, 0, 3);
        c.setMethod(L, "info", hostBlobsInfo, raw_ctx);
        c.setMethod(L, "read_text", hostBlobsReadText, raw_ctx);
        c.setMethod(L, "create", hostBlobsCreate, raw_ctx);
        c.lua_setfield(L, -2, "blobs");

        // host.time
        c.lua_createtable(L, 0, 2);
        c.setMethod(L, "now", hostTimeNow, raw_ctx);
        c.setMethod(L, "format", hostTimeFormat, raw_ctx);
        c.lua_setfield(L, -2, "time");

        // host.json
        c.lua_createtable(L, 0, 2);
        c.setMethod(L, "encode", hostJsonEncode, raw_ctx);
        c.setMethod(L, "decode", hostJsonDecode, raw_ctx);
        c.lua_setfield(L, -2, "json");

        // host.kv
        c.lua_createtable(L, 0, 4);
        c.setMethod(L, "get", hostKvGet, raw_ctx);
        c.setMethod(L, "set", hostKvSet, raw_ctx);
        c.setMethod(L, "delete", hostKvDelete, raw_ctx);
        c.setMethod(L, "list", hostKvList, raw_ctx);
        c.lua_setfield(L, -2, "kv");

        // host.crypto
        c.lua_createtable(L, 0, 4);
        c.setMethod(L, "sha256", hostCryptoSha256, raw_ctx);
        c.setMethod(L, "hmac_sha256", hostCryptoHmacSha256, raw_ctx);
        c.setMethod(L, "uuid", hostCryptoUuid, raw_ctx);
        c.setMethod(L, "random_hex", hostCryptoRandomHex, raw_ctx);
        c.lua_setfield(L, -2, "crypto");

        // host.encoding
        c.lua_createtable(L, 0, 4);
        c.setMethod(L, "base64_encode", hostBase64Encode, raw_ctx);
        c.setMethod(L, "base64_decode", hostBase64Decode, raw_ctx);
        c.setMethod(L, "url_encode", hostUrlEncode, raw_ctx);
        c.setMethod(L, "url_decode", hostUrlDecode, raw_ctx);
        c.lua_setfield(L, -2, "encoding");

        // host.text
        c.lua_createtable(L, 0, 1);
        c.setMethod(L, "html_to_text", hostTextHtmlToText, raw_ctx);
        c.lua_setfield(L, -2, "text");

        // host.http
        c.lua_createtable(L, 0, 1);
        c.setMethod(L, "request", hostHttpRequest, raw_ctx);
        c.lua_setfield(L, -2, "http");

        // host.agent
        c.lua_createtable(L, 0, 5);
        c.setMethod(L, "create", hostAgentCreate, raw_ctx);
        c.setMethod(L, "list", hostAgentList, raw_ctx);
        c.setMethod(L, "send", hostAgentSend, raw_ctx);
        c.setMethod(L, "peek", hostAgentPeek, raw_ctx);
        c.setMethod(L, "archive", hostAgentArchive, raw_ctx);
        c.lua_setfield(L, -2, "agent");

        // host.schedule
        c.lua_createtable(L, 0, 3);
        c.setMethod(L, "create", hostScheduleCreate, raw_ctx);
        c.setMethod(L, "list", hostScheduleList, raw_ctx);
        c.setMethod(L, "cancel", hostScheduleCancel, raw_ctx);
        c.lua_setfield(L, -2, "schedule");

        // host.llm
        c.lua_createtable(L, 0, 1);
        c.setMethod(L, "call", hostLlmCall, raw_ctx);
        c.lua_setfield(L, -2, "llm");

        c.lua_setglobal(L, "host");

        c.lua_sethook(L, timeoutHook, c.MASKCOUNT, 1_000_000);
        return .{ .L = L, .budget = state.budget };
    }

    pub fn deinit(self: *Sandbox) void {
        c.lua_close(self.L);
        self.budget.destroy();
    }

    pub fn runBuild(
        self: *Sandbox,
        code: []const u8,
        state: BuildState,
        gpa: std.mem.Allocator,
    ) !std.json.Parsed(BuildResult) {
        if (c.luaL_loadbufferx(self.L, code.ptr, code.len, "@context.lua", "t") != c.OK) return self.fail();
        if (c.pcall(self.L, 0, 0) != c.OK) return self.fail();

        _ = c.lua_getglobal(self.L, "build");
        try c.pushValue(self.L, gpa, state);
        if (c.pcall(self.L, 1, 1) != c.OK) return self.fail();
        defer c.pop(self.L, 1);

        const parsed = try c.readValue(BuildResult, self.L, -1, gpa);
        errdefer parsed.deinit();

        if (parsed.value.messages.len == 0) return error.EmptyMessages;
        return parsed;
    }

    /// Loads `tools.lua` and returns its declared tool schemas (ready for Gemini).
    pub fn loadTools(
        self: *Sandbox,
        code: []const u8,
        arena: std.mem.Allocator,
    ) ![]gemini.ToolDecl {
        if (c.luaL_loadbufferx(self.L, code.ptr, code.len, "@tools.lua", "t") != c.OK) return self.fail();
        if (c.pcall(self.L, 0, 0) != c.OK) return self.fail();

        _ = c.lua_getglobal(self.L, "list_tools");
        if (c.lua_type(self.L, -1) == c.TNIL) {
            c.pop(self.L, 1);
            return &.{};
        }
        if (c.pcall(self.L, 0, 1) != c.OK) return self.fail();
        defer c.pop(self.L, 1);

        const parsed = try c.readValue([]const LuaToolDecl, self.L, -1, arena);
        const out = try arena.alloc(gemini.ToolDecl, parsed.value.len);

        for (parsed.value, 0..) |t, i| {
            // Guard: Lua encodes empty `{}` as JSON `[]`; fix `"properties": []` -> `{}` for Gemini
            var params = t.parameters;
            if (params == .object) {
                if (params.object.getPtr("properties")) |props| {
                    if (props.* == .array and props.array.items.len == 0) {
                        props.* = .{ .object = .empty };
                    }
                }
            }
            out[i] = .{
                .name = t.name,
                .description = t.description,
                .parameters_json = try std.json.Stringify.valueAlloc(arena, params, .{}),
            };
        }
        return out;
    }

    /// Runs `run_tool(name, args)` in `tools.lua`, returning output (+ optional `blobs`) safely.
    pub fn runTool(
        self: *Sandbox,
        code: []const u8,
        name: []const u8,
        args: std.json.Value,
        arena: std.mem.Allocator,
    ) !ToolExecResult {
        if (c.luaL_loadbufferx(self.L, code.ptr, code.len, "@tools.lua", "t") != c.OK) {
            return .{ .output = try self.popError(arena), .is_error = true };
        }
        if (c.pcall(self.L, 0, 0) != c.OK) {
            return .{ .output = try self.popError(arena), .is_error = true };
        }

        _ = c.lua_getglobal(self.L, "run_tool");
        pushStr(self.L, name);
        try c.pushValue(self.L, arena, args);

        if (c.pcall(self.L, 2, 1) != c.OK) {
            return .{ .output = try self.popError(arena), .is_error = true };
        }
        defer c.pop(self.L, 1);

        return switch (c.lua_type(self.L, -1)) {
            c.TSTRING => .{ .output = try arena.dupe(u8, c.toSlice(self.L, -1) orelse "") },
            c.TTABLE => (try c.readValue(ToolExecResult, self.L, -1, arena)).value,
            c.TNIL => .{ .output = "ok" },
            else => .{ .output = "Lua tool returned unsupported type (expected string or {output, is_error, blobs})", .is_error = true },
        };
    }

    /// Dry-run checks that `hooks.lua` loads cleanly and any defined hooks are functions.
    pub fn validateHooks(self: *Sandbox, code: []const u8) !void {
        if (c.luaL_loadbufferx(self.L, code.ptr, code.len, "@hooks.lua", "t") != c.OK) return self.fail();
        if (c.pcall(self.L, 0, 0) != c.OK) return self.fail();

        const names = [_][*:0]const u8{ "before_turn", "after_turn" };
        for (names) |name| {
            _ = c.lua_getglobal(self.L, name);
            const t = c.lua_type(self.L, -1);
            c.pop(self.L, 1);
            if (t != c.TNIL and t != c.TFUNCTION) return error.InvalidHookType;
        }
    }

    /// Calls `before_turn(state)` or `after_turn(state)` if defined in `hooks.lua`.
    pub fn runHook(
        self: *Sandbox,
        code: []const u8,
        fn_name: [*:0]const u8,
        state: anytype,
        arena: std.mem.Allocator,
    ) !void {
        if (c.luaL_loadbufferx(self.L, code.ptr, code.len, "@hooks.lua", "t") != c.OK) return self.fail();
        if (c.pcall(self.L, 0, 0) != c.OK) return self.fail();

        _ = c.lua_getglobal(self.L, fn_name);
        if (c.lua_type(self.L, -1) == c.TNIL) {
            c.pop(self.L, 1);
            return;
        }
        try c.pushValue(self.L, arena, state);
        if (c.pcall(self.L, 1, 0) != c.OK) return self.fail();
    }

    fn popError(self: *Sandbox, arena: std.mem.Allocator) ![]const u8 {
        const msg = try arena.dupe(u8, c.toSlice(self.L, -1) orelse "unknown Lua error");
        c.pop(self.L, 1);
        return msg;
    }

    fn fail(self: *Sandbox) error{LuaError} {
        if (c.toSlice(self.L, -1)) |msg| {
            std.debug.print("Lua error: {s}\n", .{msg});
        }
        c.pop(self.L, 1);
        return error.LuaError;
    }
};

test "htmlToText strips scripts/styles and decodes entities" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const out = try htmlToText(
        "<html><head><style>body{color:red}</style></head><body><h1>Hello &amp; Welcome</h1><script>alert(1)</script><p>Line 1 &lt;ok&gt;</p></body></html>",
        arena_state.allocator(),
    );
    try std.testing.expectEqualStrings("Hello & Welcome\n\nLine 1 <ok>", out);
}

test "Ring 0 Lua standard library end-to-end (self, time, json, kv, crypto, encoding, text, blobs, http)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = std.testing.io,
    };
    defer client.deinit();

    // Spin up a tiny ephemeral loopback HTTP server to test real `host.http.request`
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var listener = try addr.listen(std.testing.io, .{ .reuse_address = true });
    defer listener.deinit(std.testing.io);
    const port = listener.socket.address.getPort();

    const MiniServer = struct {
        fn serveTwo(l: *std.Io.net.Server) void {
            var handled: usize = 0;
            while (handled < 2) : (handled += 1) {
                const stream = l.accept(std.testing.io) catch return;
                defer stream.close(std.testing.io);
                var rbuf: [4096]u8 = undefined;
                var wbuf: [4096]u8 = undefined;
                var r = stream.reader(std.testing.io, &rbuf);
                var w = stream.writer(std.testing.io, &wbuf);
                var srv = std.http.Server.init(&r.interface, &w.interface);
                var req = srv.receiveHead() catch return;
                var req_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer req_arena.deinit();
                const a = req_arena.allocator();
                const target = a.dupe(u8, req.head.target) catch return;
                var bbuf: [1024]u8 = undefined;
                const br = req.readerExpectContinue(&bbuf) catch return;
                const body = br.allocRemaining(a, .limited(64 * 1024)) catch return;
                if (std.mem.eql(u8, target, "/echo")) {
                    const resp = std.fmt.allocPrint(a, "pong:{s}", .{body}) catch return;
                    req.respond(resp, .{
                        .status = .ok,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "text/plain" },
                            .{ .name = "x-reply", .value = "ok" },
                        },
                    }) catch return;
                } else {
                    req.respond("col1,col2\n1,2\n", .{
                        .status = .ok,
                        .keep_alive = false,
                        .extra_headers = &.{
                            .{ .name = "content-type", .value = "text/csv" },
                        },
                    }) catch return;
                }
            }
        }
    };

    var group: std.Io.Group = .init;
    try group.concurrent(std.testing.io, MiniServer.serveTwo, .{&listener});
    defer group.await(std.testing.io) catch {};

    var host_ctx = HostCtx{
        .db = &db,
        .io = std.testing.io,
        .client = &client,
        .arena = arena,
        .agent_id = "main",
    };

    const lua_script =
        \\function run_tool(name, args)
        \\  -- 1. host.self
        \\  local me = assert(host.self())
        \\  assert(me.agent_id == "main" and me.name == "Nova" and me.kind == "peer", "self failed")
        \\
        \\  -- 2. host.time
        \\  local now = assert(host.time.now())
        \\  assert(now.unix > 1700000000 and now.year >= 2024 and now.iso:sub(-1) == "Z", "time.now failed")
        \\  local epoch = assert(host.time.format(0))
        \\  assert(epoch.iso == "1970-01-01T00:00:00Z", "time.format failed: " .. tostring(epoch.iso))
        \\
        \\  -- 3. host.json
        \\  local enc = assert(host.json.encode({ a = 1, ok = true, list = { "x", "y" } }))
        \\  local dec = assert(host.json.decode(enc))
        \\  assert(dec.a == 1 and dec.ok == true and dec.list[2] == "y", "json round-trip failed")
        \\
        \\  -- 4. host.kv
        \\  assert(host.kv.get("missing") == nil, "kv missing should be nil")
        \\  assert(host.kv.set("prefs:theme", { dark = true, size = 14 }))
        \\  assert(host.kv.set("prefs:lang", "en"))
        \\  assert(host.kv.set("other:k", 42))
        \\  local theme = assert(host.kv.get("prefs:theme"))
        \\  assert(theme.dark == true and theme.size == 14, "kv get failed")
        \\  local pref_keys = assert(host.kv.list("prefs:"))
        \\  assert(#pref_keys == 2, "kv prefix list expected 2, got " .. tostring(#pref_keys))
        \\  assert(host.kv.delete("other:k") == true)
        \\  assert(host.kv.delete("other:k") == false)
        \\
        \\  -- 5. host.crypto
        \\  assert(host.crypto.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "sha256 failed")
        \\  assert(host.crypto.hmac_sha256("key", "The quick brown fox jumps over the lazy dog") == "f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8", "hmac failed")
        \\  local u = assert(host.crypto.uuid())
        \\  assert(#u == 36 and u:sub(15, 15) == "4", "uuid failed: " .. u)
        \\  local rh = assert(host.crypto.random_hex(16))
        \\  assert(#rh == 32, "random_hex failed")
        \\
        \\  -- 6. host.encoding
        \\  local b64 = assert(host.encoding.base64_encode("hello world"))
        \\  assert(b64 == "aGVsbG8gd29ybGQ=", "b64 encode failed")
        \\  assert(host.encoding.base64_decode(b64) == "hello world", "b64 decode failed")
        \\  local ue = assert(host.encoding.url_encode("a b+c&d=1"))
        \\  assert(ue == "a%20b%2Bc%26d%3D1", "url_encode failed: " .. ue)
        \\  assert(host.encoding.url_decode(ue) == "a b+c&d=1", "url_decode failed")
        \\
        \\  -- 7. host.text
        \\  local txt = assert(host.text.html_to_text("<div>Hi &amp; <script>bad()</script>Bye</div>"))
        \\  assert(txt == "Hi & Bye", "html_to_text failed: " .. txt)
        \\
        \\  -- 8. host.blobs (text + binary rejection)
        \\  local tb = assert(host.blobs.create("line1\nline2\nline3", "notes.txt", "text/plain"))
        \\  local info = assert(host.blobs.info(tb.blob_id))
        \\  assert(info.name == "notes.txt" and info.mime == "text/plain" and info.size == 17)
        \\  local slice = assert(host.blobs.read_text(tb.blob_id, 2, 3))
        \\  assert(slice:find("2| line2", 1, true) and not slice:find("1| line1", 1, true), "read_text range failed: " .. slice)
        \\  local bb = assert(host.blobs.create("PNG\0\1\2\3", "pic.png", "image/png"))
        \\  local bin_res, bin_err = host.blobs.read_text(bb.blob_id, 1, 10)
        \\  assert(bin_res == nil and bin_err:find("binary", 1, true), "binary rejection failed")
        \\
        \\  -- 9. host.http (POST + response_as_blob)
        \\  local base = "http://127.0.0.1:" .. tostring(args.port)
        \\  local r1, e1 = host.http.request({
        \\    url = base .. "/echo",
        \\    method = "POST",
        \\    headers = { ["X-Test"] = "light" },
        \\    body = "ping",
        \\  })
        \\  assert(r1, "http POST failed: " .. tostring(e1))
        \\  assert(r1.status == 200 and r1.ok == true and r1.body == "pong:ping" and r1.headers["x-reply"] == "ok", "http echo mismatch")
        \\
        \\  local r2, e2 = host.http.request({
        \\    url = base .. "/data.csv",
        \\    response_as_blob = true,
        \\  })
        \\  assert(r2, "http blob failed: " .. tostring(e2))
        \\  assert(r2.status == 200 and r2.blob_id and r2.name == "data.csv" and r2.mime == "text/csv", "http blob metadata mismatch")
        \\  local csv_text = assert(host.blobs.read_text(r2.blob_id, 1, 10))
        \\  assert(csv_text:find("1| col1,col2", 1, true), "downloaded csv read_text failed")
        \\
        \\  return { output = tb.blob_id .. "," .. bb.blob_id .. "," .. r2.blob_id, blobs = { bb.blob_id } }
        \\end
    ;

    var vm = try Sandbox.init(&host_ctx);
    defer vm.deinit();

    const args_json = try std.fmt.allocPrint(arena, "{{\"port\":{d}}}", .{port});
    const test_args = try std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{});
    const res = try vm.runTool(lua_script, "verify_all", test_args, arena);
    if (res.is_error) {
        std.debug.print("Lua test failed: {s}\n", .{res.output});
    }
    try std.testing.expect(!res.is_error);
    try std.testing.expectEqual(@as(usize, 1), res.blobs.len);

    // Clean up temporary test blob files from disk
    var it = std.mem.splitScalar(u8, res.output, ',');
    while (it.next()) |bid| {
        if (blobs.diskPath(bid, arena)) |p| {
            std.Io.Dir.cwd().deleteFile(std.testing.io, p) catch {};
        } else |_| {}
    }

    // 10. Also verify real `harness/tools.lua` loads & declares new tools
    const tools_code = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "harness/tools.lua", arena, .limited(1024 * 1024));
    var vm2 = try Sandbox.init(&host_ctx);
    defer vm2.deinit();
    const decls = try vm2.loadTools(tools_code, arena);
    var found_read_file = false;
    var found_create_agent = false;
    var found_schedule_wake = false;
    for (decls) |d| {
        if (std.mem.eql(u8, d.name, "read_file")) found_read_file = true;
        if (std.mem.eql(u8, d.name, "create_agent")) found_create_agent = true;
        if (std.mem.eql(u8, d.name, "schedule_wake")) found_schedule_wake = true;
    }
    try std.testing.expect(found_read_file);
    try std.testing.expect(found_create_agent);
    try std.testing.expect(found_schedule_wake);
}

test "multi-agent creation, inter-agent messaging, schedules, and unread counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    const WakeTracker = struct {
        woken: std.ArrayList([]const u8) = .empty,
        alloc: std.mem.Allocator,
        fn onWake(ptr: *anyopaque, aid: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const copy = self.alloc.dupe(u8, aid) catch return;
            self.woken.append(self.alloc, copy) catch {};
        }
    };
    var tracker = WakeTracker{ .alloc = arena };

    var host_ctx = HostCtx{
        .db = &db,
        .io = std.testing.io,
        .wake_hook = .{ .ctx = @ptrCast(&tracker), .func = WakeTracker.onWake },
        .arena = arena,
        .agent_id = "main",
    };

    const script =
        \\function run_tool(name, args)
        \\  -- Create a worker agent & send it a task with an empty opts table `{}` (regression for UnexpectedToken)
        \\  local w = assert(host.agent.create({ name = "Researcher", kind = "worker", system_md = "You are a researcher." }))
        \\  assert(w.kind == "worker" and w.parent_id == "main", "worker create mismatch")
        \\  local sent = assert(host.agent.send(w.id, "Investigate Zig 0.17", { attachments = nil }))
        \\  assert(sent.ok == true and sent.target_agent_id == w.id)
        \\
        \\  -- Peek at the worker's events
        \\  local evs = assert(host.agent.peek(w.id, 5))
        \\  assert(#evs == 1 and evs[1].kind == "agent_msg", "peek mismatch")
        \\
        \\  -- Schedule a one-shot wake & a cron wake, then cancel the cron wake
        \\  local s1 = assert(host.schedule.create({ reason = "Check progress", in_seconds = 10 }))
        \\  local s2 = assert(host.schedule.create({ reason = "Daily brief", cron = "0 9 * * *" }))
        \\  local slist = assert(host.schedule.list())
        \\  assert(#slist == 2, "expected 2 schedules")
        \\  assert(host.schedule.cancel(s2.id) == true)
        \\  assert(#assert(host.schedule.list()) == 1)
        \\
        \\  -- Archive the worker
        \\  assert(host.agent.archive(w.id) == true)
        \\  return w.id .. "," .. s1.id
        \\end
    ;

    var vm = try Sandbox.init(&host_ctx);
    defer vm.deinit();
    const empty_args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
    const res = try vm.runTool(script, "test_multi", empty_args, arena);
    if (res.is_error) {
        std.debug.print("Multi-agent test failed: {s}\n", .{res.output});
    }
    try std.testing.expect(!res.is_error);

    var parts = std.mem.splitScalar(u8, res.output, ',');
    const worker_id = parts.next().?;
    defer {
        const hdir = std.fmt.allocPrint(arena, "data/harness/{s}", .{worker_id}) catch null;
        if (hdir) |d| std.Io.Dir.cwd().deleteTree(std.testing.io, d) catch {};
    }

    // Verify WakeHook fired for the worker
    try std.testing.expectEqual(@as(usize, 1), tracker.woken.items.len);
    try std.testing.expectEqualStrings(worker_id, tracker.woken.items[0]);

    // Verify worker's loadMessages formats `[#id Message from peer Nova (main)]`
    const worker_msgs = try db.loadMessages(worker_id, arena);
    try std.testing.expectEqual(@as(usize, 1), worker_msgs.len);
    try std.testing.expect(std.mem.find(u8, worker_msgs[0].text, "Message from peer Nova (main)") != null);

    // Verify schedule claim fires when time advances and deduplicates on repeat
    const future = @as(i64, @intCast(@divTrunc(std.Io.Clock.real.now(std.testing.io).nanoseconds, std.time.ns_per_s))) + 60;
    const fired = try db.claimDueSchedules(future, arena);
    try std.testing.expectEqual(@as(usize, 1), fired.len);
    try std.testing.expectEqualStrings("Check progress", fired[0].reason);
    const fired_again = try db.claimDueSchedules(future + 60, arena);
    try std.testing.expectEqual(@as(usize, 0), fired_again.len);

    // Verify unread_count increments on model_msg and clears on markAgentRead
    const mid = try db.appendChatMessage("main", "model_msg", "model", "Hi from schedule!", null, "");
    const peers1 = try db.listPeerAgents(arena);
    try std.testing.expectEqual(@as(i64, 1), peers1[0].unread_count);
    _ = try db.markAgentRead("main", mid);
    const peers2 = try db.listPeerAgents(arena);
    try std.testing.expectEqual(@as(i64, 0), peers2[0].unread_count);
}

test "sandbox enforces memory cap, text-only load, and safe time.format bounds" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();

    var host_ctx = HostCtx{
        .db = &db,
        .io = std.testing.io,
        .arena = arena,
        .agent_id = "main",
    };
    const empty_args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});

    // 1. Memory cap stops exponential string allocation cleanly without crashing Ring 0
    {
        var vm = try Sandbox.init(&host_ctx);
        defer vm.deinit();
        const oom_script =
            \\function run_tool()
            \\  local s = "abcdefgh"
            \\  for i = 1, 28 do s = s .. s end
            \\  return tostring(#s)
            \\end
        ;
        const res = try vm.runTool(oom_script, "oom", empty_args, arena);
        try std.testing.expect(res.is_error);
        try std.testing.expect(std.mem.find(u8, res.output, "memory") != null);
    }

    // 2. Binary bytecode is rejected by `load`, while text chunks work
    {
        var vm = try Sandbox.init(&host_ctx);
        defer vm.deinit();
        const load_script =
            \\function run_tool()
            \\  local fn_bin, err_bin = load("\27Lua\85\0")
            \\  assert(fn_bin == nil and err_bin ~= nil, "binary chunk should fail")
            \\  local fn_mode, err_mode = load("return 1", "x", "b")
            \\  assert(fn_mode == nil and err_mode ~= nil, "binary mode should fail")
            \\  local fn_ok = assert(load("return 2 + 2"))
            \\  assert(fn_ok() == 4)
            \\  -- Extreme timestamps must return nil, err instead of panicking Ring 0
            \\  local t1, e1 = host.time.format(-99999999999999)
            \\  assert(t1 == nil and e1 ~= nil, "negative overflow timestamp should fail cleanly")
            \\  local t2, e2 = host.time.format(99999999999999)
            \\  assert(t2 == nil and e2 ~= nil, "huge future timestamp should fail cleanly")
            \\  return "ok"
            \\end
        ;
        const res = try vm.runTool(load_script, "sec", empty_args, arena);
        if (res.is_error) std.debug.print("Sandbox security test failed: {s}\n", .{res.output});
        try std.testing.expect(!res.is_error);
        try std.testing.expectEqualStrings("ok", res.output);
    }
}

test "harness context.lua compaction by event_id, hooks.lua validation, and tools.lua session_read self default" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var db = try Db.open(":memory:", std.testing.io);
    defer db.close();
    try db.ensureMainAgent();
    try db.createAgent("agent-2", "Atlas", "peer", null, "");

    const e1 = try db.appendMessage("agent-2", "user_msg", "user", "first secret message");
    const e2 = try db.appendMessage("agent-2", "model_msg", "model", "second reply");
    const e3 = try db.appendMessage("agent-2", "user_msg", "user", "third message");
    _ = try db.appendMessage("main", "user_msg", "user", "main-only message");

    var host_ctx = HostCtx{
        .db = &db,
        .io = std.testing.io,
        .arena = arena,
        .agent_id = "agent-2",
    };

    // 1. Validate real harness/hooks.lua compiles cleanly in dry-run sandbox
    const hooks_code = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "harness/hooks.lua", arena, .limited(1024 * 1024));
    {
        var vm = try Sandbox.init(null);
        defer vm.deinit();
        try vm.validateHooks(hooks_code);
    }

    // 2. Verify context.lua filters accurately by up_to_event_id and passes dry-run
    const ctx_code = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "harness/context.lua", arena, .limited(1024 * 1024));
    {
        var dry_vm = try Sandbox.init(null);
        defer dry_vm.deinit();
        const dummy = [_]Message{.{ .id = 1, .role = "user", .text = "ping" }};
        const dry_res = try dry_vm.runBuild(ctx_code, .{ .system_md = "sys", .messages = &dummy }, arena);
        defer dry_res.deinit();
        try std.testing.expectEqual(@as(usize, 1), dry_res.value.messages.len);
    }
    {
        const ckpt_json = try std.fmt.allocPrint(arena, "{{\"summary\":\"Earlier summary\",\"up_to_event_id\":{d}}}", .{e1});
        try db.kvSet("agent-2", "compaction", ckpt_json);

        const msgs = try db.loadMessages("agent-2", arena);
        var vm = try Sandbox.init(&host_ctx);
        defer vm.deinit();
        const built = try vm.runBuild(ctx_code, .{ .system_md = "sys", .messages = msgs }, arena);
        defer built.deinit();
        // Should contain summary + e2 + e3 (skipping e1)
        try std.testing.expectEqual(@as(usize, 3), built.value.messages.len);
        try std.testing.expect(std.mem.find(u8, built.value.messages[0].text, "Earlier summary") != null);
        try std.testing.expectEqual(e2, built.value.messages[1].id);
        try std.testing.expectEqual(e3, built.value.messages[2].id);
    }

    // 3. Verify tools.lua session_read defaults to host.self().agent_id (agent-2, not main) and word_count is gone
    const tools_code = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "harness/tools.lua", arena, .limited(1024 * 1024));
    {
        var vm = try Sandbox.init(&host_ctx);
        defer vm.deinit();
        const decls = try vm.loadTools(tools_code, arena);
        for (decls) |d| {
            try std.testing.expect(!std.mem.eql(u8, d.name, "word_count"));
        }
    }
    {
        var vm = try Sandbox.init(&host_ctx);
        defer vm.deinit();
        const empty_args = try std.json.parseFromSliceLeaky(std.json.Value, arena, "{}", .{});
        const res = try vm.runTool(tools_code, "session_read", empty_args, arena);
        try std.testing.expect(!res.is_error);
        try std.testing.expect(std.mem.find(u8, res.output, "first secret message") != null);
        try std.testing.expect(std.mem.find(u8, res.output, "main-only message") == null);
    }
}
