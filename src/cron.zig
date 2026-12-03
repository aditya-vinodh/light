const std = @import("std");
const util = @import("util.zig");

pub const CronSpec = struct {
    minute: u64, // bits 0..59
    hour: u32, // bits 0..23
    dom: u32, // bits 1..31
    month: u16, // bits 1..12
    dow: u8, // bits 0..6 (0 = Sunday)
    dom_wild: bool,
    dow_wild: bool,

    pub fn parse(expr: []const u8) !CronSpec {
        var it = std.mem.tokenizeAny(u8, expr, " \t\r\n");
        const f_min = it.next() orelse return error.InvalidCron;
        const f_hour = it.next() orelse return error.InvalidCron;
        const f_dom = it.next() orelse return error.InvalidCron;
        const f_month = it.next() orelse return error.InvalidCron;
        const f_dow = it.next() orelse return error.InvalidCron;
        if (it.next() != null) return error.InvalidCron;

        return .{
            .minute = try parseField(u64, f_min, 0, 59, false),
            .hour = try parseField(u32, f_hour, 0, 23, false),
            .dom = try parseField(u32, f_dom, 1, 31, false),
            .month = try parseField(u16, f_month, 1, 12, false),
            .dow = try parseField(u8, f_dow, 0, 6, true),
            .dom_wild = std.mem.eql(u8, f_dom, "*"),
            .dow_wild = std.mem.eql(u8, f_dow, "*"),
        };
    }

    /// Computes the next Unix timestamp strictly after `after_unix` matching this cron expression
    /// in the host's local timezone. Scans forward up to ~4 years (covering Feb 29 leap years).
    pub fn nextAfter(self: CronSpec, after_unix: i64) !i64 {
        // Round up to the start of the next whole minute
        var cand: i64 = @divFloor(after_unix, 60) * 60 + 60;
        const limit_unix: i64 = cand + 4 * 366 * 24 * 3600;

        while (cand < limit_unix) {
            var t = cand;
            var tm: util.CTm = std.mem.zeroes(util.CTm);
            if (util.localtime_r(&t, &tm) == null) return error.NoMatchingCronTime;

            const month_bit: u16 = @as(u16, 1) << @intCast(tm.tm_mon + 1);
            if ((self.month & month_bit) == 0) {
                cand += if (tm.tm_hour < 22) 3600 else 60;
                continue;
            }

            const dom_bit: u32 = @as(u32, 1) << @intCast(tm.tm_mday);
            const dow_bit: u8 = @as(u8, 1) << @intCast(tm.tm_wday);
            const dom_ok = (self.dom & dom_bit) != 0;
            const dow_ok = (self.dow & dow_bit) != 0;
            const day_ok = if (self.dom_wild and self.dow_wild)
                true
            else if (self.dom_wild)
                dow_ok
            else if (self.dow_wild)
                dom_ok
            else
                dom_ok or dow_ok;

            if (!day_ok) {
                cand += if (tm.tm_hour < 22) 3600 else 60;
                continue;
            }

            const hour_bit: u32 = @as(u32, 1) << @intCast(tm.tm_hour);
            if ((self.hour & hour_bit) == 0) {
                const mins_left: i64 = @max(1, 60 - @as(i64, tm.tm_min));
                cand += mins_left * 60;
                continue;
            }

            const min_bit: u64 = @as(u64, 1) << @intCast(tm.tm_min);
            if ((self.minute & min_bit) != 0) {
                return cand;
            }
            cand += 60;
        }
        return error.NoMatchingCronTime;
    }
};

fn parseField(comptime T: type, raw: []const u8, min_v: u8, max_v: u8, allow_seven_sunday: bool) !T {
    if (raw.len == 0) return error.InvalidCron;
    const upper_limit: u8 = if (allow_seven_sunday) 7 else max_v;
    var mask: T = 0;
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |part| {
        if (part.len == 0) return error.InvalidCron;
        var range_str = part;
        var step: u8 = 1;
        if (std.mem.findScalar(u8, part, '/')) |slash| {
            range_str = part[0..slash];
            const step_str = part[slash + 1 ..];
            step = std.fmt.parseInt(u8, step_str, 10) catch return error.InvalidCron;
            if (step == 0) return error.InvalidCron;
        }

        var lo: u8 = min_v;
        var hi: u8 = max_v;
        if (std.mem.eql(u8, range_str, "*")) {
            lo = min_v;
            hi = max_v;
        } else if (std.mem.findScalar(u8, range_str, '-')) |dash| {
            lo = std.fmt.parseInt(u8, range_str[0..dash], 10) catch return error.InvalidCron;
            hi = std.fmt.parseInt(u8, range_str[dash + 1 ..], 10) catch return error.InvalidCron;
            if (lo < min_v or hi > upper_limit or lo > hi) return error.InvalidCron;
        } else {
            var val = std.fmt.parseInt(u8, range_str, 10) catch return error.InvalidCron;
            if (allow_seven_sunday and val == 7) val = 0;
            if (val < min_v or val > max_v) return error.InvalidCron;
            lo = val;
            hi = if (std.mem.findScalar(u8, part, '/') != null) max_v else val;
        }

        var v: u16 = lo;
        while (v <= hi) : (v += step) {
            const bit: u8 = if (allow_seven_sunday and v == 7) 0 else @intCast(v);
            mask |= @as(T, 1) << @intCast(bit);
        }
    }
    if (mask == 0) return error.InvalidCron;
    return mask;
}

test "cron parser validates and computes next timestamp" {
    const spec = try CronSpec.parse("*/15 * * * *");
    const next = try spec.nextAfter(1_700_000_000);
    try std.testing.expect(next > 1_700_000_000);
    try std.testing.expectEqual(@as(i64, 0), @mod(next, 15 * 60));

    // Verify Sunday=7 in ranges (5-7 = Fri, Sat, Sun; 7-7 = Sun)
    const fri_sun = try CronSpec.parse("0 9 * * 5-7");
    try std.testing.expect((fri_sun.dow & (@as(u8, 1) << 0)) != 0); // Sunday
    try std.testing.expect((fri_sun.dow & (@as(u8, 1) << 5)) != 0); // Friday
    try std.testing.expect((fri_sun.dow & (@as(u8, 1) << 6)) != 0); // Saturday
    try std.testing.expect((fri_sun.dow & (@as(u8, 1) << 1)) == 0); // Monday

    const sun_only = try CronSpec.parse("0 9 * * 7-7");
    try std.testing.expectEqual(@as(u8, 1), sun_only.dow);

    // Leap day (Feb 29) resolves within 4 years
    const leap = try CronSpec.parse("0 0 29 2 *");
    const leap_next = try leap.nextAfter(1_735_689_600); // 2025-01-01
    try std.testing.expect(leap_next > 1_735_689_600);

    try std.testing.expectError(error.InvalidCron, CronSpec.parse("bad cron"));
    try std.testing.expectError(error.InvalidCron, CronSpec.parse("61 * * * *"));
    try std.testing.expectError(error.InvalidCron, CronSpec.parse("0 9 * * 5-8"));
}
