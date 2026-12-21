const std = @import("std");
const Client = @import("../client.zig").Client;
const models = @import("../generated/models.zig");
const writeEndpointTarget = @import("../http.zig").writeEndpointTarget;
const Endpoints = @import("endpoints.zig");
const docker_stream = @import("stream.zig");

pub const StreamFormat = docker_stream.Format;
pub const StreamOutput = docker_stream.Output;

pub const LogOptions = struct {
    follow: bool = false,
    timestamps: bool = false,
    /// Unix timestamps in seconds.
    since: ?i64 = null,
    until: ?i64 = null,
    /// Null requests all matching lines.
    tail: ?u32 = null,
    /// Null inspects the container's TTY setting before fetching logs.
    format: ?StreamFormat = null,
    /// Applies through receipt of the logs response headers, not the streamed body.
    timeout: std.Io.Timeout = .none,
};

pub const ListOptions = struct {
    all: ?bool = null,
    limit: ?u32 = null,
    filters: ?[]const u8 = null,
};

pub const CreateOptions = struct {
    name: ?[]const u8 = null,
};

pub const StartOptions = struct {
    detach_keys: ?[]const u8 = null,
};

pub const ExecOptions = struct {
    /// Argument vector, including the executable as the first entry.
    command: []const []const u8,
    /// Docker environment entries in NAME=value form.
    environment: ?[]const []const u8 = null,
    user: ?[]const u8 = null,
    working_dir: ?[]const u8 = null,
    /// Applies to each HTTP request; for exec start it covers only the response headers.
    timeout: std.Io.Timeout = .none,
};

pub const WaitCondition = enum {
    not_running,
    next_exit,
    removed,

    fn wireValue(self: WaitCondition) []const u8 {
        return switch (self) {
            .not_running => "not-running",
            .next_exit => "next-exit",
            .removed => "removed",
        };
    }
};

pub const WaitOptions = struct {
    condition: WaitCondition = .not_running,
    timeout: std.Io.Timeout = .none,
};

pub const StopOptions = struct {
    signal: ?[]const u8 = null,
    timeout_signal: ?i32 = null,

    // http client timeout
    timeout: std.Io.Timeout = .none,
};

pub const KillOptions = struct {
    signal: ?[]const u8 = null,
};

pub const RestartOptions = struct {
    signal: ?[]const u8 = null,
    timeout_seconds: ?i32 = null,

    /// HTTP deadline, independent of Docker's stop grace period.
    timeout: std.Io.Timeout = .none,
};

pub const RemoveOptions = struct {
    force: ?bool = null,
    volumes: ?bool = null,
    link: ?bool = null,
};

pub const PruneOptions = struct {
    labels: ?[]const []const u8 = null,
    exclude_labels: ?[]const []const u8 = null,
};

pub const PruneResponse = struct {
    ContainersDeleted: ?[]const []const u8 = null,
    SpaceReclaimed: ?i64 = null,
};

pub const ContainerCreateRequest = struct {
    config: models.ContainerConfig,
    host_config: ?models.HostConfig,
    networking_config: ?models.NetworkingConfig,

    pub fn jsonStringify(self: ContainerCreateRequest, json_string: *std.json.Stringify) !void {
        try json_string.beginObject();

        inline for (comptime std.meta.fieldNames(models.ContainerConfig)) |field_name| {
            if (@field(self.config, field_name)) |value| {
                try json_string.objectField(field_name);
                try json_string.write(value);
            }
        }

        if (self.host_config) |host| {
            try json_string.objectField("HostConfig");
            try json_string.write(host);
        }

        if (self.networking_config) |network| {
            try json_string.objectField("NetworkingConfig");
            try json_string.write(network);
        }

        try json_string.endObject();
    }
};

pub const Containers = struct {
    client: *Client,

    pub fn list(self: Containers, options: ListOptions) !std.json.Parsed([]const models.ContainerSummary) {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const writer = &target.writer;

        try writeEndpointTarget(
            &target.writer,
            Endpoints.List,
            .{},
            options,
        );

        return self.client.getJson([]const models.ContainerSummary, .{
            .target = writer.buffered(),
            .versioned = true,
        });
    }

    pub fn get(self: Containers, name_or_id: []const u8) !std.json.Parsed(models.ContainerInspectResponse) {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Get,
            .{std.fmt.alt(id, .formatEscaped)},
            .{},
        );

        return self.client.getJson(models.ContainerInspectResponse, .{
            .target = target.writer.buffered(),
            .versioned = true,
        });
    }

    pub fn create(self: Containers, request: ContainerCreateRequest, options: CreateOptions) !std.json.Parsed(models.ContainerCreateResponse) {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const writer = &target.writer;

        try writeEndpointTarget(
            writer,
            Endpoints.Create,
            .{},
            options,
        );

        const payload = try std.json.Stringify.valueAlloc(
            self.client.allocator,
            request,
            .{
                .emit_null_optional_fields = false,
            },
        );
        defer self.client.allocator.free(payload);

        return self.client.getJson(models.ContainerCreateResponse, .{
            .target = writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .created,
            .payload = payload,
            .content_type = "application/json",
        });
    }

    pub fn start(self: Containers, name_or_id: []const u8, options: StartOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Start,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );

        var resp = try self.client.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
            .additional_expected_status = .not_modified,
        });
        defer resp.deinit();
    }

    /// Streams logs to the supplied writers and requests only their corresponding channels.
    /// TTY output is merged and requires a stdout writer. When following, writers are
    /// flushed as bytes arrive; otherwise the caller is responsible for flushing.
    pub fn logs(
        self: Containers,
        name_or_id: []const u8,
        options: LogOptions,
        output: StreamOutput,
    ) !void {
        if (output.stdout == null and output.stderr == null) return error.NoLogOutput;

        const format = options.format orelse detect: {
            const inspected = try self.get(name_or_id);
            defer inspected.deinit();

            const config = inspected.value.Config orelse return error.InvalidContainerInspect;
            const tty = config.Tty orelse return error.InvalidContainerInspect;
            break :detect if (tty) StreamFormat.raw else StreamFormat.multiplexed;
        };
        if (format == .raw and output.stdout == null) return error.RawOutputRequiresStdout;

        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Logs,
            .{std.fmt.alt(id, .formatEscaped)},
            .{
                .stdout = output.stdout != null,
                .stderr = output.stderr != null,
                .follow = options.follow,
                .since = options.since,
                .until = options.until,
                .timestamps = options.timestamps,
                .tail = if (options.tail) |lines| @as(?u64, lines) else null,
            },
        );

        var response = try self.client.request(.{
            .target = target.writer.buffered(),
            .stream = true,
            .timeout = options.timeout,
        });
        defer response.deinit();

        try docker_stream.copy(&response, format, output, options.follow);
    }

    /// Runs a command without stdin or a TTY, flushing output as it arrives.
    /// Omit either writer to discard that channel. Nonzero exit codes are returned as values.
    pub fn exec(
        self: Containers,
        name_or_id: []const u8,
        options: ExecOptions,
        output: StreamOutput,
    ) !i64 {
        const allocator = self.client.allocator;
        var target: std.Io.Writer.Allocating = .init(allocator);
        defer target.deinit();

        const container_id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.ExecCreate,
            .{std.fmt.alt(container_id, .formatEscaped)},
            .{},
        );
        const created = create: {
            const payload = try std.json.Stringify.valueAlloc(allocator, .{
                .Cmd = options.command,
                .Env = options.environment,
                .User = options.user,
                .WorkingDir = options.working_dir,
                .AttachStdin = false,
                // With no attached streams, Docker can close the response before the command exits.
                .AttachStdout = true,
                .AttachStderr = true,
                .Tty = false,
            }, .{ .emit_null_optional_fields = false });
            defer allocator.free(payload);

            break :create try self.client.getJson(models.IDResponse, .{
                .target = target.writer.buffered(),
                .method = .post,
                .expected_status = .created,
                .content_type = "application/json",
                .payload = payload,
                .timeout = options.timeout,
            });
        };
        defer created.deinit();

        const exec_id: std.Uri.Component = .{ .raw = created.value.Id };
        target.clearRetainingCapacity();
        try writeEndpointTarget(
            &target.writer,
            Endpoints.ExecStart,
            .{std.fmt.alt(exec_id, .formatEscaped)},
            .{},
        );
        {
            var response = try self.client.request(.{
                .target = target.writer.buffered(),
                .method = .post,
                .content_type = "application/json",
                .payload = "{\"Detach\":false,\"Tty\":false}",
                .stream = true,
                .timeout = options.timeout,
            });
            defer response.deinit();

            // Non-TTY exec is framed even if Docker sends a raw-stream Content-Type.
            try docker_stream.copy(&response, .multiplexed, output, true);
        }

        target.clearRetainingCapacity();
        try writeEndpointTarget(
            &target.writer,
            Endpoints.ExecInspect,
            .{std.fmt.alt(exec_id, .formatEscaped)},
            .{},
        );
        const inspected = try self.client.getJson(struct {
            Running: bool,
            ExitCode: ?i64 = null,
        }, .{
            .target = target.writer.buffered(),
            .timeout = options.timeout,
        });
        defer inspected.deinit();

        if (inspected.value.Running) return error.ExecExitCodeUnavailable;
        return inspected.value.ExitCode orelse error.ExecExitCodeUnavailable;
    }

    /// The caller owns the parsed response. A nonzero StatusCode is not a Zig error.
    pub fn wait(
        self: Containers,
        name_or_id: []const u8,
        options: WaitOptions,
    ) !std.json.Parsed(models.ContainerWaitResponse) {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Wait,
            .{std.fmt.alt(id, .formatEscaped)},
            .{ .condition = options.condition.wireValue() },
        );

        return self.client.getJson(models.ContainerWaitResponse, .{
            .target = target.writer.buffered(),
            .method = .post,
            .timeout = options.timeout,
        });
    }

    pub fn stop(self: Containers, name_or_id: []const u8, options: StopOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Stop,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );

        var resp = try self.client.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
            .additional_expected_status = .not_modified,
            .timeout = options.timeout,
        });
        defer resp.deinit();
    }

    pub fn pause(self: Containers, name_or_id: []const u8) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Pause,
            .{std.fmt.alt(id, .formatEscaped)},
            .{},
        );

        var resp = try self.client.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn unpause(self: Containers, name_or_id: []const u8) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Unpause,
            .{std.fmt.alt(id, .formatEscaped)},
            .{},
        );

        var resp = try self.client.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn rename(self: Containers, name_or_id: []const u8, new_name: []const u8) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Rename,
            .{std.fmt.alt(id, .formatEscaped)},
            .{ .name = new_name },
        );

        var resp = try self.client.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn kill(self: Containers, name_or_id: []const u8, options: KillOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Kill,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );

        var resp = try self.client.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn restart(self: Containers, name_or_id: []const u8, options: RestartOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Restart,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );

        var resp = try self.client.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
            .timeout = options.timeout,
        });
        defer resp.deinit();
    }

    pub fn remove(self: Containers, name_or_id: []const u8, options: RemoveOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{
            .raw = name_or_id,
        };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Remove,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );

        var resp = try self.client.request(
            .{
                .target = target.writer.buffered(),
                .versioned = true,
                .method = .delete,
                .expected_status = .no_content,
            },
        );
        resp.deinit();
    }

    pub fn prune(self: Containers, options: PruneOptions) !std.json.Parsed(PruneResponse) {
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();

        const filters = try std.json.Stringify.valueAlloc(self.client.allocator, .{
            .label = options.labels,
            .@"label!" = options.exclude_labels,
        }, .{
            .emit_null_optional_fields = false,
        });
        defer self.client.allocator.free(filters);

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Prune,
            .{},
            .{ .filters = filters },
        );

        return self.client.getJson(PruneResponse, .{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .ok,
        });
    }
};

fn serveWaitTest(
    io: std.Io,
    listener: *std.Io.net.Server,
    target: []const u8,
    body: []const u8,
) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);

    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;
    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);
    var server = std.http.Server.init(&reader.interface, &writer.interface);
    var request = try server.receiveHead();
    try std.testing.expectEqual(std.http.Method.POST, request.head.method);
    try std.testing.expectEqualStrings(target, request.head.target);
    try request.respond(body, .{ .keep_alive = false });
}

test "container wait sends each condition and preserves exit status and daemon error" {
    const io = std.testing.io;
    const cases = [_]struct {
        options: WaitOptions,
        condition: []const u8,
        body: []const u8,
        status_code: i64,
        message: ?[]const u8 = null,
    }{
        .{ .options = .{}, .condition = "not-running", .body = "{\"StatusCode\":7}", .status_code = 7 },
        .{ .options = .{ .condition = .next_exit }, .condition = "next-exit", .body = "{\"StatusCode\":0}", .status_code = 0 },
        .{
            .options = .{ .condition = .removed },
            .condition = "removed",
            .body = "{\"StatusCode\":-1,\"Error\":{\"Message\":\"wait failed\"}}",
            .status_code = -1,
            .message = "wait failed",
        },
    };

    for (cases) |case| {
        const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);

        var client = try Client.init(std.testing.allocator, io, .{
            .transport = .{ .tcp = .{
                .host = "127.0.0.1",
                .port = listener.socket.address.getPort(),
            } },
        });
        defer client.deinit();
        client.negotiated_version = .{ .major = 1, .minor = 55 };

        var target_buffer: [128]u8 = undefined;
        const target = try std.fmt.bufPrint(
            &target_buffer,
            "/v1.55/containers/job/wait?condition={s}",
            .{case.condition},
        );
        var task = try io.concurrent(serveWaitTest, .{ io, &listener, target, case.body });
        defer _ = task.cancel(io) catch {};

        const response = try client.containers().wait("job", case.options);
        defer response.deinit();
        try task.await(io);

        try std.testing.expectEqual(case.status_code, response.value.StatusCode);
        if (case.message) |message| {
            const details = response.value.Error orelse return error.TestUnexpectedResult;
            const actual = details.Message orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings(message, actual);
        } else {
            try std.testing.expectEqual(null, response.value.Error);
        }
    }
}

const RuntimeTestResponse = struct {
    target: []const u8,
    chunks: []const []const u8,
    method: std.http.Method = .GET,
    status: std.http.Status = .ok,
    request_json: ?[]const u8 = null,
    close_delimited: bool = false,
};

test "Engine container name is a query option and conflicts propagate" {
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

    const responses = [_]RuntimeTestResponse{
        .{ .target = "/v1.55/containers/create?name=my-web", .method = .POST, .status = .created, .request_json = "{\"Image\":\"nginx\"}", .chunks = &.{"{\"Id\":\"named\",\"Warnings\":[]}"} },
        .{ .target = "/v1.55/containers/create", .method = .POST, .status = .created, .request_json = "{\"Image\":\"nginx\"}", .chunks = &.{"{\"Id\":\"generated\",\"Warnings\":[]}"} },
        .{ .target = "/v1.55/containers/create?name=my-web", .method = .POST, .status = .conflict, .chunks = &.{"{\"message\":\"name in use\"}"} },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};
    const request: ContainerCreateRequest = .{
        .config = .{ .Image = "nginx" },
        .host_config = null,
        .networking_config = null,
    };
    const named = try client.containers().create(request, .{ .name = "my-web" });
    defer named.deinit();
    const generated = try client.containers().create(request, .{});
    defer generated.deinit();
    try std.testing.expectEqualStrings("named", named.value.Id);
    try std.testing.expectEqualStrings("generated", generated.value.Id);
    try std.testing.expectError(error.Conflict, client.containers().create(
        request,
        .{ .name = "my-web" },
    ));
    try task.await(io);
}

test "Engine network mode is serialized inside HostConfig" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const modes = .{ "bridge", "host", "none", "container:donor", "custom-net" };
    var responses: [modes.len]RuntimeTestResponse = undefined;
    inline for (modes, &responses) |mode, *response| {
        response.* = .{
            .target = "/v1.55/containers/create",
            .method = .POST,
            .status = .created,
            .request_json = "{\"Image\":\"alpine\",\"HostConfig\":{\"NetworkMode\":\"" ++ mode ++ "\"}}",
            .chunks = &.{"{\"Id\":\"test-id\",\"Warnings\":[]}"},
        };
    }

    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var host: std.json.Value = .{ .object = .empty };
    defer host.object.deinit(allocator);
    inline for (modes) |mode| {
        try host.object.put(allocator, "NetworkMode", .{ .string = mode });
        const created = try client.containers().create(.{
            .config = .{ .Image = "alpine" },
            .host_config = host,
            .networking_config = null,
        }, .{});
        defer created.deinit();
    }
    try task.await(io);
}

fn serveRuntimeTest(
    io: std.Io,
    listener: *std.Io.net.Server,
    responses: []const RuntimeTestResponse,
) !void {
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
        if (response.request_json) |expected| {
            var buffer: [512]u8 = undefined;
            const body = try request.readerExpectContinue(&buffer);
            const bytes = try body.allocRemaining(std.testing.allocator, .limited(buffer.len));
            defer std.testing.allocator.free(bytes);
            try std.testing.expectEqualStrings(expected, bytes);
        }

        var chunk_buffer: [32]u8 = undefined;
        var body = try request.respondStreaming(&chunk_buffer, .{
            .respond_options = .{
                .status = response.status,
                .keep_alive = false,
                .transfer_encoding = if (response.close_delimited) .none else .chunked,
                .extra_headers = if (response.close_delimited)
                    &.{.{ .name = "Content-Type", .value = "application/vnd.docker.raw-stream" }}
                else
                    &.{},
            },
        });
        for (response.chunks) |chunk| {
            try body.writer.writeAll(chunk);
            try body.flush();
        }
        try body.end();
    }
}

fn testLogs(
    options: LogOptions,
    responses: []const RuntimeTestResponse,
    output: StreamOutput,
    expected_error: ?anyerror,
) !void {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var client = try Client.init(std.testing.allocator, io, .{
        .transport = .{ .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        } },
    });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, responses });
    defer _ = task.cancel(io) catch {};

    var opts = options;
    opts.timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } };
    const result = client.containers().logs("job", opts, output);
    if (expected_error) |err| {
        try std.testing.expectError(err, result);
    } else {
        try result;
    }
    try task.await(io);
}

test "container logs inspect TTY and route split multiplexed frames" {
    const payload: [8193]u8 = @splat('x');
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stderr.deinit();

    try testLogs(
        .{ .since = 42, .until = 99, .tail = 0, .timestamps = true },
        &.{
            .{ .target = "/v1.55/containers/job/json", .chunks = &.{"{\"Config\":{\"Tty\":false}}"} },
            .{
                .target = "/v1.55/containers/job/logs?stdout=true&stderr=true&follow=false" ++
                    "&since=42&until=99&timestamps=true&tail=0",
                .chunks = &.{
                    "\x01\x00",
                    "\x00\x00\x00\x00\x20\x01",
                    payload[0..17],
                    payload[17..],
                    "\x02\x00\x00\x00\x00\x00\x00\x00",
                    "\x02\x00\x00\x00\x00\x00\x00\x03bad",
                },
            },
        },
        .{ .stdout = &stdout.writer, .stderr = &stderr.writer },
        null,
    );

    try std.testing.expectEqualStrings(&payload, stdout.written());
    try std.testing.expectEqualStrings("bad", stderr.written());
}

test "container logs follow raw TTY output without treating bytes as a header" {
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stdout.deinit();
    try testLogs(
        .{ .follow = true },
        &.{
            .{ .target = "/v1.55/containers/job/json", .chunks = &.{"{\"Config\":{\"Tty\":true}}"} },
            .{
                .target = "/v1.55/containers/job/logs?stdout=true&stderr=false&follow=true" ++
                    "&timestamps=false",
                .chunks = &.{ "\x01\x00", "raw\r\n" },
            },
        },
        .{ .stdout = &stdout.writer },
        null,
    );
    try std.testing.expectEqualStrings("\x01\x00raw\r\n", stdout.written());
}

test "container logs with explicit format skip inspect and discard unrequested frames" {
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stderr.deinit();
    try testLogs(
        .{ .format = .multiplexed },
        &.{.{
            .target = "/v1.55/containers/job/logs?stdout=false&stderr=true&follow=false" ++
                "&timestamps=false",
            .chunks = &.{
                "\x01\x00\x00\x00\x00\x00\x00\x04skip",
                "\x02\x00\x00\x00\x00\x00\x00\x04keep",
            },
        }},
        .{ .stderr = &stderr.writer },
        null,
    );
    try std.testing.expectEqualStrings("keep", stderr.written());
}

test "container logs reject truncated, invalid, and daemon error frames" {
    const cases = [_]struct { bytes: []const u8, err: anyerror }{
        .{ .bytes = "\x01\x00", .err = error.TruncatedDockerFrame },
        .{ .bytes = "\x01\x00\x00\x00\xff\xff\xff\xffx", .err = error.TruncatedDockerFrame },
        .{ .bytes = "\x01\x01\x00\x00\x00\x00\x00\x00", .err = error.InvalidDockerFrame },
        .{ .bytes = "\x04\x00\x00\x00\x00\x00\x00\x00", .err = error.InvalidDockerFrame },
        .{ .bytes = "\x03\x00\x00\x00\x00\x00\x00\x03bad", .err = error.DockerStreamSystemError },
    };
    for (cases) |case| {
        var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer stdout.deinit();
        try testLogs(
            .{ .format = .multiplexed },
            &.{.{
                .target = "/v1.55/containers/job/logs?stdout=true&stderr=false&follow=false" ++
                    "&timestamps=false",
                .chunks = &.{case.bytes},
            }},
            .{ .stdout = &stdout.writer },
            case.err,
        );
    }
}

const exec_create_test: RuntimeTestResponse = .{
    .target = "/v1.55/containers/job/exec",
    .chunks = &.{"{\"Id\":\"exec-id\"}"},
    .method = .POST,
    .status = .created,
    .request_json = "{\"Cmd\":[\"test\",\"a b\"],\"Env\":[\"KEY=value\"],\"User\":\"1000\"," ++
        "\"WorkingDir\":\"/tmp\",\"AttachStdin\":false,\"AttachStdout\":true," ++
        "\"AttachStderr\":true,\"Tty\":false}",
};

const exec_start_test: RuntimeTestResponse = .{
    .target = "/v1.55/exec/exec-id/start",
    .chunks = &.{
        "\x01\x00",
        "\x00\x00\x00\x00\x00\x03out",
        "\x02\x00\x00\x00\x00\x00\x00\x03err",
    },
    .method = .POST,
    .request_json = "{\"Detach\":false,\"Tty\":false}",
    .close_delimited = true,
};

fn testExec(
    responses: []const RuntimeTestResponse,
    output: StreamOutput,
    expected: anyerror!i64,
) !void {
    const io = std.testing.io;
    const address: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var client = try Client.init(std.testing.allocator, io, .{
        .transport = .{ .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        } },
    });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, responses });
    defer _ = task.cancel(io) catch {};

    const result = client.containers().exec("job", .{
        .command = &.{ "test", "a b" },
        .environment = &.{"KEY=value"},
        .user = "1000",
        .working_dir = "/tmp",
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    }, output);
    if (expected) |exit_code| {
        try std.testing.expectEqual(exit_code, try result);
    } else |err| {
        try std.testing.expectError(err, result);
    }
    try task.await(io);
}

test "container exec separates close-delimited output and returns a nonzero exit code" {
    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stderr.deinit();

    try testExec(&.{
        exec_create_test,
        exec_start_test,
        .{
            .target = "/v1.55/exec/exec-id/json",
            .chunks = &.{"{\"Running\":false,\"ExitCode\":23}"},
        },
    }, .{ .stdout = &stdout.writer, .stderr = &stderr.writer }, 23);

    try std.testing.expectEqualStrings("out", stdout.written());
    try std.testing.expectEqualStrings("err", stderr.written());
}

test "container exec does not report success without a final exit code" {
    for ([_][]const u8{
        "{\"Running\":true,\"ExitCode\":0}",
        "{\"Running\":false,\"ExitCode\":null}",
    }) |inspect| {
        try testExec(&.{
            exec_create_test,
            exec_start_test,
            .{ .target = "/v1.55/exec/exec-id/json", .chunks = &.{inspect} },
        }, .{}, error.ExecExitCodeUnavailable);
    }
}

test "container exec propagates start conflicts and truncated output" {
    var start = exec_start_test;
    start.status = .conflict;
    start.chunks = &.{"{\"message\":\"container paused\"}"};
    try testExec(&.{ exec_create_test, start }, .{}, error.Conflict);

    start = exec_start_test;
    start.chunks = &.{"\x01\x00\x00\x00\x00\x00\x00\x03x"};
    try testExec(&.{ exec_create_test, start }, .{}, error.TruncatedDockerFrame);
}

test "integration: container exec runs a command and returns its output and exit code" {
    if (!@import("test_options").docker_integration) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const image = std.testing.environ.getAlloc(allocator, "DOCKERZ_TEST_IMAGE") catch |err|
        switch (err) {
            error.EnvironmentVariableMissing => return error.SkipZigTest,
            else => return err,
        };
    defer allocator.free(image);

    var client = try Client.init(allocator, std.testing.io, .{});
    defer client.deinit();
    try client.connect();
    const containers = client.containers();

    const created = try containers.create(.{
        .config = .{
            .Image = image,
            .Entrypoint = &.{"/bin/sh"},
            .Cmd = &.{ "-c", "exec sleep 30" },
            .NetworkDisabled = true,
        },
        .host_config = null,
        .networking_config = null,
    }, .{});
    defer created.deinit();
    const id = created.value.Id;
    defer containers.remove(id, .{ .force = true }) catch |err| {
        std.log.err("Failed to remove exec test container: {s}", .{@errorName(err)});
    };

    try containers.start(id, .{});
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const exit_code = try containers.exec(id, .{
        .command = &.{ "/bin/sh", "-c", "printf '%s' \"$EXEC_TEST\"; pwd >&2; exit 23" },
        .environment = &.{"EXEC_TEST=out"},
        .working_dir = "/tmp",
    }, .{ .stdout = &stdout.writer, .stderr = &stderr.writer });
    try std.testing.expectEqual(23, exit_code);
    try std.testing.expectEqualStrings("out", stdout.written());
    try std.testing.expectEqualStrings("/tmp\n", stderr.written());

    const discarded_code = try containers.exec(id, .{
        .command = &.{ "/bin/sh", "-c", "printf discarded; exit 7" },
    }, .{});
    try std.testing.expectEqual(7, discarded_code);
}

test "integration: container logs read stdout and stderr from a local image" {
    if (!@import("test_options").docker_integration) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const image = std.testing.environ.getAlloc(allocator, "DOCKERZ_TEST_IMAGE") catch |err|
        switch (err) {
            error.EnvironmentVariableMissing => return error.SkipZigTest,
            else => return err,
        };
    defer allocator.free(image);

    var client = try Client.init(allocator, std.testing.io, .{});
    defer client.deinit();
    try client.connect();
    const containers = client.containers();

    const created = try containers.create(.{
        .config = .{
            .Image = image,
            .Entrypoint = &.{"/bin/sh"},
            .Cmd = &.{ "-c", "printf out; printf err >&2" },
            .NetworkDisabled = true,
        },
        .host_config = null,
        .networking_config = null,
    }, .{});
    defer created.deinit();
    const id = created.value.Id;
    defer containers.remove(id, .{ .force = true }) catch |err| {
        std.log.err("Failed to remove logs test container: {s}", .{@errorName(err)});
    };

    try containers.start(id, .{});
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    try containers.logs(id, .{ .follow = true }, .{
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    });
    try std.testing.expectEqualStrings("out", stdout.written());
    try std.testing.expectEqualStrings("err", stderr.written());
}

test "integration: container list test" {
    if (!@import("test_options").docker_integration) {
        return error.SkipZigTest;
    }

    var client = try Client.init(
        std.testing.allocator,
        std.testing.io,
        .{
            .transport = .{ .unix = "/var/run/docker.sock" },
        },
    );
    defer client.deinit();

    try client.connect();

    const result = try client.containers().list(
        .{
            .all = true,
        },
    );
    defer result.deinit();

    std.debug.print("{any}", .{result.value});

    try std.testing.expect(result.value.len > 0);
}
