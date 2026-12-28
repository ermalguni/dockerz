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
    return yaml.parseDuration(try yaml.scalar(value orelse return 0)) catch
        error.InvalidHealthcheckDuration;
}
