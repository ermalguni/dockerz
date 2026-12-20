const std = @import("std");

const model = @import("model.zig");
const loading = @import("loading/root.zig");
const execution = @import("execution/root.zig");

pub const Project = model.Project;
pub const LoadedProject = model.LoadedProject;
pub const Service = model.Service;
pub const RestartPolicy = model.RestartPolicy;
pub const Port = model.Port;
pub const Volume = model.Volume;
pub const Mount = model.Mount;
pub const Network = model.Network;
pub const NetworkAttachment = model.NetworkAttachment;
pub const EnvironmentEntry = model.EnvironmentEntry;
pub const ManagedNetwork = model.ManagedNetwork;

pub const load = loading.load;
pub const LoadOptions = loading.Options;
pub const Variable = loading.Variable;
pub const InterpolationOptions = loading.InterpolationOptions;
pub const InterpolationDiagnostic = loading.InterpolationDiagnostic;

pub const Executor = execution.Executor;
pub const ExecutionOptions = execution.Options;
pub const Report = execution.Report;
pub const CleanupError = execution.CleanupError;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Executor);
    std.testing.refAllDecls(Report);

    _ = @import("execution/configuration.zig");
    _ = @import("execution/ownership.zig");
    _ = @import("execution/executor_test.zig");
}
