const std = @import("std");
const Client = @import("../client.zig").Client;
const RequestScope = @import("../client.zig").RequestScope;
const Endpoints = @import("builder_endpoints.zig");
const writeEndpointTarget = @import("../http.zig").writeEndpointTarget;
const progress_stream = @import("progress.zig");
const buildkit_session = @import("buildkit_session.zig");
const auth_mod = @import("../auth.zig");
const filters = @import("../filters.zig");

pub const BuildKitSession = buildkit_session.Session;
pub const SessionOptions = buildkit_session.Options;
pub const RegistryAuthEntry = auth_mod.RegistryAuthEntry;
pub const BuildCachePruneFilters = filters.BuildCachePruneFilters;

pub const BuildContext = union(enum) {
    archive: []const u8,
    archive_reader: Client.BodyReader,
    remote: []const u8,
};

pub const BuildOptions = struct {
    version: []const u8 = "1",
    /// Optional session to use with BuildKit (`version = "2"`).
    session_id: ?[]const u8 = null,

    dockerfile: ?[]const u8 = null,
    tags: []const []const u8 = &.{},
    extra_hosts: ?[]const u8 = null,

    quiet: ?bool = null,
    no_cache: ?bool = null,
    pull: ?bool = null,
    remove_intermediate: ?bool = null,
    force_remove: ?bool = null,

    memory: ?i64 = null,
    memory_swap: ?i64 = null,
    cpu_shares: ?i64 = null,
    cpu_set: ?[]const u8 = null,
    cpu_period: ?i64 = null,
    cpu_quota: ?i64 = null,
    shm_size: ?i64 = null,

    cache_from: ?[]const u8 = null,
    build_args: ?[]const u8 = null,
    labels: ?[]const u8 = null,
    outputs: ?[]const u8 = null,

    squash: ?bool = null,
    network_mode: ?[]const u8 = null,
    platform: ?[]const u8 = null,
    target: ?[]const u8 = null,

    registry_config_json: ?[]const u8 = null,
    registry_config: []const RegistryAuthEntry = &.{},
    timeout: std.Io.Timeout = .none,
};

pub const PruneOptions = struct {
    all: ?bool = null,
    filters: ?[]const u8 = null,
    filter: ?filters.BuildCachePruneFilters = null,
    reserved_space: ?i64 = null,
    max_used_space: ?i64 = null,
    min_free_space: ?i64 = null,
    timeout: std.Io.Timeout = .none,
};

pub const PruneResponse = struct {
    CachesDeleted: ?[]const []const u8 = null,
    SpaceReclaimed: ?i64 = null,
};

pub const BuildEvent = struct {
    stream: ?[]const u8 = null,
    id: ?[]const u8 = null,
    status: ?[]const u8 = null,
    progress: ?[]const u8 = null,
    progressDetail: ?std.json.Value = null,
    aux: ?std.json.Value = null,
    @"error": ?[]const u8 = null,
    errorDetail: ?ErrorDetail = null,

    pub const ErrorDetail = struct {
        code: ?i64 = null,
        message: ?[]const u8 = null,
    };
};

pub const Builder = struct {
    scope: RequestScope,

    /// Opens a callback connection for a caller-provided HTTP/2 gRPC server.
    pub fn openSession(self: Builder, options: SessionOptions) !BuildKitSession {
        return buildkit_session.open(self.scope, options);
    }

    pub fn build(
        self: Builder,
        context: BuildContext,
        options: BuildOptions,
        progress: anytype,
    ) !void {
        if (options.session_id) |id| {
            if (!std.mem.eql(u8, options.version, "2")) return error.BuildKitSessionRequiresVersion2;
            try buildkit_session.validateId(id);
        }

        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);

        defer target.deinit();

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Build,
            .{},
            options,
        );

        if (context == .remote) {
            try target.writer.writeAll("&remote=");
            const component: std.Uri.Component = .{ .raw = context.remote };
            try component.formatEscaped(&target.writer);
        }

        if (options.registry_config_json != null and options.registry_config.len != 0) {
            return error.ConflictingRegistryConfig;
        }

        const reg_config: ?[]u8 = if (options.registry_config_json) |json|
            try auth_mod.encodeBase64UrlAlloc(self.scope.client.allocator, json)
        else if (options.registry_config.len != 0) blk: {
            var cfg = try auth_mod.RegistryConfigBuilder.fromEntries(self.scope.client.allocator, options.registry_config);
            defer cfg.deinit();
            break :blk try cfg.encodeHeaderAlloc(self.scope.client.allocator);
        } else null;

        defer {
            if (reg_config) |encoded| {
                self.scope.client.allocator.free(encoded);
            }
        }

        var resp = try self.scope.request(
            .{
                .target = target.writer.buffered(),
                .versioned = true,
                .method = .post,
                .expected_status = .ok,
                .payload = if (context == .archive) context.archive else null,
                .payload_reader = if (context == .archive_reader) context.archive_reader else null,
                .content_type = if (context != .remote)
                    "application/x-tar"
                else
                    null,
                .registry_config = reg_config,
                .stream = true,
                .timeout = options.timeout,
            },
        );
        defer resp.deinit();

        try progress_stream.consume(BuildEvent, &resp, self.scope.client.allocator, error.BuildFailed, progress);
    }

    pub fn prune(
        self: Builder,
        options: PruneOptions,
    ) !std.json.Parsed(PruneResponse) {
        const resolved_filters = try filters.resolve(self.scope.client.allocator, options.filters, options.filter);
        defer resolved_filters.deinit(self.scope.client.allocator);

        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);

        defer target.deinit();

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Prune,
            .{},
            .{
                .all = options.all,
                .filters = resolved_filters.slice(),
                .reserved_space = options.reserved_space,
                .max_used_space = options.max_used_space,
                .min_free_space = options.min_free_space,
            },
        );

        return try self.scope.getJson(
            PruneResponse,
            .{
                .target = target.writer.buffered(),
                .versioned = true,
                .method = .post,
                .expected_status = .ok,
                .timeout = options.timeout,
            },
        );
    }
};

test "builder encodes typed registry_config into X-Registry-Config and build prune filters" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const Serve = struct {
        fn run(server_io: std.Io, server_listener: *std.Io.net.Server) !void {
            // 1. POST /v1.55/build
            {
                const stream = try server_listener.accept(server_io);
                defer stream.close(server_io);
                var in_buf: [4096]u8 = undefined;
                var out_buf: [1024]u8 = undefined;
                var reader = stream.reader(server_io, &in_buf);
                var writer = stream.writer(server_io, &out_buf);
                var server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = try server.receiveHead();
                try std.testing.expectEqualStrings("/v1.55/build?version=1", req.head.target);

                var found_header: ?[]const u8 = null;
                var it = req.iterateHeaders();
                while (it.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "X-Registry-Config")) {
                        found_header = h.value;
                    }
                }
                const encoded = found_header orelse return error.TestUnexpectedResult;
                const dec_len = try std.base64.url_safe.Decoder.calcSizeForSlice(encoded);
                const decoded = try std.testing.allocator.alloc(u8, dec_len);
                defer std.testing.allocator.free(decoded);
                try std.base64.url_safe.Decoder.decode(decoded, encoded);
                try std.testing.expectEqualStrings(
                    "{\"ghcr.io\":{\"username\":\"bob\",\"password\":\"pw\",\"serveraddress\":\"ghcr.io\"}}",
                    decoded,
                );
                try req.respond("{\"stream\":\"Built\"}\n", .{ .status = .ok, .keep_alive = false });
            }

            // 2. POST /v1.55/build/prune
            {
                const stream = try server_listener.accept(server_io);
                defer stream.close(server_io);
                var in_buf: [4096]u8 = undefined;
                var out_buf: [1024]u8 = undefined;
                var reader = stream.reader(server_io, &in_buf);
                var writer = stream.writer(server_io, &out_buf);
                var server = std.http.Server.init(&reader.interface, &writer.interface);
                var req = try server.receiveHead();
                try std.testing.expectEqualStrings(
                    "/v1.55/build/prune?filters=%7B%22inuse%22%3A%5B%22false%22%5D%7D",
                    req.head.target,
                );
                try req.respond("{\"SpaceReclaimed\":42}", .{ .status = .ok, .keep_alive = false });
            }
        }
    };

    var task = try io.concurrent(Serve.run, .{ io, &listener });
    defer _ = task.cancel(io) catch {};

    var client = try Client.init(allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    try std.testing.expectError(error.ConflictingRegistryConfig, client.images().builder().build(
        .{ .archive = "tar" },
        .{
            .registry_config_json = "{}",
            .registry_config = &.{.{ .server = "ghcr.io", .auth = auth_mod.Auth.credentials("bob", "pw", null) }},
        },
        null,
    ));

    try client.images().builder().build(
        .{ .archive = "tar" },
        .{ .registry_config = &.{.{ .server = "ghcr.io", .auth = auth_mod.Auth.credentials("bob", "pw", null) }} },
        null,
    );

    const pruned = try client.images().builder().prune(.{
        .filter = .{ .inuse = false },
    });
    defer pruned.deinit();
    try std.testing.expectEqual(@as(i64, 42), pruned.value.SpaceReclaimed.?);
    try task.await(io);
}
