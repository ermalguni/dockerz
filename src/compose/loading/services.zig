const std = @import("std");
const Yaml = @import("yaml").Yaml;
const model = @import("../model.zig");
const interpolation = @import("interpolation.zig");
const env_file = @import("env_file.zig");
const ports = @import("ports.zig");
const runtime = @import("runtime.zig");
const healthcheck = @import("healthcheck.zig");
const volumes = @import("volumes.zig");

const scalar = @import("yaml.zig").scalar;
const boolean = @import("yaml.zig").boolean;
const checkFields = @import("yaml.zig").checkFields;
const parseStrings = @import("yaml.zig").parseStrings;

const parseNetworkAttachments = @import("networks.zig").parseNetworkAttachments;

fn parseEnvironment(
    arena: std.mem.Allocator,
    value: Yaml.Value,
) ![]model.EnvironmentEntry {
    if (value == .null) return &.{};

    if (value.asMap()) |map| {
        const entries = try arena.alloc(
            model.EnvironmentEntry,
            map.count(),
        );

        var iterator = map.iterator();
        var index: usize = 0;

        while (iterator.next()) |entry| {
            const raw_value = entry.value_ptr.*;

            entries[index] = .{
                .name = try arena.dupe(u8, entry.key_ptr.*),
                .value = if (raw_value == .null)
                    null
                else
                    try arena.dupe(
                        u8,
                        raw_value.asScalar() orelse return error.InvalidEnvironmentVariable,
                    ),
            };

            index += 1;
        }

        return entries;
    }

    if (value.asList()) |list| {
        const entries = try arena.alloc(model.EnvironmentEntry, list.len);

        for (list, 0..) |item, index| {
            const text = item.asScalar() orelse return error.InvalidEnvironmentEntry;

            if (std.mem.findScalar(u8, text, '=')) |separator| {
                entries[index] = .{
                    .name = try arena.dupe(u8, text[0..separator]),
                    .value = try arena.dupe(u8, text[separator + 1 ..]),
                };
            } else {
                entries[index] = .{
                    .name = try arena.dupe(u8, text),
                    .value = null,
                };
            }
        }

        return entries;
    }

    return error.InvalidEnvironment;
}

const Options = struct {
    gpa: std.mem.Allocator,
    mounts: volumes.MountOptions,
    env_files: ?env_file.Options,
    variables: []const interpolation.Variable,
};

pub fn parseService(
    allocator: std.mem.Allocator,
    name: []const u8,
    value: Yaml.Value,
    networks: []model.Network,
    options: Options,
) !model.Service {
    const map = value.asMap() orelse return error.ExpectedMapping;

    try checkFields(
        map,
        &([_][]const u8{
            "image",
            "build",
            "container_name",
            "command",
            "network",
            "environment",
            "env_file",
            "networks",
            "network_mode",
            "restart",
            "ports",
            "volumes",
            "healthcheck",
            "depends_on",
        } ++ runtime.fields),
    );

    const network_mode = if (map.get("network_mode")) |value_mode|
        try parseNetworkMode(allocator, value_mode)
    else
        null;
    const attachments = map.get("networks");
    if (network_mode != null and attachments != null) return error.ConflictingServiceNetworks;

    return .{
        .name = try allocator.dupe(u8, name),
        .image = if (map.get("image")) |v| try allocator.dupe(u8, try scalar(v)) else null,
        .build = if (map.get("build")) |v| try parseBuild(allocator, v) else null,
        .container_name = if (map.get("container_name")) |v|
            try allocator.dupe(u8, v.asScalar() orelse return error.InvalidContainerName)
        else
            null,
        .command = if (map.get("command")) |v|
            try parseCommand(allocator, v)
        else
            null,
        .environment = try parseServiceEnvironment(allocator, map, options),
        .runtime = try runtime.parse(allocator, map),
        .networks = if (network_mode == null)
            try parseNetworkAttachments(allocator, attachments, networks)
        else
            &.{},
        .network_mode = network_mode,
        .restart = if (map.get("restart")) |v| try parseRestart(v) else .no,
        .ports = if (map.get("ports")) |v| try ports.parse(allocator, v) else &.{},
        .mounts = if (map.get("volumes")) |v|
            try volumes.parseMounts(allocator, v, options.mounts)
        else
            &.{},
        .healthcheck = if (map.get("healthcheck")) |v| try healthcheck.parse(allocator, v) else null,
        .depends_on = if (map.get("depends_on")) |v|
            try parseDependencies(allocator, v)
        else
            &.{},
    };
}

fn parseServiceEnvironment(
    allocator: std.mem.Allocator,
    map: Yaml.Map,
    options: Options,
) ![]model.EnvironmentEntry {
    const inline_yaml = map.get("environment") orelse .null;
    const files = map.get("env_file") orelse return parseEnvironment(allocator, inline_yaml);
    if (files.asList()) |list| {
        if (list.len == 0) return parseEnvironment(allocator, inline_yaml);
    }

    var scratch = std.heap.ArenaAllocator.init(options.gpa);
    defer scratch.deinit();
    const temporary = scratch.allocator();
    return env_file.resolve(
        allocator,
        temporary,
        files,
        try parseEnvironment(temporary, inline_yaml),
        options.variables,
        options.env_files,
    );
}

fn parseBuild(allocator: std.mem.Allocator, value: Yaml.Value) !model.Build {
    if (value.asScalar()) |path| return .{ .context = try allocator.dupe(u8, path) };

    const map = value.asMap() orelse return error.InvalidBuild;
    try checkFields(map, &.{ "context", "dockerfile", "args", "target", "no_cache", "pull" });
    return .{
        .context = if (map.get("context")) |v| try allocator.dupe(u8, try scalar(v)) else ".",
        .dockerfile = if (map.get("dockerfile")) |v| try allocator.dupe(u8, try scalar(v)) else null,
        .args = if (map.get("args")) |v| try parseEnvironment(allocator, v) else &.{},
        .target = if (map.get("target")) |v| try allocator.dupe(u8, try scalar(v)) else null,
        .no_cache = if (map.get("no_cache")) |v| try boolean(v) else null,
        .pull = if (map.get("pull")) |v| try boolean(v) else null,
    };
}

fn parseNetworkMode(allocator: std.mem.Allocator, value: Yaml.Value) !model.NetworkMode {
    const text = value.asScalar() orelse return error.InvalidNetworkMode;
    if (std.mem.eql(u8, text, "bridge")) return .bridge;
    if (std.mem.eql(u8, text, "host")) return .host;
    if (std.mem.eql(u8, text, "none")) return .none;

    const separator = std.mem.findScalar(u8, text, ':') orelse return error.InvalidNetworkMode;
    const kind = text[0..separator];
    const target = text[separator + 1 ..];
    if (std.mem.eql(u8, kind, "service")) return .{ .service = try allocator.dupe(u8, target) };
    if (std.mem.eql(u8, kind, "container")) return .{ .container = try allocator.dupe(u8, target) };
    return error.InvalidNetworkMode;
}

fn parseDependencies(allocator: std.mem.Allocator, value: Yaml.Value) ![]const model.Dependency {
    if (value.asList()) |list| {
        const result = try allocator.alloc(model.Dependency, list.len);
        for (list, result) |item, *dependency| {
            dependency.* = .{ .service = try allocator.dupe(u8, try scalar(item)) };
        }
        return result;
    }

    const dependencies = value.asMap() orelse return error.InvalidDependsOn;
    const result = try allocator.alloc(model.Dependency, dependencies.count());
    var iterator = dependencies.iterator();
    for (result) |*dependency| {
        const entry = iterator.next().?;
        const options = entry.value_ptr.asMap() orelse return error.InvalidDependsOn;
        try checkFields(options, &.{ "condition", "required", "restart" });

        const condition = try scalar(options.get("condition") orelse
            return error.MissingDependencyCondition);
        dependency.* = .{
            .service = try allocator.dupe(u8, entry.key_ptr.*),
            .condition = std.meta.stringToEnum(model.Dependency.Condition, condition) orelse
                return error.UnsupportedDependencyCondition,
            .required = if (options.get("required")) |field| try boolean(field) else true,
            .restart = if (options.get("restart")) |field| try boolean(field) else false,
        };
    }
    return result;
}

fn parseRestart(value: Yaml.Value) !model.RestartPolicy {
    const text = value.asScalar() orelse return error.InvalidRestartPolicy;
    if (std.mem.eql(u8, text, "no")) return .no;
    if (std.mem.eql(u8, text, "always")) return .always;
    if (std.mem.eql(u8, text, "unless-stopped")) return .unless_stopped;
    if (std.mem.eql(u8, text, "on-failure")) return .{ .on_failure = null };

    const prefix = "on-failure:";
    if (!std.mem.startsWith(u8, text, prefix)) return error.InvalidRestartPolicy;
    const digits = text[prefix.len..];
    if (digits.len == 0) return error.InvalidRestartPolicy;
    for (digits) |digit| {
        if (!std.ascii.isDigit(digit)) return error.InvalidRestartPolicy;
    }
    const retries = std.fmt.parseInt(u32, digits, 10) catch return error.InvalidRestartPolicy;
    return .{ .on_failure = if (retries == 0) null else retries };
}

fn parseCommand(
    allocator: std.mem.Allocator,
    value: Yaml.Value,
) !?[]const []const u8 {
    if (value == .null) return null;

    if (value.asScalar()) |text| {
        return try interpolation.splitCommand(allocator, text);
    }

    return try parseStrings(allocator, value);
}
