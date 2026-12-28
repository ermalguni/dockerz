const std = @import("std");

pub const EnvironmentEntry = struct {
    name: []const u8,
    value: ?[]const u8,
};

pub const NetworkAttachment = struct {
    network_index: usize,
    aliases: []const []const u8 = &.{},
};

pub const RestartPolicy = union(enum) {
    no,
    always,
    unless_stopped,
    /// Null or zero allows unlimited retries.
    on_failure: ?u32,
};

pub const Port = struct {
    target: u16,
    /// Null or zero lets Docker assign a host port.
    published: ?u16 = null,
    /// Null leaves the host address at Docker's default.
    host_ip: ?HostIp = null,
    protocol: Protocol = .tcp,

    pub const HostIp = union(enum) {
        ip4: [4]u8,
        ip6: [16]u8,
    };

    pub const Protocol = enum { tcp, udp };

    pub fn order(left: Port, right: Port) std.math.Order {
        const target_order = std.math.order(left.target, right.target);
        if (target_order != .eq) return target_order;
        if (left.protocol != right.protocol) return if (left.protocol == .tcp) .lt else .gt;
        const published_order = std.math.order(left.published orelse 0, right.published orelse 0);
        if (published_order != .eq) return published_order;

        const left_ip = left.host_ip orelse return if (right.host_ip == null) .eq else .lt;
        const right_ip = right.host_ip orelse return .gt;
        return switch (left_ip) {
            .ip4 => |ip| switch (right_ip) {
                .ip4 => |other| std.mem.order(u8, &ip, &other),
                .ip6 => .lt,
            },
            .ip6 => |ip| switch (right_ip) {
                .ip4 => .gt,
                .ip6 => |other| std.mem.order(u8, &ip, &other),
            },
        };
    }
};

pub const Volume = struct {
    key: []const u8,
    engine_name: []const u8,
    configuration: enum { managed, external } = .managed,
};

pub const Mount = struct {
    source: union(enum) {
        volume_index: usize,
        bind: []const u8,
    },
    /// A canonical, absolute POSIX container path other than `/`.
    target: []const u8,
    read_only: bool = false,
};

pub const NetworkMode = union(enum) {
    bridge,
    host,
    none,
    service: []const u8,
    container: []const u8,
};

pub const Dependency = struct {
    service: []const u8,
    condition: Condition = .service_started,
    required: bool = true,
    restart: bool = false,

    pub const Condition = enum {
        service_started,
        service_healthy,
        service_completed_successfully,
    };
};

pub const Healthcheck = struct {
    /// Docker's test vector: NONE, CMD with arguments, or CMD-SHELL with one command.
    /// Null inherits the image's test.
    test_command: ?[]const []const u8 = null,
    interval_ns: i64 = 0,
    timeout_ns: i64 = 0,
    retries: u32 = 0,
    start_period_ns: i64 = 0,
    start_interval_ns: i64 = 0,

    pub fn isEmpty(self: Healthcheck) bool {
        return self.test_command == null and self.interval_ns == 0 and self.timeout_ns == 0 and
            self.retries == 0 and self.start_period_ns == 0 and self.start_interval_ns == 0;
    }

    pub fn validate(self: Healthcheck) !void {
        if (self.test_command) |args| {
            if (args.len == 0) return error.InvalidHealthcheckTest;
            const kind = args[0];
            const valid = if (std.mem.eql(u8, kind, "NONE"))
                args.len == 1
            else if (std.mem.eql(u8, kind, "CMD"))
                args.len >= 2 and args[1].len != 0
            else if (std.mem.eql(u8, kind, "CMD-SHELL"))
                args.len == 2 and std.mem.trim(u8, args[1], " \t\r\n").len != 0
            else
                false;
            if (!valid) return error.InvalidHealthcheckTest;
            for (args) |argument| {
                if (std.mem.findScalar(u8, argument, 0) != null)
                    return error.InvalidHealthcheckTest;
            }
        }
        for ([_]i64{ self.interval_ns, self.timeout_ns, self.start_period_ns, self.start_interval_ns }) |ns| {
            if (ns != 0 and ns < std.time.ns_per_ms) return error.InvalidHealthcheckDuration;
        }
    }
};

pub const Build = struct {
    /// Local path relative to the caller's build context directory.
    context: []const u8 = ".",
    /// Path within the context. Null uses `Dockerfile`.
    dockerfile: ?[]const u8 = null,
    args: []const EnvironmentEntry = &.{},
    target: ?[]const u8 = null,
    no_cache: ?bool = null,
    pull: ?bool = null,

    pub fn validate(self: Build) !void {
        if (!isBuildPath(self.context, true)) return error.InvalidBuildContext;
        if (self.dockerfile) |path| {
            if (!isBuildPath(path, false)) return error.InvalidBuildDockerfile;
        }
        if (self.target) |target| {
            if (!isValidName(target)) return error.InvalidBuildTarget;
        }
        for (self.args, 0..) |arg, index| {
            if (arg.name.len == 0 or std.mem.findAny(u8, arg.name, "= \t\r\n\x00") != null)
                return error.InvalidBuildArg;
            const value = arg.value orelse return error.MissingBuildArgValue;
            if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidBuildArg;
            for (self.args[0..index]) |previous| {
                if (std.mem.eql(u8, previous.name, arg.name)) return error.DuplicateBuildArg;
            }
        }
    }

    fn isBuildPath(path: []const u8, allow_root: bool) bool {
        if (path.len == 0 or path[0] == '/' or
            std.mem.findAny(u8, path, ":\\\x00") != null) return false;
        var parts = std.mem.splitScalar(u8, path, '/');
        var has_name = false;
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, "..")) return false;
            if (part.len != 0 and !std.mem.eql(u8, part, ".")) has_name = true;
        }
        return allow_root or has_name;
    }
};

const runtime_model = @import("runtime.zig");

pub const Service = struct {
    name: []const u8,
    image: ?[]const u8 = null,
    build: ?Build = null,
    container_name: ?[]const u8 = null,
    command: ?[]const []const u8 = null,
    environment: []EnvironmentEntry = &.{},
    networks: []const NetworkAttachment,
    network_mode: ?NetworkMode = null,
    restart: RestartPolicy = .no,
    ports: []const Port = &.{},
    mounts: []const Mount = &.{},
    healthcheck: ?Healthcheck = null,
    depends_on: []const Dependency = &.{},
    runtime: runtime_model.Runtime = .{},
};

pub const ManagedNetwork = struct {
    driver: []const u8 = "bridge",
    internal: bool = false,
};

pub const Network = struct {
    key: []const u8,
    engine_name: []const u8,
    configuration: union(enum) {
        managed: ManagedNetwork,
        external,
    },
};

pub const Project = struct {
    name: []const u8,
    services: []const Service,
    networks: []const Network,
    volumes: []const Volume = &.{},

    pub fn validate(self: Project, scratch: std.mem.Allocator) !void {
        if (try self.validateAndOrderServices(scratch)) |order| scratch.free(order);
    }

    /// Returns caller-owned service indices, or null when project order already suffices
    /// because there are no explicit or implicit dependencies.
    pub fn validateAndOrderServices(self: Project, scratch: std.mem.Allocator) !?[]usize {
        try self.validateConfiguration();
        return orderServices(self.services, scratch);
    }

    fn validateConfiguration(self: Project) !void {
        if (!isValidProjectName(self.name))
            return error.InvalidProjectName;

        if (self.services.len == 0)
            return error.NoServices;

        for (self.networks, 0..) |network, index| {
            if (!isValidName(network.key) or !isValidName(network.engine_name))
                return error.InvalidNetworkName;

            for (self.networks[0..index]) |previous_network| {
                if (std.mem.eql(u8, previous_network.key, network.key) or std.mem.eql(u8, previous_network.engine_name, network.engine_name))
                    return error.DuplicateNetworkNames;
            }

            switch (network.configuration) {
                .managed => |managed| {
                    if (!std.mem.eql(u8, managed.driver, "bridge")) return error.UnsupportedNetworkDriver;
                },
                .external => {},
            }
        }

        for (self.volumes, 0..) |volume, index| {
            const name = volume.engine_name;
            if (!isValidName(volume.key) or name.len < 2 or !isValidName(name) or
                !std.ascii.isAlphanumeric(name[0]))
            {
                return error.InvalidVolumeName;
            }
            for (self.volumes[0..index]) |previous| {
                if (std.mem.eql(u8, previous.key, volume.key) or
                    std.mem.eql(u8, previous.engine_name, name))
                {
                    return error.DuplicateVolumeNames;
                }
            }
        }

        for (self.services, 0..) |service, index| {
            if (!isValidName(service.name)) return error.InvalidServiceName;

            if (service.container_name) |name| {
                if (name.len < 2 or !std.ascii.isAlphanumeric(name[0]) or !isValidName(name))
                    return error.InvalidContainerName;
            }

            for (self.services[0..index]) |previous_service| {
                if (std.mem.eql(u8, previous_service.name, service.name)) return error.DuplicateServices;
                if (service.container_name) |name| {
                    if (matchesContainerName(self.name, previous_service, name))
                        return error.DuplicateContainerNames;
                } else if (previous_service.container_name) |name| {
                    if (matchesContainerName(self.name, service, name))
                        return error.DuplicateContainerNames;
                }
            }

            if (service.image) |image| {
                if (image.len == 0 or std.mem.findAny(u8, image, " \t\r\n\x00") != null)
                    return error.InvalidImageReference;
                if (service.build != null and std.mem.findScalar(u8, image, '@') != null)
                    return error.InvalidBuildImageTag;
            } else if (service.build == null) {
                return error.MissingImage;
            }
            if (service.build) |build| try build.validate();

            if (service.command) |command| {
                for (command) |arg| {
                    if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidCommand;
                }
            }

            if (service.healthcheck) |healthcheck| try healthcheck.validate();
            try service.runtime.validate();

            for (service.environment, 0..) |env, i| {
                if (env.name.len == 0 or
                    std.mem.findAny(u8, env.name, "=\x00") != null) return error.InvalidEnvironment;

                if (env.value) |value| {
                    if (std.mem.findScalar(u8, value, 0) != null)
                        return error.InvalidEnvironment;
                }

                for (service.environment[0..i]) |previous| {
                    if (std.mem.eql(u8, previous.name, env.name))
                        return error.DuplicateEnvironment;
                }
            }

            for (service.ports, 0..) |port, i| {
                if (port.target == 0) return error.InvalidPort;
                for (service.ports[0..i]) |previous| {
                    if (port.order(previous) == .eq) return error.DuplicatePort;
                }
            }

            for (service.mounts, 0..) |mount, i| {
                if (!isCanonicalMountTarget(mount.target)) return error.InvalidMountTarget;
                switch (mount.source) {
                    .volume_index => |volume| if (volume >= self.volumes.len)
                        return error.UnknownVolume,
                    .bind => |path| if (!isAbsoluteMountPath(path))
                        return error.InvalidBindSource,
                }
                for (service.mounts[0..i]) |previous| {
                    if (std.mem.eql(u8, previous.target, mount.target))
                        return error.DuplicateMountTarget;
                }
            }

            if (service.network_mode) |mode| {
                if (service.networks.len != 0) return error.ConflictingServiceNetworks;
                switch (mode) {
                    .bridge, .none => {},
                    .host, .service, .container => {
                        if (service.ports.len != 0) return error.ConflictingNetworkModePorts;
                    },
                }
                if (mode == .service or mode == .container) {
                    const runtime = service.runtime;
                    const hostname: []const u8 = runtime.hostname orelse "";
                    const domainname: []const u8 = runtime.domainname orelse "";
                    if (hostname.len != 0 or domainname.len != 0 or runtime.dns.len != 0 or
                        runtime.extra_hosts.len != 0 or runtime.expose.len != 0)
                        return error.ConflictingNetworkModeRuntime;
                }
                switch (mode) {
                    .service => |name| if (!isValidName(name)) return error.InvalidNetworkMode,
                    .container => |name| {
                        if (!isValidName(name) or !std.ascii.isAlphanumeric(name[0]))
                            return error.InvalidNetworkMode;
                    },
                    else => {},
                }
            } else if (service.networks.len == 0) {
                return error.NoServiceNetwork;
            }

            for (service.networks, 0..) |network, i| {
                if (network.network_index >= self.networks.len) return error.UnknownNetwork;

                for (service.networks[0..i]) |previous_network| {
                    if (previous_network.network_index == network.network_index) return error.DuplicateAttachment;
                }

                for (network.aliases) |alias| {
                    if (!isValidName(alias)) return error.InvalidNetworkAlias;
                }
            }
        }
    }
};

const container_name_separator = "-";
const container_name_suffix = "-1";

pub fn effectiveContainerName(
    allocator: std.mem.Allocator,
    project: []const u8,
    service: Service,
) ![]const u8 {
    return service.container_name orelse try std.mem.concat(
        allocator,
        u8,
        &.{ project, container_name_separator, service.name, container_name_suffix },
    );
}

fn matchesContainerName(project: []const u8, service: Service, name: []const u8) bool {
    if (service.container_name) |explicit| return std.mem.eql(u8, name, explicit);

    var remaining = name;
    for ([_][]const u8{ project, container_name_separator, service.name, container_name_suffix }) |part| {
        if (!std.mem.startsWith(u8, remaining, part)) return false;
        remaining = remaining[part.len..];
    }
    return remaining.len == 0;
}

fn orderServices(services: []const Service, scratch: std.mem.Allocator) !?[]usize {
    var edge_capacity: usize = 0;
    for (services) |service| {
        edge_capacity += service.depends_on.len + service.runtime.links.len;
        if (service.network_mode) |mode| {
            if (mode == .service) edge_capacity += 1;
        }
    }
    if (edge_capacity == 0) return null;

    const Edge = struct { dependent: usize, next: ?usize };
    const Node = struct {
        remaining: usize = 0,
        first_edge: ?usize = null,
        seen_from: ?usize = null,

        fn addEdge(node: *@This(), edges: []Edge, edge_index: *usize, dependent: usize) void {
            node.seen_from = dependent;
            edges[edge_index.*] = .{ .dependent = dependent, .next = node.first_edge };
            node.first_edge = edge_index.*;
            edge_index.* += 1;
        }
    };

    const nodes = try scratch.alloc(Node, services.len);
    defer scratch.free(nodes);
    const edges = try scratch.alloc(Edge, edge_capacity);
    defer scratch.free(edges);

    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_name.deinit(scratch);
    for (services, nodes, 0..) |service, *node, index| {
        try by_name.put(scratch, service.name, index);
        node.* = .{};
    }

    // Prepend edges in reverse project order so traversal visits dependents in project order.
    var edge_index: usize = 0;
    var dependent = services.len;
    while (dependent != 0) {
        dependent -= 1;
        const service = &services[dependent];
        for (service.depends_on, 0..) |spec, index| {
            if (!isValidName(spec.service)) return error.InvalidServiceDependency;
            const dependency = by_name.get(spec.service) orelse {
                if (spec.required) return error.UnknownServiceDependency;
                for (service.depends_on[0..index]) |previous| {
                    if (std.mem.eql(u8, previous.service, spec.service))
                        return error.DuplicateServiceDependency;
                }
                continue;
            };
            if (dependency == dependent) return error.SelfServiceDependency;
            const node = &nodes[dependency];
            if (node.seen_from == dependent) return error.DuplicateServiceDependency;
            node.addEdge(edges, &edge_index, dependent);
            nodes[dependent].remaining += 1;
        }
        for (service.runtime.links) |link| {
            if (!isValidName(link.service) or !isValidName(link.alias))
                return error.InvalidServiceLink;
            const dependency = by_name.get(link.service) orelse return error.UnknownServiceLink;
            if (dependency == dependent) return error.SelfServiceDependency;
            if (!(linksShareNetwork(service, &services[dependency])))
                return error.ServiceLinkWithoutCommonNetwork;
            const node = &nodes[dependency];
            if (node.seen_from != dependent) {
                node.addEdge(edges, &edge_index, dependent);
                nodes[dependent].remaining += 1;
            }
        }
        if (service.network_mode) |mode| {
            if (mode == .service) {
                const dependency = by_name.get(mode.service) orelse
                    return error.UnknownServiceDependency;
                if (dependency == dependent) return error.SelfServiceDependency;
                const node = &nodes[dependency];
                // An explicit dependency already imposes the same ordering constraint.
                if (node.seen_from != dependent) {
                    node.addEdge(edges, &edge_index, dependent);
                    nodes[dependent].remaining += 1;
                }
            }
        }
    }

    const order = try scratch.alloc(usize, services.len);
    errdefer scratch.free(order);
    var ready_count: usize = 0;
    for (nodes, 0..) |node, index| {
        if (node.remaining != 0) continue;
        order[ready_count] = index;
        ready_count += 1;
    }

    var cursor: usize = 0;
    while (cursor < ready_count) : (cursor += 1) {
        var next = nodes[order[cursor]].first_edge;
        while (next) |index| {
            const edge = edges[index];
            next = edge.next;
            const node = &nodes[edge.dependent];
            node.remaining -= 1;
            if (node.remaining != 0) continue;
            order[ready_count] = edge.dependent;
            ready_count += 1;
        }
    }

    if (ready_count != services.len) return error.ServiceDependencyCycle;
    return order;
}

fn linksShareNetwork(source: *const Service, target: *const Service) bool {
    if (source.network_mode) |mode| {
        return mode == .bridge and
            (if (target.network_mode) |other| other == .bridge else false);
    }
    for (source.networks) |left| {
        for (target.networks) |right| {
            if (left.network_index == right.network_index) return true;
        }
    }
    return false;
}

pub const LoadedProject = struct {
    arena: std.heap.ArenaAllocator,
    value: Project,

    pub fn deinit(self: *LoadedProject) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn isAbsoluteMountPath(path: []const u8) bool {
    return std.fs.path.isAbsolutePosix(path) and std.mem.findAny(u8, path, "\x00\\") == null;
}

fn isCanonicalMountTarget(path: []const u8) bool {
    if (path.len <= 1 or !isAbsoluteMountPath(path)) return false;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return false;
    }
    return true;
}

pub fn isValidName(name: []const u8) bool {
    if (name.len == 0) return false;

    for (name) |character| {
        if (!std.ascii.isAlphanumeric(character) and character != '_' and character != '-' and character != '.') return false;
    }

    return true;
}

pub fn isValidProjectName(name: []const u8) bool {
    if (name.len == 0) return false;

    if (!std.ascii.isLower(name[0]) and
        !std.ascii.isDigit(name[0]))
    {
        return false;
    }

    for (name) |character| {
        if (!std.ascii.isLower(character) and
            !std.ascii.isDigit(character) and
            character != '_' and
            character != '-')
        {
            return false;
        }
    }

    return true;
}
