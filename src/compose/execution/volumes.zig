const std = @import("std");
const Client = @import("../../engine/client.zig").Client;
const VolumeResponse = @import("../../engine/volumes/root.zig").VolumeResponse;
const model = @import("../model.zig");
const ownership = @import("ownership.zig");
const digest = @import("configuration.zig").digest;
const Report = @import("report.zig").Report;
const CleanupError = @import("report.zig").CleanupError;

const CreatePlan = struct {
    volume: model.Volume,
    labels: std.json.Value,
    hash: []const u8,
};

pub fn prepare(
    client: *Client,
    project: model.Project,
    labels: ownership.Labels,
    report: *Report,
) ![]const CreatePlan {
    if (project.volumes.len == 0) return &.{};
    try labels.validate();
    const a = report.arena.allocator();
    const api = client.volumes();
    var missing: std.ArrayList(CreatePlan) = .empty;

    for (project.volumes) |volume| {
        const inspected = api.get(volume.engine_name) catch |err| switch (err) {
            error.NotFound => {
                if (volume.configuration == .external) return error.ExternalVolumeNotFound;
                const hash = try volumeHash(a, project.name, volume);
                try report.ensured_volumes.ensureUnusedCapacity(a, missing.items.len + 1);
                var owned_name = volume;
                owned_name.engine_name = try a.dupe(u8, volume.engine_name);
                try missing.append(a, .{
                    .volume = owned_name,
                    .labels = try ownership.setLabels(
                        labels,
                        a,
                        project.name,
                        labels.volume,
                        volume.key,
                        hash,
                    ),
                    .hash = hash,
                });
                continue;
            },
            else => return err,
        };
        defer inspected.deinit();
        const actual = inspected.value;
        if (!ownership.eq(actual.Name, volume.engine_name)) return error.VolumeNameCollision;
        if (volume.configuration == .external) {
            if (actual.ClusterVolume != null) return error.UnsupportedVolumeDriver;
            continue;
        }

        try checkManaged(actual, project.name, volume, labels, try volumeHash(a, project.name, volume));
        try report.ensured_volumes.ensureUnusedCapacity(a, missing.items.len + 1);
        report.ensured_volumes.appendAssumeCapacity(try a.dupe(u8, volume.engine_name));
    }
    return missing.items;
}

pub fn create(
    client: *Client,
    project_name: []const u8,
    labels: ownership.Labels,
    missing: []const CreatePlan,
    report: *Report,
) !void {
    const api = client.volumes();
    for (missing) |plan| {
        const created = try api.create(.{
            .Name = plan.volume.engine_name,
            .Driver = "local",
            .Labels = plan.labels,
        });
        defer created.deinit();

        // The daemon can return an existing volume for the same name and driver.
        try checkManaged(created.value, project_name, plan.volume, labels, plan.hash);
        report.ensured_volumes.appendAssumeCapacity(plan.volume.engine_name);
    }
}

pub fn removeDeclared(
    client: *Client,
    project: model.Project,
    labels: ownership.Labels,
    report: *Report,
) !void {
    const api = client.volumes();
    for (project.volumes) |volume| {
        if (volume.configuration == .external) continue;
        const inspected = api.get(volume.engine_name) catch |err| {
            if (err != error.NotFound)
                try recordIssue(report, volume.engine_name, .inspect, err);
            continue;
        };
        defer inspected.deinit();
        if (!isOwned(inspected.value, project.name, volume, labels)) {
            try recordIssue(report, volume.engine_name, .inspect, error.VolumeNameCollision);
            continue;
        }
        api.remove(volume.engine_name, .{}) catch |err| {
            if (err != error.NotFound)
                try recordIssue(report, volume.engine_name, .remove, err);
        };
    }
}

fn recordIssue(
    report: *Report,
    name: []const u8,
    operation: CleanupError.Operation,
    err: anyerror,
) !void {
    const a = report.arena.allocator();
    try report.cleanup_errors.ensureUnusedCapacity(a, 1);
    report.record(.{
        .kind = .volume,
        .id = try a.dupe(u8, name),
        .operation = operation,
        .err = err,
    });
}

fn volumeHash(a: std.mem.Allocator, project: []const u8, volume: model.Volume) ![]const u8 {
    return digest(a, .{ "volume", project, volume.key, volume.engine_name, "local" });
}

fn isOwned(
    actual: VolumeResponse,
    project: []const u8,
    volume: model.Volume,
    labels: ownership.Labels,
) bool {
    return ownership.eq(actual.Name, volume.engine_name) and
        ownership.isOwned(labels, actual.Labels, project, labels.volume) and
        ownership.labelIs(actual.Labels, labels.volume, volume.key);
}

fn checkManaged(
    actual: VolumeResponse,
    project: []const u8,
    volume: model.Volume,
    labels: ownership.Labels,
    hash: []const u8,
) !void {
    if (!isOwned(actual, project, volume, labels)) return error.VolumeNameCollision;
    const default_options = switch (actual.Options) {
        .null => true,
        .object => |options| options.count() == 0,
        else => false,
    };
    if (!ownership.labelIs(actual.Labels, labels.hash, hash) or
        !ownership.eq(actual.Driver, "local") or !ownership.eq(actual.Scope, "local") or
        actual.ClusterVolume != null or !default_options)
    {
        return error.ConfigurationChanged;
    }
}
