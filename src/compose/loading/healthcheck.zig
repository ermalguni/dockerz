const std = @import("std");
const Yaml = @import("yaml").Yaml;
const Healthcheck = @import("../model.zig").Healthcheck;
const yaml = @import("yaml.zig");

pub fn parse(allocator: std.mem.Allocator, value: Yaml.Value) !?Healthcheck {
    const map = try yaml.mappingOrEmpty(value);
    try yaml.checkFields(map, &.{
        "test", "disable", "interval", "timeout", "retries", "start_period", "start_interval",
    });

    const disable = if (map.get("disable")) |field| try yaml.boolean(field) else false;
    const result: Healthcheck = .{
        .test_command = if (disable) &.{"NONE"} else if (map.get("test")) |field|
            try parseTest(allocator, field)
        else
            null,
        .interval_ns = try parseTiming(map.get("interval")),
        .timeout_ns = try parseTiming(map.get("timeout")),
        .retries = if (map.get("retries")) |field|
            std.fmt.parseUnsigned(u32, try yaml.scalar(field), 10) catch
                return error.InvalidHealthcheckRetries
        else
            0,
        .start_period_ns = try parseTiming(map.get("start_period")),
        .start_interval_ns = try parseTiming(map.get("start_interval")),
    };
    try result.validate();
    return if (result.isEmpty()) null else result;
}

fn parseTest(allocator: std.mem.Allocator, value: Yaml.Value) !?[]const []const u8 {
    if (value == .null) return null;
    if (value.asScalar()) |command| {
        const args = try allocator.alloc([]const u8, 2);
        args[0] = "CMD-SHELL";
        args[1] = try allocator.dupe(u8, command);
        return args;
    }
    if (value.asList() == null) return error.InvalidHealthcheckTest;
    return try yaml.parseStrings(allocator, value);
}

fn parseTiming(value: ?Yaml.Value) !i64 {
    const text = try yaml.scalar(value orelse return 0);
    var remaining = if (std.mem.startsWith(u8, text, "+")) text[1..] else text;
    if (std.mem.eql(u8, remaining, "0")) return 0;
    if (remaining.len == 0) return error.InvalidHealthcheckDuration;

    var nanoseconds: i64 = 0;
    while (remaining.len != 0) {
        const whole = takeDigits(&remaining);
        const fraction = if (std.mem.startsWith(u8, remaining, ".")) digits: {
            remaining = remaining[1..];
            break :digits takeDigits(&remaining);
        } else "";
        if (whole.len == 0 and fraction.len == 0) return error.InvalidHealthcheckDuration;

        const end = std.mem.indexOfAny(u8, remaining, "0123456789.") orelse remaining.len;
        const unit = durationUnit(remaining[0..end]) orelse return error.InvalidHealthcheckDuration;
        remaining = remaining[end..];

        const amount = if (whole.len == 0) 0 else std.fmt.parseInt(i64, whole, 10) catch return error.InvalidHealthcheckDuration;
        const scaled = std.math.mul(i64, amount, unit) catch return error.InvalidHealthcheckDuration;
        // Accumulate fractional nanoseconds exactly without float rounding or overflow.
        var tail: i64 = 0;
        var index = fraction.len;
        while (index != 0) {
            index -= 1;
            tail = @divTrunc(tail + @as(i64, fraction[index] - '0') * unit, 10);
        }
        nanoseconds = std.math.add(i64, nanoseconds, scaled) catch
            return error.InvalidHealthcheckDuration;
        nanoseconds = std.math.add(i64, nanoseconds, tail) catch
            return error.InvalidHealthcheckDuration;
    }
    return nanoseconds;
}

fn takeDigits(remaining: *[]const u8) []const u8 {
    const text = remaining.*;
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
    remaining.* = text[end..];
    return text[0..end];
}

fn durationUnit(text: []const u8) ?i64 {
    const units = .{
        .{ "ns", 1 },                  .{ "us", std.time.ns_per_us },
        .{ "µs", std.time.ns_per_us },
        .{ "μs", std.time.ns_per_us },
        .{ "ms", std.time.ns_per_ms }, .{ "s", std.time.ns_per_s },
        .{ "m", std.time.ns_per_min }, .{ "h", std.time.ns_per_hour },
    };
    inline for (units) |unit| {
        if (std.mem.eql(u8, text, unit[0])) return unit[1];
    }
    return null;
}
