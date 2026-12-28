const std = @import("std");
const registry = @import("../../engine/images/registry.zig");
const builder = @import("../../engine/images/builder.zig");
const containers = @import("../../engine/containers/root.zig");
const ownership = @import("ownership.zig");

pub const ImagePullPolicy = enum { missing, always };

pub const BuildOptions = struct {
    /// Borrowed for up(). Relative build contexts resolve beneath this directory.
    context_dir: ?std.Io.Dir = null,
    /// Maximum uncompressed tar size per build.
    max_context_bytes: usize = 64 * 1024 * 1024,
    /// Registry credentials for Dockerfile base images.
    registry_config: []const builder.RegistryAuthEntry = &.{},
};

pub const Options = struct {
    container_replacement: enum { reject, on_config_change } = .reject,
    image_pull: ImagePullPolicy = .missing,
    build: BuildOptions = .{},
    auth: registry.Auth = .{},
    stop: containers.StopOptions = .{},
    /// Per dependency wait, measured on the monotonic awake clock.
    dependency_timeout: std.Io.Duration = .fromSeconds(120),
    dependency_poll_interval: std.Io.Duration = .fromMilliseconds(200),

    labels: ownership.Labels = .{},
};
