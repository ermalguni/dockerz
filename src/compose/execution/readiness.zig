const std = @import("std");
const engine = @import("../../engine/containers/root.zig");
const model = @import("../model.zig");
const Options = @import("options.zig").Options;

pub fn wait(
    containers: engine.Containers,
    id: []const u8,
    condition: model.Dependency.Condition,
    options: Options,
) !void {
    if (condition == .service_started) return;

    const io = containers.scope.client.io;
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{
        .raw = options.dependency_timeout,
        .clock = .awake,
    });
    while (std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, deadline)) {
        if (try check(containers, id, condition, .{ .deadline = deadline })) return;

        const next_poll = std.Io.Clock.Timestamp.fromNow(io, .{
            .raw = options.dependency_poll_interval,
            .clock = .awake,
        });
        try (if (next_poll.compare(.lt, deadline)) next_poll else deadline).wait(io);
    }
    return error.DependencyReadinessTimeout;
}

fn check(
    containers: engine.Containers,
    id: []const u8,
    condition: model.Dependency.Condition,
    timeout: std.Io.Timeout,
) !bool {
    const inspected = containers.getWithTimeout(id, timeout) catch |err| switch (err) {
        error.NotFound => return error.DependencyMissing,
        error.Timeout => return error.DependencyReadinessTimeout,
        else => return err,
    };
    defer inspected.deinit();

    const state = inspected.value.State orelse return error.InvalidDaemonResponse;
    if (state.Dead == true) return error.DependencyExited;
    if (state.Restarting == true) return false;
    const running = state.Running orelse return error.InvalidDaemonResponse;

    switch (condition) {
        .service_started => unreachable,
        .service_healthy => {
            if (!running) return error.DependencyExited;
            const health = state.Health orelse return error.DependencyHasNoHealthcheck;
            const status = health.Status orelse return error.InvalidDaemonResponse;
            if (std.mem.eql(u8, status, "none")) return error.DependencyHasNoHealthcheck;
            if (std.mem.eql(u8, status, "unhealthy")) return error.DependencyUnhealthy;
            if (std.mem.eql(u8, status, "starting")) return false;
            if (std.mem.eql(u8, status, "healthy")) return state.Paused != true;
            return error.InvalidDaemonResponse;
        },
        .service_completed_successfully => {
            if (running) return false;
            const status = state.Status orelse return error.InvalidDaemonResponse;
            if (!std.mem.eql(u8, status, "exited")) return false;
            const exit_code = state.ExitCode orelse return error.InvalidDaemonResponse;
            if (exit_code != 0) return error.DependencyFailed;
            return true;
        },
    }
}

pub fn isUnavailable(err: anyerror) bool {
    return switch (err) {
        error.DependencyMissing, error.DependencyExited, error.DependencyHasNoHealthcheck, error.DependencyUnhealthy, error.DependencyFailed, error.DependencyReadinessTimeout => true,
        else => false,
    };
}
