const Client = @import("../../engine/client.zig").Client;
const composeModel = @import("../model.zig");
const up_impl = @import("up.zig");
const down_impl = @import("down.zig");

pub const Options = @import("options.zig").Options;
pub const Report = @import("report.zig").Report;
pub const CleanupError = @import("report.zig").CleanupError;

pub const Executor = struct {
    client: *Client,

    pub fn up(
        self: Executor,
        project: composeModel.Project,
        options: Options,
    ) Report {
        return up_impl.up(self.client, project, options);
    }

    pub fn down(
        self: Executor,
        project_name: []const u8,
        options: Options,
    ) Report {
        return down_impl.down(self.client, .{ .project_name = project_name }, options);
    }

    /// Removes owned containers in reverse dependency order and preserves volumes.
    pub fn downProject(
        self: Executor,
        project: composeModel.Project,
        options: Options,
    ) Report {
        return down_impl.down(self.client, .{ .project = project }, options);
    }

    /// Like downProject, but also deletes declared, owned managed volumes.
    pub fn downWithVolumes(
        self: Executor,
        project: composeModel.Project,
        options: Options,
    ) Report {
        return down_impl.down(self.client, .{ .with_volumes = project }, options);
    }
};
