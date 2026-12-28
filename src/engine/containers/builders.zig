const std = @import("std");
const models = @import("../generated/models.zig");

const Value = std.json.Value;

pub const KeyValue = struct {
    key: []const u8,
    value: []const u8,
};

pub const NetworkMode = union(enum) {
    bridge,
    host,
    none,
    container: []const u8,
    named: []const u8,
};

pub const RestartPolicy = union(enum) {
    no,
    always,
    unless_stopped,
    /// Null or zero allows unlimited retries on failure.
    on_failure: ?u32,
};

pub const PortProtocol = enum {
    tcp,
    udp,
    sctp,
};

pub const PortBinding = struct {
    container_port: u16,
    protocol: PortProtocol = .tcp,
    host_ip: ?[]const u8 = null,
    /// Null or zero lets Docker assign an ephemeral host port.
    host_port: ?u16 = null,
};

pub const MountSpec = union(enum) {
    bind: struct {
        source: []const u8,
        target: []const u8,
        read_only: bool = false,
        propagation: ?[]const u8 = null,
    },
    volume: struct {
        /// Null creates an anonymous volume at `target`.
        source: ?[]const u8 = null,
        target: []const u8,
        read_only: bool = false,
        no_copy: ?bool = null,
    },
    tmpfs: struct {
        target: []const u8,
        size_bytes: ?i64 = null,
        mode: ?u32 = null,
    },
};

pub const HostMapping = struct {
    host: []const u8,
    ip: []const u8,
};

pub const LogConfig = struct {
    driver: []const u8,
    config: []const KeyValue = &.{},
};

pub const HostConfigSpec = struct {
    network_mode: ?NetworkMode = null,
    restart_policy: ?RestartPolicy = null,
    port_bindings: []const PortBinding = &.{},
    publish_all_ports: ?bool = null,
    binds: []const []const u8 = &.{},
    mounts: []const MountSpec = &.{},
    auto_remove: ?bool = null,
    privileged: ?bool = null,
    readonly_rootfs: ?bool = null,
    init: ?bool = null,
    cap_add: []const []const u8 = &.{},
    cap_drop: []const []const u8 = &.{},
    security_opt: []const []const u8 = &.{},
    extra_hosts: []const HostMapping = &.{},
    dns: []const []const u8 = &.{},
    dns_search: []const []const u8 = &.{},
    shm_size: ?i64 = null,
    memory_bytes: ?i64 = null,
    memory_swap_bytes: ?i64 = null,
    nano_cpus: ?i64 = null,
    cpu_shares: ?i64 = null,
    pids_limit: ?i64 = null,
    userns_mode: ?[]const u8 = null,
    pid_mode: ?[]const u8 = null,
    ipc_mode: ?[]const u8 = null,
    runtime: ?[]const u8 = null,
    log_config: ?LogConfig = null,
};

/// Arena-backed builder producing `models.HostConfig` (`std.json.Value`) and
/// optional `ExposedPorts` for `ContainerCreateRequest`.
pub const HostConfigBuilder = struct {
    arena: std.heap.ArenaAllocator,
    root: std.json.ObjectMap = .empty,
    exposed_ports_map: std.json.ObjectMap = .empty,

    pub fn init(allocator: std.mem.Allocator) HostConfigBuilder {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *HostConfigBuilder) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn fromSpec(allocator: std.mem.Allocator, spec: HostConfigSpec) !HostConfigBuilder {
        var builder = init(allocator);
        errdefer builder.deinit();

        if (spec.network_mode) |mode| try builder.setNetworkMode(mode);
        if (spec.restart_policy) |policy| try builder.setRestartPolicy(policy);
        for (spec.port_bindings) |binding| try builder.addPortBinding(binding);
        if (spec.publish_all_ports) |v| try builder.setPublishAllPorts(v);
        for (spec.binds) |bind| try builder.addBind(bind);
        for (spec.mounts) |mount| try builder.addMount(mount);
        if (spec.auto_remove) |v| try builder.setAutoRemove(v);
        if (spec.privileged) |v| try builder.setPrivileged(v);
        if (spec.readonly_rootfs) |v| try builder.setReadonlyRootfs(v);
        if (spec.init) |v| try builder.setInit(v);
        for (spec.cap_add) |cap| try builder.addCapAdd(cap);
        for (spec.cap_drop) |cap| try builder.addCapDrop(cap);
        for (spec.security_opt) |opt| try builder.addSecurityOpt(opt);
        for (spec.extra_hosts) |mapping| try builder.addExtraHost(mapping.host, mapping.ip);
        for (spec.dns) |server| try builder.addDns(server);
        for (spec.dns_search) |domain| try builder.addDnsSearch(domain);
        if (spec.shm_size) |v| try builder.setShmSize(v);
        if (spec.memory_bytes) |v| try builder.setMemoryBytes(v);
        if (spec.memory_swap_bytes) |v| try builder.setMemorySwapBytes(v);
        if (spec.nano_cpus) |v| try builder.setNanoCpus(v);
        if (spec.cpu_shares) |v| try builder.setCpuShares(v);
        if (spec.pids_limit) |v| try builder.setPidsLimit(v);
        if (spec.userns_mode) |v| try builder.setUsernsMode(v);
        if (spec.pid_mode) |v| try builder.setPidMode(v);
        if (spec.ipc_mode) |v| try builder.setIpcMode(v);
        if (spec.runtime) |v| try builder.setRuntime(v);
        if (spec.log_config) |cfg| try builder.setLogConfig(cfg);

        return builder;
    }

    /// Borrowed `HostConfig` value; valid until `deinit()`.
    pub fn value(self: *const HostConfigBuilder) models.HostConfig {
        return .{ .object = self.root };
    }

    /// Borrowed `ExposedPorts` map derived from configured port bindings, or
    /// `null` if no port bindings were added.
    pub fn exposedPorts(self: *const HostConfigBuilder) ?Value {
        if (self.exposed_ports_map.count() == 0) return null;
        return .{ .object = self.exposed_ports_map };
    }

    pub fn setNetworkMode(self: *HostConfigBuilder, mode: NetworkMode) !void {
        const a = self.arena.allocator();
        const encoded = switch (mode) {
            .bridge => try a.dupe(u8, "bridge"),
            .host => try a.dupe(u8, "host"),
            .none => try a.dupe(u8, "none"),
            .container => |id| blk: {
                if (id.len == 0) return error.InvalidContainerReference;
                break :blk try a.print("container:{s}", .{id});
            },
            .named => |name| blk: {
                if (name.len == 0) return error.InvalidNetworkName;
                break :blk try a.dupe(u8, name);
            },
        };
        try self.root.put(a, "NetworkMode", .{ .string = encoded });
    }

    pub fn setRestartPolicy(self: *HostConfigBuilder, policy: RestartPolicy) !void {
        const a = self.arena.allocator();
        var obj: std.json.ObjectMap = .empty;
        switch (policy) {
            .no => try obj.put(a, "Name", .{ .string = "no" }),
            .always => try obj.put(a, "Name", .{ .string = "always" }),
            .unless_stopped => try obj.put(a, "Name", .{ .string = "unless-stopped" }),
            .on_failure => |max_retries| {
                try obj.put(a, "Name", .{ .string = "on-failure" });
                try obj.put(a, "MaximumRetryCount", .{ .integer = max_retries orelse 0 });
            },
        }
        try self.root.put(a, "RestartPolicy", .{ .object = obj });
    }

    pub fn addPortBinding(self: *HostConfigBuilder, binding: PortBinding) !void {
        if (binding.container_port == 0) return error.InvalidPort;
        const a = self.arena.allocator();

        const key = try a.print("{d}/{s}", .{
            binding.container_port,
            @tagName(binding.protocol),
        });

        try self.exposed_ports_map.put(a, key, .{ .object = .empty });

        const pb_gop = try self.root.getOrPut(a, "PortBindings");
        if (!pb_gop.found_existing or pb_gop.value_ptr.* != .object) {
            pb_gop.value_ptr.* = .{ .object = .empty };
        }

        const list_gop = try pb_gop.value_ptr.object.getOrPut(a, key);
        if (!list_gop.found_existing or list_gop.value_ptr.* != .array) {
            list_gop.value_ptr.* = .{ .array = .init(a) };
        }

        var entry: std.json.ObjectMap = .empty;
        if (binding.host_ip) |ip| {
            try entry.put(a, "HostIp", .{ .string = try a.dupe(u8, ip) });
        }
        const host_port_str = if (binding.host_port) |p|
            if (p != 0) try a.print("{d}", .{p}) else ""
        else
            "";
        try entry.put(a, "HostPort", .{ .string = host_port_str });
        try list_gop.value_ptr.array.append(.{ .object = entry });
    }

    pub fn addBind(self: *HostConfigBuilder, spec: []const u8) !void {
        if (spec.len == 0) return error.InvalidBindSpec;
        try self.appendString("Binds", spec);
    }

    pub fn addMount(self: *HostConfigBuilder, mount: MountSpec) !void {
        const a = self.arena.allocator();
        const mounts_gop = try self.root.getOrPut(a, "Mounts");
        if (!mounts_gop.found_existing or mounts_gop.value_ptr.* != .array) {
            mounts_gop.value_ptr.* = .{ .array = .init(a) };
        }

        var obj: std.json.ObjectMap = .empty;
        switch (mount) {
            .bind => |b| {
                if (b.source.len == 0 or b.target.len == 0) return error.InvalidMountSpec;
                try obj.put(a, "Type", .{ .string = "bind" });
                try obj.put(a, "Source", .{ .string = try a.dupe(u8, b.source) });
                try obj.put(a, "Target", .{ .string = try a.dupe(u8, b.target) });
                if (b.read_only) try obj.put(a, "ReadOnly", .{ .bool = true });
                if (b.propagation) |prop| {
                    var opts: std.json.ObjectMap = .empty;
                    try opts.put(a, "Propagation", .{ .string = try a.dupe(u8, prop) });
                    try obj.put(a, "BindOptions", .{ .object = opts });
                }
            },
            .volume => |v| {
                if (v.target.len == 0) return error.InvalidMountSpec;
                try obj.put(a, "Type", .{ .string = "volume" });
                if (v.source) |src| {
                    if (src.len == 0) return error.InvalidMountSpec;
                    try obj.put(a, "Source", .{ .string = try a.dupe(u8, src) });
                }
                try obj.put(a, "Target", .{ .string = try a.dupe(u8, v.target) });
                if (v.read_only) try obj.put(a, "ReadOnly", .{ .bool = true });
                if (v.no_copy) |nc| {
                    var opts: std.json.ObjectMap = .empty;
                    try opts.put(a, "NoCopy", .{ .bool = nc });
                    try obj.put(a, "VolumeOptions", .{ .object = opts });
                }
            },
            .tmpfs => |t| {
                if (t.target.len == 0) return error.InvalidMountSpec;
                try obj.put(a, "Type", .{ .string = "tmpfs" });
                try obj.put(a, "Target", .{ .string = try a.dupe(u8, t.target) });
                if (t.size_bytes != null or t.mode != null) {
                    var opts: std.json.ObjectMap = .empty;
                    if (t.size_bytes) |sz| try opts.put(a, "SizeBytes", .{ .integer = sz });
                    if (t.mode) |m| try opts.put(a, "Mode", .{ .integer = m });
                    try obj.put(a, "TmpfsOptions", .{ .object = opts });
                }
            },
        }
        try mounts_gop.value_ptr.array.append(.{ .object = obj });
    }

    pub fn setPublishAllPorts(self: *HostConfigBuilder, v: bool) !void {
        try self.root.put(self.arena.allocator(), "PublishAllPorts", .{ .bool = v });
    }

    pub fn setAutoRemove(self: *HostConfigBuilder, v: bool) !void {
        try self.root.put(self.arena.allocator(), "AutoRemove", .{ .bool = v });
    }

    pub fn setPrivileged(self: *HostConfigBuilder, v: bool) !void {
        try self.root.put(self.arena.allocator(), "Privileged", .{ .bool = v });
    }

    pub fn setReadonlyRootfs(self: *HostConfigBuilder, v: bool) !void {
        try self.root.put(self.arena.allocator(), "ReadonlyRootfs", .{ .bool = v });
    }

    pub fn setInit(self: *HostConfigBuilder, v: bool) !void {
        try self.root.put(self.arena.allocator(), "Init", .{ .bool = v });
    }

    pub fn setShmSize(self: *HostConfigBuilder, bytes: i64) !void {
        try self.root.put(self.arena.allocator(), "ShmSize", .{ .integer = bytes });
    }

    pub fn setMemoryBytes(self: *HostConfigBuilder, bytes: i64) !void {
        try self.root.put(self.arena.allocator(), "Memory", .{ .integer = bytes });
    }

    pub fn setMemorySwapBytes(self: *HostConfigBuilder, bytes: i64) !void {
        try self.root.put(self.arena.allocator(), "MemorySwap", .{ .integer = bytes });
    }

    pub fn setNanoCpus(self: *HostConfigBuilder, nano_cpus: i64) !void {
        try self.root.put(self.arena.allocator(), "NanoCpus", .{ .integer = nano_cpus });
    }

    pub fn setCpuShares(self: *HostConfigBuilder, shares: i64) !void {
        try self.root.put(self.arena.allocator(), "CpuShares", .{ .integer = shares });
    }

    pub fn setPidsLimit(self: *HostConfigBuilder, limit: i64) !void {
        try self.root.put(self.arena.allocator(), "PidsLimit", .{ .integer = limit });
    }

    pub fn setUsernsMode(self: *HostConfigBuilder, mode: []const u8) !void {
        try self.putString("UsernsMode", mode);
    }

    pub fn setPidMode(self: *HostConfigBuilder, mode: []const u8) !void {
        try self.putString("PidMode", mode);
    }

    pub fn setIpcMode(self: *HostConfigBuilder, mode: []const u8) !void {
        try self.putString("IpcMode", mode);
    }

    pub fn setRuntime(self: *HostConfigBuilder, runtime: []const u8) !void {
        try self.putString("Runtime", runtime);
    }

    pub fn setLogConfig(self: *HostConfigBuilder, log_config: LogConfig) !void {
        if (log_config.driver.len == 0) return error.InvalidLogDriver;
        const a = self.arena.allocator();
        var obj: std.json.ObjectMap = .empty;
        try obj.put(a, "Type", .{ .string = try a.dupe(u8, log_config.driver) });
        if (log_config.config.len != 0) {
            var cfg: std.json.ObjectMap = .empty;
            for (log_config.config) |entry| {
                try cfg.put(a, try a.dupe(u8, entry.key), .{ .string = try a.dupe(u8, entry.value) });
            }
            try obj.put(a, "Config", .{ .object = cfg });
        }
        try self.root.put(a, "LogConfig", .{ .object = obj });
    }

    pub fn addCapAdd(self: *HostConfigBuilder, cap: []const u8) !void {
        try self.appendString("CapAdd", cap);
    }

    pub fn addCapDrop(self: *HostConfigBuilder, cap: []const u8) !void {
        try self.appendString("CapDrop", cap);
    }

    pub fn addSecurityOpt(self: *HostConfigBuilder, opt: []const u8) !void {
        try self.appendString("SecurityOpt", opt);
    }

    pub fn addExtraHost(self: *HostConfigBuilder, host: []const u8, ip: []const u8) !void {
        if (host.len == 0 or ip.len == 0) return error.InvalidExtraHost;
        const a = self.arena.allocator();
        const entry = try a.print("{s}:{s}", .{ host, ip });
        try self.appendOwnedString("ExtraHosts", entry);
    }

    pub fn addDns(self: *HostConfigBuilder, server: []const u8) !void {
        try self.appendString("Dns", server);
    }

    pub fn addDnsSearch(self: *HostConfigBuilder, domain: []const u8) !void {
        try self.appendString("DnsSearch", domain);
    }

    fn putString(self: *HostConfigBuilder, field: []const u8, val: []const u8) !void {
        const a = self.arena.allocator();
        try self.root.put(a, field, .{ .string = try a.dupe(u8, val) });
    }

    fn appendString(self: *HostConfigBuilder, field: []const u8, val: []const u8) !void {
        const a = self.arena.allocator();
        try self.appendOwnedString(field, try a.dupe(u8, val));
    }

    fn appendOwnedString(self: *HostConfigBuilder, field: []const u8, owned_val: []const u8) !void {
        const a = self.arena.allocator();
        const gop = try self.root.getOrPut(a, field);
        if (!gop.found_existing or gop.value_ptr.* != .array) {
            gop.value_ptr.* = .{ .array = .init(a) };
        }
        try gop.value_ptr.array.append(.{ .string = owned_val });
    }
};

pub const EndpointConfig = struct {
    aliases: []const []const u8 = &.{},
    ipv4_address: ?[]const u8 = null,
    ipv6_address: ?[]const u8 = null,
    link_local_ips: []const []const u8 = &.{},
    mac_address: ?[]const u8 = null,
    links: []const []const u8 = &.{},
    driver_opts: []const KeyValue = &.{},
    gw_priority: ?i64 = null,
};

pub const EndpointSpec = struct {
    network: []const u8,
    config: EndpointConfig = .{},
};

/// Arena-backed builder producing `models.NetworkingConfig`.
pub const NetworkingConfigBuilder = struct {
    arena: std.heap.ArenaAllocator,
    endpoints: std.json.ObjectMap = .empty,

    pub fn init(allocator: std.mem.Allocator) NetworkingConfigBuilder {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *NetworkingConfigBuilder) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn fromSpec(allocator: std.mem.Allocator, specs: []const EndpointSpec) !NetworkingConfigBuilder {
        var builder = init(allocator);
        errdefer builder.deinit();

        for (specs) |spec| {
            try builder.addEndpoint(spec.network, spec.config);
        }
        return builder;
    }

    pub fn addEndpoint(self: *NetworkingConfigBuilder, network: []const u8, config: EndpointConfig) !void {
        if (network.len == 0) return error.InvalidNetworkName;
        const a = self.arena.allocator();

        var endpoint: std.json.ObjectMap = .empty;
        if (config.aliases.len != 0) {
            try endpoint.put(a, "Aliases", .{ .array = try dupStringArray(a, config.aliases) });
        }
        if (config.links.len != 0) {
            try endpoint.put(a, "Links", .{ .array = try dupStringArray(a, config.links) });
        }
        if (config.mac_address) |mac| {
            try endpoint.put(a, "MacAddress", .{ .string = try a.dupe(u8, mac) });
        }
        if (config.gw_priority) |prio| {
            try endpoint.put(a, "GwPriority", .{ .integer = prio });
        }
        if (config.ipv4_address != null or config.ipv6_address != null or config.link_local_ips.len != 0) {
            var ipam: std.json.ObjectMap = .empty;
            if (config.ipv4_address) |ip4| try ipam.put(a, "IPv4Address", .{ .string = try a.dupe(u8, ip4) });
            if (config.ipv6_address) |ip6| try ipam.put(a, "IPv6Address", .{ .string = try a.dupe(u8, ip6) });
            if (config.link_local_ips.len != 0) {
                try ipam.put(a, "LinkLocalIPs", .{ .array = try dupStringArray(a, config.link_local_ips) });
            }
            try endpoint.put(a, "IPAMConfig", .{ .object = ipam });
        }
        if (config.driver_opts.len != 0) {
            var opts: std.json.ObjectMap = .empty;
            for (config.driver_opts) |opt| {
                try opts.put(a, try a.dupe(u8, opt.key), .{ .string = try a.dupe(u8, opt.value) });
            }
            try endpoint.put(a, "DriverOpts", .{ .object = opts });
        }

        try self.endpoints.put(a, try a.dupe(u8, network), .{ .object = endpoint });
    }

    /// Borrowed `models.NetworkingConfig`; valid until `deinit()`.
    pub fn value(self: *const NetworkingConfigBuilder) models.NetworkingConfig {
        if (self.endpoints.count() == 0) return .{ .EndpointsConfig = null };
        return .{ .EndpointsConfig = .{ .object = self.endpoints } };
    }
};

/// Arena-backed helper for string-to-string `std.json.Value` maps such as
/// container `Labels`, network `Options`/`Labels`, and volume `DriverOpts`/`Labels`.
pub const StringMapBuilder = struct {
    arena: std.heap.ArenaAllocator,
    map: std.json.ObjectMap = .empty,

    pub fn init(allocator: std.mem.Allocator) StringMapBuilder {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *StringMapBuilder) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn fromSlice(allocator: std.mem.Allocator, entries: []const KeyValue) !StringMapBuilder {
        var builder = init(allocator);
        errdefer builder.deinit();
        for (entries) |entry| try builder.put(entry.key, entry.value);
        return builder;
    }

    pub fn put(self: *StringMapBuilder, key: []const u8, val: []const u8) !void {
        const a = self.arena.allocator();
        try self.map.put(a, try a.dupe(u8, key), .{ .string = try a.dupe(u8, val) });
    }

    pub fn value(self: *const StringMapBuilder) Value {
        return .{ .object = self.map };
    }
};

fn dupStringArray(a: std.mem.Allocator, items: []const []const u8) !std.json.Array {
    var array = std.json.Array.init(a);
    try array.ensureTotalCapacity(items.len);
    for (items) |item| {
        array.appendAssumeCapacity(.{ .string = try a.dupe(u8, item) });
    }
    return array;
}

test "HostConfigBuilder serializes network mode, ports, mounts, restart, and limits" {
    const allocator = std.testing.allocator;

    var host = try HostConfigBuilder.fromSpec(allocator, .{
        .network_mode = .{ .named = "backend" },
        .restart_policy = .{ .on_failure = 3 },
        .auto_remove = true,
        .privileged = false,
        .memory_bytes = 512 * 1024 * 1024,
        .nano_cpus = 1_000_000_000,
        .port_bindings = &.{
            .{ .container_port = 80, .host_ip = "127.0.0.1", .host_port = 8080 },
            .{ .container_port = 53, .protocol = .udp },
        },
        .mounts = &.{
            .{ .bind = .{ .source = "/host/cfg", .target = "/etc/app", .read_only = true } },
            .{ .volume = .{ .source = "data-vol", .target = "/var/lib/data" } },
            .{ .tmpfs = .{ .target = "/tmp", .size_bytes = 16 * 1024 * 1024 } },
        },
        .extra_hosts = &.{.{ .host = "host.docker.internal", .ip = "host-gateway" }},
        .log_config = .{
            .driver = "json-file",
            .config = &.{.{ .key = "max-size", .value = "10m" }},
        },
    });
    defer host.deinit();

    const host_json = try std.json.Stringify.valueAlloc(allocator, host.value(), .{});
    defer allocator.free(host_json);

    try std.testing.expectEqualStrings(
        "{\"NetworkMode\":\"backend\"," ++
            "\"RestartPolicy\":{\"Name\":\"on-failure\",\"MaximumRetryCount\":3}," ++
            "\"PortBindings\":{\"80/tcp\":[{\"HostIp\":\"127.0.0.1\",\"HostPort\":\"8080\"}],\"53/udp\":[{\"HostPort\":\"\"}]}," ++
            "\"Mounts\":[" ++
            "{\"Type\":\"bind\",\"Source\":\"/host/cfg\",\"Target\":\"/etc/app\",\"ReadOnly\":true}," ++
            "{\"Type\":\"volume\",\"Source\":\"data-vol\",\"Target\":\"/var/lib/data\"}," ++
            "{\"Type\":\"tmpfs\",\"Target\":\"/tmp\",\"TmpfsOptions\":{\"SizeBytes\":16777216}}" ++
            "]," ++
            "\"AutoRemove\":true," ++
            "\"Privileged\":false," ++
            "\"ExtraHosts\":[\"host.docker.internal:host-gateway\"]," ++
            "\"Memory\":536870912," ++
            "\"NanoCpus\":1000000000," ++
            "\"LogConfig\":{\"Type\":\"json-file\",\"Config\":{\"max-size\":\"10m\"}}}",
        host_json,
    );

    const exposed_json = try std.json.Stringify.valueAlloc(allocator, host.exposedPorts().?, .{});
    defer allocator.free(exposed_json);
    try std.testing.expectEqualStrings("{\"80/tcp\":{},\"53/udp\":{}}", exposed_json);
}

test "NetworkingConfigBuilder and StringMapBuilder serialize cleanly" {
    const allocator = std.testing.allocator;

    var net = try NetworkingConfigBuilder.fromSpec(allocator, &.{
        .{
            .network = "app-net",
            .config = .{
                .aliases = &.{ "api", "v1" },
                .ipv4_address = "172.25.0.10",
                .driver_opts = &.{.{ .key = "mtu", .value = "1400" }},
            },
        },
    });
    defer net.deinit();

    const net_json = try std.json.Stringify.valueAlloc(allocator, net.value(), .{
        .emit_null_optional_fields = false,
    });
    defer allocator.free(net_json);
    try std.testing.expectEqualStrings(
        "{\"EndpointsConfig\":{\"app-net\":{\"Aliases\":[\"api\",\"v1\"],\"IPAMConfig\":{\"IPv4Address\":\"172.25.0.10\"},\"DriverOpts\":{\"mtu\":\"1400\"}}}}",
        net_json,
    );

    var labels = try StringMapBuilder.fromSlice(allocator, &.{
        .{ .key = "env", .value = "staging" },
        .{ .key = "team", .value = "core" },
    });
    defer labels.deinit();

    const labels_json = try std.json.Stringify.valueAlloc(allocator, labels.value(), .{});
    defer allocator.free(labels_json);
    try std.testing.expectEqualStrings("{\"env\":\"staging\",\"team\":\"core\"}", labels_json);
}
