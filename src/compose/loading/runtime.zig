const std = @import("std");
const Yaml = @import("yaml").Yaml;
const model = @import("../runtime.zig");
const yaml = @import("yaml.zig");
const interpolation = @import("interpolation.zig");

pub const fields = [_][]const u8{
    "entrypoint",  "working_dir",       "user",     "hostname",   "domainname",  "tty",      "stdin_open",
    "stop_signal", "stop_grace_period", "init",     "labels",     "extra_hosts", "dns",      "expose",
    "links",       "deploy",            "shm_size", "privileged", "cap_add",     "cap_drop", "read_only",
    "sysctls",     "ulimits",
};

pub fn parse(a: std.mem.Allocator, map: Yaml.Map) !model.Runtime {
    return .{
        .entrypoint = if (map.get("entrypoint")) |value| try parseEntrypoint(a, value) else null,
        .working_dir = try optionalText(a, map, "working_dir"),
        .user = try optionalText(a, map, "user"),
        .hostname = try optionalText(a, map, "hostname"),
        .domainname = try optionalText(a, map, "domainname"),
        .tty = try optionalBool(map, "tty"),
        .stdin_open = try optionalBool(map, "stdin_open"),
        .stop_signal = try optionalText(a, map, "stop_signal"),
        .stop_grace_seconds = if (map.get("stop_grace_period")) |value| try stopGrace(value) else null,
        .init = try optionalBool(map, "init"),
        .labels = if (map.get("labels")) |value| try settings(a, value, .labels) else &.{},
        .extra_hosts = if (map.get("extra_hosts")) |value| try extraHosts(a, value) else &.{},
        .dns = if (map.get("dns")) |value| try strings(a, value, .scalar_or_list) else &.{},
        .expose = if (map.get("expose")) |value| try exposedPorts(a, value) else &.{},
        .links = if (map.get("links")) |value| try links(a, value) else &.{},
        .resources = if (map.get("deploy")) |value| try resources(value) else null,
        .shm_size_bytes = if (map.get("shm_size")) |value| try byteSize(value) else null,
        .privileged = try optionalBool(map, "privileged"),
        .cap_add = if (map.get("cap_add")) |value| try strings(a, value, .list) else &.{},
        .cap_drop = if (map.get("cap_drop")) |value| try strings(a, value, .list) else &.{},
        .read_only = try optionalBool(map, "read_only"),
        .sysctls = if (map.get("sysctls")) |value| try settings(a, value, .sysctls) else &.{},
        .ulimits = if (map.get("ulimits")) |value| try ulimits(a, value) else &.{},
    };
}

fn optionalText(a: std.mem.Allocator, map: Yaml.Map, key: []const u8) !?[]const u8 {
    const value = map.get(key) orelse return null;
    if (value == .null) return null;
    return try a.dupe(u8, try yaml.scalar(value));
}

fn optionalBool(map: Yaml.Map, key: []const u8) !?bool {
    const value = map.get(key) orelse return null;
    if (value == .null) return null;
    return try yaml.boolean(value);
}

fn parseEntrypoint(a: std.mem.Allocator, value: Yaml.Value) !?[]const []const u8 {
    if (value == .null) return null;
    if (value.asScalar()) |text| return try interpolation.splitCommand(a, text);
    return try yaml.parseStrings(a, value);
}

fn stopGrace(value: Yaml.Value) !?i32 {
    if (value == .null) return null;
    const ns = yaml.parseDuration(try yaml.scalar(value)) catch return error.InvalidStopGracePeriod;
    return std.math.cast(i32, @divTrunc(ns, std.time.ns_per_s)) orelse
        error.InvalidStopGracePeriod;
}

fn strings(
    a: std.mem.Allocator,
    value: Yaml.Value,
    form: enum { scalar_or_list, list },
) ![]const []const u8 {
    if (value == .null) return &.{};
    if (form == .scalar_or_list) {
        if (value.asScalar()) |text| {
            const result = try a.alloc([]const u8, 1);
            result[0] = try a.dupe(u8, text);
            return result;
        }
    }
    return yaml.parseStrings(a, value);
}

fn settings(
    a: std.mem.Allocator,
    value: Yaml.Value,
    kind: enum { labels, sysctls },
) ![]const model.Setting {
    if (value == .null) return &.{};
    if (value.asMap()) |map| {
        const result = try a.alloc(model.Setting, map.count());
        var iter = map.iterator();
        for (result) |*item| {
            const entry = iter.next().?;
            const field = entry.value_ptr.*;
            item.* = .{
                .name = try a.dupe(u8, entry.key_ptr.*),
                .value = if (kind == .labels and field == .null) "" else try a.dupe(u8, try yaml.scalar(field)),
            };
        }
        return result;
    }
    const list = value.asList() orelse return error.InvalidServiceSetting;
    const result = try a.alloc(model.Setting, list.len);
    for (list, result) |entry, *item| {
        const text = try yaml.scalar(entry);
        const eq = std.mem.findScalar(u8, text, '=') orelse {
            if (kind == .sysctls) return error.InvalidServiceSetting;
            item.* = .{ .name = try a.dupe(u8, text), .value = "" };
            continue;
        };
        item.* = .{ .name = try a.dupe(u8, text[0..eq]), .value = try a.dupe(u8, text[eq + 1 ..]) };
    }
    return result;
}

fn extraHosts(a: std.mem.Allocator, value: Yaml.Value) ![]const model.Setting {
    if (value == .null) return &.{};
    if (value.asList()) |list| {
        const result = try a.alloc(model.Setting, list.len);
        for (list, result) |entry, *item| {
            const text = try yaml.scalar(entry);
            const sep = std.mem.indexOfAny(u8, text, "=:") orelse return error.InvalidExtraHost;
            item.* = try extraHost(a, try a.dupe(u8, text[0..sep]), text[sep + 1 ..]);
        }
        return result;
    }
    const map = value.asMap() orelse return error.InvalidExtraHost;
    var result: std.ArrayList(model.Setting) = .empty;
    var iter = map.iterator();
    while (iter.next()) |entry| {
        const key = try a.dupe(u8, entry.key_ptr.*);
        if (entry.value_ptr.asList()) |addresses| {
            if (addresses.len == 0) return error.InvalidExtraHost;
            try result.ensureUnusedCapacity(a, addresses.len);
            for (addresses) |address| {
                result.appendAssumeCapacity(try extraHost(a, key, try yaml.scalar(address)));
            }
        } else {
            try result.append(a, try extraHost(a, key, try yaml.scalar(entry.value_ptr.*)));
        }
    }
    return result.items;
}

fn extraHost(a: std.mem.Allocator, name: []const u8, text: []const u8) !model.Setting {
    const ip = if (std.mem.startsWith(u8, text, "[") and std.mem.endsWith(u8, text, "]"))
        text[1 .. text.len - 1]
    else
        text;
    return .{ .name = name, .value = try a.dupe(u8, ip) };
}

fn exposedPorts(a: std.mem.Allocator, value: Yaml.Value) ![]const model.ExposedPort {
    if (value == .null) return &.{};
    const list = value.asList() orelse return error.InvalidExposedPort;
    const result = try a.alloc(model.ExposedPort, list.len);
    for (list, result) |entry, *port| {
        var protocol = std.mem.splitScalar(u8, try yaml.scalar(entry), '/');
        var range = std.mem.splitScalar(u8, protocol.first(), '-');
        const first = try portNumber(range.first());
        port.* = .{
            .first = first,
            .last = if (range.next()) |last| try portNumber(last) else first,
            .protocol = if (protocol.next()) |name|
                std.meta.stringToEnum(@FieldType(model.ExposedPort, "protocol"), name) orelse
                    return error.InvalidExposedPort
            else
                .tcp,
        };
        if (protocol.next() != null or range.next() != null) return error.InvalidExposedPort;
    }
    return result;
}

fn portNumber(text: []const u8) !u16 {
    if (!allDigits(text)) return error.InvalidExposedPort;
    return std.fmt.parseUnsigned(u16, text, 10) catch error.InvalidExposedPort;
}

fn links(a: std.mem.Allocator, value: Yaml.Value) ![]const model.Link {
    if (value == .null) return &.{};
    const list = value.asList() orelse return error.InvalidServiceLink;
    const result = try a.alloc(model.Link, list.len);
    for (list, result) |entry, *link| {
        const text = try yaml.scalar(entry);
        const sep = std.mem.findScalar(u8, text, ':') orelse text.len;
        const service = try a.dupe(u8, text[0..sep]);
        link.* = .{
            .service = service,
            .alias = if (sep == text.len) service else try a.dupe(u8, text[sep + 1 ..]),
        };
    }
    return result;
}

fn resources(value: Yaml.Value) !?model.Resources {
    const deploy = try yaml.mappingOrEmpty(value);
    try yaml.checkFields(deploy, &.{"resources"});
    const config = try yaml.mappingOrEmpty(deploy.get("resources") orelse return null);
    try yaml.checkFields(config, &.{ "limits", "reservations" });
    const limits = try yaml.mappingOrEmpty(config.get("limits") orelse .null);
    const reservations = try yaml.mappingOrEmpty(config.get("reservations") orelse .null);
    try yaml.checkFields(limits, &.{ "cpus", "memory", "pids" });
    try yaml.checkFields(reservations, &.{ "cpus", "memory" });
    if (reservations.get("cpus")) |field| {
        const text = try yaml.scalar(field);
        _ = scaledDecimal(text, 1_000_000_000) catch return error.InvalidCpuCount;
        if (std.mem.indexOfAny(u8, text, "123456789") != null)
            return error.CpuReservationRequiresSwarm;
    }
    const result: model.Resources = .{
        .nano_cpus = if (limits.get("cpus")) |field|
            scaledDecimal(try yaml.scalar(field), 1_000_000_000) catch return error.InvalidCpuCount
        else
            null,
        .memory_bytes = if (limits.get("memory")) |field| try byteSize(field) else null,
        .memory_reservation_bytes = if (reservations.get("memory")) |field|
            try byteSize(field)
        else
            null,
        .pids = if (limits.get("pids")) |field| try signedInteger(field) else null,
    };
    return if (std.meta.eql(result, model.Resources{})) null else result;
}

fn byteSize(value: Yaml.Value) !i64 {
    const text = std.mem.trim(u8, try yaml.scalar(value), " \t");
    const end = for (text, 0..) |byte, index| {
        if (!std.ascii.isDigit(byte) and byte != '.') break index;
    } else text.len;
    const suffix = std.mem.trimStart(u8, text[end..], " \t");
    const units = [_][]const u8{ "k", "m", "g", "t", "p" };
    const scale: i64 = if (suffix.len == 0 or std.ascii.eqlIgnoreCase(suffix, "b")) 1 else unit: {
        for (units, 1..) |unit, index| {
            if (!std.ascii.eqlIgnoreCase(suffix[0..1], unit)) continue;
            const tail = suffix[1..];
            if (tail.len == 0 or std.ascii.eqlIgnoreCase(tail, "b") or
                std.ascii.eqlIgnoreCase(tail, "ib")) break :unit @as(i64, 1) << @intCast(10 * index);
        }
        return error.InvalidByteSize;
    };
    return scaledDecimal(text[0..end], scale) catch error.InvalidByteSize;
}

fn scaledDecimal(text: []const u8, scale: i64) !i64 {
    const dot = std.mem.findScalar(u8, text, '.') orelse text.len;
    const whole = text[0..dot];
    const fraction = if (dot == text.len) "" else text[dot + 1 ..];
    if ((!allDigits(whole) and whole.len != 0) or
        (!allDigits(fraction) and fraction.len != 0) or
        (whole.len == 0 and fraction.len == 0)) return error.InvalidDecimal;
    const integer = if (whole.len == 0) 0 else try std.fmt.parseUnsigned(i64, whole, 10);
    // Fold from the least significant digit to avoid floating-point rounding.
    var fractional: i64 = 0;
    var index = fraction.len;
    while (index != 0) {
        index -= 1;
        fractional = @divTrunc(fractional + @as(i64, fraction[index] - '0') * scale, 10);
    }
    return std.math.add(i64, try std.math.mul(i64, integer, scale), fractional);
}

fn allDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| if (!std.ascii.isDigit(byte)) return false;
    return true;
}

fn signedInteger(value: Yaml.Value) !i64 {
    const text = try yaml.scalar(value);
    if (std.mem.eql(u8, text, "-1")) return -1;
    if (!allDigits(text)) return error.InvalidServiceLimit;
    return std.fmt.parseUnsigned(i64, text, 10) catch error.InvalidServiceLimit;
}

fn ulimits(a: std.mem.Allocator, value: Yaml.Value) ![]const model.Ulimit {
    const map = try yaml.mappingOrEmpty(value);
    const result = try a.alloc(model.Ulimit, map.count());
    var iter = map.iterator();
    for (result) |*limit| {
        const entry = iter.next().?;
        const name = try a.dupe(u8, entry.key_ptr.*);
        if (entry.value_ptr.asMap()) |fields_map| {
            try yaml.checkFields(fields_map, &.{ "soft", "hard" });
            limit.* = .{
                .name = name,
                .soft = try signedInteger(fields_map.get("soft") orelse return error.InvalidUlimit),
                .hard = try signedInteger(fields_map.get("hard") orelse return error.InvalidUlimit),
            };
        } else {
            const both = try signedInteger(entry.value_ptr.*);
            limit.* = .{ .name = name, .soft = both, .hard = both };
        }
    }
    return result;
}
