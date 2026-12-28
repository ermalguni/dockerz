const std = @import("std");
const Client = @import("../client.zig").Client;
const RequestScope = @import("../client.zig").RequestScope;
const RequestDiagnostic = @import("../client.zig").RequestDiagnostic;
const Endpoints = @import("transfer_endpoints.zig");
const writeEndpointTarget = @import("../http.zig").writeEndpointTarget;
const models = @import("../generated/models.zig");
const progress_stream = @import("progress.zig");

pub const LoadOptions = struct {
    quiet: ?bool = null,
    /// JSON-encoded OCI platform objects; empty loads all platforms in the archive.
    platforms: []const []const u8 = &.{},
    /// Covers the upload and receipt of response headers, not the progress stream.
    timeout: std.Io.Timeout = .none,
};

pub const LoadEvent = struct {
    stream: ?[]const u8 = null,
    status: ?[]const u8 = null,
    id: ?[]const u8 = null,
    progress: ?[]const u8 = null,
    progressDetail: ?models.ProgressDetail = null,
    @"error": ?[]const u8 = null,
    errorDetail: ?models.ErrorDetail = null,
};

pub const SaveOptions = struct {
    platforms: []const []const u8 = &.{},
    timeout: std.Io.Timeout,
};

pub const Transfer = struct {
    scope: RequestScope,

    /// Loads a Docker image archive. The caller retains ownership of the archive bytes.
    /// Pass null to ignore progress, or a handler with onProgress(LoadEvent) !void.
    /// Event data is borrowed until the callback returns.
    pub fn load(
        self: Transfer,
        archive: []const u8,
        options: LoadOptions,
        progress: anytype,
    ) !void {
        return self.loadBody(archive, null, options, progress);
    }

    /// Streams a Docker image archive. The caller retains ownership of the reader.
    /// Progress and failure reporting match `load`.
    pub fn loadReader(
        self: Transfer,
        source: Client.BodyReader,
        options: LoadOptions,
        progress: anytype,
    ) !void {
        return self.loadBody(null, source, options, progress);
    }

    fn loadBody(
        self: Transfer,
        archive: ?[]const u8,
        source: ?Client.BodyReader,
        options: LoadOptions,
        progress: anytype,
    ) !void {
        const allocator = self.scope.client.allocator;
        var target: std.Io.Writer.Allocating = .init(allocator);
        defer target.deinit();

        try writeEndpointTarget(&target.writer, Endpoints.Load, .{}, options);

        var response = try self.scope.request(.{
            .target = target.writer.buffered(),
            .method = .post,
            .payload = archive,
            .payload_reader = source,
            .content_type = "application/x-tar",
            .stream = true,
            .timeout = options.timeout,
        });
        defer response.deinit();

        try progress_stream.consume(LoadEvent, &response, allocator, error.ImageLoadFailed, progress);
    }

    pub fn save(
        self: Transfer,
        name_or_id: []const u8,
        destination: *std.Io.Writer,
        options: SaveOptions,
    ) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);

        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Save,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );

        try self.download(
            target.writer.buffered(),
            destination,
            options.timeout,
        );
    }

    pub fn saveMany(
        self: Transfer,
        names: []const []const u8,
        destination: *std.Io.Writer,
        options: SaveOptions,
    ) !void {
        if (names.len == 0) {
            return error.NoImageSelected;
        }

        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);

        defer target.deinit();

        try writeEndpointTarget(
            &target.writer,
            Endpoints.SaveMany,
            .{},
            .{
                .names = names,
                .platforms = options.platforms,
            },
        );

        try self.download(
            target.writer.buffered(),
            destination,
            options.timeout,
        );
    }

    fn download(
        self: Transfer,
        target: []const u8,
        destination: *std.Io.Writer,
        timeout: std.Io.Timeout,
    ) !void {
        var resp = try self.scope.request(
            .{
                .target = target,
                .versioned = true,
                .method = .get,
                .expected_status = .ok,
                .stream = true,
                .timeout = timeout,
            },
        );
        defer resp.deinit();

        var buffer: [8192]u8 = undefined;
        var body = try resp.reader(&buffer);

        _ = try body.interface.streamRemaining(destination);
    }
};

test "image load uploads tar bytes and reports progress and daemon errors" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const archive = &("\x00\xffarchive\n".* ++ @as([20 * 1024]u8, @splat(0)));
    const failed: LoadTestResponse = .{
        .chunks = &.{"{\"errorDetail\":{\"message\":\"invalid archive\"}}"},
    };
    const responses = [_]LoadTestResponse{
        .{
            .chunked = true,
            .target = "/v1.55/images/load?quiet=true" ++
                "&platform=%7B%22os%22%3A%22linux%22%2C%22architecture%22%3A%22amd64%22%7D" ++
                "&platform=%7B%22os%22%3A%22linux%22%2C%22architecture%22%3A%22arm64%22%7D",
            .chunks = &.{ "{\"status\":\"Loading\"}\r\n\n{\"str", "eam\":\"Loaded image: demo\"}" },
        },
        failed,
        failed,
        .{ .status = .internal_server_error, .chunks = &.{"{\"message\":\"load unavailable\"}"} },
        .{ .target = "/v1.55/build?version=1", .chunks = &.{"{\"stream\":\"Built image\"}"} },
    };
    var task = try io.concurrent(serveLoadTest, .{ io, &listener, archive, &responses });
    defer _ = task.cancel(io) catch {};

    const Handler = struct {
        events: usize = 0,

        pub fn onProgress(self: *@This(), event: LoadEvent) !void {
            switch (self.events) {
                0 => try std.testing.expectEqualStrings("Loading", event.status.?),
                1 => try std.testing.expectEqualStrings("Loaded image: demo", event.stream.?),
                2 => try std.testing.expectEqualStrings("invalid archive", event.errorDetail.?.message.?),
                else => return error.TestUnexpectedResult,
            }
            self.events += 1;
        }
    };
    var handler: Handler = .{};
    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const transfer = client.requestScope(&diagnostic).images().transfer();
    var source: std.Io.Reader = .fixed(archive);
    try transfer.loadReader(.{ .reader = &source }, .{
        .quiet = true,
        .platforms = &.{
            "{\"os\":\"linux\",\"architecture\":\"amd64\"}",
            "{\"os\":\"linux\",\"architecture\":\"arm64\"}",
        },
    }, &handler);
    try std.testing.expectEqual(2, handler.events);
    try std.testing.expectError(error.ImageLoadFailed, transfer.load(archive, .{}, &handler));
    try std.testing.expectEqual(3, handler.events);
    try std.testing.expectError(error.ImageLoadFailed, transfer.load(archive, .{}, null));
    try std.testing.expectError(error.UnexpectedHttpStatus, transfer.load(archive, .{}, null));
    try std.testing.expectEqualStrings("load unavailable", diagnostic.docker_error.?.message.?);

    source = .fixed(&(archive.* ++ "remaining".*));
    try client.images().builder().build(.{ .archive_reader = .{
        .reader = &source,
        .content_length = archive.len,
    } }, .{}, null);
    try std.testing.expectEqual('r', try source.peekByte());
    try task.await(io);
}

const LoadTestResponse = struct {
    target: []const u8 = "/v1.55/images/load",
    status: std.http.Status = .ok,
    chunked: bool = false,
    chunks: []const []const u8,
};

fn serveLoadTest(
    io: std.Io,
    listener: *std.Io.net.Server,
    archive: []const u8,
    responses: []const LoadTestResponse,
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
        try std.testing.expectEqual(std.http.Method.POST, request.head.method);
        try std.testing.expectEqualStrings(response.target, request.head.target);
        try std.testing.expectEqualStrings("application/x-tar", request.head.content_type.?);
        if (response.chunked) {
            try std.testing.expectEqual(.chunked, request.head.transfer_encoding);
            try std.testing.expectEqual(null, request.head.content_length);
        } else {
            try std.testing.expectEqual(.none, request.head.transfer_encoding);
            try std.testing.expectEqual(@as(?u64, archive.len), request.head.content_length);
        }

        var body_buffer: [128]u8 = undefined;
        const body = try request.readerExpectContinue(&body_buffer);
        const upload = try body.allocRemaining(std.testing.allocator, .limited(archive.len + 1));
        defer std.testing.allocator.free(upload);
        try std.testing.expectEqualSlices(u8, archive, upload);

        var chunk_buffer: [32]u8 = undefined;
        var stream = try request.respondStreaming(&chunk_buffer, .{
            .respond_options = .{ .status = response.status, .keep_alive = false },
        });
        for (response.chunks) |chunk| {
            try stream.writer.writeAll(chunk);
            try stream.flush();
        }
        try stream.end();
    }
}
