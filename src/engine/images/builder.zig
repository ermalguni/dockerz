const std = @import("std");
const Client = @import("../client.zig").Client;
const RequestScope = @import("../client.zig").RequestScope;
const Endpoints = @import("builder_endpoints.zig");
const writeEndpointTarget = @import("../http.zig").writeEndpointTarget;
const progress_stream = @import("progress.zig");
const buildkit_session = @import("buildkit_session.zig");

pub const BuildKitSession = buildkit_session.Session;
pub const SessionOptions = buildkit_session.Options;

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
    timeout: std.Io.Timeout = .none,
};

pub const PruneOptions = struct {
    all: ?bool = null,
    filters: ?[]const u8 = null,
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

        const reg_config: ?[]u8 = if (options.registry_config_json) |json|
            try encodeRegistryConfig(self.scope.client.allocator, json)
        else
            null;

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
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);

        defer target.deinit();

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Prune,
            .{},
            options,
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

fn encodeRegistryConfig(
    allocator: std.mem.Allocator,
    json: []const u8,
) ![]u8 {
    const encoder = std.base64.url_safe.Encoder;

    const encoded = try allocator.alloc(
        u8,
        encoder.calcSize(json.len),
    );

    _ = encoder.encode(encoded, json);

    return encoded;
}
