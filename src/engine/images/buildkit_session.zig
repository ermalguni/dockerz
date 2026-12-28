const std = @import("std");
const dusty = @import("dusty");
const Client = @import("../client.zig").Client;
const RequestScope = @import("../client.zig").RequestScope;
const RequestDiagnostic = @import("../client.zig").RequestDiagnostic;
const Endpoints = @import("builder_endpoints.zig");

const id_header = "X-Docker-Expose-Session-Uuid";
const method_header = "X-Docker-Expose-Session-Grpc-Method";
const key_header = "X-Docker-Expose-Session-Sharedkey";

pub const Options = struct {
    /// A unique ID chosen by the caller and reused on the associated build request.
    id: []const u8,
    /// Each supported gRPC method, in `/package.Service/Method` form.
    methods: []const []const u8,
    shared_key: ?[]const u8 = null,
    /// Applies to the HTTP upgrade handshake, not the upgraded connection.
    timeout: std.Io.Timeout = .none,
};

/// Owns the upgraded connection. Do not copy. The Engine client must outlive it.
/// Stop all I/O on the connection before calling deinit.
pub const Session = struct {
    response: dusty.ClientResponse,

    /// Reads raw HTTP/2 bytes, including any received alongside the 101 response.
    pub fn reader(self: *Session) *std.Io.Reader {
        return self.response.transport.reader;
    }

    /// Writes raw HTTP/2 bytes. The caller must flush the writer.
    pub fn writer(self: *Session) *std.Io.Writer {
        return self.response.transport.writer;
    }

    pub fn deinit(self: *Session) void {
        self.response.deinit();
        self.* = undefined;
    }
};

pub fn validateId(id: []const u8) !void {
    if (id.len == 0) return error.InvalidBuildKitSessionId;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') {
            return error.InvalidBuildKitSessionId;
        }
    }
}

pub fn open(scope: RequestScope, options: Options) !Session {
    try validateId(options.id);
    for (options.methods) |method| {
        if (!validMethod(method)) return error.InvalidBuildKitMethod;
    }

    const allocator = scope.client.allocator;
    var headers = try std.ArrayList(std.http.Header).initCapacity(allocator, options.methods.len + 3);
    defer headers.deinit(allocator);
    headers.appendAssumeCapacity(.{ .name = id_header, .value = options.id });
    for (options.methods) |method| {
        headers.appendAssumeCapacity(.{ .name = method_header, .value = method });
    }

    var encoded_key: std.Io.Writer.Allocating = .init(allocator);
    defer encoded_key.deinit();
    if (options.shared_key) |key| {
        for (key) |byte| {
            if (byte < 0x20 or byte > 0x7e) {
                const component: std.Uri.Component = .{ .raw = key };
                try component.formatEscaped(&encoded_key.writer);
                headers.appendAssumeCapacity(.{ .name = key_header ++ "-Encoded", .value = "1" });
                break;
            }
        }
        headers.appendAssumeCapacity(.{
            .name = key_header,
            .value = if (encoded_key.written().len == 0) key else encoded_key.written(),
        });
    }

    return .{ .response = try scope.requestUpgraded(.{
        .target = Endpoints.Session.path,
        .versioned = false,
        .method = .post,
        .timeout = options.timeout,
    }, .h2c, headers.items) };
}

fn validMethod(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    const slash = std.mem.findScalar(u8, path[1..], '/') orelse return false;
    if (slash == 0 or slash + 2 == path.len) return false;
    for (path[1..][0..slash]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '.') return false;
    }
    for (path[slash + 2 ..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

test "BuildKit session upgrades to h2c and associates a separate build request" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();

    const builder = client.images().builder();
    try std.testing.expectError(error.InvalidBuildKitSessionId, builder.openSession(.{
        .id = "invalid:id",
        .methods = &.{},
    }));
    try std.testing.expectError(error.InvalidBuildKitMethod, builder.openSession(.{
        .id = "session-01",
        .methods = &.{"/health/Check\r\n"},
    }));
    try std.testing.expectError(error.BuildKitSessionRequiresVersion2, builder.build(
        .{ .archive = "" },
        .{ .session_id = "session-01" },
        null,
    ));

    var task = try io.concurrent(serveSessionTest, .{ io, &listener });
    defer _ = task.cancel(io) catch {};

    const methods = [_][]const u8{ "/grpc.health.v1.Health/Check", "/example.Service/Callback" };
    var session = try builder.openSession(.{
        .id = "session-01",
        .methods = &methods,
        .shared_key = "key+\n",
    });
    defer session.deinit();
    try std.testing.expectEqualStrings(http2_preface, try session.reader().take(http2_preface.len));
    try session.writer().writeAll(http2_settings);
    try session.writer().flush();

    client.negotiated_version = .{ .major = 1, .minor = 55 };
    try builder.build(.{ .archive = "" }, .{ .version = "2", .session_id = "session-01" }, null);
    try task.await(io);
}

test "BuildKit session rejects an unexpected upgrade and preserves daemon errors" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();

    var task = try io.concurrent(serveSessionErrors, .{ io, &listener });
    defer _ = task.cancel(io) catch {};
    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const builder = client.requestScope(&diagnostic).images().builder();
    const options: Options = .{ .id = "session-01", .methods = &.{} };
    try std.testing.expectError(error.InvalidUpgrade, builder.openSession(options));
    try std.testing.expectError(error.UnexpectedHttpStatus, builder.openSession(options));
    try std.testing.expectEqualStrings("session rejected", diagnostic.docker_error.?.message.?);
    try task.await(io);
}

const http2_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
const http2_settings = "\x00\x00\x00\x04\x00\x00\x00\x00\x00";

fn serveSessionTest(io: std.Io, listener: *std.Io.net.Server) !void {
    const session = try listener.accept(io);
    defer session.close(io);
    var input: [4096]u8 = undefined;
    var output: [1024]u8 = undefined;
    var reader_io = session.reader(io, &input);
    var writer_io = session.writer(io, &output);
    var server = std.http.Server.init(&reader_io.interface, &writer_io.interface);
    var request = try server.receiveHead();
    try std.testing.expectEqual(std.http.Method.POST, request.head.method);
    try std.testing.expectEqualStrings("/session", request.head.target);

    var headers = request.iterateHeaders();
    var methods_seen: usize = 0;
    var id_seen = false;
    var upgrade_seen = false;
    var key_seen = false;
    var encoded_seen = false;
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, method_header)) {
            const methods = [_][]const u8{ "/grpc.health.v1.Health/Check", "/example.Service/Callback" };
            try std.testing.expect(methods_seen < methods.len);
            try std.testing.expectEqualStrings(methods[methods_seen], header.value);
            methods_seen += 1;
        } else if (std.ascii.eqlIgnoreCase(header.name, id_header)) {
            try std.testing.expectEqualStrings("session-01", header.value);
            id_seen = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, "Upgrade")) {
            try std.testing.expectEqualStrings("h2c", header.value);
            upgrade_seen = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, key_header)) {
            try std.testing.expectEqualStrings("key%2B%0A", header.value);
            key_seen = true;
        } else if (std.ascii.eqlIgnoreCase(header.name, key_header ++ "-Encoded")) {
            try std.testing.expectEqualStrings("1", header.value);
            encoded_seen = true;
        }
    }
    try std.testing.expectEqual(2, methods_seen);
    try std.testing.expect(id_seen and upgrade_seen and key_seen and encoded_seen);
    const writer_interface = &writer_io.interface;
    try writer_interface.writeAll(
        "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n" ++
            http2_preface,
    );
    try writer_interface.flush();
    const reply = try reader_io.interface.take(http2_settings.len);
    try std.testing.expectEqualSlices(u8, http2_settings, reply);

    // Keep the upgraded socket open while the build uses a different connection.
    const build = try listener.accept(io);
    defer build.close(io);
    var build_input: [4096]u8 = undefined;
    var build_output: [1024]u8 = undefined;
    var build_reader = build.reader(io, &build_input);
    var build_writer = build.writer(io, &build_output);
    var build_server = std.http.Server.init(&build_reader.interface, &build_writer.interface);
    var build_request = try build_server.receiveHead();
    try std.testing.expectEqual(std.http.Method.POST, build_request.head.method);
    try std.testing.expectEqualStrings(
        "/v1.55/build?version=2&session=session-01",
        build_request.head.target,
    );
    try build_request.respond("{\"stream\":\"finished\"}\n", .{ .keep_alive = false });
}

fn serveSessionErrors(io: std.Io, listener: *std.Io.net.Server) !void {
    for ([_]bool{ true, false }) |wrong_upgrade| {
        const stream = try listener.accept(io);
        defer stream.close(io);
        var input: [4096]u8 = undefined;
        var output: [1024]u8 = undefined;
        var reader_io = stream.reader(io, &input);
        var writer_io = stream.writer(io, &output);
        var server = std.http.Server.init(&reader_io.interface, &writer_io.interface);
        var request = try server.receiveHead();
        try std.testing.expectEqualStrings("/session", request.head.target);

        if (wrong_upgrade) {
            try writer_io.interface.writeAll(
                "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n",
            );
            try writer_io.interface.flush();
        } else {
            try request.respond("{\"message\":\"session rejected\"}", .{
                .status = .bad_request,
                .keep_alive = false,
            });
        }
    }
}
