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
    const name = switch (target) {
        .project_name => |name| blk: {
            if (!composeModel.isValidProjectName(name)) return error.InvalidProjectName;
            break :blk name;
        },
        .with_volumes => |project| blk: {
            try project.validate();
            if (project.volumes.len != 0) try options.labels.validate();
            break :blk project.name;
        },
    };

    const containers_removed = try destroy(client, name, options, report);
    if (containers_removed and target == .with_volumes)
        try volumes.removeDeclared(client, target.with_volumes, options.labels, report);
}

fn destroy(
    client: *Client,
    project_name: []const u8,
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

    const container_ids = try a.alloc(
        []const u8,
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

        container_ids[nc] = try a.dupe(
            u8,
            item.Id orelse return error.InvalidDaemonResponse,
        );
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

    for (container_ids[0..nc]) |id| {
        removeContainer(client, id, options, report);
    }
    const containers_removed = report.cleanup_errors.items.len == 0;

    for (network_ids[0..nn]) |id| {
        removeNetwork(client, id, report);
    }
    return containers_removed;
}
