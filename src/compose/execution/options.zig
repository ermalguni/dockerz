const registry = @import("../../engine/images/registry.zig");
const containers = @import("../../engine/containers/root.zig");
const ownership = @import("ownership.zig");

pub const ImagePullPolicy = enum { missing, always };

pub const Options = struct {
    container_replacement: enum { reject, on_config_change } = .reject,
    image_pull: ImagePullPolicy = .missing,
    auth: registry.Auth = .{},
    stop: containers.StopOptions = .{},

    labels: ownership.Labels = .{},
};
