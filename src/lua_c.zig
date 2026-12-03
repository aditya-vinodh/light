// Raw C bindings to Lua 5.5.1 (translated from vendor/lua/lua.h, lauxlib.h, lualib.h)
// plus generic Zig <-> Lua value conversion helpers (`pushValue`, `readValue`).
// Keep C interop boilerplate isolated here so the rest of the codebase stays clean Zig.

const std = @import("std");

pub const State = opaque {};
pub const Debug = opaque {};

pub const CFunction = *const fn (?*State) callconv(.c) c_int;
pub const Hook = *const fn (?*State, ?*Debug) callconv(.c) void;
pub const LuaAlloc = *const fn (?*anyopaque, ?*anyopaque, usize, usize) callconv(.c) ?*anyopaque;

// Status codes (lua.h)
pub const OK: c_int = 0;

// Pseudo-indices (lua.h, Lua 5.5)
pub const REGISTRYINDEX: c_int = -(@divTrunc(std.math.maxInt(c_int), 2) + 1000);
pub fn upvalueIndex(i: c_int) c_int {
    return REGISTRYINDEX - i;
}

// Basic Lua types (lua.h)
pub const TNONE: c_int = -1;
pub const TNIL: c_int = 0;
pub const TBOOLEAN: c_int = 1;
pub const TNUMBER: c_int = 3;
pub const TSTRING: c_int = 4;
pub const TTABLE: c_int = 5;
pub const TFUNCTION: c_int = 6;

// Hook masks (lua.h)
pub const MASKCOUNT: c_int = 1 << 3;

// Library bitmask flags for luaL_openselectedlibs (lualib.h, new in Lua 5.5)
pub const LIB_BASE: c_int = 1 << 0;
pub const LIB_PACKAGE: c_int = 1 << 1;
pub const LIB_COROUTINE: c_int = 1 << 2;
pub const LIB_DEBUG: c_int = 1 << 3;
pub const LIB_IO: c_int = 1 << 4;
pub const LIB_MATH: c_int = 1 << 5;
pub const LIB_OS: c_int = 1 << 6;
pub const LIB_STRING: c_int = 1 << 7;
pub const LIB_TABLE: c_int = 1 << 8;
pub const LIB_UTF8: c_int = 1 << 9;

// Safe subset for Ring 1 sandboxes (NO os, io, package, debug)
pub const SAFE_LIBS: c_int = LIB_BASE | LIB_MATH | LIB_STRING | LIB_TABLE | LIB_UTF8;

// --- Raw Lua C API functions ---

pub extern "c" fn luaL_newstate() ?*State;
pub extern "c" fn lua_newstate(f: LuaAlloc, ud: ?*anyopaque, seed: c_uint) ?*State;
pub extern "c" fn luaL_makeseed(L: ?*State) c_uint;
pub extern "c" fn lua_close(L: *State) void;
pub extern "c" fn luaL_openselectedlibs(L: *State, load: c_int, preload: c_int) void;

pub const MemBudget = struct {
    used: usize = 0,
    limit: usize,

    fn allocFn(ud: ?*anyopaque, ptr: ?*anyopaque, osize: usize, nsize: usize) callconv(.c) ?*anyopaque {
        const self: *MemBudget = @ptrCast(@alignCast(ud.?));
        const old_bytes: usize = if (ptr != null) osize else 0;

        if (nsize == 0) {
            if (ptr) |p| std.c.free(p);
            self.used -|= old_bytes;
            return null;
        }

        const next_used = (self.used -| old_bytes) +| nsize;
        if (nsize > old_bytes and next_used > self.limit) {
            return null;
        }

        const new_ptr = std.c.realloc(ptr, nsize);
        if (new_ptr != null) {
            self.used = next_used;
        }
        return new_ptr;
    }

    pub fn create(limit: usize) ?*MemBudget {
        const raw = std.c.malloc(@sizeOf(MemBudget)) orelse return null;
        const budget: *MemBudget = @ptrCast(@alignCast(raw));
        budget.* = .{ .used = 0, .limit = limit };
        return budget;
    }

    pub fn destroy(self: *MemBudget) void {
        std.c.free(@ptrCast(self));
    }
};

pub fn newCappedState(limit_bytes: usize) ?struct { L: *State, budget: *MemBudget } {
    const budget = MemBudget.create(limit_bytes) orelse return null;
    const L = lua_newstate(MemBudget.allocFn, @ptrCast(budget), luaL_makeseed(null)) orelse {
        budget.destroy();
        return null;
    };
    return .{ .L = L, .budget = budget };
}

pub extern "c" fn luaL_loadbufferx(
    L: *State,
    buff: [*]const u8,
    sz: usize,
    name: [*:0]const u8,
    mode: ?[*:0]const u8,
) c_int;
pub extern "c" fn lua_pcallk(
    L: *State,
    nargs: c_int,
    nresults: c_int,
    msgh: c_int,
    ctx: isize,
    k: ?*const anyopaque,
) c_int;

pub extern "c" fn lua_absindex(L: *State, idx: c_int) c_int;
pub extern "c" fn lua_settop(L: *State, idx: c_int) void;
pub extern "c" fn lua_type(L: *State, idx: c_int) c_int;
pub extern "c" fn lua_isinteger(L: *State, idx: c_int) c_int;
pub extern "c" fn lua_toboolean(L: *State, idx: c_int) c_int;
pub extern "c" fn lua_tointegerx(L: *State, idx: c_int, isnum: ?*c_int) i64;
pub extern "c" fn lua_tonumberx(L: *State, idx: c_int, isnum: ?*c_int) f64;
pub extern "c" fn lua_tolstring(L: *State, idx: c_int, len: ?*usize) ?[*]const u8;
pub extern "c" fn lua_touserdata(L: *State, idx: c_int) ?*anyopaque;
pub extern "c" fn lua_rawlen(L: *State, idx: c_int) u64;

pub extern "c" fn lua_pushnil(L: *State) void;
pub extern "c" fn lua_pushboolean(L: *State, b: c_int) void;
pub extern "c" fn lua_pushinteger(L: *State, n: i64) void;
pub extern "c" fn lua_pushnumber(L: *State, n: f64) void;
pub extern "c" fn lua_pushlstring(L: *State, s: [*]const u8, len: usize) ?[*]const u8;
pub extern "c" fn lua_pushlightuserdata(L: *State, p: ?*anyopaque) void;
pub extern "c" fn lua_pushcclosure(L: *State, f: CFunction, n: c_int) void;

pub extern "c" fn lua_createtable(L: *State, narr: c_int, nrec: c_int) void;
pub extern "c" fn lua_setfield(L: *State, idx: c_int, k: [*:0]const u8) void;
pub extern "c" fn lua_rawset(L: *State, idx: c_int) void;
pub extern "c" fn lua_rawseti(L: *State, idx: c_int, n: i64) void;
pub extern "c" fn lua_rawgeti(L: *State, idx: c_int, n: i64) c_int;
pub extern "c" fn lua_setglobal(L: *State, name: [*:0]const u8) void;
pub extern "c" fn lua_getglobal(L: *State, name: [*:0]const u8) c_int;
pub extern "c" fn lua_next(L: *State, idx: c_int) c_int;

pub extern "c" fn lua_sethook(L: *State, func: Hook, mask: c_int, count: c_int) void;
pub extern "c" fn luaL_error(L: *State, fmt: [*:0]const u8, ...) c_int;

// --- Small convenience wrappers (replacing C macros from lua.h) ---

/// Pop `n` values from the top of the Lua stack.
pub fn pop(L: *State, n: c_int) void {
    lua_settop(L, -n - 1);
}

/// Protected call (same as C macro `lua_pcall`).
pub fn pcall(L: *State, nargs: c_int, nresults: c_int) c_int {
    return lua_pcallk(L, nargs, nresults, 0, 0, null);
}

/// Read a string at stack index `idx` as a Zig slice (valid only while on the stack!).
pub fn toSlice(L: *State, idx: c_int) ?[]const u8 {
    var len: usize = 0;
    const ptr = lua_tolstring(L, idx, &len) orelse return null;
    return ptr[0..len];
}

/// Read an optional integer at stack index `idx` (returns null if nil/missing/not an int).
pub fn toInt(L: *State, idx: c_int) ?i64 {
    var isnum: c_int = 0;
    const val = lua_tointegerx(L, idx, &isnum);
    return if (isnum != 0) val else null;
}

/// Register a C function with 1 lightuserdata upvalue on the table at the top of the stack.
pub fn setMethod(L: *State, name: [*:0]const u8, func: CFunction, ctx: ?*anyopaque) void {
    lua_pushlightuserdata(L, ctx);
    lua_pushcclosure(L, func, 1);
    lua_setfield(L, -2, name);
}

/// Delete a global variable by setting it to nil (e.g., `dofile`, `loadfile`).
pub fn removeGlobal(L: *State, name: [*:0]const u8) void {
    lua_pushnil(L);
    lua_setglobal(L, name);
}

// --- Generic Zig <-> Lua bridge (via std.json) ---

/// Push ANY JSON-serializable Zig value (struct, slice, int, string, etc.) onto the Lua stack.
pub fn pushValue(L: *State, gpa: std.mem.Allocator, value: anytype) !void {
    const json_bytes = try std.json.Stringify.valueAlloc(gpa, value, .{});
    defer gpa.free(json_bytes);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_bytes, .{});
    defer parsed.deinit();

    pushJsonValue(L, parsed.value);
}

pub fn pushJsonValue(L: *State, v: std.json.Value) void {
    switch (v) {
        .null => lua_pushnil(L),
        .bool => |b| lua_pushboolean(L, if (b) 1 else 0),
        .integer => |i| lua_pushinteger(L, i),
        .float => |f| lua_pushnumber(L, f),
        .number_string => |s| _ = lua_pushlstring(L, s.ptr, s.len),
        .string => |s| _ = lua_pushlstring(L, s.ptr, s.len),
        .array => |arr| {
            lua_createtable(L, @intCast(arr.items.len), 0);
            for (arr.items, 1..) |item, i| {
                pushJsonValue(L, item);
                lua_rawseti(L, -2, @intCast(i)); // Lua arrays are 1-indexed!
            }
        },
        .object => |obj| {
            lua_createtable(L, 0, @intCast(obj.count()));
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                _ = lua_pushlstring(L, k.ptr, k.len);
                pushJsonValue(L, entry.value_ptr.*);
                lua_rawset(L, -3);
            }
        },
    }
}

/// Read a Lua value/table at stack index `idx` into a typed Zig struct `T`.
/// Caller owns the returned `std.json.Parsed(T)` and must call `.deinit()`.
pub fn readValue(comptime T: type, L: *State, idx: c_int, gpa: std.mem.Allocator) !std.json.Parsed(T) {
    var temp = std.heap.ArenaAllocator.init(gpa);
    defer temp.deinit();
    const alloc = temp.allocator();

    var val = try readJsonValue(L, idx, alloc, 0);
    // Lua cannot distinguish empty `{}` from empty `[]`; coerce empty array to empty object for structs.
    if (@typeInfo(T) == .@"struct" and val == .array and val.array.items.len == 0) {
        val = .{ .object = .empty };
    }
    const json_bytes = try std.json.Stringify.valueAlloc(alloc, val, .{});

    return try std.json.parseFromSlice(T, gpa, json_bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = true,
    });
}

const max_depth = 32;

const ReadError = error{
    OutOfMemory,
    MaxDepthExceeded,
    UnsupportedLuaType,
};

pub fn readJsonValue(L: *State, idx: c_int, alloc: std.mem.Allocator, depth: usize) ReadError!std.json.Value {
    if (depth > max_depth) return error.MaxDepthExceeded;
    const abs = lua_absindex(L, idx);

    return switch (lua_type(L, abs)) {
        TNIL, TNONE => .null,
        TBOOLEAN => .{ .bool = lua_toboolean(L, abs) != 0 },
        TNUMBER => if (lua_isinteger(L, abs) != 0)
            .{ .integer = lua_tointegerx(L, abs, null) }
        else
            .{ .float = lua_tonumberx(L, abs, null) },
        TSTRING => .{ .string = try alloc.dupe(u8, toSlice(L, abs) orelse "") },
        TTABLE => try readTable(L, abs, alloc, depth),
        else => return error.UnsupportedLuaType,
    };
}

fn readTable(L: *State, abs: c_int, alloc: std.mem.Allocator, depth: usize) ReadError!std.json.Value {
    // First pass: check whether all keys are sequential integers 1..len (an array)
    const seq_len = lua_rawlen(L, abs);
    var key_count: u64 = 0;
    var is_array = true;

    lua_pushnil(L);
    while (lua_next(L, abs) != 0) {
        key_count += 1;
        if (lua_type(L, -2) != TNUMBER or lua_isinteger(L, -2) == 0) {
            is_array = false;
        } else {
            const k = lua_tointegerx(L, -2, null);
            if (k < 1 or @as(u64, @intCast(k)) > seq_len) is_array = false;
        }
        pop(L, 1); // pop value, keep key for next iteration
    }

    // Treat empty `{}` and pure 1..N sequences as JSON arrays
    if (key_count == 0 or (is_array and key_count == seq_len)) {
        var arr = std.json.Array.init(alloc);
        var i: i64 = 1;
        while (i <= @as(i64, @intCast(seq_len))) : (i += 1) {
            _ = lua_rawgeti(L, abs, i);
            const item = try readJsonValue(L, -1, alloc, depth + 1);
            pop(L, 1);
            try arr.append(item);
        }
        return .{ .array = arr };
    }

    // Otherwise treat as a JSON object (string keys)
    var obj: std.json.ObjectMap = .empty;
    lua_pushnil(L);
    while (lua_next(L, abs) != 0) {
        if (lua_type(L, -2) == TSTRING) {
            const key = try alloc.dupe(u8, toSlice(L, -2) orelse "");
            const val = try readJsonValue(L, -1, alloc, depth + 1);
            try obj.put(alloc, key, val);
        }
        pop(L, 1);
    }
    return .{ .object = obj };
}

test "pushValue and readValue round-trip" {
    const Msg = struct { role: []const u8, text: []const u8 };
    const Sample = struct { model: []const u8, count: i64, messages: []const Msg };

    const L = luaL_newstate() orelse return error.OutOfMemory;
    defer lua_close(L);

    const input: Sample = .{
        .model = "gemini-4-neon",
        .count = 2,
        .messages = &.{
            .{ .role = "user", .text = "hello" },
            .{ .role = "model", .text = "hi there" },
        },
    };

    try pushValue(L, std.testing.allocator, input);
    defer pop(L, 1);

    const parsed = try readValue(Sample, L, -1, std.testing.allocator);
    defer parsed.deinit();

    try std.testing.expectEqualStrings("gemini-4-neon", parsed.value.model);
    try std.testing.expectEqual(@as(i64, 2), parsed.value.count);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.messages.len);
    try std.testing.expectEqualStrings("hello", parsed.value.messages[0].text);
    try std.testing.expectEqualStrings("hi there", parsed.value.messages[1].text);
}
