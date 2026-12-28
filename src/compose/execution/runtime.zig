const std = @import("std");
const model = @import("../runtime.zig");
const DockerConfig = @import("../../engine/generated/models.zig").ContainerConfig;
const OwnershipLabels = @import("ownership.zig").Labels;

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub fn validateLabels(settings: []const model.Setting, labels: OwnershipLabels) !void {
    const reserved = [_][]const u8{
        labels.managed, labels.project, labels.service, labels.network, labels.hash, labels.volume,
    };
    for (settings) |setting| {
        for (reserved) |key| {
            if (std.mem.eql(u8, setting.name, key)) return error.ReservedServiceLabel;
        }
    }
}

pub fn canonical(a: Allocator, runtime: model.Runtime) !model.Runtime {
    var result = runtime;
    result.labels = try sorted(model.Setting, a, runtime.labels, byName(model.Setting));
    result.sysctls = try sorted(model.Setting, a, runtime.sysctls, byName(model.Setting));
    result.ulimits = try sorted(model.Ulimit, a, runtime.ulimits, byName(model.Ulimit));
    result.links = try sorted(model.Link, a, runtime.links, struct {
        fn less(_: void, left: model.Link, right: model.Link) bool {
            return std.mem.lessThan(u8, left.alias, right.alias);
        }
    }.less);
    result.cap_add = try sorted([]const u8, a, runtime.cap_add, lessString);
    result.cap_drop = try sorted([]const u8, a, runtime.cap_drop, lessString);
    result.expose = try canonicalExpose(a, runtime.expose);
    return result;
}

fn canonicalExpose(a: Allocator, ports: []const model.ExposedPort) ![]const model.ExposedPort {
    if (ports.len < 2) return ports;
    const ordered = try sorted(model.ExposedPort, a, ports, struct {
        fn less(_: void, left: model.ExposedPort, right: model.ExposedPort) bool {
            if (left.protocol != right.protocol)
                return @backingInt(left.protocol) < @backingInt(right.protocol);
            return left.first < right.first;
        }
    }.less);
    for (ordered[1..], ordered[0 .. ordered.len - 1]) |port, previous| {
        if (previous.protocol == port.protocol and @as(u32, previous.last) + 1 >= port.first)
            break;
    } else return ordered;

    const compact = if (ordered.ptr != ports.ptr) @constCast(ordered) else try a.dupe(model.ExposedPort, ordered);
    var count: usize = 0;
    for (ordered) |port| {
        if (count != 0 and compact[count - 1].protocol == port.protocol and
            @as(u32, compact[count - 1].last) + 1 >= port.first)
        {
            compact[count - 1].last = @max(compact[count - 1].last, port.last);
        } else {
            compact[count] = port;
            count += 1;
        }
    }
    return compact[0..count];
}

fn sorted(
    comptime T: type,
    a: Allocator,
    items: []const T,
    comptime less: fn (void, T, T) bool,
) ![]const T {
    for (items, 0..) |item, index| {
        if (index != 0 and less({}, item, items[index - 1])) break;
    } else return items;
    const copy = try a.dupe(T, items);
    std.mem.sort(T, copy, {}, less);
    return copy;
}

fn lessString(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

fn byName(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn less(_: void, left: T, right: T) bool {
            return std.mem.lessThan(u8, left.name, right.name);
        }
    }.less;
}

pub fn applyConfig(a: Allocator, runtime: model.Runtime, config: *DockerConfig) !void {
    config.Entrypoint = if (runtime.entrypoint) |entrypoint|
        // Docker would inherit the image entrypoint for an empty list.
        if (entrypoint.len == 0) &.{""} else entrypoint
    else
        null;
    config.WorkingDir = runtime.working_dir;
    config.User = runtime.user;
    config.Hostname = runtime.hostname;
    config.Domainname = runtime.domainname;
    config.Tty = runtime.tty;
    config.OpenStdin = runtime.stdin_open;
    config.StopSignal = runtime.stop_signal;
    config.StopTimeout = if (runtime.stop_grace_seconds) |seconds| @as(i64, seconds) else null;

    for (runtime.labels) |label| {
        try config.Labels.?.object.put(a, label.name, .{ .string = label.value });
    }
    if (runtime.expose.len == 0) return;
    if (config.ExposedPorts == null) config.ExposedPorts = .{ .object = .empty };
    const expose = &config.ExposedPorts.?.object;
    for (runtime.expose) |range| {
        for (range.first..@as(u32, range.last) + 1) |port| {
            var buffer: [10]u8 = undefined;
            const key = std.fmt.bufPrint(&buffer, "{d}/{s}", .{ port, @tagName(range.protocol) }) catch unreachable;
            if (!expose.contains(key)) {
                try expose.put(a, try a.dupe(u8, key), .{ .object = .empty });
            }
        }
    }
}

pub fn applyHost(a: Allocator, runtime: model.Runtime, host: *std.json.ObjectMap) !void {
    const resources = runtime.resources orelse model.Resources{};
    const booleans = .{
        .Init = runtime.init,
        .Privileged = runtime.privileged,
        .ReadonlyRootfs = runtime.read_only,
    };
    const integers = .{
        .ShmSize = runtime.shm_size_bytes,
        .NanoCpus = resources.nano_cpus,
        .Memory = resources.memory_bytes,
        .MemoryReservation = resources.memory_reservation_bytes,
        .PidsLimit = resources.pids,
    };
    const lists = .{ .Dns = runtime.dns, .CapAdd = runtime.cap_add, .CapDrop = runtime.cap_drop };
    inline for (comptime std.meta.fieldNames(@TypeOf(booleans))) |name| {
        if (@field(booleans, name)) |value| try host.put(a, name, .{ .bool = value });
    }
    inline for (comptime std.meta.fieldNames(@TypeOf(integers))) |name| {
        if (@field(integers, name)) |value| try host.put(a, name, .{ .integer = value });
    }
    inline for (comptime std.meta.fieldNames(@TypeOf(lists))) |name| {
        const values = @field(lists, name);
        if (values.len != 0) try host.put(a, name, try stringArray(a, values));
    }
    if (runtime.extra_hosts.len != 0) {
        var entries: std.json.Array = try .initCapacity(a, runtime.extra_hosts.len);
        for (runtime.extra_hosts) |item| {
            entries.appendAssumeCapacity(.{ .string = try a.print("{s}:{s}", .{ item.name, item.value }) });
        }
        try host.put(a, "ExtraHosts", .{ .array = entries });
    }
    if (runtime.sysctls.len != 0) {
        var sysctls: std.json.ObjectMap = .empty;
        try sysctls.ensureTotalCapacity(a, runtime.sysctls.len);
        for (runtime.sysctls) |item| sysctls.putAssumeCapacity(item.name, .{ .string = item.value });
        try host.put(a, "Sysctls", .{ .object = sysctls });
    }
    if (runtime.ulimits.len != 0) {
        var limits: std.json.Array = try .initCapacity(a, runtime.ulimits.len);
        for (runtime.ulimits) |limit| {
            var fields: std.json.ObjectMap = .empty;
            try fields.ensureTotalCapacity(a, 3);
            fields.putAssumeCapacity("Name", .{ .string = limit.name });
            fields.putAssumeCapacity("Soft", .{ .integer = limit.soft });
            fields.putAssumeCapacity("Hard", .{ .integer = limit.hard });
            limits.appendAssumeCapacity(.{ .object = fields });
        }
        try host.put(a, "Ulimits", .{ .array = limits });
    }
}

fn stringArray(a: Allocator, values: []const []const u8) !Value {
    var list: std.json.Array = try .initCapacity(a, values.len);
    for (values) |value| list.appendAssumeCapacity(.{ .string = value });
    return .{ .array = list };
}
