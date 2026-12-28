const std = @import("std");
const dusty = @import("dusty");
const ClientConfig = @import("client.zig").ClientConfig;
const TransportConfig = @import("client.zig").TransportConfig;

pub const Source = enum {
    host_override,
    docker_host_env,
    context_override,
    docker_context_env,
    config_current_context,
    default_socket,
};

pub const DiscoverOptions = struct {
    /// Explicit daemon URI override (takes precedence over DOCKER_HOST and contexts).
    host: ?[]const u8 = null,
    /// Explicit context name override (takes precedence over DOCKER_CONTEXT and config.json).
    context: ?[]const u8 = null,
    /// Override the Docker config directory (defaults to DOCKER_CONFIG or $HOME/.docker).
    docker_config_dir: ?[]const u8 = null,
    /// Fallback Unix socket path when no host or active context overrides it.
    default_unix_socket: []const u8 = "/var/run/docker.sock",
    /// Environment variables to consult. Pass `init.environ` in applications or
    /// `std.testing.environ` in integration tests.
    environ: std.process.Environ = .empty,
    /// Maximum bytes read from `config.json` or a context `meta.json`.
    max_config_bytes: usize = 1024 * 1024,
};

/// Owns the discovered `ClientConfig` strings via its internal arena.
/// Keep this value alive until after `Client.deinit()` completes.
pub const DiscoveredClientConfig = struct {
    arena: std.heap.ArenaAllocator,
    config: ClientConfig,
    source: Source,
    context_name: ?[]const u8 = null,

    pub fn deinit(self: *DiscoveredClientConfig) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const DiscoverError = error{
    InvalidDockerHost,
    UnsupportedDockerHostScheme,
    InvalidDockerContext,
    DockerContextNotFound,
    InvalidDockerConfig,
    InvalidDockerConfigDir,
    InvalidDockerCertPath,
    InvalidTlsVerifyEnv,
    IncompleteTlsClientCertificate,
    TlsConfigurationConflict,
    InvalidSocketPath,
    NameTooLong,
    InvalidHostName,
    OutOfMemory,
    StreamTooLong,
} || std.Io.Dir.OpenError || std.Io.Dir.ReadFileAllocError || std.Io.Dir.StatFileError || std.process.Environ.CreateMapError;

const ConfigJson = struct {
    currentContext: ?[]const u8 = null,
};

const ContextMetaJson = struct {
    Name: ?[]const u8 = null,
    Endpoints: ?struct {
        docker: ?struct {
            Host: ?[]const u8 = null,
            SkipTLSVerify: ?bool = null,
        } = null,
    } = null,
};

const HostScheme = enum {
    unix,
    tcp,
    http,
    https,
};

const ParsedHost = union(HostScheme) {
    unix: []const u8,
    tcp: TcpEndpoint,
    http: TcpEndpoint,
    https: TcpEndpoint,
};

const TcpEndpoint = struct {
    host: []const u8,
    port: ?u16,
};

const TlsEnv = struct {
    verify: ?bool,
    enabled: ?bool,
    cert_path: ?[]const u8,
};

/// Resolves a Docker Engine `ClientConfig` from overrides, environment variables
/// (`DOCKER_HOST`, `DOCKER_TLS_VERIFY`, `DOCKER_TLS`, `DOCKER_CERT_PATH`,
/// `DOCKER_CONTEXT`, `DOCKER_CONFIG`), and Docker CLI context metadata.
pub fn discoverClientConfig(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: DiscoverOptions,
) !DiscoveredClientConfig {
    var result_arena = std.heap.ArenaAllocator.init(allocator);
    errdefer result_arena.deinit();
    const out = result_arena.allocator();

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const env_map = try options.environ.createMap(scratch);

    const config_dir = try resolveConfigDir(scratch, &env_map, options.docker_config_dir);
    const tls_env = try readTlsEnv(&env_map);

    if (options.host) |host_uri| {
        if (host_uri.len == 0) return error.InvalidDockerHost;
        const transport = try resolveHostTransport(
            out,
            scratch,
            io,
            host_uri,
            options.default_unix_socket,
            tls_env,
            config_dir,
        );
        return .{
            .arena = result_arena,
            .config = .{ .transport = transport },
            .source = .host_override,
        };
    }

    if (nonEmptyEnv(&env_map, "DOCKER_HOST")) |host_uri| {
        const transport = try resolveHostTransport(
            out,
            scratch,
            io,
            host_uri,
            options.default_unix_socket,
            tls_env,
            config_dir,
        );
        return .{
            .arena = result_arena,
            .config = .{ .transport = transport },
            .source = .docker_host_env,
        };
    }

    if (options.context) |ctx_name| {
        if (ctx_name.len == 0) return error.InvalidDockerContext;
        return resolveNamedContext(
            result_arena,
            scratch,
            io,
            ctx_name,
            .context_override,
            config_dir,
            options.default_unix_socket,
            options.max_config_bytes,
        );
    }

    if (nonEmptyEnv(&env_map, "DOCKER_CONTEXT")) |ctx_name| {
        return resolveNamedContext(
            result_arena,
            scratch,
            io,
            ctx_name,
            .docker_context_env,
            config_dir,
            options.default_unix_socket,
            options.max_config_bytes,
        );
    }

    if (config_dir) |dir_path| {
        if (try readCurrentContextFromConfig(scratch, io, dir_path, options.max_config_bytes)) |ctx_name| {
            return resolveNamedContext(
                result_arena,
                scratch,
                io,
                ctx_name,
                .config_current_context,
                config_dir,
                options.default_unix_socket,
                options.max_config_bytes,
            );
        }
    }

    const default_unix = try dupValidatedUnix(out, options.default_unix_socket);
    return .{
        .arena = result_arena,
        .config = .{ .transport = .{ .unix = default_unix } },
        .source = .default_socket,
    };
}

fn nonEmptyEnv(env_map: *const std.process.Environ.Map, key: []const u8) ?[]const u8 {
    const value = env_map.get(key) orelse return null;
    if (value.len == 0) return null;
    return value;
}

fn resolveConfigDir(
    scratch: std.mem.Allocator,
    env_map: *const std.process.Environ.Map,
    override: ?[]const u8,
) !?[]const u8 {
    if (override) |dir| {
        if (dir.len == 0) return error.InvalidDockerConfigDir;
        return dir;
    }
    if (nonEmptyEnv(env_map, "DOCKER_CONFIG")) |dir| {
        return dir;
    }
    if (nonEmptyEnv(env_map, "HOME")) |home| {
        return try std.Io.Dir.path.join(scratch, &.{ home, ".docker" });
    }
    if (nonEmptyEnv(env_map, "USERPROFILE")) |home| {
        return try std.Io.Dir.path.join(scratch, &.{ home, ".docker" });
    }
    return null;
}

fn readTlsEnv(env_map: *const std.process.Environ.Map) !TlsEnv {
    return .{
        .verify = try parseOptionalBoolEnv(nonEmptyEnv(env_map, "DOCKER_TLS_VERIFY")),
        .enabled = try parseOptionalBoolEnv(nonEmptyEnv(env_map, "DOCKER_TLS")),
        .cert_path = nonEmptyEnv(env_map, "DOCKER_CERT_PATH"),
    };
}

fn parseOptionalBoolEnv(raw: ?[]const u8) !?bool {
    const value = raw orelse return null;
    if (std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true")) return true;
    if (std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "false")) return false;
    return error.InvalidTlsVerifyEnv;
}

fn readCurrentContextFromConfig(
    scratch: std.mem.Allocator,
    io: std.Io,
    config_dir: []const u8,
    max_bytes: usize,
) !?[]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, config_dir, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer dir.close(io);

    const bytes = dir.readFileAlloc(io, "config.json", scratch, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };

    const parsed = std.json.parseFromSlice(ConfigJson, scratch, bytes, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidDockerConfig;
    defer parsed.deinit();

    const name = parsed.value.currentContext orelse return null;
    if (name.len == 0) return null;
    return try scratch.dupe(u8, name);
}

fn resolveNamedContext(
    result_arena_init: std.heap.ArenaAllocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    context_name: []const u8,
    source: Source,
    config_dir: ?[]const u8,
    default_unix_socket: []const u8,
    max_bytes: usize,
) !DiscoveredClientConfig {
    var result_arena = result_arena_init;
    errdefer result_arena.deinit();
    const out = result_arena.allocator();

    const owned_name = try out.dupe(u8, context_name);
    if (std.mem.eql(u8, context_name, "default")) {
        const default_unix = try dupValidatedUnix(out, default_unix_socket);
        return .{
            .arena = result_arena,
            .config = .{ .transport = .{ .unix = default_unix } },
            .source = source,
            .context_name = owned_name,
        };
    }

    const dir_path = config_dir orelse return error.DockerContextNotFound;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(context_name, &hash, .{});
    const hash_hex = std.fmt.bytesToHex(hash, .lower);

    const meta_rel = try std.Io.Dir.path.join(scratch, &.{ "contexts", "meta", &hash_hex, "meta.json" });
    var cfg_dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.DockerContextNotFound,
        else => return err,
    };
    defer cfg_dir.close(io);

    const meta_bytes = cfg_dir.readFileAlloc(io, meta_rel, scratch, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return error.DockerContextNotFound,
        else => return err,
    };

    const parsed = std.json.parseFromSlice(ContextMetaJson, scratch, meta_bytes, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidDockerContext;
    defer parsed.deinit();

    if (parsed.value.Name) |declared_name| {
        if (!std.mem.eql(u8, declared_name, context_name)) return error.InvalidDockerContext;
    }

    const endpoints = parsed.value.Endpoints orelse return error.InvalidDockerContext;
    const docker_endpoint = endpoints.docker orelse return error.InvalidDockerContext;

    const host_uri = if (docker_endpoint.Host) |h|
        if (h.len > 0) h else null
    else
        null;

    if (host_uri == null) {
        const default_unix = try dupValidatedUnix(out, default_unix_socket);
        return .{
            .arena = result_arena,
            .config = .{ .transport = .{ .unix = default_unix } },
            .source = source,
            .context_name = owned_name,
        };
    }

    const parsed_host = try parseHostUri(scratch, host_uri.?, default_unix_socket);
    const transport: TransportConfig = switch (parsed_host) {
        .unix => |path| .{ .unix = try dupValidatedUnix(out, path) },
        .tcp, .http, .https => |endpoint| blk: {
            const tls_dir = try std.Io.Dir.path.join(scratch, &.{ dir_path, "contexts", "tls", &hash_hex, "docker" });
            const tls_files = try inspectTlsDir(out, io, tls_dir, false);
            const skip_verify = docker_endpoint.SkipTLSVerify orelse false;
            const has_tls_files = tls_files.ca_path != null or tls_files.cert_path != null;

            if (parsed_host == .http and (has_tls_files or skip_verify)) {
                return error.TlsConfigurationConflict;
            }

            const use_tls = parsed_host == .https or has_tls_files or skip_verify;
            const tls_config: ?dusty.TlsConfig = if (use_tls)
                buildTlsConfig(tls_files, skip_verify)
            else
                null;

            const port = endpoint.port orelse defaultPort(parsed_host, use_tls);
            try std.Io.net.HostName.validate(endpoint.host);
            break :blk .{ .tcp = .{
                .host = try out.dupe(u8, endpoint.host),
                .port = port,
                .tls = tls_config,
            } };
        },
    };

    return .{
        .arena = result_arena,
        .config = .{ .transport = transport },
        .source = source,
        .context_name = owned_name,
    };
}

fn resolveHostTransport(
    out: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    host_uri: []const u8,
    default_unix_socket: []const u8,
    tls_env: TlsEnv,
    config_dir: ?[]const u8,
) !TransportConfig {
    const parsed_host = try parseHostUri(scratch, host_uri, default_unix_socket);
    return switch (parsed_host) {
        .unix => |path| .{ .unix = try dupValidatedUnix(out, path) },
        .tcp, .http, .https => |endpoint| blk: {
            const tls_verify = tls_env.verify orelse false;
            const tls_flag = tls_env.enabled orelse false;

            if (parsed_host == .http and (tls_verify or tls_flag)) {
                return error.TlsConfigurationConflict;
            }

            const use_tls = switch (parsed_host) {
                .https => true,
                .http => false,
                .tcp => tls_verify or tls_flag,
                .unix => unreachable,
            };

            const insecure_skip_verify = switch (parsed_host) {
                .https => if (tls_env.verify) |v| !v else false,
                .tcp => use_tls and !tls_verify,
                .http, .unix => false,
            };

            const tls_config: ?dusty.TlsConfig = if (use_tls) tls_blk: {
                const cert_dir_explicit = tls_env.cert_path != null;
                const cert_dir = tls_env.cert_path orelse config_dir;
                const tls_files: TlsFiles = if (cert_dir) |dir|
                    try inspectTlsDir(out, io, dir, cert_dir_explicit)
                else
                    .{};
                break :tls_blk buildTlsConfig(tls_files, insecure_skip_verify);
            } else null;

            const port = endpoint.port orelse defaultPort(parsed_host, use_tls);
            try std.Io.net.HostName.validate(endpoint.host);
            break :blk .{ .tcp = .{
                .host = try out.dupe(u8, endpoint.host),
                .port = port,
                .tls = tls_config,
            } };
        },
    };
}

fn defaultPort(parsed_host: ParsedHost, use_tls: bool) u16 {
    return switch (parsed_host) {
        .http => 80,
        .https => 443,
        .tcp => if (use_tls) 2376 else 2375,
        .unix => unreachable,
    };
}

fn buildTlsConfig(files: TlsFiles, insecure_skip_verify: bool) dusty.TlsConfig {
    return .{
        .ca = if (files.ca_path) |path|
            .{ .file = .{ .path = path } }
        else if (insecure_skip_verify)
            .none
        else
            .system,
        .client_certificate = if (files.cert_path != null and files.key_path != null)
            .{ .file = .{
                .cert_path = files.cert_path.?,
                .key_path = files.key_path.?,
            } }
        else
            null,
        .insecure_skip_verify = insecure_skip_verify,
    };
}

const TlsFiles = struct {
    ca_path: ?[]const u8 = null,
    cert_path: ?[]const u8 = null,
    key_path: ?[]const u8 = null,
};

fn inspectTlsDir(
    out: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    require_dir: bool,
) !TlsFiles {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            if (require_dir) return error.InvalidDockerCertPath;
            return .{};
        },
        else => return err,
    };
    defer dir.close(io);

    const has_ca = try fileExists(dir, io, "ca.pem");
    const has_cert = try fileExists(dir, io, "cert.pem");
    const has_key = try fileExists(dir, io, "key.pem");

    if (has_cert != has_key) return error.IncompleteTlsClientCertificate;

    return .{
        .ca_path = if (has_ca) try std.Io.Dir.path.join(out, &.{ dir_path, "ca.pem" }) else null,
        .cert_path = if (has_cert) try std.Io.Dir.path.join(out, &.{ dir_path, "cert.pem" }) else null,
        .key_path = if (has_key) try std.Io.Dir.path.join(out, &.{ dir_path, "key.pem" }) else null,
    };
}

fn fileExists(dir: std.Io.Dir, io: std.Io, name: []const u8) !bool {
    const stat = dir.statFile(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    return stat.kind != .directory;
}

fn dupValidatedUnix(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) {
        return error.InvalidSocketPath;
    }
    _ = try std.Io.net.UnixAddress.init(path);
    return try allocator.dupe(u8, path);
}

fn parseHostUri(
    scratch: std.mem.Allocator,
    raw_uri: []const u8,
    default_unix_socket: []const u8,
) !ParsedHost {
    if (raw_uri.len == 0) return error.InvalidDockerHost;

    const normalized_uri = if (std.mem.find(u8, raw_uri, "://:")) |idx| blk: {
        // Normalize shorthand like "tcp://:2375" to "tcp://localhost:2375" for std.Uri.parse.
        if (std.mem.findScalar(u8, raw_uri[0..idx], '/') == null) {
            break :blk try scratch.print("{s}://localhost:{s}", .{
                raw_uri[0..idx],
                raw_uri[idx + 4 ..],
            });
        }
        break :blk raw_uri;
    } else raw_uri;

    const uri = std.Uri.parse(normalized_uri) catch return error.InvalidDockerHost;

    if (std.ascii.eqlIgnoreCase(uri.scheme, "unix")) {
        if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or uri.port != null) {
            return error.InvalidDockerHost;
        }
        if (uri.host) |host_comp| {
            const host = try host_comp.toRawMaybeAlloc(scratch);
            if (host.len != 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) {
                return error.InvalidDockerHost;
            }
        }
        const path = try uri.path.toRawMaybeAlloc(scratch);
        if (path.len == 0) return .{ .unix = default_unix_socket };
        return .{ .unix = path };
    }

    const scheme: HostScheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "tcp"))
        .tcp
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "http"))
        .http
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        .https
    else
        return error.UnsupportedDockerHostScheme;

    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null) {
        return error.InvalidDockerHost;
    }

    const path = try uri.path.toRawMaybeAlloc(scratch);
    if (path.len != 0 and !std.mem.eql(u8, path, "/")) {
        return error.InvalidDockerHost;
    }

    const host = if (uri.host) |host_comp| blk: {
        const raw = try host_comp.toRawMaybeAlloc(scratch);
        break :blk if (raw.len > 0) raw else null;
    } else null;

    if (host == null and uri.port == null) return error.InvalidDockerHost;
    if (uri.port) |p| {
        if (p == 0) return error.InvalidDockerHost;
    }

    const resolved_host = host orelse "localhost";
    try std.Io.net.HostName.validate(resolved_host);

    const endpoint: TcpEndpoint = .{
        .host = resolved_host,
        .port = uri.port,
    };
    return switch (scheme) {
        .tcp => .{ .tcp = endpoint },
        .http => .{ .http = endpoint },
        .https => .{ .https = endpoint },
        .unix => unreachable,
    };
}

fn testEnviron(entries: [:null]const ?[*:0]const u8) std.process.Environ {
    if (@import("builtin").os.tag == .windows) {
        @compileError("testEnviron helper only supports POSIX targets");
    }
    return .{ .block = .{ .slice = entries } };
}

fn writeContextMeta(
    dir: std.Io.Dir,
    io: std.Io,
    allocator: std.mem.Allocator,
    name: []const u8,
    meta_json: []const u8,
) ![64]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &hash, .{});
    const hash_hex = std.fmt.bytesToHex(hash, .lower);

    const meta_dir = try std.Io.Dir.path.join(allocator, &.{ "contexts", "meta", &hash_hex });
    defer allocator.free(meta_dir);
    try dir.createDirPath(io, meta_dir);

    const meta_file = try std.Io.Dir.path.join(allocator, &.{ meta_dir, "meta.json" });
    defer allocator.free(meta_file);
    try dir.writeFile(io, .{ .sub_path = meta_file, .data = meta_json });

    return hash_hex;
}

test "discovery defaults to unix socket when env and config are absent" {
    var discovered = try discoverClientConfig(std.testing.allocator, std.testing.io, .{});
    defer discovered.deinit();

    try std.testing.expectEqual(Source.default_socket, discovered.source);
    try std.testing.expect(discovered.context_name == null);
    try std.testing.expectEqualStrings("/var/run/docker.sock", discovered.config.transport.unix);
}

test "discovery parses DOCKER_HOST unix, tcp, http, and https endpoints with TLS env" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "ca.pem", .data = "CA" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cert.pem", .data = "CERT" });
    try tmp.dir.writeFile(io, .{ .sub_path = "key.pem", .data = "KEY" });

    const tmp_path = try std.Io.Dir.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer allocator.free(tmp_path);

    // 1. DOCKER_HOST unix socket with percent-encoded space, ignoring DOCKER_TLS_VERIFY
    {
        const env_entries = [_:null]?[*:0]const u8{
            "DOCKER_HOST=unix:///tmp/my%20docker.sock",
            "DOCKER_TLS_VERIFY=1",
        };
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        try std.testing.expectEqual(Source.docker_host_env, discovered.source);
        try std.testing.expectEqualStrings("/tmp/my docker.sock", discovered.config.transport.unix);
    }

    // 2. DOCKER_HOST tcp without TLS defaults to port 2375 and plaintext HTTP
    {
        const env_entries = [_:null]?[*:0]const u8{
            "DOCKER_HOST=tcp://daemon.local",
        };
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        try std.testing.expectEqual(Source.docker_host_env, discovered.source);
        try std.testing.expectEqualStrings("daemon.local", discovered.config.transport.tcp.host);
        try std.testing.expectEqual(@as(u16, 2375), discovered.config.transport.tcp.port);
        try std.testing.expect(discovered.config.transport.tcp.tls == null);
    }

    // 3. DOCKER_HOST tcp with DOCKER_TLS_VERIFY=1 and DOCKER_CERT_PATH defaults to port 2376 + mTLS
    {
        const cert_env_z = try allocator.printSentinel("DOCKER_CERT_PATH={s}", .{tmp_path}, 0);
        defer allocator.free(cert_env_z);

        const env_entries = [_:null]?[*:0]const u8{
            "DOCKER_HOST=tcp://daemon.local",
            "DOCKER_TLS_VERIFY=1",
            cert_env_z.ptr,
        };
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        const tcp = discovered.config.transport.tcp;
        try std.testing.expectEqual(@as(u16, 2376), tcp.port);
        const tls = tcp.tls.?;
        try std.testing.expect(!tls.insecure_skip_verify);
        try std.testing.expect(std.mem.endsWith(u8, tls.ca.file.path, "/ca.pem"));
        try std.testing.expect(std.mem.endsWith(u8, tls.client_certificate.?.file.cert_path, "/cert.pem"));
        try std.testing.expect(std.mem.endsWith(u8, tls.client_certificate.?.file.key_path, "/key.pem"));
    }

    // 4. DOCKER_HOST https without DOCKER_TLS_VERIFY enables TLS with system trust
    {
        const env_entries = [_:null]?[*:0]const u8{
            "DOCKER_HOST=https://daemon.local",
        };
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        const tcp = discovered.config.transport.tcp;
        try std.testing.expectEqual(@as(u16, 443), tcp.port);
        const tls = tcp.tls.?;
        try std.testing.expect(!tls.insecure_skip_verify);
        try std.testing.expectEqual(dusty.TlsConfig.Ca.system, tls.ca);
    }

    // 5. DOCKER_HOST tcp://:2375 defaults host to localhost
    {
        const env_entries = [_:null]?[*:0]const u8{
            "DOCKER_HOST=tcp://:2375",
        };
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        try std.testing.expectEqualStrings("localhost", discovered.config.transport.tcp.host);
        try std.testing.expectEqual(@as(u16, 2375), discovered.config.transport.tcp.port);
    }
}

test "discovery resolves Docker context from config.json and DOCKER_CONTEXT with TLS" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_path = try std.Io.Dir.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer allocator.free(tmp_path);

    try tmp.dir.writeFile(io, .{
        .sub_path = "config.json",
        .data = "{\"currentContext\":\"staging\",\"auths\":{}}",
    });

    const staging_hash = try writeContextMeta(tmp.dir, io, allocator, "staging",
        \\{
        \\  "Name": "staging",
        \\  "Endpoints": {
        \\    "docker": {
        \\      "Host": "tcp://staging.internal:2376",
        \\      "SkipTLSVerify": false
        \\    }
        \\  }
        \\}
    );
    const staging_tls = try std.Io.Dir.path.join(allocator, &.{ "contexts", "tls", &staging_hash, "docker" });
    defer allocator.free(staging_tls);
    try tmp.dir.createDirPath(io, staging_tls);

    const ca_rel = try std.Io.Dir.path.join(allocator, &.{ staging_tls, "ca.pem" });
    defer allocator.free(ca_rel);
    try tmp.dir.writeFile(io, .{ .sub_path = ca_rel, .data = "CA" });

    _ = try writeContextMeta(tmp.dir, io, allocator, "insecure-remote",
        \\{
        \\  "Name": "insecure-remote",
        \\  "Endpoints": {
        \\    "docker": {
        \\      "Host": "tcp://remote.internal:2376",
        \\      "SkipTLSVerify": true
        \\    }
        \\  }
        \\}
    );

    // 1. config.json currentContext resolves staging with its context TLS dir
    {
        const cfg_env_z = try allocator.printSentinel("DOCKER_CONFIG={s}", .{tmp_path}, 0);
        defer allocator.free(cfg_env_z);

        const env_entries = [_:null]?[*:0]const u8{cfg_env_z.ptr};
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        try std.testing.expectEqual(Source.config_current_context, discovered.source);
        try std.testing.expectEqualStrings("staging", discovered.context_name.?);
        const tcp = discovered.config.transport.tcp;
        try std.testing.expectEqualStrings("staging.internal", tcp.host);
        try std.testing.expectEqual(@as(u16, 2376), tcp.port);
        try std.testing.expect(!tcp.tls.?.insecure_skip_verify);
        try std.testing.expect(std.mem.endsWith(u8, tcp.tls.?.ca.file.path, "/ca.pem"));
    }

    // 2. DOCKER_CONTEXT overrides config.json currentContext
    {
        const cfg_env_z = try allocator.printSentinel("DOCKER_CONFIG={s}", .{tmp_path}, 0);
        defer allocator.free(cfg_env_z);

        const env_entries = [_:null]?[*:0]const u8{
            cfg_env_z.ptr,
            "DOCKER_CONTEXT=insecure-remote",
        };
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        try std.testing.expectEqual(Source.docker_context_env, discovered.source);
        try std.testing.expectEqualStrings("insecure-remote", discovered.context_name.?);
        const tls = discovered.config.transport.tcp.tls.?;
        try std.testing.expect(tls.insecure_skip_verify);
        try std.testing.expectEqual(dusty.TlsConfig.Ca.none, tls.ca);
    }

    // 3. DOCKER_HOST overrides DOCKER_CONTEXT
    {
        const cfg_env_z = try allocator.printSentinel("DOCKER_CONFIG={s}", .{tmp_path}, 0);
        defer allocator.free(cfg_env_z);

        const env_entries = [_:null]?[*:0]const u8{
            cfg_env_z.ptr,
            "DOCKER_CONTEXT=staging",
            "DOCKER_HOST=unix:///run/user/1000/docker.sock",
        };
        var discovered = try discoverClientConfig(allocator, io, .{
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        try std.testing.expectEqual(Source.docker_host_env, discovered.source);
        try std.testing.expect(discovered.context_name == null);
        try std.testing.expectEqualStrings("/run/user/1000/docker.sock", discovered.config.transport.unix);
    }

    // 4. DOCKER_CONTEXT=default bypasses config.json currentContext
    {
        const env_entries = [_:null]?[*:0]const u8{"DOCKER_CONTEXT=default"};
        var discovered = try discoverClientConfig(allocator, io, .{
            .docker_config_dir = tmp_path,
            .environ = testEnviron(&env_entries),
        });
        defer discovered.deinit();

        try std.testing.expectEqual(Source.docker_context_env, discovered.source);
        try std.testing.expectEqualStrings("default", discovered.context_name.?);
        try std.testing.expectEqualStrings("/var/run/docker.sock", discovered.config.transport.unix);
    }
}

test "discovery rejects malformed hosts, unsupported schemes, missing contexts, and incomplete TLS" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "cert.pem", .data = "CERT" });
    const tmp_path = try std.Io.Dir.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    defer allocator.free(tmp_path);

    try std.testing.expectError(error.UnsupportedDockerHostScheme, discoverClientConfig(allocator, io, .{
        .host = "ssh://user@example.com",
    }));
    try std.testing.expectError(error.InvalidDockerHost, discoverClientConfig(allocator, io, .{
        .host = "tcp://127.0.0.1:0",
    }));
    try std.testing.expectError(error.InvalidDockerHost, discoverClientConfig(allocator, io, .{
        .host = "not-a-uri",
    }));
    try std.testing.expectError(error.TlsConfigurationConflict, discoverClientConfig(allocator, io, .{
        .host = "http://127.0.0.1:2375",
        .environ = testEnviron(&[_:null]?[*:0]const u8{"DOCKER_TLS_VERIFY=1"}),
    }));
    try std.testing.expectError(error.DockerContextNotFound, discoverClientConfig(allocator, io, .{
        .context = "missing-context",
        .docker_config_dir = tmp_path,
    }));

    const cert_env_z = try allocator.printSentinel("DOCKER_CERT_PATH={s}", .{tmp_path}, 0);
    defer allocator.free(cert_env_z);

    try std.testing.expectError(error.IncompleteTlsClientCertificate, discoverClientConfig(allocator, io, .{
        .host = "tcp://daemon.local:2376",
        .environ = testEnviron(&[_:null]?[*:0]const u8{ "DOCKER_TLS_VERIFY=1", cert_env_z.ptr }),
    }));
}

test "discovery result initializes a working Client" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;

    var listener = try (std.Io.net.IpAddress{ .ip4 = .loopback(0) }).listen(io, .{});
    defer listener.deinit(io);

    const ServeOnce = struct {
        fn run(server_io: std.Io, server_listener: *std.Io.net.Server) !void {
            const stream = try server_listener.accept(server_io);
            defer stream.close(server_io);
            var in_buf: [4096]u8 = undefined;
            var out_buf: [1024]u8 = undefined;
            var reader = stream.reader(server_io, &in_buf);
            var writer = stream.writer(server_io, &out_buf);
            var server = std.http.Server.init(&reader.interface, &writer.interface);
            var req = try server.receiveHead();
            try std.testing.expectEqualStrings("/_ping", req.head.target);
            try req.respond("OK", .{ .status = .ok, .keep_alive = false });
        }
    };

    var server_task = try io.concurrent(ServeOnce.run, .{ io, &listener });
    defer server_task.cancel(io) catch {};

    const host_env_z = try allocator.printSentinel("DOCKER_HOST=tcp://127.0.0.1:{d}", .{
        listener.socket.address.getPort(),
    }, 0);
    defer allocator.free(host_env_z);

    var discovered = try discoverClientConfig(allocator, io, .{
        .environ = testEnviron(&[_:null]?[*:0]const u8{host_env_z.ptr}),
    });
    defer discovered.deinit();

    const Client = @import("client.zig").Client;
    var client = try Client.init(allocator, io, discovered.config);
    defer client.deinit();

    try client.system().ping();
    try server_task.await(io);
}
