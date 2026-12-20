const std = @import("std");
const Client = @import("../../engine/client.zig").Client;
const Options = @import("options.zig").Options;
const Report = @import("report.zig").Report;
const composeModel = @import("../model.zig");
const cleanup = @import("cleanup.zig");
const ownership = @import("ownership.zig");
const volumes = @import("volumes.zig");

const isOwned = ownership.isOwned;

const removeContainer = cleanup.removeContainer;
const removeNetwork = cleanup.removeNetwork;

const Target = union(enum) {
    project_name: []const u8,
    project: composeModel.Project,
    with_volumes: composeModel.Project,
};

pub fn down(
    client: *Client,
    target: Target,
    options: Options,
) Report {
    var report: Report = .{
        .arena = .init(client.allocator),
    };

    teardown(client, target, options, &report) catch |err| {
        if (report.failure == null) report.failure = err;
    };

    return report;
}

fn teardown(client: *Client, target: Target, options: Options, report: *Report) !void {
    var shutdown_ranks: std.StringHashMapUnmanaged(usize) = .empty;
    defer shutdown_ranks.deinit(client.allocator);
    const name = switch (target) {
        .project_name => |name| blk: {
            if (!composeModel.isValidProjectName(name)) return error.InvalidProjectName;
            break :blk name;
        },
        .project, .with_volumes => |project| blk: {
            const order = try project.validateAndOrderServices(client.allocator);
            defer if (order) |indices| client.allocator.free(indices);
            if (target == .with_volumes and project.volumes.len != 0)
                try options.labels.validate();

            for (0..project.services.len) |position| {
                const index = if (order) |indices| indices[position] else position;
                try shutdown_ranks.put(
                    client.allocator,
                    project.services[index].name,
                    project.services.len - position,
                );
            }
            break :blk project.name;
        },
    };

    const containers_removed = try destroy(client, name, shutdown_ranks, options, report);
    if (containers_removed and target == .with_volumes)
        try volumes.removeDeclared(client, target.with_volumes, options.labels, report);
}

const ContainerRemoval = struct {
    id: []const u8,
    rank: usize,
    discovery_index: usize,

    fn lessThan(_: void, lhs: ContainerRemoval, rhs: ContainerRemoval) bool {
        if (lhs.rank != rhs.rank) return lhs.rank < rhs.rank;
        return lhs.discovery_index < rhs.discovery_index;
    }
};

fn destroy(
    client: *Client,
    project_name: []const u8,
    shutdown_ranks: std.StringHashMapUnmanaged(usize),
    options: Options,
    report: *Report,
) !bool {
    const a = report.arena.allocator();
    const labels = options.labels;

    const project_filter = try a.print(
        "{s}={s}",
        .{ labels.project, project_name },
    );
    const managed_filter = try a.print(
        "{s}=true",
        .{labels.managed},
    );

    const filters = try std.json.Stringify.valueAlloc(
        a,
        .{
            .label = [_][]const u8{
                managed_filter,
                project_filter,
            },
        },
        .{},
    );

    const container_list = try client.containers().list(.{
        .all = true,
        .filters = filters,
    });
    defer container_list.deinit();

    const network_list = try client.networks().list(.{
        .filters = filters,
    });
    defer network_list.deinit();

    const containers = try a.alloc(
        ContainerRemoval,
        container_list.value.len,
    );
    const network_ids = try a.alloc(
        []const u8,
        network_list.value.len,
    );

    var nc: usize = 0;
    var nn: usize = 0;

    for (container_list.value) |item| {
        if (!isOwned(labels, item.Labels, project_name, labels.service))
            continue;

        const service = ownership.stringField(item.Labels.?, labels.service).?;
        containers[nc] = .{
            .id = try a.dupe(u8, item.Id orelse return error.InvalidDaemonResponse),
            .rank = shutdown_ranks.get(service) orelse 0,
            .discovery_index = nc,
        };
        nc += 1;
    }

    for (network_list.value) |item| {
        if (!isOwned(labels, item.Labels, project_name, labels.network))
            continue;

        network_ids[nn] = try a.dupe(
            u8,
            item.Id orelse return error.InvalidDaemonResponse,
        );
        nn += 1;
    }

    try report.cleanup_errors.ensureTotalCapacity(a, nc + nn);

    // Owned services absent from the model have no known dependencies.
    if (shutdown_ranks.count() != 0)
        std.mem.sort(ContainerRemoval, containers[0..nc], {}, ContainerRemoval.lessThan);

    for (containers[0..nc]) |container| {
        removeContainer(client, container.id, options, report);
    }
    const containers_removed = report.cleanup_errors.items.len == 0;

    for (network_ids[0..nn]) |id| {
        removeNetwork(client, id, report);
    }
    return containers_removed;
}
