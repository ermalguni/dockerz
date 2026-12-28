const std = @import("std");
const Yaml = @import("yaml");
const composeModel = @import("../model.zig");
const dockerApiModel = @import("../../engine/generated/models.zig");
const eq = @import("ownership.zig").eq;
const stringField = @import("ownership.zig").stringField;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const NetworkPlan = struct {
    id: ?[]const u8,
    labels: ?Value,
};

const NetworkAttachment = struct {
    name: []const u8,
    key: []const u8,
    external: bool,
    aliases: []const []const u8,
};

pub fn digest(a: Allocator, value: anytype) ![]const u8 {
    const canonical = try std.json.Stringify.valueAlloc(
        a,
        .{ "dockerz-config-v1", value },
        .{},
    );

    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(canonical, &hash, .{});

    return a.print("v1:{s}", .{
        std.fmt.bytesToHex(hash, .lower),
    });
}

pub fn configureHealthcheck(value: ?composeModel.Healthcheck) ?dockerApiModel.HealthConfig {
    const health = value orelse return null;
    if (health.isEmpty()) return null;

    return .{
        .Test = health.test_command,
        .Interval = inheritIfZero(health.interval_ns),
        .Timeout = inheritIfZero(health.timeout_ns),
        .Retries = inheritIfZero(health.retries),
        .StartPeriod = inheritIfZero(health.start_period_ns),
        .StartInterval = inheritIfZero(health.start_interval_ns),
    };
}

fn inheritIfZero(value: i64) ?i64 {
    return if (value == 0) null else value;
}

const EngineRestartPolicy = struct {
    name: []const u8,
    maximum_retry_count: u32 = 0,

    pub fn toJson(self: EngineRestartPolicy, a: Allocator) !Value {
        var result: Value = .{ .object = .empty };
        try result.object.put(a, "Name", .{ .string = self.name });
        try result.object.put(a, "MaximumRetryCount", .{ .integer = self.maximum_retry_count });
        return result;
    }
};

pub fn restartPolicy(policy: composeModel.RestartPolicy) ?EngineRestartPolicy {
    return switch (policy) {
        .no => null,
        .always => .{ .name = "always" },
        .unless_stopped => .{ .name = "unless-stopped" },
        .on_failure => |retries| .{ .name = "on-failure", .maximum_retry_count = retries orelse 0 },
    };
}

pub fn checkRestartPolicy(host: ?Value, expected: ?EngineRestartPolicy) !void {
    const actual = if (host) |value| switch (value) {
        .object => value.object.get("RestartPolicy") orelse Value.null,
        .null => Value.null,
        else => return error.ConfigurationChanged,
    } else Value.null;

    const name: []const u8, const retries: i64 = switch (actual) {
        .null => .{ "", 0 },
        .object => .{
            if (actual.object.get("Name")) |field| switch (field) {
                .string => field.string,
                else => return error.ConfigurationChanged,
            } else "",
            if (actual.object.get("MaximumRetryCount")) |field| switch (field) {
                .integer => field.integer,
                else => return error.ConfigurationChanged,
            } else 0,
        },
        else => return error.ConfigurationChanged,
    };

    if (expected) |policy| {
        if (!eq(name, policy.name) or retries != policy.maximum_retry_count)
            return error.ConfigurationChanged;
    } else if ((name.len != 0 and !eq(name, "no")) or retries != 0) {
        return error.ConfigurationChanged;
    }
}

pub fn canonicalPorts(a: Allocator, ports: []const composeModel.Port) ![]const composeModel.Port {
    for (ports, 0..) |port, index| {
        if (port.published == 0 or (index != 0 and ports[index - 1].order(port) == .gt)) break;
    } else return ports;

    const sorted = try a.dupe(composeModel.Port, ports);
    for (sorted) |*port| {
        if (port.published == 0) port.published = null;
    }
    std.mem.sort(composeModel.Port, sorted, {}, struct {
        fn less(_: void, left: composeModel.Port, right: composeModel.Port) bool {
            return left.order(right) == .lt;
        }
    }.less);
    return sorted;
}

pub fn configurePorts(a: Allocator, ports: []const composeModel.Port, host: *Value) !?Value {
    if (ports.len == 0) return null;

    var exposed: Value = .{ .object = .empty };
    var bindings: Value = .{ .object = .empty };
    var index: usize = 0;
    while (index < ports.len) {
        const first = ports[index];
        const key = try a.print("{d}/{s}", .{ first.target, @tagName(first.protocol) });
        var group: std.json.Array = .init(a);
        while (index < ports.len) : (index += 1) {
            const port = ports[index];
            if (port.target != first.target or port.protocol != first.protocol) break;
            var binding: Value = .{ .object = .empty };
            const host_ip = if (port.host_ip) |address| try formatHostIp(a, address) else "";
            const host_port = if (port.published) |number| try a.print("{d}", .{number}) else "";
            try binding.object.put(a, "HostIp", .{ .string = host_ip });
            try binding.object.put(a, "HostPort", .{ .string = host_port });
            try group.append(binding);
        }
        try exposed.object.put(a, key, .{ .object = .empty });
        try bindings.object.put(a, key, .{ .array = group });
    }

    try host.object.put(a, "PortBindings", bindings);
    return exposed;
}

fn formatHostIp(a: Allocator, address: composeModel.Port.HostIp) ![]const u8 {
    return switch (address) {
        .ip4 => |ip| a.print("{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }),
        .ip6 => |ip| a.print("{f}", .{std.Io.net.Ip6Address.Unresolved{
            .bytes = ip,
            .interface_name = null,
        }}),
    };
}

pub fn configureMounts(
    a: Allocator,
    mounts: []const composeModel.Mount,
    volumes: []const composeModel.Volume,
) !?Value {
    if (mounts.len == 0) return null;

    var wire: std.json.Array = .init(a);
    try wire.ensureTotalCapacity(mounts.len);
    for (mounts) |mount| {
        const kind: []const u8, const source: []const u8 = switch (mount.source) {
            .volume_index => |index| .{ "volume", volumes[index].engine_name },
            .bind => |path| .{ "bind", path },
        };
        var entry: Value = .{ .object = .empty };
        try entry.object.ensureTotalCapacity(a, 4);
        entry.object.putAssumeCapacity("Type", .{ .string = kind });
        entry.object.putAssumeCapacity("Source", .{ .string = source });
        entry.object.putAssumeCapacity("Target", .{ .string = mount.target });
        entry.object.putAssumeCapacity("ReadOnly", .{ .bool = mount.read_only });
        wire.appendAssumeCapacity(entry);
    }
    return .{ .array = wire };
}

pub fn lessString(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

pub fn lessNetworkAttachment(_: void, left: NetworkAttachment, right: NetworkAttachment) bool {
    return lessString({}, left.name, right.name);
}

pub fn environment(
    a: Allocator,
    envs: []const composeModel.EnvironmentEntry,
) ![]const []const u8 {
    const sorted = try a.dupe(composeModel.EnvironmentEntry, envs);

    std.mem.sort(composeModel.EnvironmentEntry, sorted, {}, struct {
        fn less(
            _: void,
            left: composeModel.EnvironmentEntry,
            right: composeModel.EnvironmentEntry,
        ) bool {
            return lessString({}, left.name, right.name);
        }
    }.less);

    const result = try a.alloc([]const u8, sorted.len);

    for (sorted, result) |env, *text| {
        text.* = if (env.value) |value|
            try a.print("{s}={s}", .{ env.name, value })
        else
            env.name;
    }

    return result;
}

pub fn hasAlias(
    endpoint: Value,
    alias: []const u8,
) bool {
    if (endpoint != .object) return false;

    const aliases = endpoint.object.get("Aliases") orelse return false;
    if (aliases != .array) return false;

    for (aliases.array.items) |value| {
        if (value == .string and std.mem.eql(u8, value.string, alias))
            return true;
    }

    return false;
}

pub fn checkAttachments(
    value: dockerApiModel.ContainerInspectResponse,
    service: composeModel.Service,
    project: composeModel.Project,
    networks: []const NetworkPlan,
) !void {
    const settings = value.NetworkSettings orelse
        return error.ConfigurationChanged;
    const attached = settings.Networks orelse
        return error.ConfigurationChanged;

    if (attached != .object or
        attached.object.count() != service.networks.len)
    {
        return error.ConfigurationChanged;
    }

    for (service.networks) |attachment| {
        const index = attachment.network_index;

        const endpoint = attached.object.get(
            project.networks[index].engine_name,
        ) orelse return error.ConfigurationChanged;

        const id = networks[index].id orelse
            return error.ConfigurationChanged;

        if (!eq(stringField(endpoint, "NetworkID"), id) or
            !hasAlias(endpoint, service.name))
        {
            return error.ConfigurationChanged;
        }

        for (attachment.aliases) |alias| {
            if (!hasAlias(endpoint, alias))
                return error.ConfigurationChanged;
        }
    }
}

pub fn containerNetworkMode(a: Allocator, id: []const u8) ![]const u8 {
    return a.print("container:{s}", .{id});
}

pub fn configureNetworking(
    a: Allocator,
    attachments: []const NetworkAttachment,
) !dockerApiModel.NetworkingConfig {
    var endpoints: Value = .{ .object = .empty };
    for (attachments) |attachment| {
        var aliases: std.json.Array = .init(a);
        try aliases.ensureTotalCapacity(attachment.aliases.len);
        for (attachment.aliases) |alias| aliases.appendAssumeCapacity(.{ .string = alias });

        var endpoint: Value = .{ .object = .empty };
        try endpoint.object.put(a, "Aliases", .{ .array = aliases });
        try endpoints.object.put(a, attachment.name, endpoint);
    }
    return .{ .EndpointsConfig = endpoints };
}

pub fn canonicalAttachments(
    a: Allocator,
    service: composeModel.Service,
    networks: []const composeModel.Network,
) ![]NetworkAttachment {
    const result = try a.alloc(NetworkAttachment, service.networks.len);

    for (service.networks, result) |attachment, *canonical| {
        const network = networks[attachment.network_index];

        const aliases = try a.alloc(
            []const u8,
            attachment.aliases.len + 1,
        );
        aliases[0] = service.name;
        @memcpy(aliases[1..], attachment.aliases);

        std.mem.sort([]const u8, aliases, {}, lessString);

        var count: usize = 0;
        for (aliases) |alias| {
            if (count == 0 or
                !std.mem.eql(u8, aliases[count - 1], alias))
            {
                aliases[count] = alias;
                count += 1;
            }
        }

        canonical.* = .{
            .name = network.engine_name,
            .key = network.key,
            .external = network.configuration == .external,
            .aliases = aliases[0..count],
        };
    }

    std.mem.sort(NetworkAttachment, result, {}, lessNetworkAttachment);
    return result;
}

test "environment identity ignores ordering but distinguishes bare keys from empty values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const entries = [_]composeModel.EnvironmentEntry{
        .{ .name = "Z", .value = "" },
        .{ .name = "A", .value = null },
    };
    const reordered = [_]composeModel.EnvironmentEntry{
        entries[1],
        entries[0],
    };

    const first = try environment(a, &entries);
    const second = try environment(a, &reordered);

    try std.testing.expectEqualStrings("A", first[0]);
    try std.testing.expectEqualStrings("Z=", first[1]);

    try std.testing.expectEqualStrings(
        try digest(a, first),
        try digest(a, second),
    );

    const changed = try environment(a, &.{
        .{ .name = "A", .value = "" },
        entries[0],
    });

    try std.testing.expect(!std.mem.eql(
        u8,
        try digest(a, first),
        try digest(a, changed),
    ));
}

test "attachment identity uses names not project indices and normalizes aliases" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const front: composeModel.Network = .{
        .key = "front",
        .engine_name = "p-front",
        .configuration = .{ .managed = .{} },
    };
    const back: composeModel.Network = .{
        .key = "back",
        .engine_name = "shared",
        .configuration = .external,
    };

    var service: composeModel.Service = .{
        .name = "web",
        .image = "alpine",
        .networks = &.{
            .{
                .network_index = 0,
                .aliases = &.{ "www", "web", "www" },
            },
            .{ .network_index = 1 },
        },
    };

    const first = try canonicalAttachments(
        a,
        service,
        &.{ front, back },
    );

    service.networks = &.{
        .{ .network_index = 0 },
        .{ .network_index = 1, .aliases = &.{"www"} },
    };

    const second = try canonicalAttachments(
        a,
        service,
        &.{ back, front },
    );

    try std.testing.expectEqualStrings(
        try digest(a, first),
        try digest(a, second),
    );

    service.networks = &.{
        .{ .network_index = 0 },
        .{ .network_index = 1, .aliases = &.{"other"} },
    };

    const changed = try canonicalAttachments(
        a,
        service,
        &.{ back, front },
    );

    try std.testing.expect(!std.mem.eql(
        u8,
        try digest(a, first),
        try digest(a, changed),
    ));
}
