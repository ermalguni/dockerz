const std = @import("std");
const Transport = @import("transport/transport.zig").Transport;
pub const TransportConfig = Transport.Config;

const dusty = @import("dusty");
const models = @import("generated/models.zig");

const system_api = @import("system/root.zig");
const version_types = @import("system/version.zig");
const Version = version_types.Version;

const http = std.http;

pub const ApiVersionPolicy = union(enum) {
    negotiate,
    exact: Version,
};

pub const ClientConfig = struct {
    transport: TransportConfig = .{ .unix = "/var/run/docker.sock" },
    /// An exact version is selected at init without contacting the daemon.
    api_version: ApiVersionPolicy = .negotiate,
    /// Maximum accepted size of a buffered success body, in bytes.
    response_body_limit: usize = 8 * 1024 * 1024,
    /// Maximum accepted size of a buffered diagnostic body, in bytes.
    error_body_limit: usize = 1024 * 1024,
};

pub const DockerError = struct {
    status: dusty.Status,
    message: ?[]const u8 = null,
    details_error: ?anyerror = null,
    parsed: ?std.json.Parsed(Message) = null,

    const Message = struct { message: []const u8 };

    fn deinit(self: *DockerError) void {
        if (self.parsed) |parsed| parsed.deinit();
        self.* = undefined;
    }
};

/// Owns the decoded Docker message. Use a separate diagnostic for each
/// overlapping operation. Do not copy it while it owns a message.
pub const RequestDiagnostic = struct {
    docker_error: ?DockerError = null,

    pub fn deinit(self: *RequestDiagnostic) void {
        if (self.docker_error) |*details| details.deinit();
        self.* = .{};
    }
};

/// Select an exact version or connect before issuing concurrent requests. Use
/// an allocator that supports the calling tasks, and close all responses and
/// sessions before deinit.
pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: dusty.Client,
    transport: Transport,
    base_url: []const u8,
    /// The selected API version, whether negotiated or pinned.
    negotiated_version: ?Version,
    error_body_limit: usize,

    pub const BodyReader = dusty.FetchOptions.BodyReader;

    pub const RequestOptions = struct {
        target: []const u8,
        versioned: bool = true,
        method: dusty.Method = .get,
        expected_status: dusty.Status = .ok,
        additional_expected_status: ?dusty.Status = null,
        /// Optionally lower the client limit for a buffered body on this request.
        /// Does not limit reads through a streaming response's reader.
        max_body_bytes: ?usize = null,
        payload: ?[]const u8 = null,
        /// Borrowed for this request. Mutually exclusive with `payload`.
        payload_reader: ?BodyReader = null,
        content_type: ?[]const u8 = null,
        registry_auth: ?[]const u8 = null,
        stream: bool = false,
        upgrade_tcp: bool = false,
        timeout: std.Io.Timeout = default_timeout,
        registry_config: ?[]const u8 = null,

        pub const default_timeout: std.Io.Timeout = .{
            .duration = .{ .raw = .fromSeconds(3), .clock = .awake },
        };
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: ClientConfig) !Client {
        const version: ?Version = switch (config.api_version) {
            .negotiate => null,
            .exact => |exact| version: {
                if (!version_types.supported_versions.isSupported(exact)) {
                    return error.UnsupportedApiVersion;
                }
                break :version exact;
            },
        };

        var transport = try Transport.init(allocator, config.transport);
        errdefer transport.deinit(allocator);

        const base_url = switch (transport) {
            .unix => try allocator.dupe(u8, "http://localhost"),

            .tcp => |tcp| try allocator.print(
                "{s}://{s}:{d}",
                .{
                    if (tcp.tls != null) "https" else "http",
                    tcp.host,
                    tcp.port,
                },
            ),
        };
        errdefer allocator.free(base_url);

        var http_client = dusty.Client.init(allocator, io, .{
            .max_redirects = 0,
            .max_response_size = config.response_body_limit,
            .tls = switch (transport) {
                .unix => .{},
                .tcp => |tcp| tcp.tls orelse .{},
            },
        });
        errdefer http_client.deinit();

        const client = Client{
            .allocator = allocator,
            .io = io,
            .client = http_client,
            .transport = transport,
            .base_url = base_url,
            .negotiated_version = version,
            .error_body_limit = config.error_body_limit,
        };

        return client;
    }

    /// Bind an optional diagnostic for one Engine operation. Clears old details
    /// even if the operation fails validation before issuing an HTTP request.
    pub fn requestScope(self: *Client, diagnostic: ?*RequestDiagnostic) RequestScope {
        if (diagnostic) |out| out.deinit();
        return .{ .client = self, .diagnostic = diagnostic };
    }

    /// Negotiate with the daemon if no API version has already been selected.
    pub fn connect(self: *Client) !void {
        return self.requestScope(null).connect();
    }

    pub fn containers(self: *Client) @import("containers/root.zig").Containers {
        return self.requestScope(null).containers();
    }

    pub fn images(self: *Client) @import("images/root.zig").Images {
        return self.requestScope(null).images();
    }

    pub fn networks(self: *Client) @import("networks/root.zig").Networks {
        return self.requestScope(null).networks();
    }

    pub fn volumes(self: *Client) @import("volumes/root.zig").Volumes {
        return self.requestScope(null).volumes();
    }

    pub fn system(self: *Client) system_api.System {
        return self.requestScope(null).system();
    }

    fn buildUrl(self: *Client, target: []const u8, versioned: bool) ![]u8 {
        if (!versioned) {
            return self.allocator.print("{s}{s}", .{ self.base_url, target });
        }

        const vers = self.negotiated_version orelse return error.ApiVersionNotNegotiated;
        return self.allocator.print("{s}/v{d}.{d}{s}", .{ self.base_url, vers.major, vers.minor, target });
    }

    fn unixSocketPath(self: *const Client) ?[]const u8 {
        return switch (self.transport) {
            .unix => |unix| unix.socket_path,
            .tcp => null,
        };
    }

    pub fn connectWebSocket(self: *Client, target: []const u8) !dusty.WebSocketClient {
        const url = try self.buildUrl(target, true);
        defer self.allocator.free(url);
        return self.client.connectWebSocket(url, .{ .unix_socket_path = self.unixSocketPath() });
    }

    pub const UpgradeProtocol = enum { tcp, h2c };

    pub fn request(self: *Client, options: RequestOptions) !dusty.ClientResponse {
        return self.requestScope(null).request(options);
    }

    /// Requests an HTTP 101 upgrade. The caller owns the upgraded response.
    pub fn requestUpgraded(
        self: *Client,
        options: RequestOptions,
        protocol: UpgradeProtocol,
        headers: []const http.Header,
    ) !dusty.ClientResponse {
        return self.requestScope(null).requestUpgraded(options, protocol, headers);
    }

    fn requestInternal(
        self: *Client,
        options: RequestOptions,
        protocol: ?UpgradeProtocol,
        extra_headers: []const http.Header,
        diagnostic: ?*RequestDiagnostic,
    ) !dusty.ClientResponse {
        if (diagnostic) |out| out.deinit();
        const url = try self.buildUrl(options.target, options.versioned);
        defer self.allocator.free(url);

        const base_header_count: usize = if (protocol != null) 6 else 4;
        var headers = try dusty.Headers.init(self.allocator, base_header_count + extra_headers.len);
        defer headers.deinit(self.allocator);

        try headers.put("Accept-Encoding", "identity");

        if (protocol) |value| {
            try headers.put("Connection", "Upgrade");
            try headers.put("Upgrade", @tagName(value));
        }

        if (options.content_type) |content_type| {
            try headers.put("Content-Type", content_type);
        }

        if (options.registry_auth) |reg_auth| {
            try headers.put("X-Registry-Auth", reg_auth);
        }

        if (options.registry_config) |reg_config| {
            try headers.put("X-Registry-Config", reg_config);
        }

        for (extra_headers) |field| {
            if (headers.get(field.name) != null and
                (std.ascii.eqlIgnoreCase(field.name, "Connection") or
                    std.ascii.eqlIgnoreCase(field.name, "Upgrade")))
            {
                return error.ConflictingUpgradeHeaders;
            }
            try headers.add(field.name, field.value);
        }

        const handling: ResponseHandling = .{
            .client = self,
            .options = &options,
            .protocol = protocol,
            .diagnostic = diagnostic,
        };
        return self.client.fetch(url, .{
            .method = options.method,
            .headers = &headers,
            .body = options.payload,
            .body_reader = options.payload_reader,
            .max_redirects = 0,
            .decompress = false,
            .timeout = options.timeout,
            .unix_socket_path = self.unixSocketPath(),
            .response_handler = .{ .context = &handling, .run = ResponseHandling.run },
        });
    }

    const ResponseHandling = struct {
        client: *Client,
        options: *const RequestOptions,
        protocol: ?UpgradeProtocol,
        diagnostic: ?*RequestDiagnostic,

        fn run(context: *const anyopaque, response: *dusty.ClientResponse) anyerror!void {
            const self: *const ResponseHandling = @ptrCast(@alignCast(context));
            const status = response.status();

            // An upgraded connection must never be returned to the HTTP pool.
            if (status == .switching_protocols) {
                if (response.owner) |owner| owner.closing = true;
            }

            if (status != self.options.expected_status and
                status != self.options.additional_expected_status)
            {
                if (self.diagnostic) |out| {
                    const limit = self.client.error_body_limit;
                    response.max_response_size = @min(limit, self.options.max_body_bytes orelse limit);
                    var details: DockerError = .{ .status = status };
                    if (self.client.readDockerMessage(response)) |parsed| {
                        details.parsed = parsed;
                        details.message = parsed.value.message;
                    } else |err| {
                        details.details_error = err;
                    }
                    out.docker_error = details;
                }

                return switch (status) {
                    .not_found => error.NotFound,
                    .conflict => error.Conflict,
                    else => error.UnexpectedHttpStatus,
                };
            }

            if (self.protocol) |protocol| {
                const upgrade = response.headers().get("Upgrade") orelse return error.InvalidUpgrade;
                if (!std.ascii.eqlIgnoreCase(upgrade, @tagName(protocol))) return error.InvalidUpgrade;
            }

            if (response.contentEncoding() != .identity) return error.UnsupportedContentEncoding;

            if (self.options.max_body_bytes) |limit| {
                response.max_response_size = @min(response.max_response_size, limit);
            }

            if (!self.options.stream and self.protocol == null) _ = try response.body();
        }
    };

    pub fn getJson(self: *Client, comptime T: type, options: RequestOptions) !std.json.Parsed(T) {
        return self.requestScope(null).getJson(T, options);
    }

    fn readDockerMessage(
        self: *Client,
        response: *dusty.ClientResponse,
    ) !std.json.Parsed(DockerError.Message) {
        if (response.contentEncoding() != .identity)
            return error.UnsupportedContentEncoding;

        const body = try response.body() orelse
            return error.EmptyResponseBody;

        return std.json.parseFromSlice(
            DockerError.Message,
            self.allocator,
            body,
            .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = true,
            },
        );
    }

    pub fn deinit(self: *Client) void {
        self.client.deinit();
        self.allocator.free(self.base_url);
        self.transport.deinit(self.allocator);

        self.* = undefined;
    }
};

/// A borrowed Engine view for one operation. The client and the optional
/// diagnostic must outlive the operation. Streams do not retain the diagnostic.
pub const RequestScope = struct {
    client: *Client,
    diagnostic: ?*RequestDiagnostic = null,

    pub fn request(self: RequestScope, options: Client.RequestOptions) !dusty.ClientResponse {
        if (options.upgrade_tcp) return self.requestUpgraded(options, .tcp, &.{});
        return self.client.requestInternal(options, null, &.{}, self.diagnostic);
    }

    pub fn requestUpgraded(
        self: RequestScope,
        options: Client.RequestOptions,
        protocol: Client.UpgradeProtocol,
        headers: []const http.Header,
    ) !dusty.ClientResponse {
        var upgraded = options;
        upgraded.expected_status = .switching_protocols;
        upgraded.additional_expected_status = null;
        return self.client.requestInternal(upgraded, protocol, headers, self.diagnostic);
    }

    pub fn getJson(
        self: RequestScope,
        comptime T: type,
        options: Client.RequestOptions,
    ) !std.json.Parsed(T) {
        var response = try self.request(options);
        defer response.deinit();

        const body = try response.body() orelse return error.EmptyResponseBody;
        return std.json.parseFromSlice(T, self.client.allocator, body, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
    }

    pub fn connect(self: RequestScope) !void {
        if (self.client.negotiated_version != null) return;
        self.client.negotiated_version = try self.system().negotiateVersion();
    }

    pub fn containers(self: RequestScope) @import("containers/root.zig").Containers {
        return .{ .scope = self };
    }

    pub fn images(self: RequestScope) @import("images/root.zig").Images {
        return .{ .scope = self };
    }

    pub fn networks(self: RequestScope) @import("networks/root.zig").Networks {
        return .{ .scope = self };
    }

    pub fn volumes(self: RequestScope) @import("volumes/root.zig").Volumes {
        return .{ .scope = self };
    }

    pub fn system(self: RequestScope) system_api.System {
        return .{ .scope = self };
    }
};

fn servePing(io: std.Io, listener: *std.Io.net.Server, status: http.Status, body: []const u8) !void {
    return serveResponse(io, listener, "/_ping", status, body);
}

fn serveResponse(
    io: std.Io,
    listener: *std.Io.net.Server,
    target: []const u8,
    status: http.Status,
    body: []const u8,
) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);

    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;

    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);

    var server = http.Server.init(&reader.interface, &writer.interface);

    var request = try server.receiveHead();

    try std.testing.expectEqual(http.Method.GET, request.head.method);

    try std.testing.expectEqualStrings(target, request.head.target);

    try request.respond(body, .{ .status = status, .keep_alive = false });
}

test "client ping HTTP over a tcp connection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    const cases = [_]struct {
        status: http.Status,
        body: []const u8,
        expected: ?anyerror,
    }{ .{
        .status = .ok,
        .body = "OK",
        .expected = null,
    }, .{
        .status = .internal_server_error,
        .body = "error",
        .expected = error.UnexpectedHttpStatus,
    } };

    for (cases) |case| {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);

        var listener = try address.listen(io, .{});
        defer listener.deinit(io);

        var server_task = try io.concurrent(servePing, .{ io, &listener, case.status, case.body });
        defer server_task.cancel(io) catch {};

        const config: TransportConfig = .{
            .tcp = .{
                .host = "127.0.0.1",
                .port = listener.socket.address.getPort(),
            },
        };

        var client = try Client.init(allocator, io, .{ .transport = config });
        defer client.deinit();

        const result = client.system().ping();

        if (case.expected) |expected| {
            try std.testing.expectError(expected, result);
        } else {
            try result;
        }

        try server_task.await(io);
    }
}

test "streaming request body rejects conflicts, short input, and oversized input" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();

    // These local failures must abort without waiting for a daemon response.
    var source: std.Io.Reader = .fixed("abc");
    var request_options: Client.RequestOptions = .{
        .target = "/upload",
        .versioned = false,
        .method = .post,
        .payload = "xyz",
        .payload_reader = .{ .reader = &source },
    };
    try std.testing.expectError(error.ConflictingRequestBodies, client.request(request_options));
    try std.testing.expectEqual('a', try source.peekByte());

    request_options.payload = null;
    request_options.payload_reader.?.content_length = 4;
    try std.testing.expectError(error.TruncatedRequestBody, client.request(request_options));

    source = .fixed("abc");
    request_options.payload_reader.?.content_length = null;
    request_options.payload_reader.?.max_bytes = 2;
    try std.testing.expectError(error.RequestBodyTooLarge, client.request(request_options));
    try std.testing.expectEqual('c', try source.peekByte());
}

test "client initialization does not require a running daemon" {
    const config: TransportConfig = .{
        .tcp = .{
            .host = "127.0.0.1",
            .port = 0,
        },
    };
    var client = try Client.init(
        std.testing.allocator,
        std.testing.io,
        .{ .transport = config },
    );
    defer client.deinit();
}

test "client API version pins the first request or negotiates by default" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    const transport: TransportConfig = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } };

    {
        var client = try Client.init(std.testing.allocator, io, .{
            .transport = transport,
            .api_version = .{ .exact = .{ .major = 1, .minor = 40 } },
        });
        defer client.deinit();

        // The only request the server will accept is the actual operation.
        var task = try io.concurrent(serveResponse, .{
            io, &listener, "/v1.40/containers/json", .ok, "[]",
        });
        defer task.cancel(io) catch {};

        try client.connect();
        const containers = try client.containers().list(.{});
        defer containers.deinit();
        try task.await(io);
    }

    {
        var client = try Client.init(std.testing.allocator, io, .{ .transport = transport });
        defer client.deinit();

        var version_task = try io.concurrent(serveResponse, .{
            io, &listener, "/version", .ok, "{\"ApiVersion\":\"1.60\",\"MinAPIVersion\":\"1.41\"}",
        });
        defer version_task.cancel(io) catch {};
        try client.connect();
        try version_task.await(io);

        var list_task = try io.concurrent(serveResponse, .{
            io, &listener, "/v1.55/containers/json", .ok, "[]",
        });
        defer list_task.cancel(io) catch {};
        const containers = try client.containers().list(.{});
        defer containers.deinit();
        try list_task.await(io);
    }
}

test "client API version rejects pins outside the supported range" {
    for ([_]Version{ .{ .major = 1, .minor = 39 }, .{ .major = 1, .minor = 56 } }) |version| {
        try std.testing.expectError(error.UnsupportedApiVersion, Client.init(
            std.testing.allocator,
            std.testing.io,
            .{ .api_version = .{ .exact = version } },
        ));
    }
}

test "client body limits apply at the boundary without capping streaming readers" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    var client = try Client.init(std.testing.allocator, io, .{
        .transport = .{ .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        } },
        .response_body_limit = 3,
    });
    defer client.deinit();

    const cases = [_]struct {
        body: []const u8,
        override: ?usize = null,
        stream: bool = false,
        rejected: bool = false,
    }{
        .{ .body = "123" },
        .{ .body = "1234", .rejected = true },
        .{ .body = "123", .override = 2, .rejected = true },
        .{ .body = "1234", .override = 4, .rejected = true },
        .{ .body = "1", .override = 0, .rejected = true },
        .{ .body = "1234", .override = 2, .stream = true },
    };
    for (cases) |case| {
        var task = try io.concurrent(servePing, .{ io, &listener, .ok, case.body });
        defer task.cancel(io) catch {};

        const response = client.request(.{
            .target = "/_ping",
            .versioned = false,
            .max_body_bytes = case.override,
            .stream = case.stream,
        });
        if (case.rejected) {
            try std.testing.expectError(error.ResponseTooLarge, response);
        } else {
            var accepted = try response;
            defer accepted.deinit();
            if (case.stream) {
                var buffer: [8]u8 = undefined;
                var body = try accepted.reader(&buffer);
                try std.testing.expectEqualStrings(case.body, try body.interface.take(case.body.len));
            } else {
                try std.testing.expectEqualStrings(case.body, (try accepted.body()).?);
            }
        }
        try task.await(io);
    }
}

test "client body limits can be raised above the default" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const size = (ClientConfig{}).response_body_limit + 1;
    var client = try Client.init(allocator, io, .{
        .transport = .{ .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        } },
        .response_body_limit = size,
    });
    defer client.deinit();

    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    @memset(bytes, 'x');
    var task = try io.concurrent(servePing, .{ io, &listener, .ok, bytes });
    defer task.cancel(io) catch {};

    var response = try client.request(.{ .target = "/_ping", .versioned = false });
    defer response.deinit();
    try std.testing.expectEqual(size, (try response.body()).?.len);
    try task.await(io);
}

test "client body limits bound diagnostics separately and preserve HTTP errors" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const message = "{\"message\":\"missing\"}";
    var client = try Client.init(std.testing.allocator, io, .{
        .transport = .{ .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        } },
        .response_body_limit = 1,
        .error_body_limit = message.len,
    });
    defer client.deinit();

    const cases = [_]struct {
        body: []const u8,
        override: ?usize = null,
        stream: bool = false,
        rejected: bool = false,
    }{
        .{ .body = message },
        .{ .body = message ++ " ", .override = message.len + 1, .rejected = true },
        .{ .body = message ++ " ", .stream = true, .rejected = true },
        .{ .body = message, .override = message.len - 1, .rejected = true },
    };
    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    for (cases) |case| {
        var task = try io.concurrent(servePing, .{ io, &listener, .not_found, case.body });
        defer task.cancel(io) catch {};
        try std.testing.expectError(error.NotFound, client.requestScope(&diagnostic).request(.{
            .target = "/_ping",
            .versioned = false,
            .stream = case.stream,
            .max_body_bytes = case.override,
        }));
        const details = diagnostic.docker_error orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(dusty.Status.not_found, details.status);
        if (case.rejected) {
            try std.testing.expectEqual(error.ResponseTooLarge, details.details_error.?);
            try std.testing.expect(details.message == null);
        } else {
            try std.testing.expectEqualStrings("missing", details.message.?);
        }
        try task.await(io);
    }
}

test "Docker diagnostics survive response cleanup and clear before the next request" {
    const cases = [_]struct {
        status: http.Status,
        body: []const u8,
        expected: anyerror,
        message: ?[]const u8 = null,
        limit: usize = 1024,
        details_error: ?anyerror = null,
    }{
        .{
            .status = .bad_request,
            .body = "{\"message\":\"invalid mount\"}",
            .expected = error.UnexpectedHttpStatus,
            .message = "invalid mount",
        },
        .{
            .status = .not_found,
            .body = "{\"message\":\"missing\"}",
            .expected = error.NotFound,
            .message = "missing",
        },
        .{
            .status = .conflict,
            .body = "{\"message\":\"name in use\"}",
            .expected = error.Conflict,
            .message = "name in use",
        },
        .{
            .status = .internal_server_error,
            .body = "",
            .expected = error.UnexpectedHttpStatus,
            .details_error = error.EmptyResponseBody,
        },
        .{
            .status = .bad_request,
            .body = "{\"message\":\"too large\"}",
            .expected = error.UnexpectedHttpStatus,
            .limit = 4,
            .details_error = error.ResponseTooLarge,
        },
    };

    const io = std.testing.io;

    for (cases) |case| {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var listener = try address.listen(io, .{});
        defer listener.deinit(io);

        var server_task = try io.concurrent(
            servePing,
            .{ io, &listener, case.status, case.body },
        );
        defer server_task.cancel(io) catch {};

        var client = try Client.init(std.testing.allocator, io, .{
            .transport = .{
                .tcp = .{
                    .host = "127.0.0.1",
                    .port = listener.socket.address.getPort(),
                },
            },
        });
        defer client.deinit();

        var diagnostic: RequestDiagnostic = .{};
        defer diagnostic.deinit();
        const scope = client.requestScope(&diagnostic);
        try std.testing.expectError(case.expected, scope.request(.{
            .target = "/_ping",
            .versioned = false,
            .max_body_bytes = case.limit,
        }));

        const details = diagnostic.docker_error.?;

        try std.testing.expectEqual(
            @backingInt(case.status),
            @backingInt(details.status),
        );

        if (case.message) |message| {
            try std.testing.expectEqualStrings(message, details.message.?);
        } else {
            try std.testing.expect(details.message == null);
        }

        try std.testing.expectEqual(
            case.details_error,
            details.details_error,
        );

        try server_task.await(io);

        try std.testing.expectError(
            error.ApiVersionNotNegotiated,
            scope.request(.{ .target = "/_ping" }),
        );
        try std.testing.expect(diagnostic.docker_error == null);
    }
}

fn pingWithDiagnostic(client: *Client, diagnostic: *RequestDiagnostic) !void {
    return client.requestScope(diagnostic).system().ping();
}

test "Docker diagnostics remain independent during overlapping requests" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    var client = try Client.init(std.testing.allocator, io, .{
        .transport = .{ .tcp = .{
            .host = "127.0.0.1",
            .port = listener.socket.address.getPort(),
        } },
    });
    defer client.deinit();

    var first_diagnostic: RequestDiagnostic = .{};
    defer first_diagnostic.deinit();
    var second_diagnostic: RequestDiagnostic = .{};
    defer second_diagnostic.deinit();

    var first = try io.concurrent(pingWithDiagnostic, .{ &client, &first_diagnostic });
    defer first.cancel(io) catch {};

    const connection = try listener.accept(io);
    defer connection.close(io);
    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;
    var reader = connection.reader(io, &input);
    var writer = connection.writer(io, &output);
    var server = http.Server.init(&reader.interface, &writer.interface);
    var request_head = try server.receiveHead();
    try std.testing.expectEqualStrings("/_ping", request_head.head.target);

    var second_server = try io.concurrent(servePing, .{
        io, &listener, .conflict, "{\"message\":\"second request conflicted\"}",
    });
    defer second_server.cancel(io) catch {};

    try std.testing.expectError(error.Conflict, pingWithDiagnostic(&client, &second_diagnostic));
    try second_server.await(io);

    try request_head.respond("{\"message\":\"first request was missing\"}", .{
        .status = .not_found,
        .keep_alive = false,
    });
    try std.testing.expectError(error.NotFound, first.await(io));

    const first_error = first_diagnostic.docker_error orelse return error.TestUnexpectedResult;
    const second_error = second_diagnostic.docker_error orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(dusty.Status.not_found, first_error.status);
    try std.testing.expectEqual(dusty.Status.conflict, second_error.status);
    try std.testing.expectEqualStrings("first request was missing", first_error.message.?);
    try std.testing.expectEqualStrings("second request conflicted", second_error.message.?);
}
