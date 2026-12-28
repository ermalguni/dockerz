const std = @import("std");
const dusty = @import("dusty");
const Client = @import("../client.zig").Client;
const RequestScope = @import("../client.zig").RequestScope;
const RequestDiagnostic = @import("../client.zig").RequestDiagnostic;
const models = @import("../generated/models.zig");
const writeEndpointTarget = @import("../http.zig").writeEndpointTarget;
const Endpoints = @import("endpoints.zig");
const docker_stream = @import("stream.zig");
const filters = @import("../filters.zig");
pub const builders = @import("builders.zig");

pub const HostConfigBuilder = builders.HostConfigBuilder;
pub const HostConfigSpec = builders.HostConfigSpec;
pub const NetworkingConfigBuilder = builders.NetworkingConfigBuilder;
pub const EndpointConfig = builders.EndpointConfig;
pub const EndpointSpec = builders.EndpointSpec;
pub const StringMapBuilder = builders.StringMapBuilder;
pub const NetworkMode = builders.NetworkMode;
pub const RestartPolicy = builders.RestartPolicy;
pub const PortProtocol = builders.PortProtocol;
pub const PortBinding = builders.PortBinding;
pub const MountSpec = builders.MountSpec;
pub const HostMapping = builders.HostMapping;
pub const LogConfig = builders.LogConfig;
pub const KeyValue = builders.KeyValue;
pub const ContainerFilters = filters.ContainerFilters;
pub const ContainerPruneFilters = filters.ContainerPruneFilters;

pub const StreamFormat = docker_stream.Format;
pub const StreamOutput = docker_stream.Output;

const directory = @import("directory.zig");
pub const DirectoryEntry = directory.Entry;
pub const DirectoryListing = directory.Listing;
pub const ListDirectoryOptions = directory.Options;
const walk = @import("walk.zig");
pub const WalkDirectoryOptions = walk.Options;
pub const ListDirectoryExecOptions = walk.Options;
pub const PathListing = walk.Listing;

pub const ArchiveOptions = struct {
    /// Maximum tar bytes to write. Null leaves the stream unbounded.
    max_archive_bytes: ?u64 = null,
    /// Applies through receipt of response headers, not the streamed body.
    timeout: std.Io.Timeout = .none,
};

pub const UploadArchiveOptions = struct {
    /// If true, unpacking fails when an existing directory would be replaced
    /// with a non-directory or vice versa.
    no_overwrite_dir_non_dir: ?bool = null,
    /// If true, copies UID/GID maps to the destination file or directory.
    copy_uid_gid: ?bool = null,
    /// Applies to the HTTP upload request and response.
    timeout: std.Io.Timeout = .none,
};

pub const UploadArchiveReaderOptions = struct {
    /// Maximum tar bytes to send before failing with `error.ArchiveTooLarge`.
    /// An oversized chunked upload may already have sent data to the daemon.
    max_archive_bytes: ?usize = null,
    /// Number of bytes to send. Null sends a chunked body, reading until EOF.
    content_length: ?u64 = null,
    /// If true, unpacking fails when an existing directory would be replaced
    /// with a non-directory or vice versa.
    no_overwrite_dir_non_dir: ?bool = null,
    /// If true, copies UID/GID maps to the destination file or directory.
    copy_uid_gid: ?bool = null,
    /// Applies to the HTTP upload request and response.
    timeout: std.Io.Timeout = .none,
};

pub const ReadFileOptions = struct {
    /// Maximum regular-file payload size, excluding tar headers and padding.
    max_file_bytes: u64,
    /// Applies through receipt of response headers, not the streamed body.
    timeout: std.Io.Timeout = .none,
};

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

pub const AttachOptions = struct {
    detach_keys: ?[]const u8 = null,
    /// Replay previous logs before any live output.
    logs: bool = false,
    stream: bool = true,
    stdin: bool = false,
    stdout: bool = true,
    stderr: bool = true,

    fn validate(self: AttachOptions) !void {
        if (!self.stream and !self.logs) return error.NoAttachSource;
        if (self.stdin and !self.stream) return error.AttachStdinRequiresStream;
        if (!self.stdin and !self.stdout and !self.stderr) return error.NoAttachChannels;
    }
};

/// Owns the upgraded connection. Do not copy. The client must outlive it.
/// One task may read and one may write; stop both before calling deinit.
pub const AttachSession = struct {
    response: dusty.ClientResponse,
    format: StreamFormat,
    stdin: bool,

    /// Wire bytes: raw for TTYs, framed otherwise. Use copyOutput to demultiplex.
    pub fn reader(self: *AttachSession) *std.Io.Reader {
        return self.response.transport.reader;
    }

    /// Null unless stdin was requested. Flush after writing interactive input.
    pub fn writer(self: *AttachSession) ?*std.Io.Writer {
        return if (self.stdin) self.response.transport.writer else null;
    }

    /// Drains output until disconnect and flushes it as it arrives.
    /// TTY output goes to stdout. Omitted writers discard their channels.
    /// Do not read from reader while this is running.
    pub fn copyOutput(self: *AttachSession, output: StreamOutput) !void {
        docker_stream.copyBody(self.reader(), self.format, output, true) catch |err|
            return if (err == error.ReadFailed)
                self.response.transport.getReadError() orelse err
            else
                err;
    }

    pub fn deinit(self: *AttachSession) void {
        self.response.deinit();
        self.* = undefined;
    }
};

/// Owns the WebSocket. Do not copy. The client must outlive it.
/// One task may receive while another sends; stop both before calling deinit.
pub const WebSocketAttachSession = struct {
    websocket: dusty.WebSocketClient,
    stdin: bool,

    pub fn send(self: *WebSocketAttachSession, input: []const u8) !void {
        if (!self.stdin) return error.AttachStdinDisabled;
        try self.websocket.send(.binary, input);
    }

    /// Returns merged output, borrowed until the next receive. Null means EOF.
    pub fn receive(self: *WebSocketAttachSession) !?[]const u8 {
        const message = self.websocket.receive() catch |err| switch (err) {
            error.EndOfStream => return null,
            error.SocketUnconnected, error.ConnectionResetByPeer => {
                // Docker can disconnect before Dusty flushes its control reply.
                // Keep read-side connection failures visible to the caller.
                if (self.websocket.ws.transport.getReadError() != null) return err;
                return null;
            },
            else => return err,
        };
        return switch (message.type) {
            .binary, .text => message.data,
            .close => null,
            else => return error.InvalidAttachWebSocketMessage,
        };
    }

    pub fn deinit(self: *WebSocketAttachSession) void {
        self.websocket.deinit();
        self.* = undefined;
    }
};

pub const ResizeOptions = struct {
    rows: u32,
    columns: u32,
    timeout: std.Io.Timeout = .none,
};

pub const TopOptions = struct {
    /// Null lets Docker use its default ps arguments (`-ef`).
    ps_args: ?[]const u8 = null,
    timeout: std.Io.Timeout = .none,
};

pub const ChangesOptions = struct {
    timeout: std.Io.Timeout = .none,
};

pub const Stats = models.ContainerStatsResponse;

pub const StatsOptions = struct {
    /// Skip waiting for a second sampling cycle; previous CPU counters may be absent.
    one_shot: bool = false,
    timeout: std.Io.Timeout = .none,
};

pub const StatsStreamOptions = struct {
    /// Maximum bytes per JSON line, excluding the newline.
    max_sample_bytes: usize = 256 * 1024,
    /// Applies through receipt of response headers, not the streamed body.
    timeout: std.Io.Timeout = .none,
};

pub const ListOptions = struct {
    all: ?bool = null,
    limit: ?u32 = null,
    filters: ?[]const u8 = null,
    filter: ?filters.ContainerFilters = null,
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

pub const ExecStatus = struct {
    running: bool,
    /// Null while running or when the daemon has not reported an exit code.
    exit_code: ?i64,
};

const ExecMode = enum { attached, interactive, detached };

/// Owns the upgraded connection and exec ID. Do not copy. The client must outlive it.
/// One task may read and one may write; stop both before calling deinit.
pub const ExecSession = struct {
    client: *Client,
    id: std.json.Parsed(models.IDResponse),
    response: @import("dusty").ClientResponse,
    timeout: std.Io.Timeout,

    pub fn reader(self: *ExecSession) *std.Io.Reader {
        return self.response.transport.reader;
    }

    /// Flush after writing interactive input.
    pub fn writer(self: *ExecSession) *std.Io.Writer {
        return self.response.transport.writer;
    }

    pub fn resize(self: *const ExecSession, size: struct {
        rows: u32,
        columns: u32,
        diagnostic: ?*RequestDiagnostic = null,
    }) !void {
        const scope = self.client.requestScope(size.diagnostic);
        var target: std.Io.Writer.Allocating = .init(self.client.allocator);
        defer target.deinit();
        const id: std.Uri.Component = .{ .raw = self.id.value.Id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.ExecResize,
            .{std.fmt.alt(id, .formatEscaped)},
            .{ .rows = @as(?u64, size.rows), .columns = @as(?u64, size.columns) },
        );
        var response = try scope.request(.{
            .target = target.writer.buffered(),
            .method = .post,
            .timeout = self.timeout,
        });
        response.deinit();
    }

    pub fn exitCode(self: *const ExecSession, diagnostic: ?*RequestDiagnostic) !i64 {
        const scope = self.client.requestScope(diagnostic);
        return scope.containers().execExitCode(self.id.value.Id, self.timeout);
    }

    pub fn deinit(self: *ExecSession) void {
        self.response.deinit();
        self.id.deinit();
        self.* = undefined;
    }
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

pub const UpdateOptions = struct {
    timeout: std.Io.Timeout = .none,
};

pub const ContainerUpdateRequest = struct {
    resources: models.Resources = .{},
    restart_policy: ?models.RestartPolicy = null,

    pub fn jsonStringify(self: ContainerUpdateRequest, json_string: *std.json.Stringify) !void {
        try json_string.beginObject();

        // Docker expects resource fields at the same level as RestartPolicy.
        inline for (comptime std.meta.fieldNames(models.Resources)) |field_name| {
            if (@field(self.resources, field_name)) |value| {
                try json_string.objectField(field_name);
                try json_string.write(value);
            }
        }

        if (self.restart_policy) |policy| {
            try json_string.objectField("RestartPolicy");
            try json_string.write(policy);
        }

        try json_string.endObject();
    }
};

pub const RemoveOptions = struct {
    force: ?bool = null,
    volumes: ?bool = null,
    link: ?bool = null,
};

pub const PruneOptions = struct {
    labels: ?[]const []const u8 = null,
    exclude_labels: ?[]const []const u8 = null,
    filter: ?filters.ContainerPruneFilters = null,
};

pub const PruneResponse = struct {
    ContainersDeleted: ?[]const []const u8 = null,
    SpaceReclaimed: ?i64 = null,
};

pub const ContainerCreateRequest = struct {
    config: models.ContainerConfig,
    host_config: ?models.HostConfig = null,
    networking_config: ?models.NetworkingConfig = null,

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
    scope: RequestScope,

    pub fn list(self: Containers, options: ListOptions) !std.json.Parsed([]const models.ContainerSummary) {
        const allocator = self.scope.client.allocator;
        const resolved_filters = try filters.resolve(allocator, options.filters, options.filter);
        defer resolved_filters.deinit(allocator);

        var target: std.Io.Writer.Allocating = .init(allocator);
        defer target.deinit();

        const writer = &target.writer;

        try writeEndpointTarget(
            &target.writer,
            Endpoints.List,
            .{},
            .{
                .all = options.all,
                .limit = options.limit,
                .filters = resolved_filters.slice(),
            },
        );

        return self.scope.getJson([]const models.ContainerSummary, .{
            .target = writer.buffered(),
            .versioned = true,
        });
    }

    pub fn get(self: Containers, name_or_id: []const u8) !std.json.Parsed(models.ContainerInspectResponse) {
        return self.getWithTimeout(name_or_id, Client.RequestOptions.default_timeout);
    }

    pub fn getWithTimeout(
        self: Containers,
        name_or_id: []const u8,
        timeout: std.Io.Timeout,
    ) !std.json.Parsed(models.ContainerInspectResponse) {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        return self.scope.getJson(models.ContainerInspectResponse, .{
            .target = target.writer.buffered(),
            .versioned = true,
            .timeout = timeout,
        });
    }

    pub fn create(self: Containers, request: ContainerCreateRequest, options: CreateOptions) !std.json.Parsed(models.ContainerCreateResponse) {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const writer = &target.writer;

        try writeEndpointTarget(
            writer,
            Endpoints.Create,
            .{},
            options,
        );

        const payload = try std.json.Stringify.valueAlloc(
            self.scope.client.allocator,
            request,
            .{
                .emit_null_optional_fields = false,
            },
        );
        defer self.scope.client.allocator.free(payload);

        return self.scope.getJson(models.ContainerCreateResponse, .{
            .target = writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .created,
            .payload = payload,
            .content_type = "application/json",
        });
    }

    pub fn start(self: Containers, name_or_id: []const u8, options: StartOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
            .additional_expected_status = .not_modified,
        });
        defer resp.deinit();
    }

    /// Streams Docker's tar archive verbatim. The caller owns and flushes the writer.
    /// On failure, the writer may contain partial output.
    pub fn downloadArchive(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        destination: *std.Io.Writer,
        options: ArchiveOptions,
    ) !void {
        var response = try self.requestArchive(name_or_id, path, options.timeout);
        defer response.deinit();
        try copyArchiveResponse(&response, destination, options.max_archive_bytes);
    }

    /// Streams the container filesystem as a tar archive, excluding mounted volume contents.
    /// The caller owns and flushes the writer. On failure it may contain partial output.
    pub fn exportFilesystem(
        self: Containers,
        name_or_id: []const u8,
        destination: *std.Io.Writer,
        options: ArchiveOptions,
    ) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Export,
            .{std.fmt.alt(id, .formatEscaped)},
            .{},
        );

        var response = try self.scope.request(.{
            .target = target.writer.buffered(),
            .stream = true,
            .timeout = options.timeout,
        });
        defer response.deinit();
        try copyArchiveResponse(&response, destination, options.max_archive_bytes);
    }

    /// Uploads a tar archive (uncompressed or gzip/bzip2/xz-compressed) to be
    /// extracted into an existing directory `path` inside the container.
    pub fn uploadArchive(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        archive: []const u8,
        options: UploadArchiveOptions,
    ) !void {
        return self.uploadArchiveBody(name_or_id, path, archive, null, options);
    }

    fn uploadArchiveBody(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        archive: ?[]const u8,
        source: ?Client.BodyReader,
        options: UploadArchiveOptions,
    ) !void {
        if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null)
            return error.InvalidContainerPath;

        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.UploadArchive,
            .{std.fmt.alt(id, .formatEscaped)},
            .{
                .path = path,
                .no_overwrite_dir_non_dir = options.no_overwrite_dir_non_dir,
                .copy_uid_gid = options.copy_uid_gid,
            },
        );

        var response = try self.scope.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .put,
            .expected_status = .ok,
            .payload = archive,
            .payload_reader = source,
            .content_type = "application/x-tar",
            .timeout = options.timeout,
        });
        defer response.deinit();
    }

    /// Streams a tar archive from `source` for Docker to extract at `path`.
    /// A failed upload may leave partially extracted files.
    pub fn uploadArchiveReader(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        source: *std.Io.Reader,
        options: UploadArchiveReaderOptions,
    ) !void {
        self.uploadArchiveBody(name_or_id, path, null, .{
            .reader = source,
            .content_length = options.content_length,
            .max_bytes = options.max_archive_bytes,
        }, .{
            .no_overwrite_dir_non_dir = options.no_overwrite_dir_non_dir,
            .copy_uid_gid = options.copy_uid_gid,
            .timeout = options.timeout,
        }) catch |err| switch (err) {
            error.RequestBodyTooLarge => return error.ArchiveTooLarge,
            else => return err,
        };
    }

    /// Streams only the payload of a single regular-file archive entry.
    /// The caller owns and flushes the writer, which may contain partial output on failure.
    pub fn readFile(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        destination: *std.Io.Writer,
        options: ReadFileOptions,
    ) !void {
        var response = try self.requestArchive(name_or_id, path, options.timeout);
        defer response.deinit();

        var buffer: [4096]u8 = undefined;
        var body = try response.reader(&buffer);
        copyArchiveFile(&body.interface, destination, options.max_file_bytes) catch |err|
            return if (err == error.ReadFailed) body.err orelse err else err;
    }

    /// Lists the immediate children of an absolute container path, in unspecified order.
    /// Uses Docker's tar archive endpoint first (works on stopped and distroless containers),
    /// and falls back to `listDirectoryExec` if the archive exceeds `max_archive_bytes`.
    /// The caller owns the returned listing and must call deinit.
    pub fn listDirectory(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        options: ListDirectoryOptions,
    ) !DirectoryListing {
        if (path.len == 0 or path[0] != '/' or std.mem.findScalar(u8, path, 0) != null)
            return error.InvalidContainerPath;

        const tar_result: anyerror!DirectoryListing = tar: {
            // A trailing dot makes Docker rebase the root archive to relative names.
            const archive_path = if (std.mem.eql(u8, path, "/")) "/." else path;
            var response = try self.requestArchive(name_or_id, archive_path, options.timeout);
            defer response.deinit();

            var buffer: [4096]u8 = undefined;
            var body = try response.reader(&buffer);
            break :tar directory.read(self.scope.client.allocator, &body.interface, options) catch |err|
                if (err == error.ReadFailed) body.err orelse err else err;
        };

        return tar_result catch |err| switch (err) {
            error.ResponseTooLarge => self.listDirectoryExec(name_or_id, path, .{
                .max_entries = options.max_entries,
                .timeout = options.timeout,
            }) catch |exec_err| switch (exec_err) {
                error.Conflict,
                error.ShellNotInstalled,
                error.BadRequest,
                error.InternalServerError,
                => return error.ResponseTooLarge,
                else => return exec_err,
            },
            else => return err,
        };
    }

    /// Lists the immediate children of an absolute container path using a POSIX `/bin/sh` exec,
    /// returning typed `DirectoryEntry` items (including regular-file sizes when `stat` is present).
    /// Works on Debian/Ubuntu (`dash`) and Alpine/BusyBox (`ash`) without reading file contents.
    /// The caller owns the returned listing and must call deinit.
    pub fn listDirectoryExec(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        options: ListDirectoryExecOptions,
    ) !DirectoryListing {
        if (path.len == 0 or path[0] != '/' or std.mem.findScalar(u8, path, 0) != null)
            return error.InvalidContainerPath;

        const script =
            "set +f\n" ++
            "d=${1%/}\n" ++
            "[ -e \"$1\" ] || [ -L \"$1\" ] || { printf 'sh: %s: No such file or directory\\n' \"$1\" >&2; exit 1; }\n" ++
            "[ -d \"$1\" ] || { printf 'sh: %s: Not a directory\\n' \"$1\" >&2; exit 1; }\n" ++
            "[ -r \"$1\" ] || { printf 'sh: %s: Permission denied\\n' \"$1\" >&2; exit 1; }\n" ++
            "for p in \"$d\"/* \"$d\"/.*; do\n" ++
            "  b=${p##*/}\n" ++
            "  case \"$b\" in .|..) continue;; esac\n" ++
            "  [ -e \"$p\" ] || [ -L \"$p\" ] || continue\n" ++
            "  if [ -L \"$p\" ]; then t=l; s=\"\"\n" ++
            "  elif [ -d \"$p\" ]; then t=d; s=\"\"\n" ++
            "  elif [ -f \"$p\" ]; then t=f; s=$(stat -c '%s' \"$p\" 2>/dev/null) || s=\"\"\n" ++
            "  else t=s; s=\"\"\n" ++
            "  fi\n" ++
            "  printf '%s\\t%s\\t%s\\0' \"$t\" \"$s\" \"$b\"\n" ++
            "done";

        var listing = DirectoryListing{ .entries = &.{}, .arena = .init(self.scope.client.allocator) };
        errdefer listing.deinit();

        var entries: std.ArrayList(DirectoryEntry) = .empty;
        defer entries.deinit(self.scope.client.allocator);

        var stdout_buf: [4096]u8 = undefined;
        var entry_writer = walk.EntryCollectorWriter.init(
            self.scope.client.allocator,
            listing.arena.allocator(),
            &entries,
            &stdout_buf,
            options.max_entries,
            options.max_path_bytes,
        );
        defer entry_writer.deinit();

        const stderr_buf = try self.scope.client.allocator.alloc(u8, options.max_stderr_bytes);
        defer self.scope.client.allocator.free(stderr_buf);
        var stderr_io_buf: [512]u8 = undefined;
        var stderr_writer = walk.BoundedWriter.init(stderr_buf, &stderr_io_buf);

        const exit_code = self.exec(
            name_or_id,
            .{
                .command = &.{ "/bin/sh", "-c", script, "_", path },
                .timeout = options.timeout,
            },
            .{
                .stdout = &entry_writer.interface,
                .stderr = &stderr_writer.interface,
            },
        ) catch |err| {
            return entry_writer.collect_err orelse err;
        };

        if (exit_code != 0) {
            return walk.mapExecError(exit_code, stderr_writer.buffered());
        }
        entry_writer.interface.flush() catch |err| return entry_writer.collect_err orelse err;
        if (entry_writer.pending.items.len != 0) return error.InvalidDirectoryEntry;

        listing.entries = try listing.arena.allocator().dupe(DirectoryEntry, entries.items);
        return listing;
    }

    /// Lists the immediate children of an absolute container path using `find -print0` via exec.
    /// Returns full paths. The caller owns the returned listing and must call deinit.
    pub fn walkDirectory(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        options: WalkDirectoryOptions,
    ) !PathListing {
        if (path.len == 0 or path[0] != '/' or std.mem.findScalar(u8, path, 0) != null)
            return error.InvalidContainerPath;

        var listing = PathListing{ .paths = &.{}, .arena = .init(self.scope.client.allocator) };
        errdefer listing.deinit();

        var paths: std.ArrayList([]const u8) = .empty;
        defer paths.deinit(self.scope.client.allocator);

        var stdout_buf: [4096]u8 = undefined;
        var path_writer = walk.PathCollectorWriter.init(
            self.scope.client.allocator,
            listing.arena.allocator(),
            &paths,
            &stdout_buf,
            options.max_entries,
            options.max_path_bytes,
        );
        defer path_writer.deinit();

        const stderr_buf = try self.scope.client.allocator.alloc(u8, options.max_stderr_bytes);
        defer self.scope.client.allocator.free(stderr_buf);
        var stderr_io_buf: [512]u8 = undefined;
        var stderr_writer = walk.BoundedWriter.init(stderr_buf, &stderr_io_buf);

        const exit_code = self.exec(
            name_or_id,
            .{
                .command = &.{ "find", path, "-mindepth", "1", "-maxdepth", "1", "-print0" },
                .timeout = options.timeout,
            },
            .{
                .stdout = &path_writer.interface,
                .stderr = &stderr_writer.interface,
            },
        ) catch |err| {
            return path_writer.collect_err orelse err;
        };

        if (exit_code != 0) {
            return walk.mapFindError(stderr_writer.buffered());
        }
        path_writer.interface.flush() catch |err| return path_writer.collect_err orelse err;
        if (path_writer.pending.items.len != 0) return error.InvalidDirectoryEntry;

        listing.paths = try listing.arena.allocator().dupe([]const u8, paths.items);
        return listing;
    }

    fn requestArchive(
        self: Containers,
        name_or_id: []const u8,
        path: []const u8,
        timeout: std.Io.Timeout,
    ) !@import("dusty").ClientResponse {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Archive,
            .{std.fmt.alt(id, .formatEscaped)},
            .{ .path = path },
        );
        return self.scope.request(.{
            .target = target.writer.buffered(),
            .stream = true,
            .timeout = timeout,
        });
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

        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var response = try self.scope.request(.{
            .target = target.writer.buffered(),
            .stream = true,
            .timeout = options.timeout,
        });
        defer response.deinit();

        try docker_stream.copy(&response, format, output, options.follow);
    }

    /// Attaches to the container's main process via an HTTP TCP upgrade.
    pub fn attach(
        self: Containers,
        name_or_id: []const u8,
        options: AttachOptions,
    ) !AttachSession {
        try options.validate();
        const version = self.scope.client.negotiated_version orelse
            return error.ApiVersionNotNegotiated;
        // Before v1.42, Docker labeled both stream formats as raw.
        const inspected = if (version.order(.{ .major = 1, .minor = 42 }) == .lt)
            try self.get(name_or_id)
        else
            null;
        defer if (inspected) |value| value.deinit();

        const container = if (inspected) |value|
            value.value.Id orelse return error.InvalidContainerInspect
        else
            name_or_id;
        const legacy_format: ?StreamFormat = if (inspected) |value| format: {
            const config = value.value.Config orelse return error.InvalidContainerInspect;
            const tty = config.Tty orelse return error.InvalidContainerInspect;
            break :format if (tty) .raw else .multiplexed;
        } else null;

        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();
        const id: std.Uri.Component = .{ .raw = container };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Attach,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );

        var response = try self.scope.request(.{
            .target = target.writer.buffered(),
            .method = .post,
            .expected_status = .switching_protocols,
            .upgrade_tcp = true,
        });
        errdefer response.deinit();

        const format = legacy_format orelse try attachStreamFormat(&response);
        return .{ .response = response, .format = format, .stdin = options.stdin };
    }

    /// Attaches via WebSocket. Docker merges stdout and stderr into one stream.
    pub fn attachWebSocket(
        self: Containers,
        name_or_id: []const u8,
        options: AttachOptions,
    ) !WebSocketAttachSession {
        try options.validate();
        const version = self.scope.client.negotiated_version orelse
            return error.ApiVersionNotNegotiated;
        if (version.order(.{ .major = 1, .minor = 42 }) == .lt) {
            // Older daemons ignore the channel flags and always attach all three.
            if (!options.stdin or !options.stdout or !options.stderr)
                return error.UnsupportedWebSocketAttachChannels;
        }

        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();
        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.AttachWebSocket,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );
        return .{
            .websocket = try self.scope.client.connectWebSocket(target.writer.buffered()),
            .stdin = options.stdin,
        };
    }

    /// Resizes the main process's TTY, not an exec session's TTY.
    pub fn resize(self: Containers, name_or_id: []const u8, options: ResizeOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();
        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Resize,
            .{std.fmt.alt(id, .formatEscaped)},
            .{ .rows = @as(u64, options.rows), .columns = @as(u64, options.columns) },
        );
        var response = try self.scope.request(.{
            .target = target.writer.buffered(),
            .method = .post,
            .timeout = options.timeout,
        });
        response.deinit();
    }

    /// Starts a command with attached stdin and a TTY. Read output until EOF
    /// before requesting the exit code.
    pub fn execInteractive(
        self: Containers,
        name_or_id: []const u8,
        options: ExecOptions,
    ) !ExecSession {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();
        const created = try self.execCreate(&target, name_or_id, options, .interactive);
        errdefer created.deinit();

        const response = try self.execStart(&target, created.value.Id, .interactive, options.timeout);
        return .{
            .client = self.scope.client,
            .id = created,
            .response = response,
            .timeout = options.timeout,
        };
    }

    /// Runs a command without stdin or a TTY, flushing output as it arrives.
    /// Omit either writer to discard that channel. Nonzero exit codes are returned as values.
    pub fn exec(
        self: Containers,
        name_or_id: []const u8,
        options: ExecOptions,
        output: StreamOutput,
    ) !i64 {
        const allocator = self.scope.client.allocator;
        var target: std.Io.Writer.Allocating = .init(allocator);
        defer target.deinit();

        const created = try self.execCreate(&target, name_or_id, options, .attached);
        defer created.deinit();

        {
            var response = try self.execStart(&target, created.value.Id, .attached, options.timeout);
            defer response.deinit();

            // Non-TTY exec is framed even if Docker sends a raw-stream Content-Type.
            try docker_stream.copy(&response, .multiplexed, output, true);
        }

        return self.execExitCode(created.value.Id, options.timeout);
    }

    /// Starts a command without attaching stdin or output, then returns its exec ID.
    /// The caller owns the parsed ID and must deinit it. Use execStatus to poll the command.
    pub fn execDetached(
        self: Containers,
        name_or_id: []const u8,
        options: ExecOptions,
    ) !std.json.Parsed(models.IDResponse) {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const created = try self.execCreate(&target, name_or_id, options, .detached);
        errdefer created.deinit();

        var response = try self.execStart(&target, created.value.Id, .detached, options.timeout);
        response.deinit();
        return created;
    }

    fn execStart(
        self: Containers,
        target: *std.Io.Writer.Allocating,
        exec_id: []const u8,
        mode: ExecMode,
        timeout: std.Io.Timeout,
    ) !dusty.ClientResponse {
        const id: std.Uri.Component = .{ .raw = exec_id };
        target.clearRetainingCapacity();
        try writeEndpointTarget(
            &target.writer,
            Endpoints.ExecStart,
            .{std.fmt.alt(id, .formatEscaped)},
            .{},
        );
        return self.scope.request(.{
            .target = target.writer.buffered(),
            .method = .post,
            .expected_status = if (mode == .interactive) .switching_protocols else .ok,
            .content_type = "application/json",
            .payload = switch (mode) {
                .attached => "{\"Detach\":false,\"Tty\":false}",
                .interactive => "{\"Detach\":false,\"Tty\":true}",
                .detached => "{\"Detach\":true,\"Tty\":false}",
            },
            .stream = mode == .attached,
            .upgrade_tcp = mode == .interactive,
            .timeout = timeout,
        });
    }

    fn execCreate(
        self: Containers,
        target: *std.Io.Writer.Allocating,
        name_or_id: []const u8,
        options: ExecOptions,
        mode: ExecMode,
    ) !std.json.Parsed(models.IDResponse) {
        const container_id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.ExecCreate,
            .{std.fmt.alt(container_id, .formatEscaped)},
            .{},
        );
        const allocator = self.scope.client.allocator;
        const payload = try std.json.Stringify.valueAlloc(allocator, .{
            .Cmd = options.command,
            .Env = options.environment,
            .User = options.user,
            .WorkingDir = options.working_dir,
            .AttachStdin = mode == .interactive,
            .AttachStdout = mode != .detached,
            .AttachStderr = mode != .detached,
            .Tty = mode == .interactive,
        }, .{ .emit_null_optional_fields = false });
        defer allocator.free(payload);
        return self.scope.getJson(models.IDResponse, .{
            .target = target.writer.buffered(),
            .method = .post,
            .expected_status = .created,
            .content_type = "application/json",
            .payload = payload,
            .timeout = options.timeout,
        });
    }

    /// Inspects an exec ID without waiting for the command to finish.
    pub fn execStatus(self: Containers, id: []const u8, timeout: std.Io.Timeout) !ExecStatus {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();
        const exec_id: std.Uri.Component = .{ .raw = id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.ExecInspect,
            .{std.fmt.alt(exec_id, .formatEscaped)},
            .{},
        );
        const inspected = try self.scope.getJson(struct {
            Running: bool,
            ExitCode: ?i64 = null,
        }, .{
            .target = target.writer.buffered(),
            .timeout = timeout,
        });
        defer inspected.deinit();

        return .{
            .running = inspected.value.Running,
            .exit_code = if (inspected.value.Running) null else inspected.value.ExitCode,
        };
    }

    fn execExitCode(self: Containers, id: []const u8, timeout: std.Io.Timeout) !i64 {
        const status = try self.execStatus(id, timeout);
        return status.exit_code orelse error.ExecExitCodeUnavailable;
    }

    /// Lists running processes in the daemon's column order.
    /// The caller owns the parsed result and must deinit it.
    pub fn top(
        self: Containers,
        name_or_id: []const u8,
        options: TopOptions,
    ) !std.json.Parsed(models.ContainerTopResponse) {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Top,
            .{std.fmt.alt(id, .formatEscaped)},
            options,
        );
        return self.scope.getJson(models.ContainerTopResponse, .{
            .target = target.writer.buffered(),
            .timeout = options.timeout,
        });
    }

    /// Updates a container without recreating it.
    /// The caller owns the parsed result, including any daemon warnings.
    pub fn update(
        self: Containers,
        name_or_id: []const u8,
        request: ContainerUpdateRequest,
        options: UpdateOptions,
    ) !std.json.Parsed(models.ContainerUpdateResponse) {
        const allocator = self.scope.client.allocator;
        var target: std.Io.Writer.Allocating = .init(allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Update,
            .{std.fmt.alt(id, .formatEscaped)},
            .{},
        );

        const payload = try std.json.Stringify.valueAlloc(allocator, request, .{
            .emit_null_optional_fields = false,
        });
        defer allocator.free(payload);

        return self.scope.getJson(models.ContainerUpdateResponse, .{
            .target = target.writer.buffered(),
            .method = .post,
            .payload = payload,
            .content_type = "application/json",
            .timeout = options.timeout,
        });
    }

    /// Lists paths modified (0), added (1), or deleted (2) in the writable layer.
    /// The caller owns the parsed result and must deinit it.
    pub fn changes(
        self: Containers,
        name_or_id: []const u8,
        options: ChangesOptions,
    ) !std.json.Parsed([]const models.FilesystemChange) {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Changes,
            .{std.fmt.alt(id, .formatEscaped)},
            .{},
        );
        return self.scope.getJson([]const models.FilesystemChange, .{
            .target = target.writer.buffered(),
            .timeout = options.timeout,
        });
    }

    /// Returns one sample. The caller owns the parsed result and must deinit it.
    pub fn stats(
        self: Containers,
        name_or_id: []const u8,
        options: StatsOptions,
    ) !std.json.Parsed(Stats) {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();
        try writeStatsTarget(&target.writer, name_or_id, false, options.one_shot);
        return self.scope.getJson(Stats, .{
            .target = target.writer.buffered(),
            .timeout = options.timeout,
        });
    }

    /// Calls handler.onStats(sample) for each sample. Return false to stop.
    /// Sample data is borrowed until the callback returns.
    pub fn streamStats(
        self: Containers,
        name_or_id: []const u8,
        options: StatsStreamOptions,
        handler: anytype,
    ) !void {
        const allocator = self.scope.client.allocator;
        var target: std.Io.Writer.Allocating = .init(allocator);
        defer target.deinit();
        try writeStatsTarget(&target.writer, name_or_id, true, null);

        var response = try self.scope.request(.{
            .target = target.writer.buffered(),
            .stream = true,
            .timeout = options.timeout,
        });
        defer response.deinit();

        const sample_buffer = try allocator.alloc(u8, options.max_sample_bytes);
        defer allocator.free(sample_buffer);
        var buffer: [8192]u8 = undefined;
        var body = try response.reader(&buffer);

        while (true) {
            var line: std.Io.Writer = .fixed(sample_buffer);
            const eof = eof: {
                _ = body.interface.streamDelimiter(&line, '\n') catch |err| switch (err) {
                    error.EndOfStream => break :eof true,
                    error.WriteFailed => return error.StatsSampleTooLarge,
                    error.ReadFailed => return body.err orelse err,
                };
                body.interface.toss(1);
                break :eof false;
            };
            const bytes = std.mem.trim(u8, line.buffered(), " \t\r");
            if (bytes.len != 0) {
                const sample = try std.json.parseFromSlice(Stats, allocator, bytes, .{
                    .ignore_unknown_fields = true,
                });
                defer sample.deinit();
                if (!try handler.onStats(sample.value)) return;
            }
            if (eof) return;
        }
    }

    fn writeStatsTarget(
        writer: *std.Io.Writer,
        name_or_id: []const u8,
        stream: bool,
        one_shot: ?bool,
    ) !void {
        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            writer,
            Endpoints.Stats,
            .{std.fmt.alt(id, .formatEscaped)},
            .{ .stream = stream, .one_shot = one_shot },
        );
    }

    /// The caller owns the parsed response. A nonzero StatusCode is not a Zig error.
    pub fn wait(
        self: Containers,
        name_or_id: []const u8,
        options: WaitOptions,
    ) !std.json.Parsed(models.ContainerWaitResponse) {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
        defer target.deinit();

        const id: std.Uri.Component = .{ .raw = name_or_id };
        try writeEndpointTarget(
            &target.writer,
            Endpoints.Wait,
            .{std.fmt.alt(id, .formatEscaped)},
            .{ .condition = options.condition.wireValue() },
        );

        return self.scope.getJson(models.ContainerWaitResponse, .{
            .target = target.writer.buffered(),
            .method = .post,
            .timeout = options.timeout,
        });
    }

    pub fn stop(self: Containers, name_or_id: []const u8, options: StopOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(.{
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
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn unpause(self: Containers, name_or_id: []const u8) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn rename(self: Containers, name_or_id: []const u8, new_name: []const u8) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn kill(self: Containers, name_or_id: []const u8, options: KillOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
        });
        defer resp.deinit();
    }

    pub fn restart(self: Containers, name_or_id: []const u8, options: RestartOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(.{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .no_content,
            .timeout = options.timeout,
        });
        defer resp.deinit();
    }

    pub fn remove(self: Containers, name_or_id: []const u8, options: RemoveOptions) !void {
        var target: std.Io.Writer.Allocating = .init(self.scope.client.allocator);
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

        var resp = try self.scope.request(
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
        const allocator = self.scope.client.allocator;
        if (options.filter != null and (options.labels != null or options.exclude_labels != null)) {
            return error.ConflictingFilters;
        }

        const resolved_filters: filters.ResolvedFilter = if (options.filter) |typed| blk: {
            break :blk try filters.resolve(allocator, null, @as(?filters.ContainerPruneFilters, typed));
        } else .{ .owned = try std.json.Stringify.valueAlloc(allocator, .{
            .label = options.labels,
            .@"label!" = options.exclude_labels,
        }, .{
            .emit_null_optional_fields = false,
        }) };
        defer resolved_filters.deinit(allocator);

        var target: std.Io.Writer.Allocating = .init(allocator);
        defer target.deinit();

        try writeEndpointTarget(
            &target.writer,
            Endpoints.Prune,
            .{},
            .{ .filters = resolved_filters.slice() },
        );

        return self.scope.getJson(PruneResponse, .{
            .target = target.writer.buffered(),
            .versioned = true,
            .method = .post,
            .expected_status = .ok,
        });
    }
};

fn attachStreamFormat(response: *const dusty.ClientResponse) !StreamFormat {
    const content_type = response.headers().get("Content-Type") orelse
        return error.InvalidAttachContentType;
    if (std.ascii.eqlIgnoreCase(content_type, "application/vnd.docker.raw-stream")) return .raw;
    if (std.ascii.eqlIgnoreCase(content_type, "application/vnd.docker.multiplexed-stream")) {
        return .multiplexed;
    }
    return error.InvalidAttachContentType;
}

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

test "container top preserves process columns, encodes ps args, and reports missing containers" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/top",
            .chunks = &.{"{\"Titles\":[\"PID\",\"CMD\"],\"Processes\":null}"},
        },
        .{
            .target = "/v1.55/containers/job/top?ps_args=-o%20pid%2Cargs",
            .chunks = &.{
                "{\"Titles\":[\"PID\",\"COMMAND\"],",
                "\"Processes\":[[\"42\",\"sleep 30\"],[\"43\",\"sh -c 'echo ok'\"]]}",
            },
        },
        .{
            .target = "/v1.55/containers/missing/top",
            .status = .not_found,
            .chunks = &.{"{\"message\":\"No such container\"}"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    const empty = try containers.top("job", .{});
    defer empty.deinit();
    try std.testing.expectEqualStrings("CMD", empty.value.Titles.?[1]);
    try std.testing.expectEqual(null, empty.value.Processes);

    const custom = try containers.top("job", .{ .ps_args = "-o pid,args" });
    defer custom.deinit();
    const titles = custom.value.Titles.?;
    try std.testing.expectEqual(2, titles.len);
    try std.testing.expectEqualStrings("PID", titles[0]);
    try std.testing.expectEqualStrings("COMMAND", titles[1]);
    const processes = custom.value.Processes.?;
    try std.testing.expectEqual(2, processes.len);
    try std.testing.expectEqualStrings("42", processes[0][0]);
    try std.testing.expectEqualStrings("sleep 30", processes[0][1]);
    try std.testing.expectEqualStrings("43", processes[1][0]);
    try std.testing.expectEqualStrings("sh -c 'echo ok'", processes[1][1]);

    try std.testing.expectError(error.NotFound, containers.top("missing", .{}));
    try std.testing.expectEqualStrings("No such container", diagnostic.docker_error.?.message.?);
    try task.await(io);
}

test "container update submits partial settings and preserves daemon warnings and errors" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/update",
            .method = .POST,
            .request_content_type = "application/json",
            .request_json = "{\"PidsLimit\":-1,\"CpuShares\":512,\"Memory\":268435456}",
            .chunks = &.{"{\"Warnings\":[\"resource limit not applied\"]}"},
        },
        .{
            .target = "/v1.55/containers/job/update",
            .method = .POST,
            .request_json = "{\"RestartPolicy\":{\"Name\":\"no\"}}",
            .chunks = &.{"{\"Warnings\":null}"},
        },
        .{
            .target = "/v1.55/containers/missing/update",
            .method = .POST,
            .request_json = "{\"CpuShares\":512,\"RestartPolicy\":" ++
                "{\"MaximumRetryCount\":0,\"Name\":\"on-failure\"}}",
            .status = .not_found,
            .chunks = &.{"{\"message\":\"No such container\"}"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    const resources = try containers.update("job", .{
        .resources = .{ .PidsLimit = -1, .CpuShares = 512, .Memory = 268435456 },
    }, .{});
    defer resources.deinit();
    try std.testing.expectEqual(1, resources.value.Warnings.?.len);
    try std.testing.expectEqualStrings("resource limit not applied", resources.value.Warnings.?[0]);

    const policy = try containers.update("job", .{ .restart_policy = .{ .Name = "no" } }, .{});
    defer policy.deinit();
    try std.testing.expectEqual(null, policy.value.Warnings);

    try std.testing.expectError(error.NotFound, containers.update("missing", .{
        .resources = .{ .CpuShares = 512 },
        .restart_policy = .{ .Name = "on-failure", .MaximumRetryCount = 0 },
    }, .{}));
    try std.testing.expectEqualStrings("No such container", diagnostic.docker_error.?.message.?);
    try task.await(io);
}

test "container changes returns writable layer paths and preserves daemon errors" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/changes",
            .chunks = &.{
                "[{\"Path\":\"/etc/settings\",\"Kind\":0},",
                "{\"Path\":\"/tmp/new file\",\"Kind\":1},",
                "{\"Path\":\"/tmp/old\",\"Kind\":2}]",
            },
        },
        .{ .target = "/v1.55/containers/clean/changes", .chunks = &.{"[]"} },
        .{
            .target = "/v1.55/containers/missing/changes",
            .status = .not_found,
            .chunks = &.{"{\"message\":\"No such container\"}"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    const result = try containers.changes("job", .{});
    defer result.deinit();
    const expected = [_]models.FilesystemChange{
        .{ .Path = "/etc/settings", .Kind = 0 },
        .{ .Path = "/tmp/new file", .Kind = 1 },
        .{ .Path = "/tmp/old", .Kind = 2 },
    };
    try std.testing.expectEqualDeep(&expected, result.value);

    const clean = try containers.changes("clean", .{});
    defer clean.deinit();
    try std.testing.expectEqual(0, clean.value.len);

    try std.testing.expectError(error.NotFound, containers.changes("missing", .{}));
    try std.testing.expectEqualStrings("No such container", diagnostic.docker_error.?.message.?);
    try task.await(io);
}

test "container stats snapshots and bounded streams" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const stream_target = "/v1.55/containers/job/stats?stream=true";
    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/stats?stream=false&one-shot=false",
            .chunks = &.{"{\"memory_stats\":{\"usage\":4096},\"future\":true}"},
        },
        .{
            .target = "/v1.55/containers/job/stats?stream=false&one-shot=true",
            .chunks = &.{"{\"id\":\"job\"}"},
        },
        .{
            .target = "/v1.55/containers/missing/stats?stream=false&one-shot=false",
            .status = .not_found,
            .chunks = &.{"{\"message\":\"No such container\"}"},
        },
        .{ .target = stream_target, .chunks = &.{ "{\"id\":", "\"one\"}\r\n\n{\"id\":\"two\"}" } },
        .{ .target = stream_target, .chunks = &.{"{\"id\":\"one\"}\ninvalid\n"} },
        .{ .target = stream_target, .chunks = &.{"{\"id\":\"one\"}\n"} },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    const snapshot = try containers.stats("job", .{});
    defer snapshot.deinit();
    try std.testing.expectEqual(4096, snapshot.value.memory_stats.?.usage.?);
    const one_shot = try containers.stats("job", .{ .one_shot = true });
    defer one_shot.deinit();
    try std.testing.expectEqualStrings("job", one_shot.value.id.?);
    try std.testing.expectError(error.NotFound, containers.stats("missing", .{}));
    try std.testing.expectEqualStrings("No such container", diagnostic.docker_error.?.message.?);

    const Handler = struct {
        count: usize = 0,
        stop: bool = false,

        pub fn onStats(self: *@This(), sample: Stats) !bool {
            try std.testing.expect(self.count < 2);
            const expected = [_][]const u8{ "one", "two" };
            try std.testing.expectEqualStrings(expected[self.count], sample.id.?);
            self.count += 1;
            return !self.stop;
        }
    };
    var handler: Handler = .{};
    try containers.streamStats("job", .{ .max_sample_bytes = 13 }, &handler);
    try std.testing.expectEqual(2, handler.count);
    handler = .{ .stop = true };
    try containers.streamStats("job", .{}, &handler);
    try std.testing.expectEqual(1, handler.count);
    handler = .{};
    try std.testing.expectError(error.StatsSampleTooLarge, containers.streamStats(
        "job",
        .{ .max_sample_bytes = 11 },
        &handler,
    ));
    try std.testing.expectEqual(0, handler.count);
    try task.await(io);
}

const RuntimeTestResponse = struct {
    target: []const u8,
    chunks: []const []const u8,
    method: std.http.Method = .GET,
    status: std.http.Status = .ok,
    request_json: ?[]const u8 = null,
    request_body: ?[]const u8 = null,
    request_content_type: ?[]const u8 = null,
    close_delimited: bool = false,
    tcp_upgrade: ?struct {
        content_type: []const u8 = "application/vnd.docker.raw-stream",
        input: ?[]const u8 = null,
        reply: []const u8 = "",
    } = null,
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

test "HostConfigBuilder, NetworkingConfigBuilder, and ContainerFilters serialize through Containers API" {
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

    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/create?name=typed-web",
            .method = .POST,
            .status = .created,
            .request_json = "{\"ExposedPorts\":{\"80/tcp\":{}},\"Labels\":{\"env\":\"prod\"},\"Image\":\"nginx\"," ++
                "\"HostConfig\":{\"NetworkMode\":\"app-net\",\"RestartPolicy\":{\"Name\":\"unless-stopped\"}," ++
                "\"PortBindings\":{\"80/tcp\":[{\"HostIp\":\"127.0.0.1\",\"HostPort\":\"8080\"}]},\"AutoRemove\":true}," ++
                "\"NetworkingConfig\":{\"EndpointsConfig\":{\"app-net\":{\"Aliases\":[\"web\"]}}}}",
            .chunks = &.{"{\"Id\":\"typed-id\",\"Warnings\":[]}"},
        },
        .{
            .target = "/v1.55/containers/json?all=true&filters=%7B%22status%22%3A%5B%22running%22%5D%2C%22label%22%3A%5B%22env%3Dprod%22%5D%7D",
            .method = .GET,
            .status = .ok,
            .chunks = &.{"[]"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var labels = try StringMapBuilder.fromSlice(allocator, &.{.{ .key = "env", .value = "prod" }});
    defer labels.deinit();

    var host = try HostConfigBuilder.fromSpec(allocator, .{
        .network_mode = .{ .named = "app-net" },
        .restart_policy = .unless_stopped,
        .auto_remove = true,
        .port_bindings = &.{.{ .container_port = 80, .host_ip = "127.0.0.1", .host_port = 8080 }},
    });
    defer host.deinit();

    var net = try NetworkingConfigBuilder.fromSpec(allocator, &.{
        .{ .network = "app-net", .config = .{ .aliases = &.{"web"} } },
    });
    defer net.deinit();

    const created = try client.containers().create(.{
        .config = .{
            .Image = "nginx",
            .ExposedPorts = host.exposedPorts(),
            .Labels = labels.value(),
        },
        .host_config = host.value(),
        .networking_config = net.value(),
    }, .{ .name = "typed-web" });
    defer created.deinit();
    try std.testing.expectEqualStrings("typed-id", created.value.Id);

    const listed = try client.containers().list(.{
        .all = true,
        .filter = .{
            .statuses = &.{.running},
            .labels = &.{.{ .key = "env", .value = "prod" }},
        },
    });
    defer listed.deinit();
    try std.testing.expectEqual(@as(usize, 0), listed.value.len);
    try task.await(io);
}

fn copyArchiveResponse(
    response: *dusty.ClientResponse,
    destination: *std.Io.Writer,
    max_archive_bytes: ?u64,
) !void {
    var buffer: [1]u8 = undefined;
    var body = try response.reader(&buffer);
    const reader = &body.interface;
    copyArchive(reader, destination, max_archive_bytes) catch |err|
        return if (err == error.ReadFailed) body.err orelse err else err;
}

fn copyArchive(
    reader: *std.Io.Reader,
    destination: *std.Io.Writer,
    max_archive_bytes: ?u64,
) !void {
    var remaining = max_archive_bytes orelse {
        _ = try reader.streamRemaining(destination);
        return;
    };
    while (remaining != 0) {
        const count = reader.stream(destination, .limited64(remaining)) catch |err|
            switch (err) {
                error.EndOfStream => return,
                else => return err,
            };
        remaining -= count;
    }
    _ = reader.peekByte() catch |err| switch (err) {
        error.EndOfStream => return,
        else => return err,
    };
    return error.ResponseTooLarge;
}

fn copyArchiveFile(
    reader: *std.Io.Reader,
    destination: *std.Io.Writer,
    max_file_bytes: u64,
) !void {
    var name_buffer: [4096]u8 = undefined;
    var link_buffer: [4096]u8 = undefined;
    var archive: std.tar.Iterator = .init(reader, .{
        .file_name_buffer = &name_buffer,
        .link_name_buffer = &link_buffer,
    });
    const file = (try archive.next()) orelse return error.ExpectedRegularFile;
    if (file.kind != .file) return error.ExpectedRegularFile;
    if (file.size > max_file_bytes) return error.ResponseTooLarge;

    try archive.streamRemaining(file, destination);
    if (try archive.next() != null) return error.ExpectedSingleFile;

    // The iterator stops at the first zero header (or EOF). Require the second
    // zero block and finish the HTTP body to detect truncated transfer framing.
    const end = try reader.takeArray(512);
    if (!std.mem.allEqual(u8, end, 0)) return error.InvalidArchiveEnd;
    _ = try reader.discardRemaining();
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
        if (response.request_content_type) |expected_content_type| {
            try std.testing.expectEqualStrings(
                expected_content_type,
                request.head.content_type orelse return error.TestUnexpectedResult,
            );
        }
        if (response.tcp_upgrade != null) {
            var headers = request.iterateHeaders();
            var upgrade_requested = false;
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "Upgrade")) {
                    try std.testing.expectEqualStrings("tcp", header.value);
                    upgrade_requested = true;
                }
            }
            try std.testing.expect(upgrade_requested);
        }
        if (response.request_json orelse response.request_body) |expected| {
            var buffer: [4096]u8 = undefined;
            const body = try request.readerExpectContinue(&buffer);
            const bytes = try body.allocRemaining(std.testing.allocator, .limited(buffer.len));
            defer std.testing.allocator.free(bytes);
            try std.testing.expectEqualStrings(expected, bytes);
        }

        if (response.tcp_upgrade) |upgrade| {
            try writer.interface.print(
                "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\n" ++
                    "Upgrade: tcp\r\nContent-Type: {s}\r\n\r\n",
                .{upgrade.content_type},
            );
            for (response.chunks) |chunk| {
                try writer.interface.writeAll(chunk);
                try writer.interface.flush();
            }
            try writer.interface.flush();
            if (upgrade.input) |expected| {
                try std.testing.expectEqualStrings(expected, try reader.interface.take(expected.len));
                try writer.interface.writeAll(upgrade.reply);
                try writer.interface.flush();
            }
            continue;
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

fn archiveTestHeader(kind: u8, size: u8) [512]u8 {
    var header: [512]u8 = @splat(0);
    header[0] = 'f';
    header[100] = '0';
    header[124] = '0' + size;
    @memset(header[148..156], ' ');
    header[156] = kind;
    var checksum: usize = 0;
    for (header) |byte| checksum += byte;
    _ = std.fmt.bufPrint(header[148..154], "{o:0>6}", .{checksum}) catch unreachable;
    header[154] = 0;
    return header;
}

fn directoryTestHeader(name: []const u8, kind: u8) [512]u8 {
    var header = archiveTestHeader(kind, 0);
    @memset(header[0..100], 0);
    @memcpy(header[0..name.len], name);
    @memset(header[148..156], ' ');
    var checksum: usize = 0;
    for (header) |byte| checksum += byte;
    _ = std.fmt.bufPrint(header[148..154], "{o:0>6}", .{checksum}) catch unreachable;
    header[154] = 0;
    return header;
}

test "container directory lists only immediate children and rejects incomplete results" {
    const tar = directoryTestHeader("dir/", '5') ++
        directoryTestHeader("dir/.hidden", '0') ++
        directoryTestHeader("dir/sub/", '5') ++
        directoryTestHeader("dir/sub/grandchild", '0') ++
        directoryTestHeader("dir/link", '2') ++
        directoryTestHeader("dir/hard", '1') ++ @as([1024]u8, @splat(0));
    const allocator = std.testing.allocator;
    var reader: std.Io.Reader = .fixed(&tar);
    var listing = try directory.read(allocator, &reader, .{
        .max_archive_bytes = tar.len,
        .max_entries = 4,
    });
    defer listing.deinit();
    try std.testing.expectEqual(4, listing.entries.len);
    try std.testing.expectEqualStrings(".hidden", listing.entries[0].name);
    try std.testing.expectEqual(@as(?u64, 0), listing.entries[0].size_bytes);
    try std.testing.expectEqual(.directory, listing.entries[1].kind);
    try std.testing.expectEqual(.symlink, listing.entries[2].kind);
    try std.testing.expectEqual(.hardlink, listing.entries[3].kind);

    reader = .fixed(&tar);
    try std.testing.expectError(error.ResponseTooLarge, directory.read(allocator, &reader, .{
        .max_archive_bytes = tar.len - 1,
        .max_entries = 4,
    }));
    reader = .fixed(&tar);
    try std.testing.expectError(error.TooManyDirectoryEntries, directory.read(
        allocator,
        &reader,
        .{ .max_archive_bytes = tar.len, .max_entries = 3 },
    ));
    reader = .fixed(tar[0 .. tar.len - 1]);
    try std.testing.expectError(error.EndOfStream, directory.read(
        allocator,
        &reader,
        .{ .max_archive_bytes = tar.len, .max_entries = 4 },
    ));
}

test "container directory distinguishes empty directories, files and invalid paths" {
    const allocator = std.testing.allocator;
    const end: [1024]u8 = @splat(0);
    const empty = directoryTestHeader("./", '5') ++ end;
    const invalid = directoryTestHeader("./", '5') ++ directoryTestHeader("../escape", '0') ++ end;
    const file = directoryTestHeader("file", '0') ++ end;
    const options: ListDirectoryOptions = .{ .max_archive_bytes = invalid.len, .max_entries = 0 };
    var reader: std.Io.Reader = .fixed(&empty);
    var listing = try directory.read(allocator, &reader, options);
    defer listing.deinit();
    try std.testing.expectEqual(0, listing.entries.len);
    reader = .fixed(&invalid);
    try std.testing.expectError(error.InvalidArchivePath, directory.read(allocator, &reader, options));
    reader = .fixed(&file);
    try std.testing.expectError(error.NotDirectory, directory.read(allocator, &reader, options));
}

test "integration: container directory lists and opens files in a stopped container" {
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
        .config = .{ .Image = image },
        .host_config = null,
        .networking_config = null,
    }, .{});
    defer created.deinit();
    const id = created.value.Id;
    defer containers.remove(id, .{}) catch |err| {
        std.log.err("Failed to remove directory test container: {s}", .{@errorName(err)});
    };

    const options: ListDirectoryOptions = .{
        .max_archive_bytes = 32 * 1024 * 1024,
        .max_entries = 512,
    };
    var root = try containers.listDirectory(id, "/", options);
    defer root.deinit();
    for (root.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "etc") and entry.kind == .directory) break;
    } else return error.MissingEtcDirectory;
    var etc = try containers.listDirectory(id, "/etc", options);
    defer etc.deinit();
    const size = for (etc.entries) |entry| {
        if (std.mem.eql(u8, entry.name, "passwd") and entry.kind == .file) break entry.size_bytes.?;
    } else return error.MissingPasswdFile;
    var buffer: [4096]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try containers.readFile(id, "/etc/passwd", &writer, .{ .max_file_bytes = buffer.len });
    try std.testing.expectEqual(size, writer.buffered().len);
    try std.testing.expect(std.mem.startsWith(u8, writer.buffered(), "root:"));
}

test "container export streams tar bytes and enforces the archive limit" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const payload = "\x00\xff\n";
    const header = archiveTestHeader('0', payload.len);
    const padding: [509 + 1024]u8 = @splat(0);
    const archive = header ++ payload.* ++ padding;
    const target = "/v1.55/containers/job/export";
    const success: RuntimeTestResponse = .{
        .target = target,
        .chunks = &.{ &header, payload[0..1], payload[1..], &padding },
    };
    const responses = [_]RuntimeTestResponse{
        success,
        success,
        success,
        .{
            .target = "/v1.55/containers/missing/export",
            .status = .not_found,
            .chunks = &.{"{\"message\":\"No such container\"}"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    var bytes: [archive.len]u8 = undefined;
    for ([_]ArchiveOptions{ .{}, .{ .max_archive_bytes = archive.len } }) |options| {
        var output: std.Io.Writer = .fixed(&bytes);
        try containers.exportFilesystem("job", &output, options);
        try std.testing.expectEqualSlices(u8, &archive, output.buffered());
    }

    const limit = archive.len - 1;
    var output: std.Io.Writer = .fixed(&bytes);
    try std.testing.expectError(error.ResponseTooLarge, containers.exportFilesystem(
        "job",
        &output,
        .{ .max_archive_bytes = limit },
    ));
    try std.testing.expectEqualSlices(u8, archive[0..limit], output.buffered());

    output = .fixed(&bytes);
    try std.testing.expectError(error.NotFound, containers.exportFilesystem(
        "missing",
        &output,
        .{},
    ));
    try std.testing.expectEqual(0, output.buffered().len);
    try std.testing.expectEqualStrings("No such container", diagnostic.docker_error.?.message.?);
    try task.await(io);
}

test "container archive streams binary files and enforces limits" {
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
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const path = "/a b+&%";
    const target = "/v1.55/containers/job/archive?path=%2Fa%20b%2B%26%25";
    const payload = "\x00\xff\n";
    const header = archiveTestHeader('0', payload.len);
    const directory_header = archiveTestHeader('5', 0);
    const link = archiveTestHeader('2', 0);
    const padding: [509 + 1024]u8 = @splat(0);
    const chunks: []const []const u8 = &.{ &header, payload[0..1], payload[1..], &padding };
    const success: RuntimeTestResponse = .{ .target = target, .chunks = chunks };
    const cases = [_]RuntimeTestResponse{
        success,
        success,
        success,
        success,
        .{ .target = target, .chunks = &.{&directory_header} },
        .{ .target = target, .chunks = &.{&link} },
        .{ .target = target, .chunks = &.{ &header, payload[0..1] } },
        .{ .target = target, .chunks = &.{"{\"message\":\"missing path\"}"}, .status = .not_found },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &cases });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    var bytes: [2048]u8 = undefined;
    var output: std.Io.Writer = .fixed(&bytes);
    try containers.downloadArchive("job", path, &output, .{ .max_archive_bytes = bytes.len });
    try std.testing.expectEqualSlices(u8, &header, bytes[0..512]);
    try std.testing.expectEqualSlices(u8, payload, bytes[512..515]);
    try std.testing.expectEqualSlices(u8, &padding, bytes[515..]);

    output = .fixed(&bytes);
    try std.testing.expectError(error.ResponseTooLarge, containers.downloadArchive(
        "job",
        path,
        &output,
        .{ .max_archive_bytes = bytes.len - 1 },
    ));
    try std.testing.expectEqual(bytes.len - 1, output.buffered().len);

    output = .fixed(&bytes);
    const options: ReadFileOptions = .{ .max_file_bytes = payload.len };
    try containers.readFile("job", path, &output, options);
    try std.testing.expectEqualSlices(u8, payload, output.buffered());

    output = .fixed(&bytes);
    try std.testing.expectError(error.ResponseTooLarge, containers.readFile(
        "job",
        path,
        &output,
        .{ .max_file_bytes = payload.len - 1 },
    ));
    try std.testing.expectError(error.ExpectedRegularFile, containers.readFile(
        "job",
        path,
        &output,
        options,
    ));
    try std.testing.expectError(error.ExpectedRegularFile, containers.readFile(
        "job",
        path,
        &output,
        options,
    ));
    try std.testing.expectEqual(0, output.buffered().len);
    try std.testing.expectError(error.EndOfStream, containers.readFile(
        "job",
        path,
        &output,
        options,
    ));
    try std.testing.expectError(error.NotFound, containers.readFile(
        "job",
        path,
        &output,
        options,
    ));
    try std.testing.expectEqualStrings("missing path", diagnostic.docker_error.?.message.?);
    try task.await(io);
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

test "container exec interactive preserves prompt bytes and exchanges terminal input" {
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

    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/exec",
            .method = .POST,
            .status = .created,
            .chunks = &.{"{\"Id\":\"exec-id\"}"},
            .request_json = "{\"Cmd\":[\"/bin/sh\"],\"AttachStdin\":true," ++
                "\"AttachStdout\":true,\"AttachStderr\":true,\"Tty\":true}",
        },
        .{
            .target = "/v1.55/exec/exec-id/start",
            .method = .POST,
            .chunks = &.{"$ "},
            .request_json = "{\"Detach\":false,\"Tty\":true}",
            .tcp_upgrade = .{ .input = "exit 7\n", .reply = "bye\n" },
        },
        .{ .target = "/v1.55/exec/exec-id/resize?h=24&w=80", .method = .POST, .chunks = &.{} },
        .{ .target = "/v1.55/exec/exec-id/json", .chunks = &.{"{\"Running\":false,\"ExitCode\":7}"} },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var session = try client.containers().execInteractive("job", .{
        .command = &.{"/bin/sh"},
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    });
    defer session.deinit();
    try std.testing.expectEqualStrings("$ ", try session.reader().take(2));
    try session.writer().writeAll("exit 7\n");
    try session.writer().flush();
    try std.testing.expectEqualStrings("bye\n", try session.reader().take(4));
    try std.testing.expectError(error.EndOfStream, session.reader().takeByte());
    try session.resize(.{ .rows = 24, .columns = 80 });
    try std.testing.expectEqual(@as(i64, 7), try session.exitCode(null));
    try task.await(io);
}

test "container attach exchanges main process TTY bytes and resizes its terminal" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/attach?detachKeys=ctrl-x%2Cctrl-y" ++
                "&logs=true&stream=true&stdin=true&stdout=true&stderr=true",
            .method = .POST,
            .chunks = &.{"$ "},
            .tcp_upgrade = .{ .input = "exit\n", .reply = "bye\n" },
        },
        .{ .target = "/v1.55/containers/job/resize?h=24&w=80", .method = .POST, .chunks = &.{} },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    const containers = client.containers();
    var session = try containers.attach("job", .{
        .stdin = true,
        .logs = true,
        .detach_keys = "ctrl-x,ctrl-y",
    });
    defer session.deinit();
    try std.testing.expectEqual(.raw, session.format);
    try std.testing.expectEqualStrings("$ ", try session.reader().take(2));
    const input = session.writer().?;
    try input.writeAll("exit\n");
    try input.flush();

    var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer stdout.deinit();
    try session.copyOutput(.{ .stdout = &stdout.writer });
    try std.testing.expectEqualStrings("bye\n", stdout.written());

    try containers.resize("job", .{ .rows = 24, .columns = 80 });
    try task.await(io);
}

test "container attach demultiplexes modern and legacy logs-only streams" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();

    const query = "?logs=true&stream=false&stdin=false&stdout=true&stderr=true";
    const chunks: []const []const u8 = &.{
        "\x01\x00",
        "\x00\x00\x00\x00\x00\x03out",
        "\x02\x00\x00\x00\x00\x00\x00\x03err",
    };
    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/attach" ++ query,
            .method = .POST,
            .chunks = chunks,
            .tcp_upgrade = .{ .content_type = "application/vnd.docker.multiplexed-stream" },
        },
        .{
            .target = "/v1.41/containers/job/json",
            .chunks = &.{"{\"Id\":\"abc\",\"Config\":{\"Tty\":false}}"},
        },
        .{
            .target = "/v1.41/containers/abc/attach" ++ query,
            .method = .POST,
            .chunks = chunks,
            .tcp_upgrade = .{},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    for ([_]u8{ 55, 41 }) |minor| {
        client.negotiated_version = .{ .major = 1, .minor = minor };
        var session = try client.containers().attach("job", .{ .stream = false, .logs = true });
        defer session.deinit();
        try std.testing.expectEqual(null, session.writer());

        var stdout: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer stderr.deinit();
        try session.copyOutput(.{ .stdout = &stdout.writer, .stderr = &stderr.writer });
        try std.testing.expectEqualStrings("out", stdout.written());
        try std.testing.expectEqualStrings("err", stderr.written());
    }
    try task.await(io);
}

test "container attach surfaces daemon errors and rejects non-Docker streams" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const query = "?logs=false&stream=true&stdin=false&stdout=true&stderr=true";
    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/missing/attach" ++ query,
            .method = .POST,
            .status = .not_found,
            .chunks = &.{"{\"message\":\"No such container\"}"},
        },
        .{
            .target = "/v1.55/containers/job/attach" ++ query,
            .method = .POST,
            .chunks = &.{},
            .tcp_upgrade = .{ .content_type = "text/plain" },
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    try std.testing.expectError(error.AttachStdinRequiresStream, containers.attach("job", .{
        .stream = false,
        .logs = true,
        .stdin = true,
    }));
    try std.testing.expectError(error.NoAttachChannels, containers.attach("job", .{
        .stdout = false,
        .stderr = false,
    }));
    try std.testing.expectError(error.NotFound, containers.attach("missing", .{}));
    try std.testing.expectEqualStrings("No such container", diagnostic.docker_error.?.message.?);
    const fresh = client.requestScope(&diagnostic).containers();
    try std.testing.expectError(error.NoAttachSource, fresh.attach("job", .{ .stream = false }));
    try std.testing.expect(diagnostic.docker_error == null);
    try std.testing.expectError(error.InvalidAttachContentType, containers.attach("job", .{}));
    try task.await(io);
}

test "integration: container attach resizes a live TTY and exchanges WebSocket input" {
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
    const containers = client.containers();

    for ([_]bool{ true, false }) |tty| {
        const created = try containers.create(.{
            .config = .{
                .Image = image,
                .Entrypoint = &.{"/bin/sh"},
                .Cmd = &.{
                    "-c",
                    "read -r -t 5 value || exit 1; if [ -t 0 ]; then stty size; fi; " ++
                        "printf 'out:%s\\n' \"$value\"; printf 'err:%s\\n' \"$value\" >&2",
                },
                .OpenStdin = true,
                .Tty = tty,
                .NetworkDisabled = true,
            },
            .host_config = null,
            .networking_config = null,
        }, .{});
        defer created.deinit();
        const id = created.value.Id;
        defer containers.remove(id, .{ .force = true }) catch |err| {
            std.log.err("Failed to remove attach test container: {s}", .{@errorName(err)});
        };

        try containers.start(id, .{});
        var buffer: [512]u8 = undefined;
        var output: std.Io.Writer = .fixed(&buffer);
        if (tty) {
            var session = try containers.attach(id, .{ .stdin = true });
            defer session.deinit();
            try containers.resize(id, .{ .rows = 24, .columns = 80 });
            try session.writer().?.writeAll("hello\n");
            try session.writer().?.flush();
            // The TTY echoes the input before the process writes both output channels.
            const expected = "hello\r\n24 80\r\nout:hello\r\nerr:hello\r\n";
            try std.testing.expectEqualStrings(expected, try session.reader().take(expected.len));
        } else {
            var session = try containers.attachWebSocket(id, .{ .stdin = true });
            defer session.deinit();
            try session.send("hello\n");
            while (try session.receive()) |bytes| try output.writeAll(bytes);
            try std.testing.expect(std.mem.find(u8, output.buffered(), "out:hello\n") != null);
            try std.testing.expect(std.mem.find(u8, output.buffered(), "err:hello\n") != null);
        }
    }
}

test "container exec detached returns an ID before inspection and preserves start errors" {
    const io = std.testing.io;
    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);
    var client = try Client.init(std.testing.allocator, io, .{ .transport = .{ .tcp = .{
        .host = "127.0.0.1",
        .port = listener.socket.address.getPort(),
    } } });
    defer client.deinit();
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const create: RuntimeTestResponse = .{
        .target = "/v1.55/containers/job/exec",
        .method = .POST,
        .status = .created,
        .request_json = "{\"Cmd\":[\"test\",\"a b\"],\"Env\":[\"KEY=value\"],\"User\":\"1000\"," ++
            "\"WorkingDir\":\"/tmp\",\"AttachStdin\":false,\"AttachStdout\":false," ++
            "\"AttachStderr\":false,\"Tty\":false}",
        .chunks = &.{"{\"Id\":\"exec-id\"}"},
    };
    const start: RuntimeTestResponse = .{
        .target = "/v1.55/exec/exec-id/start",
        .method = .POST,
        .request_content_type = "application/json",
        .request_json = "{\"Detach\":true,\"Tty\":false}",
        .chunks = &.{},
    };
    var conflict = start;
    conflict.status = .conflict;
    conflict.chunks = &.{"{\"message\":\"container paused\"}"};

    const responses = [_]RuntimeTestResponse{
        create,
        start,
        .{
            .target = "/v1.55/exec/exec-id/json",
            .chunks = &.{"{\"Running\":true,\"ExitCode\":0}"},
        },
        .{
            .target = "/v1.55/exec/exec-id/json",
            .chunks = &.{"{\"Running\":false,\"ExitCode\":23}"},
        },
        create,
        conflict,
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    const options: ExecOptions = .{
        .command = &.{ "test", "a b" },
        .environment = &.{"KEY=value"},
        .user = "1000",
        .working_dir = "/tmp",
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    };
    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    const started = try containers.execDetached("job", options);
    defer started.deinit();
    try std.testing.expectEqualStrings("exec-id", started.value.Id);

    const running = try containers.execStatus(started.value.Id, options.timeout);
    try std.testing.expect(running.running);
    try std.testing.expectEqual(null, running.exit_code);
    const exited = try containers.execStatus(started.value.Id, options.timeout);
    try std.testing.expect(!exited.running);
    try std.testing.expectEqual(@as(?i64, 23), exited.exit_code);

    try std.testing.expectError(error.Conflict, containers.execDetached("job", options));
    try std.testing.expectEqualStrings("container paused", diagnostic.docker_error.?.message.?);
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

fn dockerStdoutFrame(comptime payload: []const u8) []const u8 {
    comptime {
        var header: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u32, header[4..8], payload.len, .big);
        return &header ++ payload;
    }
}

test "listDirectoryExec returns typed DirectoryEntry items with sizes" {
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
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const stdout_frame = comptime dockerStdoutFrame(
        "f\t128\tpasswd\x00d\t\tsub\x00l\t\tlink\x00s\t\tsock\x00u\t\tweird\x00",
    );
    const responses = [_]RuntimeTestResponse{
        .{
            .target = "/v1.55/containers/job/exec",
            .method = .POST,
            .status = .created,
            .chunks = &.{"{\"Id\":\"exec-id\"}"},
        },
        .{
            .target = "/v1.55/exec/exec-id/start",
            .method = .POST,
            .chunks = &.{stdout_frame},
            .request_json = "{\"Detach\":false,\"Tty\":false}",
            .close_delimited = true,
        },
        .{
            .target = "/v1.55/exec/exec-id/json",
            .chunks = &.{"{\"Running\":false,\"ExitCode\":0}"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    var listing = try client.containers().listDirectoryExec("job", "/etc", .{});
    defer listing.deinit();

    try std.testing.expectEqual(@as(usize, 5), listing.entries.len);
    try std.testing.expectEqualStrings("passwd", listing.entries[0].name);
    try std.testing.expectEqual(DirectoryEntry.Kind.file, listing.entries[0].kind);
    try std.testing.expectEqual(@as(?u64, 128), listing.entries[0].size_bytes);

    try std.testing.expectEqualStrings("sub", listing.entries[1].name);
    try std.testing.expectEqual(DirectoryEntry.Kind.directory, listing.entries[1].kind);
    try std.testing.expectEqual(@as(?u64, null), listing.entries[1].size_bytes);

    try std.testing.expectEqual(DirectoryEntry.Kind.symlink, listing.entries[2].kind);
    try std.testing.expectEqual(DirectoryEntry.Kind.special, listing.entries[3].kind);
    try std.testing.expectEqual(DirectoryEntry.Kind.unknown, listing.entries[4].kind);

    try task.await(io);
}

test "listDirectory falls back to listDirectoryExec on ResponseTooLarge and preserves error if exec unavailable" {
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
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const tar = directoryTestHeader("etc/", '5') ++
        directoryTestHeader("etc/hosts", '0') ++ @as([1024]u8, @splat(0));
    const stdout_frame = comptime dockerStdoutFrame("f\t64\thosts\x00d\t\tapt\x00");
    const responses = [_]RuntimeTestResponse{
        // Case 1: tar exceeds max_archive_bytes, exec fallback succeeds.
        .{
            .target = "/v1.55/containers/job/archive?path=%2Fetc",
            .chunks = &.{&tar},
        },
        .{
            .target = "/v1.55/containers/job/exec",
            .method = .POST,
            .status = .created,
            .chunks = &.{"{\"Id\":\"exec-id\"}"},
        },
        .{
            .target = "/v1.55/exec/exec-id/start",
            .method = .POST,
            .chunks = &.{stdout_frame},
            .close_delimited = true,
        },
        .{
            .target = "/v1.55/exec/exec-id/json",
            .chunks = &.{"{\"Running\":false,\"ExitCode\":0}"},
        },
        // Case 2: tar exceeds max_archive_bytes, container is stopped (Conflict) -> ResponseTooLarge.
        .{
            .target = "/v1.55/containers/stopped/archive?path=%2Fetc",
            .chunks = &.{&tar},
        },
        .{
            .target = "/v1.55/containers/stopped/exec",
            .method = .POST,
            .status = .conflict,
            .chunks = &.{"{\"message\":\"container is not running\"}"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &responses });
    defer _ = task.cancel(io) catch {};

    const containers = client.containers();
    const small_limit: ListDirectoryOptions = .{
        .max_archive_bytes = tar.len - 1,
        .max_entries = 16,
    };

    var listing = try containers.listDirectory("job", "/etc", small_limit);
    defer listing.deinit();
    try std.testing.expectEqual(@as(usize, 2), listing.entries.len);
    try std.testing.expectEqualStrings("hosts", listing.entries[0].name);
    try std.testing.expectEqual(DirectoryEntry.Kind.file, listing.entries[0].kind);
    try std.testing.expectEqual(@as(?u64, 64), listing.entries[0].size_bytes);
    try std.testing.expectEqualStrings("apt", listing.entries[1].name);
    try std.testing.expectEqual(DirectoryEntry.Kind.directory, listing.entries[1].kind);

    try std.testing.expectError(
        error.ResponseTooLarge,
        containers.listDirectory("stopped", "/etc", small_limit),
    );

    try task.await(io);
}

test "container uploadArchive sends tar body, query options, and maps errors" {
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
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const payload = "\x00\xff\n";
    const tar = archiveTestHeader('0', payload.len) ++
        payload.* ++
        @as([512 - payload.len + 1024]u8, @splat(0));
    const path = "/a b+&%";
    const base_target = "/v1.55/containers/job%201/archive?path=%2Fa%20b%2B%26%25";

    const cases = [_]RuntimeTestResponse{
        .{
            .target = base_target,
            .method = .PUT,
            .request_content_type = "application/x-tar",
            .request_body = &tar,
            .chunks = &.{},
        },
        .{
            .target = base_target ++ "&noOverwriteDirNonDir=true&copyUIDGID=false",
            .method = .PUT,
            .request_content_type = "application/x-tar",
            .request_body = &tar,
            .chunks = &.{},
        },
        .{
            .target = base_target,
            .method = .PUT,
            .status = .bad_request,
            .chunks = &.{"{\"message\":\"not a directory\"}"},
        },
        .{
            .target = base_target,
            .method = .PUT,
            .status = .forbidden,
            .chunks = &.{"{\"message\":\"container rootfs is read-only\"}"},
        },
        .{
            .target = base_target,
            .method = .PUT,
            .status = .not_found,
            .chunks = &.{"{\"message\":\"No such container: job 1\"}"},
        },
    };
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &cases });
    defer _ = task.cancel(io) catch {};

    var diagnostic: RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const containers = client.requestScope(&diagnostic).containers();
    try std.testing.expectError(
        error.InvalidContainerPath,
        containers.uploadArchive("job 1", "", &tar, .{}),
    );
    try std.testing.expectError(
        error.InvalidContainerPath,
        containers.uploadArchive("job 1", "/bad\x00path", &tar, .{}),
    );

    try containers.uploadArchive("job 1", path, &tar, .{});
    try containers.uploadArchive("job 1", path, &tar, .{
        .no_overwrite_dir_non_dir = true,
        .copy_uid_gid = false,
    });

    try std.testing.expectError(
        error.UnexpectedHttpStatus,
        containers.uploadArchive("job 1", path, &tar, .{}),
    );
    try std.testing.expectEqual(@import("dusty").Status.bad_request, diagnostic.docker_error.?.status);
    try std.testing.expectEqualStrings("not a directory", diagnostic.docker_error.?.message.?);

    try std.testing.expectError(
        error.UnexpectedHttpStatus,
        containers.uploadArchive("job 1", path, &tar, .{}),
    );
    try std.testing.expectEqual(@import("dusty").Status.forbidden, diagnostic.docker_error.?.status);
    try std.testing.expectEqualStrings(
        "container rootfs is read-only",
        diagnostic.docker_error.?.message.?,
    );

    try std.testing.expectError(
        error.NotFound,
        containers.uploadArchive("job 1", path, &tar, .{}),
    );
    try std.testing.expectEqualStrings("No such container: job 1", diagnostic.docker_error.?.message.?);

    try task.await(io);
}

test "container uploadArchiveReader streams bounded tar input" {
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
    client.negotiated_version = .{ .major = 1, .minor = 55 };

    const payload = "hello";
    const tar = archiveTestHeader('0', payload.len) ++
        payload.* ++
        @as([512 - payload.len + 1024]u8, @splat(0));

    const cases = [_]RuntimeTestResponse{.{
        .target = "/v1.55/containers/job/archive?path=%2Ftmp&copyUIDGID=true",
        .method = .PUT,
        .request_content_type = "application/x-tar",
        .request_body = &tar,
        .chunks = &.{},
    }};
    var task = try io.concurrent(serveRuntimeTest, .{ io, &listener, &cases });
    defer _ = task.cancel(io) catch {};

    const containers = client.containers();
    var reader: std.Io.Reader = .fixed(&tar);
    try containers.uploadArchiveReader("job", "/tmp", &reader, .{
        .max_archive_bytes = tar.len,
        .copy_uid_gid = true,
    });

    reader = .fixed(&tar);
    try std.testing.expectError(
        error.ArchiveTooLarge,
        containers.uploadArchiveReader("job", "/tmp", &reader, .{
            .content_length = tar.len,
            .max_archive_bytes = tar.len - 1,
        }),
    );

    try task.await(io);
}

test "integration: container uploadArchive extracts files into a container" {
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
        .config = .{ .Image = image },
        .host_config = null,
        .networking_config = null,
    }, .{});
    defer created.deinit();
    const id = created.value.Id;
    defer containers.remove(id, .{ .force = true }) catch |err| {
        std.log.err("Failed to remove upload test container: {s}", .{@errorName(err)});
    };

    var tar_buffer: std.Io.Writer.Allocating = .init(allocator);
    defer tar_buffer.deinit();
    var tar_writer: std.tar.Writer = .{ .underlying_writer = &tar_buffer.writer };
    try tar_writer.writeFileBytes("uploaded.txt", "hello from dockerz\n", .{ .mode = 0o644 });
    try tar_writer.finish();

    try containers.uploadArchive(id, "/tmp", tar_buffer.written(), .{});

    var read_back: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&read_back);
    try containers.readFile(id, "/tmp/uploaded.txt", &writer, .{ .max_file_bytes = read_back.len });
    try std.testing.expectEqualStrings("hello from dockerz\n", writer.buffered());
}
