const std = @import("std");
const Client = @import("../../engine/client.zig").Client;
const model = @import("../model.zig");
const execution = @import("root.zig");
const Executor = execution.Executor;
const configuration = @import("configuration.zig");

const WirePolicy = struct {
    Name: []const u8,
    MaximumRetryCount: u32,
};

const WireBinding = struct {
    HostIp: []const u8,
    HostPort: []const u8,
};

const WireMount = struct {
    Type: []const u8,
    Source: []const u8,
    Target: []const u8,
    ReadOnly: bool = false,
    BindOptions: ?struct { CreateMountpoint: bool = false } = null,
};

const WireConfig = struct {
    restart: ?WirePolicy = null,
    ports: []const PublishedPort = &.{},
    mounts: ?[]const WireMount = null,

    const PublishedPort = struct { key: []const u8, bindings: []const WireBinding };
};

const ServiceSettings = struct {
    restart: model.RestartPolicy = .no,
    ports: []const model.Port = &.{},
};

const CreateCheck = struct {
    config: WireConfig,
    label: ?*[67]u8 = null,
};

const VolumeCheck = struct {
    name: []const u8,
    key: []const u8,
    hash: []const u8,
};

const Response = struct {
    target: []const u8,
    body: []const u8 = "",
    method: std.http.Method = .GET,
    status: std.http.Status = .ok,
    create: ?CreateCheck = null,
    volume: ?VolumeCheck = null,
};

const preflight = [_]Response{
    .{ .target = "/v1.55/networks/shared", .body = "{\"Name\":\"shared\",\"Id\":\"net-1\"}" },
    .{ .target = "/v1.55/images/alpine/json", .body = "{\"Id\":\"image-1\"}" },
};
const container_inspect = "/v1.55/containers/demo-job-1/json";
const start: Response = .{
    .target = "/v1.55/containers/job-1/start",
    .method = .POST,
    .status = .no_content,
};

fn serve(io: std.Io, listener: *std.Io.net.Server, responses: []const Response) !void {
    for (responses) |response| {
        const connection = try listener.accept(io);
        defer connection.close(io);

        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader = connection.reader(io, &input);
        var writer = connection.writer(io, &output);
        var server = std.http.Server.init(&reader.interface, &writer.interface);
        var request = try server.receiveHead();
        try std.testing.expectEqual(response.method, request.head.method);
        try std.testing.expectEqualStrings(response.target, request.head.target);
        if (response.create) |check| {
            var buffer: [1024]u8 = undefined;
            const body = try request.readerExpectContinue(&buffer);
            const allocator = std.testing.allocator;
            const bytes = try body.allocRemaining(allocator, .limited(buffer.len));
            defer allocator.free(bytes);
            const CreateRequest = struct {
                ExposedPorts: ?std.json.ArrayHashMap(std.json.Value) = null,
                HostConfig: struct {
                    RestartPolicy: ?WirePolicy = null,
                    PortBindings: ?std.json.ArrayHashMap([]const WireBinding) = null,
                    Mounts: ?[]const WireMount = null,
                },
                Labels: struct { @"com.dockerz.config-hash": []const u8 },
            };
            const parsed = try std.json.parseFromSlice(CreateRequest, allocator, bytes, .{
                .ignore_unknown_fields = true,
            });
            defer parsed.deinit();
            try std.testing.expectEqualDeep(check.config.restart, parsed.value.HostConfig.RestartPolicy);
            try std.testing.expectEqualDeep(check.config.mounts, parsed.value.HostConfig.Mounts);
            if (check.config.ports.len == 0) {
                try std.testing.expect(parsed.value.ExposedPorts == null);
                try std.testing.expect(parsed.value.HostConfig.PortBindings == null);
            } else {
                const exposed = (parsed.value.ExposedPorts orelse return error.MissingExposedPorts).map;
                const bindings = (parsed.value.HostConfig.PortBindings orelse return error.MissingPortBindings).map;
                try std.testing.expectEqual(check.config.ports.len, exposed.count());
                try std.testing.expectEqual(check.config.ports.len, bindings.count());
                for (check.config.ports) |port| {
                    const value = exposed.get(port.key) orelse return error.MissingExposedPort;
                    try std.testing.expect(value == .object and value.object.count() == 0);
                    const actual = bindings.get(port.key) orelse return error.MissingPortBinding;
                    try std.testing.expectEqualDeep(port.bindings, actual);
                }
            }
            if (check.label) |capture| {
                const label = parsed.value.Labels.@"com.dockerz.config-hash";
                try std.testing.expectEqual(capture.len, label.len);
                @memcpy(capture, label);
            }
        }
        if (response.volume) |check| {
            var buffer: [1024]u8 = undefined;
            const body = try request.readerExpectContinue(&buffer);
            const allocator = std.testing.allocator;
            const bytes = try body.allocRemaining(allocator, .limited(buffer.len));
            defer allocator.free(bytes);
            const CreateRequest = struct {
                Name: []const u8,
                Driver: []const u8,
                Labels: struct {
                    @"io.dockerz.managed": []const u8,
                    @"com.docker.compose.project": []const u8,
                    @"test.volume": []const u8,
                    @"com.dockerz.config-hash": []const u8,
                },
            };
            const parsed = try std.json.parseFromSlice(CreateRequest, allocator, bytes, .{});
            defer parsed.deinit();
            try std.testing.expectEqualStrings(check.name, parsed.value.Name);
            try std.testing.expectEqualStrings("local", parsed.value.Driver);
            try std.testing.expectEqualStrings("true", parsed.value.Labels.@"io.dockerz.managed");
            try std.testing.expectEqualStrings("demo", parsed.value.Labels.@"com.docker.compose.project");
            try std.testing.expectEqualStrings(check.key, parsed.value.Labels.@"test.volume");
            try std.testing.expectEqualStrings(check.hash, parsed.value.Labels.@"com.dockerz.config-hash");
        }
        try request.respond(response.body, .{ .status = response.status, .keep_alive = false });
    }
}

const Expected = struct {
    failure: ?anyerror = null,
    cleanup: []const execution.CleanupError = &.{},
    ensured: []const []const u8 = &.{},
};

const Operation = enum { up, down, down_with_volumes };

fn run(
    operation: Operation,
    project: model.Project,
    options: execution.Options,
    responses: []const Response,
    expected: Expected,
) !void {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    var task = try io.concurrent(serve, .{ io, &listener, responses });
    defer _ = task.cancel(io) catch {};
    const executor: Executor = .{ .client = &client };
    var report = switch (operation) {
        .up => executor.up(project, options),
        .down => executor.down(project.name, options),
        .down_with_volumes => executor.downWithVolumes(project, options),
    };
    defer report.deinit();
    try std.testing.expectEqual(expected.failure, report.failure);
    try std.testing.expectEqualDeep(expected.cleanup, report.cleanup_errors.items);
    try std.testing.expectEqualDeep(expected.ensured, report.ensured_volumes.items);
    try task.await(io);
}

const shared_networks: []const model.Network = &.{
    .{ .key = "default", .engine_name = "shared", .configuration = .external },
};

fn runUp(
    settings: ServiceSettings,
    responses: []const Response,
    expected_failure: ?anyerror,
) !void {
    try run(.up, .{
        .name = "demo",
        .services = &.{.{
            .name = "job",
            .image = "alpine",
            .networks = &.{.{ .network_index = 0 }},
            .restart = settings.restart,
            .ports = settings.ports,
        }},
        .networks = shared_networks,
    }, .{}, responses, .{ .failure = expected_failure });
}

fn createResponses(check: CreateCheck) [preflight.len + 2]Response {
    return preflight ++ [_]Response{
        .{ .target = container_inspect, .status = .not_found },
        .{
            .target = "/v1.55/containers/create?name=demo-job-1",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"job-1\",\"Warnings\":[]}",
            .create = check,
        },
    };
}

fn createContainer(settings: ServiceSettings, wire: WireConfig) ![67]u8 {
    var label: [67]u8 = undefined;
    const created = createResponses(.{ .config = wire, .label = &label });
    try runUp(settings, &(created ++ [_]Response{start}), null);
    return label;
}

fn reuseContainer(
    settings: ServiceSettings,
    label: []const u8,
    wire: ?WirePolicy,
    expected_failure: ?anyerror,
) !void {
    const allocator = std.testing.allocator;
    const body = try inspectJob(allocator, label, wire);
    defer allocator.free(body);
    const inspect: Response = .{ .target = container_inspect, .body = body };
    if (expected_failure) |err| {
        try runUp(settings, &(preflight ++ [_]Response{inspect}), err);
    } else {
        try runUp(settings, &(preflight ++ [_]Response{ inspect, start }), null);
    }
}

fn inspectJob(a: std.mem.Allocator, label: []const u8, wire: ?WirePolicy) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .Id = "job-1",
        .Image = "image-1",
        .Config = .{ .Labels = .{
            .@"io.dockerz.managed" = "true",
            .@"com.docker.compose.project" = "demo",
            .@"com.docker.compose.service" = "job",
            .@"com.dockerz.config-hash" = label,
        } },
        .HostConfig = .{ .RestartPolicy = wire },
        .NetworkSettings = .{ .Networks = .{ .shared = .{
            .NetworkID = "net-1",
            .Aliases = .{"job"},
        } } },
    }, .{ .emit_null_optional_fields = false });
}

test "Compose restart writes Docker policy and reuses an unchanged container" {
    const cases = [_]struct { policy: model.RestartPolicy, wire: WirePolicy }{
        .{ .policy = .always, .wire = .{ .Name = "always", .MaximumRetryCount = 0 } },
        .{ .policy = .unless_stopped, .wire = .{ .Name = "unless-stopped", .MaximumRetryCount = 0 } },
        .{ .policy = .{ .on_failure = 3 }, .wire = .{ .Name = "on-failure", .MaximumRetryCount = 3 } },
        .{ .policy = .{ .on_failure = null }, .wire = .{ .Name = "on-failure", .MaximumRetryCount = 0 } },
    };
    for (cases) |case| {
        const label = try createContainer(.{ .restart = case.policy }, .{ .restart = case.wire });
        try reuseContainer(.{ .restart = case.policy }, &label, case.wire, null);
    }
    const zero = try createContainer(.{ .restart = .{ .on_failure = 0 } }, .{ .restart = cases[3].wire });
    try reuseContainer(.{ .restart = .{ .on_failure = null } }, &zero, cases[3].wire, null);
}

test "Compose restart preserves legacy identity and rejects desired changes and live drift" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const legacy = try configuration.digest(arena.allocator(), .{
        "demo",                        "job",                                                                             "alpine", "image-1", @as(?[]const []const u8, null),
        @as([]const []const u8, &.{}), .{.{ .name = "shared", .key = "default", .external = true, .aliases = .{"job"} }},
    });

    const label = try createContainer(.{}, .{});
    try std.testing.expectEqualStrings(legacy, &label);
    try reuseContainer(.{}, legacy, null, null);
    try reuseContainer(.{}, legacy, .{ .Name = "no", .MaximumRetryCount = 0 }, null);
    try reuseContainer(.{}, legacy, .{ .Name = "", .MaximumRetryCount = 0 }, null);

    const always: WirePolicy = .{ .Name = "always", .MaximumRetryCount = 0 };
    try reuseContainer(.{ .restart = .always }, legacy, always, error.ConfigurationChanged);
    try reuseContainer(.{}, legacy, always, error.ConfigurationChanged);

    const settings: ServiceSettings = .{ .restart = .{ .on_failure = 3 } };
    const limited = try createContainer(settings, .{ .restart = .{
        .Name = "on-failure",
        .MaximumRetryCount = 3,
    } });
    try reuseContainer(settings, &limited, .{
        .Name = "on-failure",
        .MaximumRetryCount = 4,
    }, error.ConfigurationChanged);
}

test "Compose ports publish grouped bindings and reuse equivalent requests" {
    const ports = [_]model.Port{
        .{
            .target = 80,
            .published = 9090,
            .host_ip = .{ .ip6 = @as([15]u8, @splat(0)) ++ [1]u8{1} },
            .protocol = .udp,
        },
        .{ .target = 80, .published = 8081 },
        .{ .target = 53, .published = 0, .protocol = .udp },
        .{ .target = 80, .published = 8080, .host_ip = .{ .ip4 = .{ 127, 0, 0, 1 } } },
    };
    const restart: WirePolicy = .{ .Name = "always", .MaximumRetryCount = 0 };
    const label = try createContainer(.{ .ports = &ports, .restart = .always }, .{
        .restart = restart,
        .ports = &.{
            .{ .key = "53/udp", .bindings = &.{.{ .HostIp = "", .HostPort = "" }} },
            .{ .key = "80/udp", .bindings = &.{.{ .HostIp = "::1", .HostPort = "9090" }} },
            .{ .key = "80/tcp", .bindings = &.{
                .{ .HostIp = "127.0.0.1", .HostPort = "8080" },
                .{ .HostIp = "", .HostPort = "8081" },
            } },
        },
    });
    var equivalent = [4]model.Port{ ports[3], ports[2], ports[1], ports[0] };
    equivalent[1].published = null;
    try reuseContainer(.{ .ports = &equivalent, .restart = .always }, &label, restart, null);

    equivalent[0].published = 8082;
    try reuseContainer(
        .{ .ports = &equivalent, .restart = .always },
        &label,
        restart,
        error.ConfigurationChanged,
    );
}

test "Compose ports reject invalid programmatic bindings before Docker calls" {
    try runUp(.{ .ports = &.{.{ .target = 0 }} }, &.{}, error.InvalidPort);
    try runUp(.{ .ports = &.{ .{ .target = 80 }, .{ .target = 80, .published = 0 } } }, &.{}, error.DuplicatePort);
}

test "Compose ports roll back a new container when Docker cannot bind the host port" {
    var label: [67]u8 = undefined;
    const created = createResponses(.{
        .label = &label,
        .config = .{ .ports = &.{
            .{ .key = "80/tcp", .bindings = &.{.{ .HostIp = "", .HostPort = "8080" }} },
        } },
    });
    try runUp(.{ .ports = &.{.{ .target = 80, .published = 8080 }} }, &(created ++ [_]Response{
        .{
            .target = start.target,
            .method = .POST,
            .status = .internal_server_error,
            .body = "{\"message\":\"port is already allocated\"}",
        },
        .{ .target = "/v1.55/containers/job-1/stop", .method = .POST, .status = .not_modified },
        .{ .target = "/v1.55/containers/job-1", .method = .DELETE, .status = .no_content },
    }), error.UnexpectedHttpStatus);
}

const volume_options: execution.Options = .{ .labels = .{ .volume = "test.volume" } };
const data: model.Volume = .{ .key = "data", .engine_name = "demo_data" };
const external: model.Volume = .{ .key = "external", .engine_name = "outside", .configuration = .external };
const inspect_data = "/v1.55/volumes/demo_data";
const inspect_external = "/v1.55/volumes/outside";

fn dataHash(a: std.mem.Allocator) ![]const u8 {
    return configuration.digest(a, .{ "volume", "demo", "data", "demo_data", "local" });
}

fn volumeBody(
    a: std.mem.Allocator,
    name: []const u8,
    key: ?[]const u8,
    hash: ?[]const u8,
) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .Name = name,
        .Driver = "local",
        .Scope = "local",
        .Mountpoint = "/var/lib/docker/volumes",
        .Options = @as(?struct {}, null),
        .Labels = if (key) |logical_name| .{
            .@"io.dockerz.managed" = "true",
            .@"com.docker.compose.project" = "demo",
            .@"test.volume" = logical_name,
            .@"com.dockerz.config-hash" = hash orelse "",
        } else null,
    }, .{});
}

const job: model.Service = .{
    .name = "job",
    .image = "alpine",
    .networks = &.{.{ .network_index = 0 }},
};

fn projectWith(volumes: []const model.Volume, services: []const model.Service) model.Project {
    return .{ .name = "demo", .networks = shared_networks, .volumes = volumes, .services = services };
}

test "Compose volumes ensure shared storage before creating services with mounts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = try dataHash(a);
    const managed_body = try volumeBody(a, data.engine_name, data.key, hash);
    const external_body = try volumeBody(a, external.engine_name, null, null);
    var writer = job;
    writer.mounts = &.{
        .{ .source = .{ .volume_index = 0 }, .target = "/data" },
        .{ .source = .{ .bind = "/real/config" }, .target = "/config", .read_only = true },
    };
    var reader = job;
    reader.name = "reader";
    reader.mounts = &.{
        .{ .source = .{ .volume_index = 0 }, .target = "/input", .read_only = true },
        .{ .source = .{ .volume_index = 1 }, .target = "/outside" },
    };
    var label: [67]u8 = undefined;

    try run(.up, projectWith(&.{ data, external }, &.{ writer, reader }), volume_options, &([_]Response{
        .{ .target = inspect_data, .status = .not_found },
        .{ .target = inspect_external, .body = external_body },
    } ++ preflight ++ [_]Response{
        .{ .target = container_inspect, .status = .not_found },
        preflight[1],
        .{ .target = "/v1.55/containers/demo-reader-1/json", .status = .not_found },
        .{
            .target = "/v1.55/volumes/create",
            .method = .POST,
            .status = .created,
            .body = managed_body,
            .volume = .{ .name = data.engine_name, .key = data.key, .hash = hash },
        },
        .{
            .target = "/v1.55/containers/create?name=demo-job-1",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"job-1\",\"Warnings\":[]}",
            .create = .{ .label = &label, .config = .{ .mounts = &.{
                .{ .Type = "volume", .Source = "demo_data", .Target = "/data" },
                .{ .Type = "bind", .Source = "/real/config", .Target = "/config", .ReadOnly = true },
            } } },
        },
        .{
            .target = "/v1.55/containers/create?name=demo-reader-1",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"reader-1\",\"Warnings\":[]}",
            .create = .{ .config = .{ .mounts = &.{
                .{ .Type = "volume", .Source = "demo_data", .Target = "/input", .ReadOnly = true },
                .{ .Type = "volume", .Source = "outside", .Target = "/outside" },
            } } },
        },
        start,
        .{ .target = "/v1.55/containers/reader-1/start", .method = .POST, .status = .no_content },
    }), .{ .ensured = &.{data.engine_name} });

    const inspected = try inspectJob(a, &label, null);
    const volumes_ready = [_]Response{
        .{ .target = inspect_external, .body = external_body },
        .{ .target = inspect_data, .body = managed_body },
    };
    const existing = Response{ .target = container_inspect, .body = inspected };
    writer.mounts = &.{
        .{ .source = .{ .volume_index = 1 }, .target = "/data" },
        writer.mounts[1],
    };
    try run(.up, projectWith(&.{ external, data }, &.{writer}), volume_options, &(volumes_ready ++ preflight ++ [_]Response{ existing, start }), .{ .ensured = &.{data.engine_name} });

    writer.mounts = &.{.{ .source = .{ .volume_index = 1 }, .target = "/data" }};
    try run(.up, projectWith(&.{ external, data }, &.{writer}), volume_options, &(volumes_ready ++ preflight ++ [_]Response{existing}), .{ .failure = error.ConfigurationChanged, .ensured = &.{data.engine_name} });
}

test "Compose volumes refuse missing external volumes, collisions, and configuration drift" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const foreign = try volumeBody(a, data.engine_name, null, null);
    const drift = try volumeBody(a, data.engine_name, data.key, "old-config");
    try run(.up, projectWith(&.{external}, &.{job}), volume_options, &.{.{ .target = inspect_external, .status = .not_found }}, .{ .failure = error.ExternalVolumeNotFound });
    try run(.up, projectWith(&.{data}, &.{job}), volume_options, &.{.{ .target = inspect_data, .body = foreign }}, .{ .failure = error.VolumeNameCollision });
    try run(.up, projectWith(&.{data}, &.{job}), volume_options, &.{.{ .target = inspect_data, .body = drift }}, .{ .failure = error.ConfigurationChanged });

    const hash = try dataHash(a);
    try run(.up, projectWith(&.{data}, &.{job}), volume_options, &([_]Response{.{ .target = inspect_data, .status = .not_found }} ++ preflight ++ [_]Response{
        .{ .target = container_inspect, .status = .not_found },
        .{
            .target = "/v1.55/volumes/create",
            .method = .POST,
            .status = .created,
            .body = foreign,
            .volume = .{ .name = data.engine_name, .key = data.key, .hash = hash },
        },
    }), .{ .failure = error.VolumeNameCollision });
}

test "Compose volumes keep managed data when a service fails to start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hash = try dataHash(a);
    const body = try volumeBody(a, data.engine_name, data.key, hash);
    var service = job;
    service.mounts = &.{.{ .source = .{ .volume_index = 0 }, .target = "/data" }};
    try run(.up, projectWith(&.{data}, &.{service}), volume_options, &([_]Response{.{ .target = inspect_data, .status = .not_found }} ++ preflight ++ [_]Response{
        .{ .target = container_inspect, .status = .not_found },
        .{ .target = "/v1.55/volumes/create", .method = .POST, .status = .created, .body = body },
        .{
            .target = "/v1.55/containers/create?name=demo-job-1",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"job-1\",\"Warnings\":[]}",
        },
        .{ .target = start.target, .method = .POST, .status = .internal_server_error },
        .{ .target = "/v1.55/containers/job-1/stop", .method = .POST, .status = .not_modified },
        .{ .target = "/v1.55/containers/job-1", .method = .DELETE, .status = .no_content },
    }), .{ .failure = error.UnexpectedHttpStatus, .ensured = &.{data.engine_name} });
}

const filters = "filters=%7B%22label%22%3A%5B%22io.dockerz.managed%3Dtrue%22%2C" ++
    "%22com.docker.compose.project%3Ddemo%22%5D%7D";
const down_preflight = [_]Response{
    .{
        .target = "/v1.55/containers/json?all=true&" ++ filters,
        .body = "[{\"Id\":\"job-1\",\"Labels\":{\"io.dockerz.managed\":\"true\"," ++
            "\"com.docker.compose.project\":\"demo\",\"com.docker.compose.service\":\"job\"}}]",
    },
    .{ .target = "/v1.55/networks?" ++ filters, .body = "[]" },
};
const container_cleanup = [_]Response{
    .{ .target = "/v1.55/containers/job-1/stop", .method = .POST, .status = .no_content },
    .{ .target = "/v1.55/containers/job-1", .method = .DELETE, .status = .no_content },
};

test "Compose volumes keep data on down and limit explicit deletion to owned declarations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const foreign: model.Volume = .{ .key = "foreign", .engine_name = "foreign_name" };
    const missing: model.Volume = .{ .key = "missing", .engine_name = "demo_missing" };
    const project = projectWith(&.{ data, external, foreign, missing }, &.{job});
    const body = try volumeBody(a, data.engine_name, data.key, try dataHash(a));
    const other = try volumeBody(a, foreign.engine_name, "different_key", null);
    try run(.down, project, volume_options, &(down_preflight ++ container_cleanup), .{});
    try run(.down_with_volumes, project, volume_options, &(down_preflight ++ container_cleanup ++ [_]Response{
        .{ .target = inspect_data, .body = body },
        .{ .target = inspect_data, .method = .DELETE, .status = .no_content },
        .{ .target = "/v1.55/volumes/foreign_name", .body = other },
        .{ .target = "/v1.55/volumes/demo_missing", .status = .not_found },
    }), .{
        .failure = error.VolumeNameCollision,
        .cleanup = &.{.{
            .kind = .volume,
            .id = foreign.engine_name,
            .operation = .inspect,
            .err = error.VolumeNameCollision,
        }},
    });
}

test "Compose volumes skip deletion after container failure and report in-use volumes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const project = projectWith(&.{data}, &.{job});
    const body = try volumeBody(a, data.engine_name, data.key, try dataHash(a));
    try run(.down_with_volumes, project, volume_options, &(down_preflight ++ [_]Response{
        .{ .target = container_cleanup[0].target, .method = .POST, .status = .internal_server_error },
    }), .{
        .failure = error.UnexpectedHttpStatus,
        .cleanup = &.{.{
            .kind = .container,
            .id = "job-1",
            .operation = .stop,
            .err = error.UnexpectedHttpStatus,
        }},
    });
    try run(.down_with_volumes, project, volume_options, &(down_preflight ++ container_cleanup ++ [_]Response{
        .{ .target = inspect_data, .body = body },
        .{ .target = inspect_data, .method = .DELETE, .status = .conflict },
    }), .{
        .failure = error.Conflict,
        .cleanup = &.{.{
            .kind = .volume,
            .id = data.engine_name,
            .operation = .remove,
            .err = error.Conflict,
        }},
    });
}
