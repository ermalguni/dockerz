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

/// Service names are owned by the report.
pub const DependencyIssue = struct {
    service: []const u8,
    dependency: []const u8,
    err: anyerror,
};

/// Strings are owned by the report. The corresponding error is in Report.failure.
pub const BuildIssue = struct {
    service: []const u8,
    message: ?[]const u8,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    failure: ?anyerror = null,
    build_failure: ?BuildIssue = null,
    cleanup_errors: std.ArrayList(CleanupError) = .empty,
    /// The dependency check that prevented up from starting a service.
    dependency_failure: ?DependencyIssue = null,
    /// Optional dependencies that did not satisfy their conditions during up.
    dependency_warnings: std.ArrayList(DependencyIssue) = .empty,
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

    pub fn recordDependency(
        self: *Report,
        service: []const u8,
        dependency: []const u8,
        err: anyerror,
        fatal: bool,
    ) !void {
        const allocator = self.arena.allocator();
        const issue: DependencyIssue = .{
            .service = try allocator.dupe(u8, service),
            .dependency = try allocator.dupe(u8, dependency),
            .err = err,
        };
        if (fatal) {
            self.dependency_failure = issue;
        } else {
            try self.dependency_warnings.append(allocator, issue);
        }
    }

    pub fn record(self: *Report, issue: CleanupError) void {
        if (self.failure == null) self.failure = issue.err;

        self.cleanup_errors.appendAssumeCapacity(issue);
    }
};
