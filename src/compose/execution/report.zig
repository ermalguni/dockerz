const std = @import("std");
const dockerApiModel = @import("../../engine/generated/models.zig");

pub const CleanupError = struct {
    kind: enum { container, network, volume },
    id: []const u8,
    operation: Operation,
    err: anyerror,

    pub const Operation = enum { stop, remove, inspect, rename, start };
};

pub const ReplacementRecovery = struct {
    container_name: []const u8,
    backup_id: []const u8,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    failure: ?anyerror = null,
    cleanup_errors: std.ArrayList(CleanupError) = .empty,
    /// Retained originals that could not safely be restored or removed.
    replacement_recovery: std.ArrayList(ReplacementRecovery) = .empty,

    created_containers: std.ArrayList(std.json.Parsed(dockerApiModel.ContainerCreateResponse)) = .empty,
    created_networks: std.ArrayList(std.json.Parsed(dockerApiModel.NetworkCreateResponse)) = .empty,
    /// Report-owned names of managed volumes verified or ensured by up.
    ensured_volumes: std.ArrayList([]const u8) = .empty,

    pub fn deinit(self: *Report) void {
        for (self.created_containers.items) |container| container.deinit();
        for (self.created_networks.items) |network| network.deinit();

        self.arena.deinit();
        self.* = undefined;
    }

    pub fn record(self: *Report, issue: CleanupError) void {
        if (self.failure == null) self.failure = issue.err;

        self.cleanup_errors.appendAssumeCapacity(issue);
    }
};
