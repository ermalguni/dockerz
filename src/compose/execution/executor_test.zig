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
    healthcheck: ?@import("../../engine/generated/models.zig").HealthConfig = null,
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
    image: ?[]const u8 = null,
    env: ?[]const []const u8 = null,
    label: ?*[67]u8 = null,
    network_mode: ?[]const u8 = null,
};

const VolumeCheck = struct {
    name: []const u8,
    key: []const u8,
    hash: []const u8,
};

const BuildFile = struct { path: []const u8, content: []const u8 };

const Response = struct {
    target: []const u8,
    body: []const u8 = "",
    method: std.http.Method = .GET,
    status: std.http.Status = .ok,
    create: ?CreateCheck = null,
    runtime_create: ?struct {
        expected_json: []const u8,
        hash: ?*[67]u8 = null,
    } = null,
    volume: ?VolumeCheck = null,
    build_files: ?[]const BuildFile = null,
    delay: ?std.Io.Duration = null,
};

const preflight = [_]Response{
    .{ .target = "/v1.55/networks/shared", .body = "{\"Name\":\"shared\",\"Id\":\"net-1\"}" },
    .{ .target = "/v1.55/images/alpine/json", .body = "{\"Id\":\"image-1\"}" },
};
const pull_alpine: Response = .{
    .target = "/v1.55/images/create?fromImage=alpine&tag=latest",
    .method = .POST,
    .body = "{\"status\":\"done\"}\n",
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
        if (response.delay) |delay| {
            try io.sleep(delay, .awake);
            continue;
        }
        if (response.build_files) |files| try checkBuildArchive(&request, files);
        if (response.create) |check| {
            var buffer: [1024]u8 = undefined;
            const body = try request.readerExpectContinue(&buffer);
            const allocator = std.testing.allocator;
            const bytes = try body.allocRemaining(allocator, .limited(buffer.len));
            defer allocator.free(bytes);
            const CreateRequest = struct {
                Image: []const u8,
                Env: ?[]const []const u8 = null,
                Healthcheck: ?@import("../../engine/generated/models.zig").HealthConfig = null,
                ExposedPorts: ?std.json.ArrayHashMap(std.json.Value) = null,
                NetworkingConfig: ?std.json.Value = null,
                HostConfig: struct {
                    NetworkMode: []const u8,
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
            if (check.image) |image| try std.testing.expectEqualStrings(image, parsed.value.Image);
            if (check.env) |env| {
                try std.testing.expectEqualDeep(env, parsed.value.Env orelse return error.MissingEnv);
            }
            if (check.network_mode) |mode| {
                try std.testing.expectEqualStrings(mode, parsed.value.HostConfig.NetworkMode);
                try std.testing.expect(parsed.value.NetworkingConfig == null);
            }
            try std.testing.expectEqualDeep(check.config.healthcheck, parsed.value.Healthcheck);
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
        if (response.runtime_create) |check| {
            const allocator = std.testing.allocator;
            var buffer: [4096]u8 = undefined;
            const body = try request.readerExpectContinue(&buffer);
            const bytes = try body.allocRemaining(allocator, .limited(buffer.len));
            defer allocator.free(bytes);
            const actual = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{});
            defer actual.deinit();
            const wanted = try std.json.parseFromSlice(
                std.json.Value,
                allocator,
                check.expected_json,
                .{},
            );
            defer wanted.deinit();
            try expectJsonFields(wanted.value, actual.value);
            if (check.hash) |capture| {
                const hash = actual.value.object.get("Labels").?.object.get("com.dockerz.config-hash").?.string;
                try std.testing.expectEqual(capture.len, hash.len);
                @memcpy(capture, hash);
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

fn expectJsonFields(expected: std.json.Value, actual: std.json.Value) anyerror!void {
    switch (expected) {
        .object => |map| {
            try std.testing.expect(actual == .object);
            for (map.keys(), map.values()) |key, value| {
                if (value == .null) {
                    try std.testing.expect(actual.object.get(key) == null);
                    continue;
                }
                try expectJsonFields(value, actual.object.get(key) orelse {
                    std.debug.print("Missing Docker create field: {s}\n", .{key});
                    return error.TestUnexpectedResult;
                });
            }
        },
        .array => |array| {
            try std.testing.expect(actual == .array);
            try std.testing.expectEqual(array.items.len, actual.array.items.len);
            for (array.items, actual.array.items) |wanted, got| try expectJsonFields(wanted, got);
        },
        else => try std.testing.expectEqualDeep(expected, actual),
    }
}

fn checkBuildArchive(request: *std.http.Server.Request, files: []const BuildFile) !void {
    var headers = request.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "Content-Type")) {
            try std.testing.expectEqualStrings("application/x-tar", header.value);
            break;
        }
    } else return error.MissingBuildContentType;

    var body_buffer: [8192]u8 = undefined;
    const body = try request.readerExpectContinue(&body_buffer);
    var name_buffer: [1024]u8 = undefined;
    var link_buffer: [1024]u8 = undefined;
    var archive: std.tar.Iterator = .init(body, .{
        .file_name_buffer = &name_buffer,
        .link_name_buffer = &link_buffer,
    });
    var remaining: u32 = (@as(u32, 1) << @as(u5, @intCast(files.len))) - 1;
    while (try archive.next()) |entry| {
        if (entry.kind == .directory) continue;
        const index = for (files, 0..) |file, index| {
            if (std.mem.eql(u8, file.path, entry.name)) break index;
        } else return error.UnexpectedBuildArchiveEntry;
        const bit = @as(u32, 1) << @as(u5, @intCast(index));
        try std.testing.expect(remaining & bit != 0);
        remaining &= ~bit;
        try std.testing.expectEqual(.file, entry.kind);
        try std.testing.expectEqual(files[index].content.len, entry.size);
        var content_buffer: [512]u8 = undefined;
        var content: std.Io.Writer = .fixed(&content_buffer);
        try archive.streamRemaining(entry, &content);
        try std.testing.expectEqualStrings(files[index].content, content.buffered());
    }
    try std.testing.expectEqual(@as(u32, 0), remaining);
}

const Expected = struct {
    failure: ?anyerror = null,
    build_failure: ?@import("report.zig").BuildIssue = null,
    cleanup: []const execution.CleanupError = &.{},
    ensured: []const []const u8 = &.{},
    recovery: []const @import("report.zig").ReplacementRecovery = &.{},
    dependency_failure: ?@import("report.zig").DependencyIssue = null,
    dependency_warnings: []const @import("report.zig").DependencyIssue = &.{},
};

const Operation = enum { up, down, down_project, down_with_volumes };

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

    const script = if (operation == .up) try withEmptyDiscovery(responses) else null;
    defer if (script) |entries| std.testing.allocator.free(entries);
    var task = try io.concurrent(serve, .{ io, &listener, script orelse responses });
    defer _ = task.cancel(io) catch {};
    const executor: Executor = .{ .client = &client };
    var report = switch (operation) {
        .up => executor.up(project, options),
        .down => executor.down(project.name, options),
        .down_project => executor.downProject(project, options),
        .down_with_volumes => executor.downWithVolumes(project, options),
    };
    defer report.deinit();
    try std.testing.expectEqual(expected.failure, report.failure);
    try std.testing.expectEqualDeep(expected.build_failure, report.build_failure);
    try std.testing.expectEqualDeep(expected.cleanup, report.cleanup_errors.items);
    try std.testing.expectEqualDeep(expected.ensured, report.ensured_volumes.items);
    try std.testing.expectEqualDeep(expected.recovery, report.replacement_recovery.items);
    try std.testing.expectEqualDeep(expected.dependency_failure, report.dependency_failure);
    try std.testing.expectEqualDeep(expected.dependency_warnings, report.dependency_warnings.items);
    try task.await(io);
}

const discovery_target = "/v1.55/containers/json?all=true&" ++ filters;
const empty_discovery: Response = .{ .target = discovery_target, .body = "[]" };

// Existing bring-up fixtures describe new services unless they supply an inventory.
fn withEmptyDiscovery(responses: []const Response) !?[]Response {
    var missing = false;
    for (responses, 0..) |response, index| {
        if (std.mem.startsWith(u8, response.target, "/v1.55/containers/json?")) return null;
        if (response.status == .not_found and
            std.mem.startsWith(u8, response.target, "/v1.55/containers/") and
            std.mem.endsWith(u8, response.target, "/json") and
            !std.mem.endsWith(u8, response.target, "-dockerz-rollback/json"))
        {
            missing = true;
        }
        if (missing and response.method == .POST and
            !std.mem.startsWith(u8, response.target, "/v1.55/images/"))
        {
            return try std.mem.concat(
                std.testing.allocator,
                Response,
                &.{ responses[0..index], &.{empty_discovery}, responses[index..] },
            );
        }
    }
    return null;
}

test "Compose container name is created exactly and never duplicates an owned service" {
    const names = [_]?[]const u8{ "custom-job", "new-job", null };
    const targets = [_][]const u8{
        "/v1.55/containers/custom-job/json",
        "/v1.55/containers/new-job/json",
        container_inspect,
    };
    for (names, targets, 0..) |name, target, index| {
        const project: model.Project = .{
            .name = "demo",
            .services = &.{.{
                .name = "job",
                .image = "alpine",
                .container_name = name,
                .networks = &.{.{ .network_index = 0 }},
            }},
            .networks = shared_networks,
        };
        const missing: Response = .{ .target = target, .status = .not_found };
        if (index == 0) {
            var label: [67]u8 = undefined;
            try run(.up, project, .{}, &(preflight ++ [_]Response{
                missing,
                empty_discovery,
                .{
                    .target = "/v1.55/containers/create?name=custom-job",
                    .method = .POST,
                    .status = .created,
                    .body = "{\"Id\":\"job-1\",\"Warnings\":[]}",
                    .create = .{ .config = .{}, .label = &label },
                },
                start,
            }), .{});
            const allocator = std.testing.allocator;
            const inspect = try inspectJob(allocator, &label, null);
            defer allocator.free(inspect);
            const named_inspect = try std.mem.concat(
                allocator,
                u8,
                &.{ "{\"Name\":\"/custom-job\",", inspect[1..] },
            );
            defer allocator.free(named_inspect);
            try run(.up, project, .{}, &(preflight ++ [_]Response{
                .{ .target = target, .body = named_inspect },
                start,
            }), .{});
            try run(.down_project, project, .{}, &(down_preflight ++ container_cleanup), .{});
            try run(.up, project, .{}, &(preflight ++ [_]Response{
                .{ .target = target, .body = "{\"Name\":\"/custom-job\",\"Config\":{}}" },
            }), .{ .failure = error.ContainerNameCollision });
        }
        try run(.up, project, .{}, &(preflight ++ [_]Response{
            missing,
            .{ .target = discovery_target, .body = comptime "[" ++ discoveredContainer("old", "job", "demo") ++ "]" },
        }), .{ .failure = error.ContainerNameChanged });
    }
}

test "Compose container name is restored when replacement fails to start" {
    const project: model.Project = .{
        .name = "demo",
        .services = &.{.{
            .name = "job",
            .image = "alpine",
            .container_name = "custom-job",
            .networks = &.{.{ .network_index = 0 }},
        }},
        .networks = shared_networks,
    };
    var failed_start = start;
    failed_start.status = .internal_server_error;
    try run(.up, project, .{ .container_replacement = .on_config_change }, &(preflight ++ [_]Response{
        .{ .target = "/v1.55/containers/custom-job-dockerz-rollback/json", .status = .not_found },
        .{
            .target = "/v1.55/containers/custom-job/json",
            .body = "{\"Name\":\"/custom-job\",\"Id\":\"old\",\"State\":{\"Running\":true},\"Config\":{\"Labels\":{\"io.dockerz.managed\":\"true\",\"com.docker.compose.project\":\"demo\",\"com.docker.compose.service\":\"job\"}}}",
        },
        .{ .target = "/v1.55/containers/old/stop", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/rename?name=custom-job-dockerz-rollback", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/create?name=custom-job", .method = .POST, .status = .created, .body = "{\"Id\":\"job-1\",\"Warnings\":[]}" },
        failed_start,
    } ++ container_cleanup ++ [_]Response{
        .{ .target = "/v1.55/containers/old/rename?name=custom-job", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/start", .method = .POST, .status = .no_content },
    }), .{ .failure = error.UnexpectedHttpStatus });
}

const shared_networks: []const model.Network = &.{
    .{ .key = "default", .engine_name = "shared", .configuration = .external },
};

const short_build_source =
    \\name: demo
    \\services:
    \\  job:
    \\    build: .
    \\    network_mode: none
;
const default_build_request = "/v1.55/build?version=1&t=demo-job";
const basic_dockerfile = "FROM scratch\nCOPY payload.txt /payload.txt\n";

test "Compose env_file sends merged values and unsets to Docker" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "defaults.env",
        .data = "MODE=default\r\nCLEAR=default\r\nREMOVE=default\r\nUNSET=default\r\n" ++
            "HOST=localhost\r\nURL=\"http://$HOST:$PORT\" # base\r\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "override.env",
        .data = "MODE=override\nUNSET\nLITERAL='${HOST}'\nMULTI='first\nsecond'\n" ++
            "ESCAPED=\"a\\tb\\\"c\\$HOST\"\nEMPTY_REF=$UNKNOWN\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "raw.env",
        .data = "RAW=\"${HOST}\" # kept  \n",
    });

    var loaded = try @import("../loading/root.zig").load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  job:
        \\    image: alpine
        \\    network_mode: none
        \\    env_file:
        \\      - "./${DEFAULTS}"
        \\      - path: absent.env
        \\        required: false
        \\      - override.env
        \\      - path: raw.env
        \\        format: raw
        \\    environment:
        \\      - CLEAR=
        \\      - REMOVE
    , .{
        .env_files = .{ .io = io, .dir = tmp.dir },
        .interpolation = .{ .variables = &.{
            .{ .name = "DEFAULTS", .value = "defaults.env" },
            .{ .name = "PORT", .value = "8080" },
        } },
    });
    defer loaded.deinit();

    // The executor uses the loaded snapshot even if a source changes before up().
    try tmp.dir.writeFile(io, .{ .sub_path = "override.env", .data = "MODE=changed\n" });

    try run(.up, loaded.value, .{}, &.{
        preflight[1],
        .{ .target = container_inspect, .status = .not_found },
        .{
            .target = "/v1.55/containers/create?name=demo-job-1",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"job-1\",\"Warnings\":[]}",
            .create = .{ .config = .{}, .env = &.{
                "CLEAR=",
                "EMPTY_REF=",
                "ESCAPED=a\tb\"c$HOST",
                "HOST=localhost",
                "LITERAL=${HOST}",
                "MODE=override",
                "MULTI=first\nsecond",
                "RAW=\"${HOST}\" # kept  ",
                "REMOVE",
                "UNSET",
                "URL=http://localhost:8080",
            } },
        },
        start,
    }, .{});
}

test "Compose build sends filtered context and starts the immutable built image" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "app", .default_dir);
    try tmp.dir.createDir(io, "app/docker", .default_dir);
    try tmp.dir.createDir(io, "app/ignored", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "app/docker/Devfile", .data = basic_dockerfile });
    const ignore = "ignored\n!ignored/keep.txt\n**/*.key\nsecr?t[0-9]\ndocker/Devfile\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "app/.dockerignore", .data = ignore });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/ignored/keep.txt", .data = "include" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/ignored/private.txt", .data = "exclude" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/private.key", .data = "exclude" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/docker/private.key", .data = "exclude" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/secrét1", .data = "exclude" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/payload.txt", .data = "runtime" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "outside the context" });

    var loaded = try @import("../loading/root.zig").load(allocator,
        \\name: demo
        \\services:
        \\  job:
        \\    image: app:dev
        \\    network_mode: none
        \\    build:
        \\      context: app
        \\      dockerfile: ./docker/Devfile
        \\      args: [MODE=a:b]
        \\      target: dev
        \\      no_cache: true
        \\      pull: false
    , .{});
    defer loaded.deinit();
    try run(.up, loaded.value, .{
        .image_pull = .always,
        .build = .{ .context_dir = tmp.dir },
    }, &.{
        .{
            .target = "/v1.55/build?version=1&dockerfile=docker%2FDevfile&nocache=true" ++
                "&pull=false&buildargs=%7B%22MODE%22%3A%22a%3Ab%22%7D&target=dev&t=app%3Adev",
            .method = .POST,
            .body = "{\"stream\":\"Successfully built image\\n\"}\n",
            .build_files = &.{
                .{ .path = "docker/Devfile", .content = basic_dockerfile },
                .{ .path = ".dockerignore", .content = ignore },
                .{ .path = "ignored/keep.txt", .content = "include" },
                .{ .path = "payload.txt", .content = "runtime" },
            },
        },
        .{ .target = "/v1.55/images/app%3Adev/json", .body = "{\"Id\":\"built-image-id\"}" },
        .{ .target = container_inspect, .status = .not_found },
        .{
            .target = "/v1.55/containers/create?name=demo-job-1",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"job-1\",\"Warnings\":[]}",
            .create = .{ .config = .{}, .image = "built-image-id", .network_mode = "none" },
        },
        start,
    }, .{});
}

test "Compose build failure retains daemon details without touching containers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Dockerfile", .data = basic_dockerfile });
    var loaded = try @import("../loading/root.zig").load(std.testing.allocator, short_build_source, .{});
    defer loaded.deinit();

    try run(.up, loaded.value, .{
        .container_replacement = .on_config_change,
        .build = .{ .context_dir = tmp.dir },
    }, &.{.{
        .target = default_build_request,
        .method = .POST,
        .body = "{\"errorDetail\":{\"message\":\"COPY failed: missing payload.txt\"}}\n",
        .build_files = &.{.{ .path = "Dockerfile", .content = basic_dockerfile }},
    }}, .{
        .failure = error.BuildFailed,
        .build_failure = .{ .service = "job", .message = "COPY failed: missing payload.txt" },
    });

    try run(.up, loaded.value, .{}, &.{}, .{
        .failure = error.MissingBuildContextDir,
        .build_failure = .{ .service = "job", .message = null },
    });
    try run(.up, loaded.value, .{
        .build = .{ .context_dir = tmp.dir, .max_context_bytes = 1023 },
    }, &.{}, .{
        .failure = error.BuildContextTooLarge,
        .build_failure = .{ .service = "job", .message = null },
    });
}

test "Compose build integration runs a locally built image and reuses an unchanged build" {
    if (!@import("test_options").docker_integration) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const base = std.testing.environ.getAlloc(allocator, "DOCKERZ_TEST_IMAGE") catch |err|
        switch (err) {
            error.EnvironmentVariableMissing => return error.SkipZigTest,
            else => return err,
        };
    defer allocator.free(base);
    var client = try Client.init(allocator, io, .{});
    defer client.deinit();
    try client.connect();
    const inspected_base = try client.images().local().get(base, .{});
    inspected_base.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const name = try allocator.print("dockerz-build-{x}", .{std.mem.readInt(u64, &nonce, .little)});
    defer allocator.free(name);
    const tag = try allocator.print("{s}-app", .{name});
    defer allocator.free(tag);
    const dockerfile = try allocator.print(
        "FROM {s}\nLABEL io.dockerz.test={s}\nCOPY payload.txt /payload.txt\n",
        .{ base, name },
    );
    defer allocator.free(dockerfile);
    try tmp.dir.writeFile(io, .{ .sub_path = "Dockerfile", .data = dockerfile });
    try tmp.dir.writeFile(io, .{ .sub_path = "payload.txt", .data = "built locally\n" });

    var loaded = try @import("../loading/root.zig").load(allocator,
        \\services:
        \\  app:
        \\    build: .
        \\    network_mode: none
        \\    command: [sleep, "120"]
    , .{ .name = name });
    defer loaded.deinit();
    const executor: Executor = .{ .client = &client };
    const options: execution.Options = .{ .build = .{ .context_dir = tmp.dir } };
    defer {
        const removed = client.images().local().remove(tag, .{}) catch |err| blk: {
            if (err != error.NotFound) std.log.err("Failed to remove build test image: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (removed) |result| result.deinit();
    }
    defer {
        var down_report = executor.downProject(loaded.value, options);
        defer down_report.deinit();
        if (down_report.failure) |err| std.log.err("Failed to remove build test project: {s}", .{@errorName(err)});
    }

    var first = executor.up(loaded.value, options);
    defer first.deinit();
    if (first.failure) |err| {
        if (first.build_failure) |issue| {
            if (issue.message) |message| std.debug.print("Build failed: {s}\n", .{message});
        }
        return err;
    }
    const created = first.created_containers.items;
    try std.testing.expectEqual(@as(usize, 1), created.len);
    const id = created[0].value.Id;
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try client.containers().readFile(id, "/payload.txt", &output.writer, .{ .max_file_bytes = 1024 });
    try std.testing.expectEqualStrings("built locally\n", output.written());

    var second = executor.up(loaded.value, options);
    defer second.deinit();
    if (second.failure) |err| return err;
    const container_name = try allocator.print("{s}-app-1", .{name});
    defer allocator.free(container_name);
    const inspected = try client.containers().get(container_name);
    defer inspected.deinit();
    try std.testing.expectEqualStrings(id, inspected.value.Id.?);
    try std.testing.expectEqual(true, inspected.value.State.?.Running.?);
}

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

test "Compose depends_on rejects a programmatic cycle before contacting Docker" {
    const project: model.Project = .{
        .name = "demo",
        .services = &.{
            .{
                .name = "web",
                .image = "alpine",
                .networks = &.{.{ .network_index = 0 }},
                .depends_on = &.{.{ .service = "db" }},
            },
            .{
                .name = "db",
                .image = "alpine",
                .networks = &.{.{ .network_index = 0 }},
                .depends_on = &.{.{ .service = "web" }},
            },
        },
        .networks = shared_networks,
    };

    try run(.up, project, .{}, &.{}, .{ .failure = error.ServiceDependencyCycle });
}

const dependent_project: model.Project = .{
    .name = "demo",
    .networks = shared_networks,
    .services = &.{
        .{
            .name = "web",
            .image = "alpine",
            .networks = &.{.{ .network_index = 0 }},
            .depends_on = &.{.{ .service = "db" }},
        },
        .{ .name = "db", .image = "alpine", .networks = &.{.{ .network_index = 0 }} },
    },
};

fn dependencyCreate(comptime service: []const u8) Response {
    return .{
        .target = "/v1.55/containers/create?name=demo-" ++ service ++ "-1",
        .method = .POST,
        .status = .created,
        .body = "{\"Id\":\"" ++ service ++ "-1\",\"Warnings\":[]}",
    };
}

fn dependencyStart(comptime id: []const u8, status: std.http.Status) Response {
    return .{ .target = "/v1.55/containers/" ++ id ++ "/start", .method = .POST, .status = status };
}

fn dependencyCleanup(comptime id: []const u8) [2]Response {
    return .{
        .{ .target = "/v1.55/containers/" ++ id ++ "/stop", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/" ++ id, .method = .DELETE, .status = .no_content },
    };
}

fn modeCreate(comptime service: []const u8, wire_mode: []const u8, label: ?*[67]u8) Response {
    var response = dependencyCreate(service);
    response.create = .{ .config = .{}, .network_mode = wire_mode, .label = label };
    return response;
}

fn modeInspect(
    a: std.mem.Allocator,
    service: []const u8,
    id: []const u8,
    image: []const u8,
    hash: []const u8,
    mode: []const u8,
) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .Id = id,
        .Image = image,
        .Config = .{ .Labels = .{
            .@"io.dockerz.managed" = "true",
            .@"com.docker.compose.project" = "demo",
            .@"com.docker.compose.service" = service,
            .@"com.dockerz.config-hash" = hash,
        } },
        .HostConfig = .{ .NetworkMode = mode },
        .State = .{ .Running = true },
    }, .{});
}

test "network mode sends explicit built-ins without endpoint configuration and checks reuse" {
    const allocator = std.testing.allocator;
    const cases: []const model.NetworkMode = &.{ .bridge, .host, .none };
    for (cases) |mode| {
        const services = [_]model.Service{.{
            .name = "job",
            .image = "alpine",
            .networks = &.{},
            .network_mode = mode,
        }};
        const project: model.Project = .{ .name = "demo", .networks = &.{}, .services = &services };
        var label: [67]u8 = undefined;
        try run(.up, project, .{}, &.{
            preflight[1],
            .{ .target = container_inspect, .status = .not_found },
            modeCreate("job", @tagName(mode), &label),
            start,
        }, .{});
        const current = try modeInspect(allocator, "job", "job-1", "image-1", &label, @tagName(mode));
        defer allocator.free(current);
        try run(.up, project, .{}, &.{
            preflight[1],
            .{ .target = container_inspect, .body = current },
            start,
        }, .{});
        const drift = try modeInspect(allocator, "job", "job-1", "image-1", &label, "wrong");
        defer allocator.free(drift);
        try run(.up, project, .{}, &.{
            preflight[1],
            .{ .target = container_inspect, .body = drift },
        }, .{ .failure = error.ConfigurationChanged });
    }
}

test "network mode resolves external names before pulling or mutating and detects ID drift" {
    const project: model.Project = .{
        .name = "demo",
        .networks = &.{},
        .services = &.{.{
            .name = "job",
            .image = "alpine",
            .networks = &.{},
            .network_mode = .{ .container = "external-donor" },
        }},
    };
    const donor_inspect = "/v1.55/containers/external-donor/json";
    try run(.up, project, .{ .image_pull = .always }, &.{
        .{ .target = donor_inspect, .status = .not_found },
    }, .{ .failure = error.ExternalContainerNotFound });
    try run(.up, project, .{ .image_pull = .always }, &.{
        .{ .target = donor_inspect, .body = "{\"Id\":\"external-id\",\"State\":{\"Running\":false}}" },
    }, .{ .failure = error.ExternalContainerNotRunning });

    var label: [67]u8 = undefined;
    try run(.up, project, .{}, &.{
        .{ .target = donor_inspect, .body = "{\"Id\":\"external-id\",\"State\":{\"Running\":true}}" },
        preflight[1],
        .{ .target = container_inspect, .status = .not_found },
        modeCreate("job", "container:external-id", &label),
        start,
    }, .{});

    const allocator = std.testing.allocator;
    const current = try modeInspect(allocator, "job", "job-1", "image-1", &label, "container:external-id");
    defer allocator.free(current);
    try run(.up, project, .{}, &.{
        .{ .target = donor_inspect, .body = "{\"Id\":\"updated-id\",\"State\":{\"Running\":true}}" },
        preflight[1],
        .{ .target = container_inspect, .body = current },
    }, .{ .failure = error.ConfigurationChanged });
}

test "network mode binds service chains to current IDs and replaces or rolls back in order" {
    const project: model.Project = .{
        .name = "demo",
        .networks = &.{},
        .services = &.{
            .{ .name = "web", .image = "alpine", .networks = &.{}, .network_mode = .{ .service = "sidecar" } },
            .{ .name = "sidecar", .image = "alpine", .networks = &.{}, .network_mode = .{ .service = "db" } },
            .{ .name = "db", .image = "alpine", .networks = &.{}, .network_mode = .bridge },
        },
    };
    const db = "/v1.55/containers/demo-db-1";
    const sidecar = "/v1.55/containers/demo-sidecar-1";
    const web = "/v1.55/containers/demo-web-1";
    var db_label: [67]u8 = undefined;
    var sidecar_label: [67]u8 = undefined;
    var web_label: [67]u8 = undefined;
    const started = [_]Response{
        dependencyStart("db-1", .no_content),
        dependencyStart("sidecar-1", .no_content),
        dependencyStart("web-1", .no_content),
    };
    try run(.up, project, .{}, &([_]Response{
        preflight[1],
        .{ .target = db ++ "/json", .status = .not_found },
        .{ .target = sidecar ++ "/json", .status = .not_found },
        .{ .target = web ++ "/json", .status = .not_found },
        modeCreate("db", "bridge", &db_label),
        modeCreate("sidecar", "container:db-1", &sidecar_label),
        modeCreate("web", "container:sidecar-1", &web_label),
    } ++ started), .{});

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const same_db = try modeInspect(a, "db", "db-1", "image-1", &db_label, "bridge");
    const same_sidecar = try modeInspect(a, "sidecar", "sidecar-1", "image-1", &sidecar_label, "container:db-1");
    const same_web = try modeInspect(a, "web", "web-1", "image-1", &web_label, "container:sidecar-1");
    try run(.up, project, .{}, &([_]Response{
        preflight[1],
        .{ .target = db ++ "/json", .body = same_db },
        .{ .target = sidecar ++ "/json", .body = same_sidecar },
        .{ .target = web ++ "/json", .body = same_web },
    } ++ started), .{});

    const old_db = try modeInspect(a, "db", "old-db", "old-image", &db_label, "bridge");
    const old_sidecar = try modeInspect(a, "sidecar", "old-sidecar", "image-1", &sidecar_label, "container:old-db");
    const old_web = try modeInspect(a, "web", "old-web", "image-1", &web_label, "container:old-sidecar");
    var replace_db = dependencyReplace("db");
    replace_db[2] = modeCreate("db", "bridge", null);
    var replace_sidecar = dependencyReplace("sidecar");
    replace_sidecar[2] = modeCreate("sidecar", "container:db-1", null);
    var replace_web = dependencyReplace("web");
    replace_web[2] = modeCreate("web", "container:sidecar-1", null);
    const replace = [_]Response{
        preflight[1],
        .{ .target = db ++ "-dockerz-rollback/json", .status = .not_found },
        .{ .target = db ++ "/json", .body = old_db },
        .{ .target = sidecar ++ "-dockerz-rollback/json", .status = .not_found },
        .{ .target = sidecar ++ "/json", .body = old_sidecar },
        .{ .target = web ++ "-dockerz-rollback/json", .status = .not_found },
        .{ .target = web ++ "/json", .body = old_web },
    } ++ replace_db ++ replace_sidecar ++ replace_web;
    const options: execution.Options = .{ .container_replacement = .on_config_change };
    try run(.up, project, options, &(replace ++ started ++ [_]Response{
        dependencyCleanup("old-web")[1],
        dependencyCleanup("old-sidecar")[1],
        dependencyCleanup("old-db")[1],
    }), .{});
    try run(.up, project, options, &(replace ++ [_]Response{
        started[0],
        started[1],
        dependencyStart("web-1", .internal_server_error),
    } ++ dependencyCleanup("web-1") ++ dependencyCleanup("sidecar-1") ++
        dependencyCleanup("db-1") ++ [_]Response{
        dependencyRename("db", ""),
        dependencyStart("old-db", .no_content),
        dependencyRename("sidecar", ""),
        dependencyStart("old-sidecar", .no_content),
        dependencyRename("web", ""),
        dependencyStart("old-web", .no_content),
    }), .{ .failure = error.UnexpectedHttpStatus });
}

test "Compose external network uses an existing unlabeled network and never creates it" {
    var loaded = try @import("../loading/root.zig").load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  job:
        \\    image: alpine
        \\networks:
        \\  default:
        \\    external: true
        \\    name: shared
    , .{});
    defer loaded.deinit();

    try run(.up, loaded.value, .{}, &(preflight ++ [_]Response{
        .{ .target = container_inspect, .status = .not_found },
        dependencyCreate("job"),
        start,
    }), .{});

    try run(.up, loaded.value, .{}, &.{.{
        .target = preflight[0].target,
        .status = .not_found,
    }}, .{ .failure = error.ExternalNetworkNotFound });
}

test "Compose depends_on from YAML creates and starts dependencies first and blocks on failure" {
    var loaded = try @import("../loading/root.zig").load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  web:
        \\    image: alpine
        \\    depends_on:
        \\      db:
        \\        condition: service_started
        \\  db:
        \\    image: alpine
    , .{});
    defer loaded.deinit();
    const prepare = [_]Response{
        .{ .target = "/v1.55/networks/demo_default", .status = .not_found },
        preflight[1],
        .{ .target = "/v1.55/containers/demo-db-1/json", .status = .not_found },
        .{ .target = "/v1.55/containers/demo-web-1/json", .status = .not_found },
        .{
            .target = "/v1.55/networks/create",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"net-1\",\"Warning\":\"\"}",
        },
        dependencyCreate("db"),
        dependencyCreate("web"),
    };

    try run(.up, loaded.value, .{}, &(prepare ++ [_]Response{
        dependencyStart("db-1", .no_content),
        dependencyStart("web-1", .no_content),
    }), .{});

    try run(.up, loaded.value, .{}, &(prepare ++ [_]Response{
        dependencyStart("db-1", .internal_server_error),
    } ++ dependencyCleanup("web-1") ++ dependencyCleanup("db-1") ++ [_]Response{
        .{ .target = "/v1.55/networks/net-1", .method = .DELETE, .status = .no_content },
    }), .{ .failure = error.UnexpectedHttpStatus });
}

const readiness_preflight = preflight ++ [_]Response{
    .{ .target = "/v1.55/containers/demo-db-1/json", .status = .not_found },
    .{ .target = "/v1.55/containers/demo-web-1/json", .status = .not_found },
};

fn dbState(body: []const u8) Response {
    return .{ .target = "/v1.55/containers/db-1/json", .body = body };
}

fn readinessProject(
    service_storage: *[2]model.Service,
    dependencies: []const model.Dependency,
) model.Project {
    service_storage.* = dependent_project.services[0..2].*;
    service_storage[0].depends_on = dependencies;
    var project = dependent_project;
    project.services = service_storage;
    return project;
}

test "Compose readiness sends the Docker healthcheck and waits through starting" {
    var loaded = try @import("../loading/root.zig").load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  web:
        \\    image: alpine
        \\    depends_on:
        \\      db:
        \\        condition: service_healthy
        \\  db:
        \\    image: alpine
        \\    healthcheck:
        \\      test: [CMD, test, -f, /ready]
        \\      interval: 1.5s
        \\      timeout: 500ms
        \\      retries: 4
        \\      start_period: 2s
        \\      start_interval: 100ms
        \\networks:
        \\  default:
        \\    name: shared
        \\    external: true
    , .{});
    defer loaded.deinit();

    var create = dependencyCreate("db");
    create.create = .{ .config = .{ .healthcheck = .{
        .Test = &.{ "CMD", "test", "-f", "/ready" },
        .Interval = 1_500_000_000,
        .Timeout = 500_000_000,
        .Retries = 4,
        .StartPeriod = 2_000_000_000,
        .StartInterval = 100_000_000,
    } } };
    try run(.up, loaded.value, .{ .dependency_poll_interval = .fromMilliseconds(1) }, &(readiness_preflight ++ [_]Response{
        create,
        dependencyCreate("web"),
        dependencyStart("db-1", .no_content),
        dbState("{\"State\":{\"Running\":true,\"Health\":{\"Status\":\"starting\"}}}"),
        dbState("{\"State\":{\"Running\":true,\"Health\":{\"Status\":\"healthy\"}}}"),
        dependencyStart("web-1", .no_content),
    }), .{});
}

const readiness_started = readiness_preflight ++ [_]Response{
    dependencyCreate("db"),
    dependencyCreate("web"),
    dependencyStart("db-1", .no_content),
};
const readiness_cleanup = dependencyCleanup("web-1") ++ dependencyCleanup("db-1");

fn dependencyFailure(err: anyerror) Expected {
    return .{
        .failure = err,
        .dependency_failure = .{ .service = "web", .dependency = "db", .err = err },
    };
}

test "Compose readiness reports failed health and completion without starting dependents" {
    for ([_]struct { condition: model.Dependency.Condition, body: []const u8, err: anyerror }{
        .{
            .condition = .service_healthy,
            .body = "{\"State\":{\"Running\":true,\"Health\":{\"Status\":\"unhealthy\"}}}",
            .err = error.DependencyUnhealthy,
        },
        .{
            .condition = .service_healthy,
            .body = "{\"State\":{\"Running\":true}}",
            .err = error.DependencyHasNoHealthcheck,
        },
        .{
            .condition = .service_healthy,
            .body = "{\"State\":{\"Running\":false,\"Status\":\"exited\",\"ExitCode\":0}}",
            .err = error.DependencyExited,
        },
        .{
            .condition = .service_completed_successfully,
            .body = "{\"State\":{\"Running\":false,\"Status\":\"exited\",\"ExitCode\":2}}",
            .err = error.DependencyFailed,
        },
    }) |case| {
        var services: [2]model.Service = undefined;
        const project = readinessProject(&services, &.{.{
            .service = "db",
            .condition = case.condition,
        }});
        const responses = readiness_started ++ [_]Response{dbState(case.body)} ++ readiness_cleanup;
        try run(.up, project, .{}, &responses, dependencyFailure(case.err));
    }
}

test "Compose readiness starts a dependent only after its job exits successfully" {
    var services: [2]model.Service = undefined;
    const project = readinessProject(&services, &.{.{
        .service = "db",
        .condition = .service_completed_successfully,
    }});
    try run(.up, project, .{ .dependency_poll_interval = .fromMilliseconds(1) }, &(readiness_started ++ [_]Response{
        dbState("{\"State\":{\"Running\":true,\"Status\":\"running\",\"ExitCode\":0}}"),
        dbState("{\"State\":{\"Running\":true,\"Restarting\":true,\"ExitCode\":1}}"),
        dbState("{\"State\":{\"Running\":false,\"Status\":\"created\",\"ExitCode\":0}}"),
        dbState("{\"State\":{\"Running\":false,\"Status\":\"exited\",\"ExitCode\":0}}"),
        dependencyStart("web-1", .no_content),
    }), .{});
}

test "Compose readiness enforces its deadline while polling or waiting on the daemon" {
    var services: [2]model.Service = undefined;
    const project = readinessProject(&services, &.{.{
        .service = "db",
        .condition = .service_healthy,
    }});
    const options: execution.Options = .{
        .dependency_timeout = .fromMilliseconds(100),
        .dependency_poll_interval = .fromSeconds(1),
    };
    const probes = [_]Response{
        dbState("{\"State\":{\"Running\":true,\"Health\":{\"Status\":\"starting\"}}}"),
        .{ .target = "/v1.55/containers/db-1/json", .delay = .fromMilliseconds(250) },
    };
    for (probes) |probe| {
        try run(.up, project, options, &(readiness_started ++ [_]Response{probe} ++ readiness_cleanup), dependencyFailure(error.DependencyReadinessTimeout));
    }
}

test "Compose readiness warns for missing or unhealthy optional dependencies" {
    var services: [2]model.Service = undefined;
    const project = readinessProject(&services, &.{
        .{ .service = "absent", .required = false },
        .{ .service = "db", .condition = .service_healthy, .required = false },
    });
    try run(.up, project, .{}, &(readiness_started ++ [_]Response{
        dbState("{\"State\":{\"Running\":true,\"Health\":{\"Status\":\"unhealthy\"}}}"),
        dependencyStart("web-1", .no_content),
    }), .{ .dependency_warnings = &.{
        .{ .service = "web", .dependency = "absent", .err = error.DependencyMissing },
        .{ .service = "web", .dependency = "db", .err = error.DependencyUnhealthy },
    } });
}

test "Compose healthcheck drift requires opt-in replacement and start_interval needs API 1.44" {
    const allocator = std.testing.allocator;
    const label = try createContainer(.{}, .{});
    const body = try inspectJob(allocator, &label, null);
    defer allocator.free(body);
    const project: model.Project = .{
        .name = "demo",
        .networks = shared_networks,
        .services = &.{.{
            .name = "job",
            .image = "alpine",
            .networks = &.{.{ .network_index = 0 }},
            .healthcheck = .{ .start_interval_ns = 1_000_000, .test_command = &.{"NONE"} },
        }},
    };
    try run(.up, project, .{}, &(preflight ++ [_]Response{
        .{ .target = container_inspect, .body = body },
    }), .{ .failure = error.ConfigurationChanged });

    var client = try Client.init(allocator, std.testing.io, .{
        .transport = .{ .unix = "/dev/null/dockerz.sock" },
        .api_version = .{ .exact = .{ .major = 1, .minor = 43 } },
    });
    defer client.deinit();
    const executor: Executor = .{ .client = &client };
    var report = executor.up(project, .{});
    defer report.deinit();
    try std.testing.expectEqual(
        @as(?anyerror, error.HealthcheckStartIntervalUnsupported),
        report.failure,
    );
}

fn dependencyReplacementInspect(comptime service: []const u8) [2]Response {
    const target = "/v1.55/containers/demo-" ++ service;
    return .{
        .{ .target = target ++ "-1-dockerz-rollback/json", .status = .not_found },
        .{ .target = target ++ "-1/json", .body = "{\"Id\":\"old-" ++ service ++ "\",\"Image\":\"old-image\",\"State\":{\"Running\":true}," ++
            "\"Config\":{\"Labels\":{\"io.dockerz.managed\":\"true\"," ++
            "\"com.docker.compose.project\":\"demo\",\"com.docker.compose.service\":\"" ++
            service ++ "\"}}}" },
    };
}

fn dependencyRename(comptime service: []const u8, comptime suffix: []const u8) Response {
    return .{
        .target = "/v1.55/containers/old-" ++ service ++ "/rename?name=demo-" ++ service ++ "-1" ++ suffix,
        .method = .POST,
        .status = .no_content,
    };
}

fn dependencyReplace(comptime service: []const u8) [3]Response {
    return .{
        .{
            .target = "/v1.55/containers/old-" ++ service ++ "/stop",
            .method = .POST,
            .status = .no_content,
        },
        dependencyRename(service, "-dockerz-rollback"),
        dependencyCreate(service),
    };
}

test "Compose depends_on reuses a container when only its dependencies change" {
    const allocator = std.testing.allocator;
    const label = try createContainer(.{}, .{});
    const body = try inspectJob(allocator, &label, null);
    defer allocator.free(body);

    var services = [2]model.Service{
        dependent_project.services[0],
        dependent_project.services[1],
    };
    services[0].name = "job";
    var project = dependent_project;
    project.services = &services;

    const responses = preflight ++ [_]Response{
        .{ .target = "/v1.55/containers/demo-db-1/json", .status = .not_found },
        .{ .target = container_inspect, .body = body },
        dependencyCreate("db"),
        dependencyStart("db-1", .no_content),
        start,
    };
    try run(.up, project, .{}, &responses, .{});
}

test "Compose depends_on restarts a reused dependent only after an explicit replacement" {
    const allocator = std.testing.allocator;
    const label = try createContainer(.{}, .{});
    const body = try inspectJob(allocator, &label, null);
    defer allocator.free(body);
    var services: [2]model.Service = undefined;
    const project = readinessProject(&services, &.{.{ .service = "db", .restart = true }});
    services[0].name = "job";
    const job_backup: Response = .{
        .target = "/v1.55/containers/demo-job-1-dockerz-rollback/json",
        .status = .not_found,
    };
    const inspect_job: Response = .{ .target = container_inspect, .body = body };
    const options: execution.Options = .{ .container_replacement = .on_config_change };

    try run(.up, project, options, &(preflight ++ dependencyReplacementInspect("db") ++
        [_]Response{ job_backup, inspect_job } ++ dependencyReplace("db") ++ [_]Response{
        dependencyStart("db-1", .no_content),
        .{ .target = "/v1.55/containers/job-1/restart", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old-db", .method = .DELETE, .status = .no_content },
    }), .{});

    try run(.up, project, options, &(preflight ++ [_]Response{
        .{ .target = "/v1.55/containers/demo-db-1-dockerz-rollback/json", .status = .not_found },
        .{ .target = "/v1.55/containers/demo-db-1/json", .status = .not_found },
        job_backup,
        inspect_job,
        dependencyCreate("db"),
        dependencyStart("db-1", .no_content),
        start,
    }), .{});
}

test "Compose readiness preserves replacement backups until a required probe passes" {
    var services: [2]model.Service = undefined;
    const project = readinessProject(&services, &.{.{
        .service = "db",
        .condition = .service_healthy,
    }});
    const responses = preflight ++
        dependencyReplacementInspect("db") ++ dependencyReplacementInspect("web") ++
        dependencyReplace("db") ++ dependencyReplace("web") ++ [_]Response{
        dependencyStart("db-1", .no_content),
        dbState("{\"State\":{\"Running\":true,\"Health\":{\"Status\":\"unhealthy\"}}}"),
    } ++ readiness_cleanup ++ [_]Response{
        dependencyRename("db", ""),
        dependencyStart("old-db", .no_content),
        dependencyRename("web", ""),
        dependencyStart("old-web", .no_content),
    };
    try run(.up, project, .{ .container_replacement = .on_config_change }, &responses, dependencyFailure(error.DependencyUnhealthy));
}

test "Compose depends_on restores original dependencies before their dependents" {
    const responses = preflight ++
        dependencyReplacementInspect("db") ++ dependencyReplacementInspect("web") ++
        dependencyReplace("db") ++ dependencyReplace("web") ++ [_]Response{
        dependencyStart("db-1", .no_content),
        dependencyStart("web-1", .internal_server_error),
    } ++ dependencyCleanup("web-1") ++ dependencyCleanup("db-1") ++ [_]Response{
        dependencyRename("db", ""),
        dependencyStart("old-db", .no_content),
        dependencyRename("web", ""),
        dependencyStart("old-web", .no_content),
    };
    try run(.up, dependent_project, .{ .container_replacement = .on_config_change }, &responses, .{
        .failure = error.UnexpectedHttpStatus,
    });
}

test "Compose replacement keeps the old container until the new start succeeds" {
    const project: model.Project = .{
        .name = "demo",
        .services = &.{.{
            .name = "job",
            .image = "alpine",
            .networks = &.{.{ .network_index = 0 }},
        }},
        .networks = shared_networks,
    };
    const prepare = preflight ++ [_]Response{
        .{ .target = "/v1.55/containers/demo-job-1-dockerz-rollback/json", .status = .not_found },
        .{
            .target = container_inspect,
            .body =
            \\{"Id":"old","Image":"old-image","State":{"Running":true},"Config":{"Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"job"}}}
            ,
        },
        .{ .target = "/v1.55/containers/old/stop", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/rename?name=demo-job-1-dockerz-rollback", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/create?name=demo-job-1", .method = .POST, .status = .created, .body = "{\"Id\":\"job-1\",\"Warnings\":[]}" },
    };

    try run(.up, project, .{ .container_replacement = .on_config_change }, &(prepare ++ [_]Response{
        start,
        .{ .target = "/v1.55/containers/old", .method = .DELETE, .status = .no_content },
    }), .{});

    var failed_start = start;
    failed_start.status = .internal_server_error;
    try run(.up, project, .{ .container_replacement = .on_config_change }, &(prepare ++ [_]Response{
        failed_start,
        .{ .target = "/v1.55/containers/job-1/stop", .method = .POST, .status = .not_modified },
        .{ .target = "/v1.55/containers/job-1", .method = .DELETE, .status = .no_content },
        .{ .target = "/v1.55/containers/old/rename?name=demo-job-1", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/start", .method = .POST, .status = .no_content },
    }), .{ .failure = error.UnexpectedHttpStatus });

    const recovery: []const @import("report.zig").ReplacementRecovery = &.{
        .{ .container_name = "demo-job-1", .backup_id = "old" },
    };
    try run(.up, project, .{ .container_replacement = .on_config_change }, &(preflight ++ [_]Response{
        .{ .target = "/v1.55/containers/demo-job-1-dockerz-rollback/json", .body = "{\"Id\":\"old\"}" },
    }), .{ .failure = error.ContainerBackupNameCollision, .recovery = recovery });

    var failed_rename = prepare[5];
    failed_rename.status = .internal_server_error;
    try run(.up, project, .{ .container_replacement = .on_config_change }, &(prepare[0..5].* ++ [_]Response{
        failed_rename,
        .{
            .target = "/v1.55/containers/old/json",
            .body = "{\"Id\":\"old\",\"Name\":\"/demo-job-1-dockerz-rollback\",\"State\":{\"Running\":false}}",
        },
        .{ .target = "/v1.55/containers/old/rename?name=demo-job-1", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/start", .method = .POST, .status = .no_content },
    }), .{ .failure = error.UnexpectedHttpStatus });

    var failed_create = prepare[6];
    failed_create.status = .internal_server_error;
    try run(.up, project, .{ .container_replacement = .on_config_change }, &(prepare[0..6].* ++ [_]Response{
        failed_create,
        .{ .target = container_inspect, .body = "{\"Id\":\"unconfirmed\"}" },
    }), .{
        .failure = error.UnexpectedHttpStatus,
        .cleanup = &.{.{
            .kind = .container,
            .id = "old",
            .operation = .inspect,
            .err = error.ContainerReplacementUncertain,
        }},
        .recovery = recovery,
    });

    try run(.up, project, .{ .container_replacement = .on_config_change }, &(prepare ++ [_]Response{
        start,
        .{ .target = "/v1.55/containers/old", .method = .DELETE, .status = .internal_server_error },
    }), .{
        .failure = error.UnexpectedHttpStatus,
        .cleanup = &.{.{
            .kind = .container,
            .id = "old",
            .operation = .remove,
            .err = error.UnexpectedHttpStatus,
        }},
        .recovery = recovery,
    });
}

test "Compose image refresh reuses the same ID and replaces only when enabled" {
    const allocator = std.testing.allocator;
    const label = try createContainer(.{}, .{});
    const body = try inspectJob(allocator, &label, null);
    defer allocator.free(body);

    const project: model.Project = .{
        .name = "demo",
        .services = &.{.{ .name = "job", .image = "alpine", .networks = &.{.{ .network_index = 0 }} }},
        .networks = shared_networks,
    };

    try run(.up, project, .{ .image_pull = .always }, &.{
        preflight[0],
        pull_alpine,
        preflight[1],
        .{ .target = container_inspect, .body = body },
        start,
    }, .{});

    const updated: Response = .{ .target = preflight[1].target, .body = "{\"Id\":\"image-2\"}" };
    try run(.up, project, .{ .image_pull = .always }, &.{
        preflight[0],
        pull_alpine,
        updated,
        .{ .target = container_inspect, .body = body },
    }, .{ .failure = error.ConfigurationChanged });

    try run(.up, project, .{ .image_pull = .always, .container_replacement = .on_config_change }, &.{
        preflight[0],
        pull_alpine,
        updated,
        .{ .target = "/v1.55/containers/demo-job-1-dockerz-rollback/json", .status = .not_found },
        .{ .target = container_inspect, .body =
        \\{"Id":"old","Image":"image-1","State":{"Running":true},"Config":{"Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"job"}}}
        },
        .{ .target = "/v1.55/containers/old/stop", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/rename?name=demo-job-1-dockerz-rollback", .method = .POST, .status = .no_content },
        .{
            .target = "/v1.55/containers/create?name=demo-job-1",
            .method = .POST,
            .status = .created,
            .body = "{\"Id\":\"job-1\",\"Warnings\":[]}",
            .create = .{ .config = .{}, .image = "image-2" },
        },
        start,
        .{ .target = "/v1.55/containers/old", .method = .DELETE, .status = .no_content },
    }, .{});
}

test "Compose image refresh aborts before stopping an earlier changed service" {
    const project: model.Project = .{
        .name = "demo",
        .services = &.{
            .{ .name = "job", .image = "alpine", .networks = &.{.{ .network_index = 0 }} },
            .{ .name = "later", .image = "busybox", .networks = &.{.{ .network_index = 0 }} },
        },
        .networks = shared_networks,
    };
    const prepare = [_]Response{
        preflight[0],
        pull_alpine,
        .{ .target = preflight[1].target, .body = "{\"Id\":\"image-2\"}" },
        .{ .target = "/v1.55/containers/demo-job-1-dockerz-rollback/json", .status = .not_found },
        .{ .target = container_inspect, .body =
        \\{"Id":"old","Image":"image-1","State":{"Running":true},"Config":{"Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"job"}}}
        },
    };
    const options: execution.Options = .{ .image_pull = .always, .container_replacement = .on_config_change };
    const later_pull = "/v1.55/images/create?fromImage=busybox&tag=latest";
    try run(.up, project, options, &(prepare ++ [_]Response{
        .{ .target = later_pull, .method = .POST, .status = .internal_server_error },
    }), .{ .failure = error.UnexpectedHttpStatus });
    try run(.up, project, options, &(prepare ++ [_]Response{
        .{ .target = later_pull, .method = .POST, .body = "{\"error\":\"pull failed\"}\n" },
    }), .{ .failure = error.RegistryOperationFailed });
    try run(.up, project, options, &(prepare ++ [_]Response{
        .{ .target = later_pull, .method = .POST, .body = pull_alpine.body },
        .{ .target = "/v1.55/images/busybox/json", .status = .not_found },
    }), .{ .failure = error.NotFound });
}

test "Compose replacement restores an earlier service when a later start fails" {
    const project: model.Project = .{
        .name = "demo",
        .services = &.{
            .{ .name = "job", .image = "alpine", .networks = &.{.{ .network_index = 0 }} },
            .{ .name = "later", .image = "alpine", .networks = &.{.{ .network_index = 0 }} },
        },
        .networks = shared_networks,
    };

    try run(.up, project, .{ .image_pull = .always, .container_replacement = .on_config_change }, &([_]Response{
        preflight[0],
        pull_alpine,
        preflight[1],
        .{ .target = "/v1.55/containers/demo-job-1-dockerz-rollback/json", .status = .not_found },
        .{
            .target = container_inspect,
            .body =
            \\{"Id":"old","Image":"old-image","State":{"Running":true},"Config":{"Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"job"}}}
            ,
        },
        .{ .target = "/v1.55/containers/demo-later-1-dockerz-rollback/json", .status = .not_found },
        .{ .target = "/v1.55/containers/demo-later-1/json", .status = .not_found },
        .{ .target = "/v1.55/containers/old/stop", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/rename?name=demo-job-1-dockerz-rollback", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/create?name=demo-job-1", .method = .POST, .status = .created, .body = "{\"Id\":\"job-1\",\"Warnings\":[]}" },
        .{ .target = "/v1.55/containers/create?name=demo-later-1", .method = .POST, .status = .created, .body = "{\"Id\":\"later-1\",\"Warnings\":[]}" },
        start,
        .{ .target = "/v1.55/containers/later-1/start", .method = .POST, .status = .internal_server_error },
        .{ .target = "/v1.55/containers/later-1/stop", .method = .POST, .status = .not_modified },
        .{ .target = "/v1.55/containers/later-1", .method = .DELETE, .status = .no_content },
        .{ .target = "/v1.55/containers/job-1/stop", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/job-1", .method = .DELETE, .status = .no_content },
        .{ .target = "/v1.55/containers/old/rename?name=demo-job-1", .method = .POST, .status = .no_content },
        .{ .target = "/v1.55/containers/old/start", .method = .POST, .status = .no_content },
    }), .{ .failure = error.UnexpectedHttpStatus });
}

test "Compose replacement integration rebinds a published port and preserves named volume data" {
    if (!@import("test_options").docker_integration) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var name_buffer: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "dockerz-replace-{x}", .{std.mem.readInt(u64, &nonce, .little)});
    const port = port: {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);
        break :port listener.socket.address.getPort();
    };
    var port_buffer: [5]u8 = undefined;
    const port_text = try std.fmt.bufPrint(&port_buffer, "{d}", .{port});
    const compose = @import("../root.zig");
    const source =
        \\services:
        \\  job:
        \\    image: "alpine:${TAG}"
        \\    command:
        \\      - sleep
        \\      - "120"
        \\    ports:
        \\      - "127.0.0.1:${PORT}:8080"
        \\    volumes:
        \\      - "data:/data"
        \\volumes:
        \\  data:
    ;

    var first = try compose.load(allocator, source, .{
        .name = name,
        .interpolation = .{ .variables = &.{
            .{ .name = "TAG", .value = "3.21" },
            .{ .name = "PORT", .value = port_text },
        } },
    });
    defer first.deinit();
    var second = try compose.load(allocator, source, .{
        .name = name,
        .interpolation = .{ .variables = &.{
            .{ .name = "TAG", .value = "3.22" },
            .{ .name = "PORT", .value = port_text },
        } },
    });
    defer second.deinit();

    var client = try Client.init(allocator, io, .{});
    defer client.deinit();
    try client.connect();
    const executor: Executor = .{ .client = &client };
    errdefer {
        var cleanup = executor.downWithVolumes(first.value, .{});
        defer cleanup.deinit();
        if (cleanup.failure) |err| std.log.err("Failed to clean up project {s}: {s}", .{ name, @errorName(err) });
    }

    var original = executor.up(first.value, .{});
    defer original.deinit();
    if (original.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), original.created_containers.items.len);
    const old_id = original.created_containers.items[0].value.Id;
    try std.testing.expectEqual(0, try client.containers().exec(old_id, .{
        .command = &.{ "/bin/sh", "-c", "printf persisted >/data/proof" },
    }, .{}));

    var replacement = executor.up(second.value, .{ .container_replacement = .on_config_change });
    defer replacement.deinit();
    if (replacement.failure) |err| return err;
    try std.testing.expectEqual(@as(usize, 1), replacement.created_containers.items.len);
    const new_id = replacement.created_containers.items[0].value.Id;
    try std.testing.expect(!std.mem.eql(u8, old_id, new_id));
    try std.testing.expectError(error.NotFound, client.containers().get(old_id));

    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    try std.testing.expectEqual(0, try client.containers().exec(new_id, .{
        .command = &.{ "cat", "/data/proof" },
    }, .{ .stdout = &output.writer }));
    try std.testing.expectEqualStrings("persisted", output.written());

    var cleanup = executor.downWithVolumes(second.value, .{});
    defer cleanup.deinit();
    if (cleanup.failure) |err| return err;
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

const runtime_source =
    \\name: demo
    \\services:
    \\  job:
    \\    image: alpine
    \\    entrypoint: '/bin/tool --flag "two words"'
    \\    command: [run]
    \\    working_dir: /work
    \\    user: "1000:1001"
    \\    hostname: task
    \\    domainname: example.test
    \\    tty: true
    \\    stdin_open: true
    \\    stop_signal: SIGQUIT
    \\    stop_grace_period: 1m2.5s
    \\    init: false
    \\    labels:
    \\      team: ops
    \\      role: worker
    \\    extra_hosts:
    \\      - "v6=[::1]"
    \\      - "local:host-gateway"
    \\    dns: [1.1.1.1, 8.8.8.8]
    \\    expose: [65534-65535/udp, 80, 90/sctp, 80/tcp]
    \\    ports:
    \\      - "8080:80"
    \\    deploy:
    \\      resources:
    \\        limits:
    \\          cpus: "1.25"
    \\          memory: 1.5GiB
    \\          pids: 32
    \\        reservations:
    \\          memory: 256m
    \\    shm_size: 128MB
    \\    privileged: false
    \\    cap_add: [NET_BIND_SERVICE]
    \\    cap_drop: [ALL]
    \\    read_only: true
    \\    sysctls:
    \\      - net.ipv4.ip_unprivileged_port_start=80
    \\    ulimits:
    \\      nofile:
    \\        soft: 1024
    \\        hard: 2048
    \\      core: -1
    \\networks:
    \\  default:
    \\    name: shared
    \\    external: true
;

test "Compose service runtime writes Docker config, reuses equivalent input and rejects drift" {
    const allocator = std.testing.allocator;
    var loaded = try @import("../loading/root.zig").load(allocator, runtime_source, .{});
    defer loaded.deinit();
    var hash: [67]u8 = undefined;
    var create = dependencyCreate("job");
    create.runtime_create = .{
        .hash = &hash,
        .expected_json =
        \\{
        \\  "Image": "image-1", "Entrypoint": ["/bin/tool","--flag","two words"], "Cmd":["run"],
        \\  "WorkingDir":"/work","User":"1000:1001","Hostname":"task","Domainname":"example.test",
        \\  "Tty":true, "OpenStdin":true, "StopSignal":"SIGQUIT","StopTimeout":62,
        \\  "Labels":{"role":"worker","team":"ops","io.dockerz.managed":"true"},
        \\  "ExposedPorts":{"80/tcp":{},"65534/udp":{},"65535/udp":{},"90/sctp":{}},
        \\  "HostConfig":{
        \\    "NetworkMode":"shared","PortBindings":{"80/tcp":[{"HostIp":"","HostPort":"8080"}],
        \\      "65534/udp":null,"65535/udp":null,"90/sctp":null},
        \\    "Init":false,"Privileged":false,"ReadonlyRootfs":true,
        \\    "ExtraHosts":["v6:::1","local:host-gateway"],"Dns":["1.1.1.1","8.8.8.8"],
        \\    "ShmSize":134217728,"NanoCpus":1250000000,"Memory":1610612736,
        \\    "MemoryReservation":268435456,"PidsLimit":32,
        \\    "CapAdd":["NET_BIND_SERVICE"],"CapDrop":["ALL"],
        \\    "Sysctls":{"net.ipv4.ip_unprivileged_port_start":"80"},
        \\    "Ulimits":[{"Name":"core","Soft":-1,"Hard":-1},{"Name":"nofile","Soft":1024,"Hard":2048}]
        \\  }
        \\}
        ,
    };
    const absent: Response = .{ .target = container_inspect, .status = .not_found };
    try run(.up, loaded.value, .{}, &(preflight ++ [_]Response{ absent, create, start }), .{});

    const body = try inspectJob(allocator, &hash, null);
    defer allocator.free(body);
    const inspect: Response = .{ .target = container_inspect, .body = body };
    var services = [1]model.Service{loaded.value.services[0]};
    const project: model.Project = .{
        .name = "demo",
        .networks = loaded.value.networks,
        .services = &services,
    };
    services[0].runtime.labels = &.{
        .{ .name = "role", .value = "worker" },
        .{ .name = "team", .value = "ops" },
    };
    services[0].runtime.expose = &.{
        .{ .first = 90, .last = 90, .protocol = .sctp },
        .{ .first = 80, .last = 80 },
        .{ .first = 65535, .last = 65535, .protocol = .udp },
        .{ .first = 65534, .last = 65534, .protocol = .udp },
    };
    try run(.up, project, .{}, &(preflight ++ [_]Response{ inspect, start }), .{});
    services[0].runtime.read_only = false;
    try run(.up, project, .{}, &(preflight ++ [_]Response{inspect}), .{
        .failure = error.ConfigurationChanged,
    });

    try run(.up, project, .{ .labels = .{ .managed = "team" } }, &.{}, .{
        .failure = error.ReservedServiceLabel,
    });
}

test "Compose service runtime links use the target container name and order create and teardown" {
    const source =
        \\name: demo
        \\services:
        \\  job:
        \\    image: alpine
        \\    links: ["db:data"]
        \\    entrypoint: []
        \\    command: [sleep, "60"]
        \\    stop_grace_period: 0s
        \\  db:
        \\    image: alpine
        \\    container_name: custom-db
        \\    entrypoint: null
        \\networks:
        \\  default:
        \\    name: shared
        \\    external: true
    ;
    var loaded = try @import("../loading/root.zig").load(std.testing.allocator, source, .{});
    defer loaded.deinit();
    var receiver = dependencyCreate("job");
    receiver.runtime_create = .{ .expected_json =
        \\{"Entrypoint":[""],"Cmd":["sleep","60"],"StopTimeout":0,
        \\ "HostConfig":{"Links":["custom-db:data"]},
        \\ "NetworkingConfig":{"EndpointsConfig":{"shared":{"Links":["custom-db:data"]}}}}
    };
    var donor = dependencyCreate("db");
    donor.target = "/v1.55/containers/create?name=custom-db";
    donor.runtime_create = .{ .expected_json = "{\"Entrypoint\":null,\"StopTimeout\":null}" };
    try run(.up, loaded.value, .{}, &(preflight ++ [_]Response{
        .{ .target = "/v1.55/containers/custom-db/json", .status = .not_found },
        .{ .target = container_inspect, .status = .not_found },
        donor,
        receiver,
        dependencyStart("db-1", .no_content),
        start,
    }), .{});

    var inventory = down_preflight;
    inventory[0].body =
        \\[{"Id":"db-1","Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"db"}},
        \\ {"Id":"job-1","Labels":{"io.dockerz.managed":"true","com.docker.compose.project":"demo","com.docker.compose.service":"job"}}]
    ;
    try run(.down_project, loaded.value, .{}, &(inventory ++
        dependencyCleanup("job-1") ++ dependencyCleanup("db-1")), .{});
}

test "Compose service runtime integration resolves a scoped link and applies process settings" {
    if (!@import("test_options").docker_integration) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const image = std.testing.environ.getAlloc(allocator, "DOCKERZ_TEST_IMAGE") catch |err|
        switch (err) {
            error.EnvironmentVariableMissing => return error.SkipZigTest,
            else => return err,
        };
    defer allocator.free(image);
    var client = try Client.init(allocator, io, .{});
    defer client.deinit();
    try client.connect();
    const local_image = try client.images().local().get(image, .{});
    local_image.deinit();

    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const name = try allocator.print("dockerz-runtime-{x}", .{std.mem.readInt(u64, &nonce, .little)});
    defer allocator.free(name);
    var loaded = try @import("../loading/root.zig").load(allocator,
        \\services:
        \\  job:
        \\    image: "$IMAGE"
        \\    entrypoint: [/bin/sleep]
        \\    command: ["60"]
        \\    user: "65534:65534"
        \\    working_dir: /tmp
        \\    hostname: worker
        \\    extra_hosts:
        \\      fixture.test: 192.0.2.10
        \\    labels: [test.role=worker]
        \\    links: ["db:runtime-db"]
        \\    init: true
        \\    stop_signal: SIGTERM
        \\    stop_grace_period: 1s
        \\  db:
        \\    image: "$IMAGE"
        \\    entrypoint: [/bin/sleep]
        \\    command: ["60"]
        \\    stop_grace_period: 1s
    , .{ .name = name, .interpolation = .{ .variables = &.{.{ .name = "IMAGE", .value = image }} } });
    defer loaded.deinit();
    const executor: Executor = .{ .client = &client };
    defer {
        var down_report = executor.downProject(loaded.value, .{});
        defer down_report.deinit();
        if (down_report.failure) |err| std.log.err("Runtime project cleanup failed: {s}", .{@errorName(err)});
    }

    var report = executor.up(loaded.value, .{});
    defer report.deinit();
    if (report.failure) |err| return err;
    try std.testing.expectEqual(2, report.created_containers.items.len);
    const id = report.created_containers.items[1].value.Id;
    const status = try client.containers().get(id);
    defer status.deinit();
    const config = status.value.Config orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("worker", config.Hostname.?);
    try std.testing.expectEqualStrings("/tmp", config.WorkingDir.?);
    try std.testing.expectEqualStrings("65534:65534", config.User.?);
    try std.testing.expectEqualStrings("SIGTERM", config.StopSignal.?);
    try std.testing.expectEqual(@as(?i64, 1), config.StopTimeout);
    try std.testing.expectEqualStrings("worker", config.Labels.?.object.get("test.role").?.string);
    const command =
        "getent hosts runtime-db && grep -q '192\\.0\\.2\\.10.*fixture\\.test' /etc/hosts";
    const code = try client.containers().exec(id, .{ .command = &.{ "/bin/sh", "-ec", command } }, .{});
    try std.testing.expectEqual(0, code);
}

test "Compose service runtime rejects invalid values before daemon access" {
    const allocator = std.testing.allocator;
    const load = @import("../loading/root.zig").load;
    const prefix = "name: demo\nservices:\n  job:\n    image: alpine\n";
    for ([_]struct { suffix: []const u8, err: anyerror }{
        .{ .suffix = "    stop_grace_period: -1s\n", .err = error.InvalidStopGracePeriod },
        .{ .suffix = "    stop_grace_period: 2147483648s\n", .err = error.InvalidStopGracePeriod },
        .{ .suffix = "    shm_size: 9223372036854775808K\n", .err = error.InvalidByteSize },
        .{ .suffix = "    dns: invalid\n", .err = error.InvalidDnsServer },
        .{ .suffix = "    extra_hosts: [host=invalid]\n", .err = error.InvalidExtraHost },
        .{ .suffix = "    expose: [90-80]\n", .err = error.InvalidExposedPort },
        .{ .suffix = "    ulimits:\n      nofile:\n        soft: 9\n        hard: 8\n", .err = error.InvalidUlimit },
        .{ .suffix = "    labels: [com.docker.compose.service=other]\n", .err = error.ReservedServiceLabel },
        .{ .suffix = "    links: [missing]\n", .err = error.UnknownServiceLink },
        .{ .suffix = "    links: [job]\n", .err = error.SelfServiceDependency },
        .{ .suffix = "    links: [db]\n  db:\n    image: alpine\n    links: [job]\n", .err = error.ServiceDependencyCycle },
        .{ .suffix = "    links: [db]\n  db:\n    image: alpine\n    network_mode: none\n", .err = error.ServiceLinkWithoutCommonNetwork },
        .{ .suffix = "    deploy:\n      resources:\n        reservations:\n          cpus: '0.5'\n", .err = error.CpuReservationRequiresSwarm },
        .{ .suffix = "    deploy:\n      resources:\n        limits:\n          cpus: '1e100'\n", .err = error.InvalidCpuCount },
        .{ .suffix = "    deploy:\n      resources:\n        limits:\n          memory: 64m\n        reservations:\n          memory: 128m\n", .err = error.InvalidServiceResources },
    }) |case| {
        const input = try std.mem.concat(allocator, u8, &.{ prefix, case.suffix });
        defer allocator.free(input);
        try std.testing.expectError(case.err, load(allocator, input, .{}));
    }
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

fn discoveredContainer(
    comptime id: []const u8,
    comptime service: []const u8,
    comptime project: []const u8,
) []const u8 {
    return "{\"Id\":\"" ++ id ++ "\",\"Labels\":{\"io.dockerz.managed\":\"true\"," ++
        "\"com.docker.compose.project\":\"" ++ project ++ "\",\"com.docker.compose.service\":\"" ++
        service ++ "\"}}";
}

test "Compose depends_on tears down owned dependents first for project-aware operations" {
    const discovery = comptime [_]Response{
        .{
            .target = down_preflight[0].target,
            .body = "[" ++ discoveredContainer("db-1", "db", "demo") ++ "," ++
                discoveredContainer("foreign-1", "web", "other") ++ "," ++
                discoveredContainer("web-1", "web", "demo") ++ "," ++
                discoveredContainer("orphan-1", "orphan", "demo") ++ "]",
        },
        down_preflight[1],
    };
    var project = dependent_project;
    project.volumes = &.{data};

    const ordered = discovery ++ dependencyCleanup("orphan-1") ++
        dependencyCleanup("web-1") ++ dependencyCleanup("db-1");
    try run(.down_project, project, volume_options, &ordered, .{});
    try run(.down_with_volumes, project, volume_options, &(ordered ++ [_]Response{
        .{ .target = inspect_data, .status = .not_found },
    }), .{});
    try run(.down, project, volume_options, &(discovery ++ dependencyCleanup("db-1") ++
        dependencyCleanup("web-1") ++ dependencyCleanup("orphan-1")), .{});
}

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
