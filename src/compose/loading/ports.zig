const std = @import("std");
const Yaml = @import("yaml").Yaml;
const Port = @import("../model.zig").Port;
const checkFields = @import("yaml.zig").checkFields;

pub fn parse(allocator: std.mem.Allocator, value: Yaml.Value) ![]const Port {
    const list = value.asList() orelse return error.InvalidPorts;
    if (list.len == 0) return &.{};

    const ports = try allocator.alloc(Port, list.len);
    for (list, ports) |entry, *port| {
        port.* = if (entry.asMap()) |map|
            try parseLong(map)
        else if (entry.asScalar()) |text|
            try parseShort(text)
        else
            return error.InvalidPort;
    }
    return ports;
}

fn parseLong(map: Yaml.Map) !Port {
    try checkFields(map, &.{ "target", "published", "host_ip", "protocol" });
    const target = map.get("target") orelse return error.InvalidPort;
    return .{
        .target = try parseTarget(try scalar(target)),
        .published = if (map.get("published")) |value| try parsePublished(try scalar(value)) else null,
        .host_ip = if (map.get("host_ip")) |value| try parseHostIp(try scalar(value)) else null,
        .protocol = if (map.get("protocol")) |value| try parseProtocol(try scalar(value)) else .tcp,
    };
}

fn parseShort(text: []const u8) !Port {
    const slash = std.mem.findScalar(u8, text, '/') orelse text.len;
    const binding = text[0..slash];
    const protocol = if (slash == text.len) .tcp else try parseProtocol(text[slash + 1 ..]);
    const target_colon = std.mem.findScalarLast(u8, binding, ':') orelse
        return .{ .target = try parseTarget(binding), .protocol = protocol };
    const target = try parseTarget(binding[target_colon + 1 ..]);
    const host = binding[0..target_colon];
    const published_colon = std.mem.findScalarLast(u8, host, ':') orelse
        return .{ .target = target, .published = try parseShortPublished(host), .protocol = protocol };

    // Splitting from the right leaves an IPv6 literal intact.
    const ip = host[0..published_colon];
    return .{
        .target = target,
        .published = try parseShortPublished(host[published_colon + 1 ..]),
        .host_ip = if (ip.len == 0) null else try parseHostIp(ip),
        .protocol = protocol,
    };
}

fn scalar(value: Yaml.Value) ![]const u8 {
    return value.asScalar() orelse error.InvalidPort;
}

fn parseNumber(text: []const u8) !u16 {
    if (text.len == 0) return error.InvalidPort;
    for (text) |digit| {
        if (!std.ascii.isDigit(digit)) return error.InvalidPort;
    }
    return std.fmt.parseInt(u16, text, 10) catch error.InvalidPort;
}

fn parseTarget(text: []const u8) !u16 {
    const port = try parseNumber(text);
    if (port == 0) return error.InvalidPort;
    return port;
}

fn parsePublished(text: []const u8) !?u16 {
    const port = try parseNumber(text);
    return if (port == 0) null else port;
}

fn parseShortPublished(text: []const u8) !?u16 {
    return if (text.len == 0) null else parsePublished(text);
}

fn parseHostIp(text: []const u8) !Port.HostIp {
    const net = std.Io.net;
    if (std.mem.startsWith(u8, text, "[")) {
        if (!std.mem.endsWith(u8, text, "]")) return error.InvalidPort;
        const address = net.Ip6Address.parse(text[1 .. text.len - 1], 0) catch
            return error.InvalidPort;
        return .{ .ip6 = address.bytes };
    }
    const address = net.IpAddress.parse(text, 0) catch return error.InvalidPort;
    return switch (address) {
        .ip4 => |ip| .{ .ip4 = ip.bytes },
        .ip6 => |ip| .{ .ip6 = ip.bytes },
    };
}

fn parseProtocol(text: []const u8) !Port.Protocol {
    if (std.mem.eql(u8, text, "tcp")) return .tcp;
    if (std.mem.eql(u8, text, "udp")) return .udp;
    return error.InvalidPort;
}
