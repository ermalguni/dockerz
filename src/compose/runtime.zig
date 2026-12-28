const std = @import("std");

pub const Setting = struct {
    name: []const u8,
    value: []const u8,
};

pub const ExposedPort = struct {
    first: u16,
    last: u16,
    protocol: enum { tcp, udp, sctp } = .tcp,
};

pub const Link = struct {
    service: []const u8,
    alias: []const u8,
};

pub const Ulimit = struct {
    name: []const u8,
    soft: i64,
    hard: i64,
};

pub const Resources = struct {
    nano_cpus: ?i64 = null,
    memory_bytes: ?i64 = null,
    memory_reservation_bytes: ?i64 = null,
    pids: ?i64 = null,
};

pub const Runtime = struct {
    entrypoint: ?[]const []const u8 = null,
    working_dir: ?[]const u8 = null,
    user: ?[]const u8 = null,
    hostname: ?[]const u8 = null,
    domainname: ?[]const u8 = null,
    tty: ?bool = null,
    stdin_open: ?bool = null,
    stop_signal: ?[]const u8 = null,
    stop_grace_seconds: ?i32 = null,
    init: ?bool = null,
    labels: []const Setting = &.{},
    extra_hosts: []const Setting = &.{},
    dns: []const []const u8 = &.{},
    expose: []const ExposedPort = &.{},
    links: []const Link = &.{},
    resources: ?Resources = null,
    shm_size_bytes: ?i64 = null,
    privileged: ?bool = null,
    cap_add: []const []const u8 = &.{},
    cap_drop: []const []const u8 = &.{},
    read_only: ?bool = null,
    sysctls: []const Setting = &.{},
    ulimits: []const Ulimit = &.{},

    pub fn isEmpty(self: Runtime) bool {
        inline for (comptime std.meta.fieldNames(Runtime)) |field| {
            const value = @field(self, field);
            switch (@typeInfo(@TypeOf(value))) {
                .optional => if (value != null) return false,
                else => if (value.len != 0) return false,
            }
        }
        return true;
    }

    pub fn validate(self: Runtime) !void {
        for (self.entrypoint orelse &.{}) |arg| {
            if (hasNul(arg)) return error.InvalidEntrypoint;
        }
        for ([_]?[]const u8{ self.working_dir, self.user, self.hostname, self.domainname }) |field| {
            if (field) |text| if (hasNul(text)) return error.InvalidServiceRuntime;
        }
        if (self.stop_signal) |signal| {
            if (signal.len == 0 or std.mem.findAny(u8, signal, " \t\r\n\x00") != null)
                return error.InvalidStopSignal;
        }
        if ((self.stop_grace_seconds orelse 0) < 0) return error.InvalidStopGracePeriod;
        if ((self.shm_size_bytes orelse 0) < 0) return error.InvalidByteSize;
        if (self.resources) |resources| {
            const limit = resources.memory_bytes orelse 0;
            const reservation = resources.memory_reservation_bytes orelse 0;
            if (limit < 0 or reservation < 0 or (resources.nano_cpus orelse 0) < 0 or
                (resources.pids orelse 0) < -1 or (limit != 0 and reservation > limit))
                return error.InvalidServiceResources;
        }
        try validateSettings(self.labels);
        for (self.labels) |label| {
            if (std.mem.startsWith(u8, label.name, "com.docker.compose."))
                return error.ReservedServiceLabel;
        }
        try validateSettings(self.sysctls);
        for (self.extra_hosts) |host| {
            if (host.name.len == 0 or std.mem.findAny(u8, host.name, ":= \t\r\n\x00") != null)
                return error.InvalidExtraHost;
            if (!std.mem.eql(u8, host.value, "host-gateway")) {
                _ = std.Io.net.IpAddress.parse(host.value, 0) catch return error.InvalidExtraHost;
            }
        }
        for (self.dns) |server| {
            _ = std.Io.net.IpAddress.parse(server, 0) catch return error.InvalidDnsServer;
        }
        for (self.expose) |port| {
            if (port.first == 0 or port.last < port.first) return error.InvalidExposedPort;
        }
        for (self.links, 0..) |link, index| {
            for (self.links[0..index]) |previous| {
                if (std.mem.eql(u8, previous.alias, link.alias)) return error.DuplicateServiceLink;
            }
        }
        for ([_][]const []const u8{ self.cap_add, self.cap_drop }) |capabilities| {
            for (capabilities) |capability| {
                if (capability.len == 0 or hasNul(capability)) return error.InvalidCapability;
            }
        }
        for (self.ulimits, 0..) |limit, index| {
            if (limit.name.len == 0 or hasNul(limit.name) or limit.soft < -1 or limit.hard < -1 or
                (limit.hard != -1 and (limit.soft == -1 or limit.soft > limit.hard)))
                return error.InvalidUlimit;
            for (self.ulimits[0..index]) |previous| {
                if (std.mem.eql(u8, previous.name, limit.name)) return error.DuplicateUlimit;
            }
        }
    }
};

fn hasNul(text: []const u8) bool {
    return std.mem.findScalar(u8, text, 0) != null;
}

fn validateSettings(settings: []const Setting) !void {
    for (settings, 0..) |setting, index| {
        if (setting.name.len == 0 or std.mem.findAny(u8, setting.name, "=\x00") != null or
            hasNul(setting.value)) return error.InvalidServiceSetting;
        for (settings[0..index]) |previous| {
            if (std.mem.eql(u8, previous.name, setting.name)) return error.DuplicateServiceSetting;
        }
    }
}
