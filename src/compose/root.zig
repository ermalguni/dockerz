const std = @import("std");

const model = @import("model.zig");
const runtime = @import("runtime.zig");
const loading = @import("loading/root.zig");
const dot_env = @import("dot_env.zig");
const execution = @import("execution/root.zig");

pub const Project = model.Project;
pub const LoadedProject = model.LoadedProject;
pub const Service = model.Service;
pub const ServiceRuntime = runtime.Runtime;
pub const ServiceSetting = runtime.Setting;
pub const ServiceResources = runtime.Resources;
pub const ExposedPort = runtime.ExposedPort;
pub const ServiceLink = runtime.Link;
pub const Ulimit = runtime.Ulimit;
pub const Build = model.Build;
pub const Dependency = model.Dependency;
pub const Healthcheck = model.Healthcheck;
pub const RestartPolicy = model.RestartPolicy;
pub const Port = model.Port;
pub const Volume = model.Volume;
pub const Mount = model.Mount;
pub const Network = model.Network;
pub const NetworkMode = model.NetworkMode;
pub const NetworkAttachment = model.NetworkAttachment;
pub const EnvironmentEntry = model.EnvironmentEntry;
pub const ManagedNetwork = model.ManagedNetwork;

pub const load = loading.load;
pub const LoadOptions = loading.Options;
pub const EnvFileOptions = loading.EnvFileOptions;
pub const Variable = loading.Variable;
pub const InterpolationOptions = loading.InterpolationOptions;
pub const InterpolationDiagnostic = loading.InterpolationDiagnostic;

pub const parseDotEnv = dot_env.parseDotEnv;
pub const ParsedDotEnv = dot_env.ParsedDotEnv;
pub const DotEnvDiagnostic = dot_env.DotEnvDiagnostic;
pub const DotEnvOptions = dot_env.DotEnvOptions;

pub const Executor = execution.Executor;
pub const ExecutionOptions = execution.Options;
pub const BuildExecutionOptions = @import("execution/options.zig").BuildOptions;
pub const BuildIssue = @import("execution/report.zig").BuildIssue;
pub const ImagePullPolicy = @import("execution/options.zig").ImagePullPolicy;
pub const Report = execution.Report;
pub const CleanupError = execution.CleanupError;
pub const DependencyIssue = @import("execution/report.zig").DependencyIssue;
pub const ReplacementRecovery = @import("execution/report.zig").ReplacementRecovery;

test "Compose dotenv values reach the project without a second expansion pass" {
    const allocator = std.testing.allocator;
    var loaded = blk: {
        var parsed = parsed: {
            const upload = try allocator.dupe(u8, "TAG=stable\r\nTOKEN='${TAG}'");
            defer allocator.free(upload);
            break :parsed try parseDotEnv(allocator, upload, .{});
        };
        defer parsed.deinit();

        break :blk try load(allocator,
            \\name: demo
            \\services:
            \\  web:
            \\    image: "nginx:${TAG}"
            \\    environment:
            \\      TOKEN: "${TOKEN}"
        , .{ .interpolation = .{ .variables = parsed.variables } });
    };
    defer loaded.deinit();

    const service = loaded.value.services[0];
    try std.testing.expectEqualStrings("nginx:stable", service.image.?);
    try std.testing.expectEqualStrings("${TAG}", service.environment[0].value.?);
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Executor);
    std.testing.refAllDecls(Report);

    _ = @import("execution/configuration.zig");
    _ = @import("execution/ownership.zig");
    _ = @import("execution/executor_test.zig");
    _ = @import("execution/network_mode_test.zig");
}
