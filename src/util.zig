const std = @import("std");

/// POSIX / Darwin `struct tm` layout for `localtime_r` and `gmtime_r`.
pub const CTm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

pub extern "c" fn localtime_r(timep: *const i64, result: *CTm) ?*CTm;
pub extern "c" fn gmtime_r(timep: *const i64, result: *CTm) ?*CTm;

/// Truncates `s` to at most `max_bytes` bytes without splitting a multi-byte UTF-8 sequence.
pub fn trimUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

pub fn formatSize(bytes: i64, arena: std.mem.Allocator) ![]u8 {
    if (bytes < 1024) return try std.fmt.allocPrint(arena, "{d} B", .{bytes});
    if (bytes < 1024 * 1024) {
        const kb = @as(f64, @floatFromInt(bytes)) / 1024.0;
        return try std.fmt.allocPrint(arena, "{d:.1} KB", .{kb});
    }
    const mb = @as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0);
    return try std.fmt.allocPrint(arena, "{d:.1} MB", .{mb});
}

pub fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

pub fn urlDecode(raw: []const u8, arena: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '+') {
            try out.append(arena, ' ');
            i += 1;
        } else if (raw[i] == '%' and i + 2 < raw.len) {
            if (hexNibble(raw[i + 1])) |hi| {
                if (hexNibble(raw[i + 2])) |lo| {
                    try out.append(arena, (hi << 4) | lo);
                    i += 3;
                    continue;
                }
            }
            try out.append(arena, raw[i]);
            i += 1;
        } else {
            try out.append(arena, raw[i]);
            i += 1;
        }
    }
    return try out.toOwnedSlice(arena);
}

test "trimUtf8 preserves multi-byte UTF-8 boundaries" {
    const emoji = "hi 😀🎉!"; // "hi " (3) + "😀" (4) + "🎉" (4) + "!" (1) = 12 bytes
    try std.testing.expectEqualStrings("hi ", trimUtf8(emoji, 5));
    try std.testing.expectEqualStrings("hi 😀", trimUtf8(emoji, 7));
    try std.testing.expectEqualStrings("hi 😀", trimUtf8(emoji, 10));
    try std.testing.expect(std.unicode.utf8ValidateSlice(trimUtf8(emoji, 5)));
    try std.testing.expect(std.unicode.utf8ValidateSlice(trimUtf8(emoji, 9)));
    try std.testing.expectEqualStrings(emoji, trimUtf8(emoji, 20));
}

test "urlDecode decodes percent escapes and plus signs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try urlDecode("hello+world%21%20%2Ftest%ZZ", arena.allocator());
    try std.testing.expectEqualStrings("hello world! /test%ZZ", out);
}
