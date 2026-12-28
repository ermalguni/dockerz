const std = @import("std");

pub const Auth = struct {
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    serveraddress: ?[]const u8 = null,
    identitytoken: ?[]const u8 = null,
    registrytoken: ?[]const u8 = null,

    pub fn credentials(
        username: []const u8,
        password: []const u8,
        server_address: ?[]const u8,
    ) Auth {
        return .{
            .username = username,
            .password = password,
            .serveraddress = server_address,
        };
    }

    pub fn identityToken(token: []const u8, server_address: ?[]const u8) Auth {
        return .{
            .identitytoken = token,
            .serveraddress = server_address,
        };
    }

    pub fn registryToken(token: []const u8, server_address: ?[]const u8) Auth {
        return .{
            .registrytoken = token,
            .serveraddress = server_address,
        };
    }

    /// Encodes this auth payload as base64url JSON for `X-Registry-Auth`.
    pub fn encodeHeaderAlloc(self: Auth, allocator: std.mem.Allocator) ![]u8 {
        const json = try std.json.Stringify.valueAlloc(
            allocator,
            self,
            .{ .emit_null_optional_fields = false },
        );
        defer allocator.free(json);
        return encodeBase64UrlAlloc(allocator, json);
    }
};

pub const RegistryAuthEntry = struct {
    server: []const u8,
    auth: Auth,
};

/// Builds `X-Registry-Config` payloads mapping registry server addresses to `Auth`.
pub const RegistryConfigBuilder = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.StringArrayHashMapUnmanaged(Auth) = .empty,

    pub fn init(allocator: std.mem.Allocator) RegistryConfigBuilder {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *RegistryConfigBuilder) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn fromEntries(allocator: std.mem.Allocator, items: []const RegistryAuthEntry) !RegistryConfigBuilder {
        var builder = init(allocator);
        errdefer builder.deinit();
        for (items) |item| try builder.add(item.server, item.auth);
        return builder;
    }

    pub fn add(self: *RegistryConfigBuilder, server: []const u8, auth: Auth) !void {
        if (server.len == 0) return error.InvalidRegistryServer;
        const a = self.arena.allocator();
        const owned_server = try a.dupe(u8, server);
        const owned_auth: Auth = .{
            .username = if (auth.username) |v| try a.dupe(u8, v) else null,
            .password = if (auth.password) |v| try a.dupe(u8, v) else null,
            .serveraddress = if (auth.serveraddress) |v| try a.dupe(u8, v) else owned_server,
            .identitytoken = if (auth.identitytoken) |v| try a.dupe(u8, v) else null,
            .registrytoken = if (auth.registrytoken) |v| try a.dupe(u8, v) else null,
        };
        try self.entries.put(a, owned_server, owned_auth);
    }

    pub fn writeJson(self: *const RegistryConfigBuilder, writer: *std.Io.Writer) !void {
        var json: std.json.Stringify = .{
            .writer = writer,
            .options = .{ .emit_null_optional_fields = false },
        };
        try json.beginObject();
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            try json.objectField(entry.key_ptr.*);
            try json.write(entry.value_ptr.*);
        }
        try json.endObject();
    }

    pub fn toJsonAlloc(self: *const RegistryConfigBuilder, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try self.writeJson(&out.writer);
        return out.toOwnedSlice();
    }

    pub fn encodeHeaderAlloc(self: *const RegistryConfigBuilder, allocator: std.mem.Allocator) ![]u8 {
        const json = try self.toJsonAlloc(allocator);
        defer allocator.free(json);
        return encodeBase64UrlAlloc(allocator, json);
    }
};

/// Parsed `"auths"` entries from Docker CLI `config.json`.
pub const DockerAuthStore = struct {
    arena: std.heap.ArenaAllocator,
    entries: []const RegistryAuthEntry,

    pub fn deinit(self: *DockerAuthStore) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Returns borrowed credentials matching `server` (normalizing Docker Hub aliases
    /// and optional `https://` / trailing `/` differences), or `null` if absent.
    pub fn lookup(self: *const DockerAuthStore, server: []const u8) ?Auth {
        const target = normalizeRegistryKey(server);
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.server, server) or
                std.mem.eql(u8, normalizeRegistryKey(entry.server), target))
            {
                return entry.auth;
            }
        }
        return null;
    }
};

const DockerConfigJson = struct {
    auths: ?std.json.Value = null,
};

const DockerConfigAuthEntry = struct {
    auth: ?[]const u8 = null,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    serveraddress: ?[]const u8 = null,
    identitytoken: ?[]const u8 = null,
    registrytoken: ?[]const u8 = null,
};

/// Parses `"auths"` from Docker CLI `config.json` bytes into owned `Auth` entries,
/// decoding base64 `"auth"` (`username:password`) fields automatically.
pub fn parseDockerConfigAuths(
    allocator: std.mem.Allocator,
    config_json_bytes: []const u8,
) !DockerAuthStore {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const out = arena.allocator();

    var scratch_arena = std.heap.ArenaAllocator.init(allocator);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    const parsed = std.json.parseFromSlice(DockerConfigJson, scratch, config_json_bytes, .{
        .ignore_unknown_fields = true,
    }) catch return error.InvalidDockerAuthConfig;
    defer parsed.deinit();

    const auths_val = parsed.value.auths orelse {
        return .{
            .arena = arena,
            .entries = &.{},
        };
    };
    if (auths_val != .object) return error.InvalidDockerAuthConfig;

    var list: std.ArrayList(RegistryAuthEntry) = .empty;
    var it = auths_val.object.iterator();
    while (it.next()) |kv| {
        if (kv.key_ptr.*.len == 0 or kv.value_ptr.* != .object) {
            return error.InvalidDockerAuthConfig;
        }
        const entry = std.json.parseFromValue(DockerConfigAuthEntry, scratch, kv.value_ptr.*, .{
            .ignore_unknown_fields = true,
        }) catch return error.InvalidDockerAuthConfig;
        defer entry.deinit();

        var username: ?[]const u8 = if (entry.value.username) |u| try out.dupe(u8, u) else null;
        var password: ?[]const u8 = if (entry.value.password) |p| try out.dupe(u8, p) else null;

        if ((username == null or password == null) and entry.value.auth != null) {
            const raw_b64 = entry.value.auth.?;
            if (raw_b64.len != 0) {
                const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(raw_b64) catch
                    return error.InvalidDockerAuthConfig;
                const decoded = try scratch.alloc(u8, decoded_len);
                std.base64.standard.Decoder.decode(decoded, raw_b64) catch
                    return error.InvalidDockerAuthConfig;

                const colon = std.mem.findScalar(u8, decoded, ':') orelse
                    return error.InvalidDockerAuthConfig;
                if (username == null) username = try out.dupe(u8, decoded[0..colon]);
                if (password == null) password = try out.dupe(u8, decoded[colon + 1 ..]);
            }
        }

        const server = try out.dupe(u8, kv.key_ptr.*);
        const server_address = if (entry.value.serveraddress) |s|
            try out.dupe(u8, s)
        else
            server;

        try list.append(out, .{
            .server = server,
            .auth = .{
                .username = username,
                .password = password,
                .serveraddress = server_address,
                .identitytoken = if (entry.value.identitytoken) |t| try out.dupe(u8, t) else null,
                .registrytoken = if (entry.value.registrytoken) |t| try out.dupe(u8, t) else null,
            },
        });
    }

    const entries = try list.toOwnedSlice(out);
    return .{
        .arena = arena,
        .entries = entries,
    };
}

fn normalizeRegistryKey(server: []const u8) []const u8 {
    var s = server;
    if (std.mem.startsWith(u8, s, "https://")) {
        s = s["https://".len..];
    } else if (std.mem.startsWith(u8, s, "http://")) {
        s = s["http://".len..];
    }
    if (std.mem.endsWith(u8, s, "/")) {
        s = s[0 .. s.len - 1];
    }
    if (std.mem.eql(u8, s, "index.docker.io") or
        std.mem.eql(u8, s, "index.docker.io/v1") or
        std.mem.eql(u8, s, "registry-1.docker.io") or
        std.mem.eql(u8, s, "docker.io"))
    {
        return "index.docker.io/v1";
    }
    return s;
}

pub fn encodeBase64UrlAlloc(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const encoder = std.base64.url_safe.Encoder;
    const encoded = try allocator.alloc(u8, encoder.calcSize(raw.len));
    _ = encoder.encode(encoded, raw);
    return encoded;
}

test "RegistryAuth constructors and RegistryConfigBuilder encode headers" {
    const allocator = std.testing.allocator;

    const auth = Auth.credentials("alice", "s3cr3t", "ghcr.io");
    const encoded_auth = try auth.encodeHeaderAlloc(allocator);
    defer allocator.free(encoded_auth);

    const dec_len = try std.base64.url_safe.Decoder.calcSizeForSlice(encoded_auth);
    const decoded_auth = try allocator.alloc(u8, dec_len);
    defer allocator.free(decoded_auth);
    try std.base64.url_safe.Decoder.decode(decoded_auth, encoded_auth);
    try std.testing.expectEqualStrings(
        "{\"username\":\"alice\",\"password\":\"s3cr3t\",\"serveraddress\":\"ghcr.io\"}",
        decoded_auth,
    );

    var cfg = try RegistryConfigBuilder.fromEntries(allocator, &.{
        .{ .server = "ghcr.io", .auth = Auth.credentials("alice", "s3cr3t", null) },
        .{ .server = "https://index.docker.io/v1/", .auth = Auth.identityToken("tok", null) },
    });
    defer cfg.deinit();

    const json = try cfg.toJsonAlloc(allocator);
    defer allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"ghcr.io\":{\"username\":\"alice\",\"password\":\"s3cr3t\",\"serveraddress\":\"ghcr.io\"}," ++
            "\"https://index.docker.io/v1/\":{\"serveraddress\":\"https://index.docker.io/v1/\",\"identitytoken\":\"tok\"}}",
        json,
    );
}

test "parseDockerConfigAuths decodes base64 credentials and normalizes Docker Hub lookups" {
    const allocator = std.testing.allocator;

    var store = try parseDockerConfigAuths(allocator,
        \\{
        \\  "auths": {
        \\    "https://index.docker.io/v1/": {
        \\      "auth": "YWxpY2U6cGFzczp3aXRoOmNvbG9ucw=="
        \\    },
        \\    "ghcr.io": {
        \\      "identitytoken": "id-tok"
        \\    }
        \\  }
        \\}
    );
    defer store.deinit();

    const hub = store.lookup("docker.io").?;
    try std.testing.expectEqualStrings("alice", hub.username.?);
    try std.testing.expectEqualStrings("pass:with:colons", hub.password.?);
    try std.testing.expectEqualStrings("https://index.docker.io/v1/", hub.serveraddress.?);

    const ghcr = store.lookup("https://ghcr.io/").?;
    try std.testing.expectEqualStrings("id-tok", ghcr.identitytoken.?);
    try std.testing.expect(store.lookup("quay.io") == null);

    try std.testing.expectError(
        error.InvalidDockerAuthConfig,
        parseDockerConfigAuths(allocator, "{\"auths\":{\"ghcr.io\":{\"auth\":\"bm9jb2xvbg==\"}}}"),
    );
}
