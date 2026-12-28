const std = @import("std");
const Transport = @import("transport/transport.zig").Transport;
pub const TransportConfig = Transport.Config;

const dusty = @import("dusty");
const models = @import("generated/models.zig");

const system_api = @import("system/root.zig");
const Version = @import("system/version.zig").Version;

const http = std.http;

pub const ClientConfig = struct {
    transport: TransportConfig = .{ .unix = "/var/run/docker.sock" },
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

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    client: dusty.Client,
    transport: Transport,
    base_url: []const u8,
    negotiated_version: ?Version,
    /// Owned by this client; invalidated at the start of the next request.
    /// Requests on this client must not overlap.
    last_error: ?DockerError = null,

    pub const BodyReader = dusty.FetchOptions.BodyReader;

    pub const RequestOptions = struct {
        target: []const u8,
        versioned: bool = true,
        method: dusty.Method = .get,
        expected_status: dusty.Status = .ok,
        additional_expected_status: ?dusty.Status = null,
        max_body_bytes: usize = 8 * 1024 * 1024,
        payload: ?[]const u8 = null,
        /// Borrowed for this request. Mutually exclusive with `payload`.
        payload_reader: ?BodyReader = null,
        content_type: ?[]const u8 = null,
        registry_auth: ?[]const u8 = null,
        stream: bool = false,
        upgrade_tcp: bool = false,
        timeout: std.Io.Timeout = .{
            .duration = .{
                .raw = .fromSeconds(3),
                .clock = .awake,
            },
        },
        registry_config: ?[]const u8 = null,
    };

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: ClientConfig) !Client {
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
            .max_response_size = 8 * 1024 * 1024,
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
            .negotiated_version = null,
        };

        return client;
    }

    pub fn connect(self: *Client) !void {
        if (self.negotiated_version != null) {
            return;
        }

        self.negotiated_version = try self.system().negotiateVersion();
    }

    pub fn containers(self: *Client) @import("containers/root.zig").Containers {
        return .{ .client = self };
    }

    pub fn images(self: *Client) @import("images/root.zig").Images {
        return .{ .client = self };
    }

    pub fn networks(self: *Client) @import("networks/root.zig").Networks {
        return .{ .client = self };
    }

    pub fn volumes(self: *Client) @import("volumes/root.zig").Volumes {
        return .{ .client = self };
    }

    pub fn system(self: *Client) system_api.System {
        return .{ .client = self };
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
        self.clearLastError();
        const url = try self.buildUrl(target, true);
        defer self.allocator.free(url);
        return self.client.connectWebSocket(url, .{ .unix_socket_path = self.unixSocketPath() });
    }

    pub const UpgradeProtocol = enum { tcp, h2c };

    pub fn request(self: *Client, options: RequestOptions) !dusty.ClientResponse {
        if (options.upgrade_tcp) return self.requestUpgraded(options, .tcp, &.{});
        return self.requestInternal(options, null, &.{});
    }

    /// Requests an HTTP 101 upgrade. The caller owns the upgraded response.
    pub fn requestUpgraded(
        self: *Client,
        options: RequestOptions,
        protocol: UpgradeProtocol,
        headers: []const http.Header,
    ) !dusty.ClientResponse {
        var upgraded = options;
        upgraded.expected_status = .switching_protocols;
        upgraded.additional_expected_status = null;
        return self.requestInternal(upgraded, protocol, headers);
    }

    fn requestInternal(
        self: *Client,
        options: RequestOptions,
        protocol: ?UpgradeProtocol,
        extra_headers: []const http.Header,
    ) !dusty.ClientResponse {
        self.clearLastError();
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

        var response = try self.client.fetch(url, .{
            .method = options.method,
            .headers = &headers,
            .body = options.payload,
            .body_reader = options.payload_reader,
            .max_redirects = 0,
            .decompress = false,
            .timeout = options.timeout,
            .stream = options.stream or protocol != null,
            .unix_socket_path = self.unixSocketPath(),
        });
        errdefer response.deinit();

        // An upgraded connection must never be returned to the HTTP pool.
        if (response.status() == .switching_protocols) {
            if (response.owner) |owner| owner.closing = true;
        }

        response.max_response_size = @min(
            response.max_response_size,
            options.max_body_bytes,
        );

        const matches_additional_status = if (options.additional_expected_status) |status|
            response.status() == status
        else
            false;

        if (response.status() != options.expected_status and !matches_additional_status) {
            self.last_error = .{ .status = response.status() };

            if (self.readDockerMessage(&response)) |parsed| {
                self.last_error.?.parsed = parsed;
                self.last_error.?.message = parsed.value.message;
            } else |err| {
                self.last_error.?.details_error = err;
            }

            return switch (response.status()) {
                .not_found => error.NotFound,
                .conflict => error.Conflict,
                else => error.UnexpectedHttpStatus,
            };
        }

        if (protocol) |value| {
            const upgrade = response.headers().get("Upgrade") orelse return error.InvalidUpgrade;
            if (!std.ascii.eqlIgnoreCase(upgrade, @tagName(value))) return error.InvalidUpgrade;
        }

        if (response.contentEncoding() != .identity) {
            return error.UnsupportedContentEncoding;
        }

        response.max_response_size = @min(response.max_response_size, options.max_body_bytes);

        return response;
    }

    pub fn getJson(self: *Client, comptime T: type, options: RequestOptions) !std.json.Parsed(T) {
        var response = try self.request(options);
        defer response.deinit();

        const body = try response.body() orelse return error.EmptyResponseBody;

        return std.json.parseFromSlice(T, self.allocator, body, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        });
    }

    fn clearLastError(self: *Client) void {
        if (self.last_error) |*details| details.deinit();
        self.last_error = null;
    }

    fn readDockerMessage(
        self: *Client,
        response: *dusty.ClientResponse,
    ) !std.json.Parsed(DockerError.Message) {
        if (response.contentEncoding() != .identity)
            return error.UnsupportedContentEncoding;

        const body = try response.body() orelse
            return error.EmptyResponseBody;

        // Non-streaming fetches may already have buffered the body.
        if (body.len > response.max_response_size)
            return error.ResponseTooLarge;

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
        self.clearLastError();
        self.client.deinit();
        self.allocator.free(self.base_url);
        self.transport.deinit(self.allocator);

        self.* = undefined;
    }
};

fn servePing(io: std.Io, listener: *std.Io.net.Server, status: http.Status, body: []const u8) !void {
    const stream = try listener.accept(io);
    defer stream.close(io);

    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;

    var reader = stream.reader(io, &input);
    var writer = stream.writer(io, &output);

    var server = http.Server.init(&reader.interface, &writer.interface);

    var request = try server.receiveHead();

    try std.testing.expectEqual(http.Method.GET, request.head.method);

    try std.testing.expectEqualStrings("/_ping", request.head.target);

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

        try std.testing.expectError(case.expected, client.request(.{
            .target = "/_ping",
            .versioned = false,
            .max_body_bytes = case.limit,
        }));

        const details = client.last_error.?;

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
            client.request(.{ .target = "/_ping" }),
        );
        try std.testing.expect(client.last_error == null);
    }
}
