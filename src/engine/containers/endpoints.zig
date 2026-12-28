const Endpoint = @import("../http.zig").Endpoint;

pub const List: Endpoint = .{
    .path = "/containers/json",
    .query = &.{
        .{ .field = "all", .name = "all", .tag = .boolean },
        .{ .field = "limit", .name = "limit", .tag = .uint },
        .{ .field = "filters", .name = "filters", .tag = .string },
    },
};

pub const Logs: Endpoint = .{
    .path = "/containers/{f}/logs",
    .query = &.{
        .{ .field = "stdout", .name = "stdout", .tag = .boolean },
        .{ .field = "stderr", .name = "stderr", .tag = .boolean },
        .{ .field = "follow", .name = "follow", .tag = .boolean },
        .{ .field = "since", .name = "since", .tag = .int },
        .{ .field = "until", .name = "until", .tag = .int },
        .{ .field = "timestamps", .name = "timestamps", .tag = .boolean },
        .{ .field = "tail", .name = "tail", .tag = .uint },
    },
};

pub const ExecCreate: Endpoint = .{ .path = "/containers/{f}/exec" };
pub const ExecStart: Endpoint = .{ .path = "/exec/{f}/start" };
pub const ExecInspect: Endpoint = .{ .path = "/exec/{f}/json" };
pub const ExecResize: Endpoint = .{
    .path = "/exec/{f}/resize",
    .query = &.{
        .{ .field = "rows", .name = "h", .tag = .uint },
        .{ .field = "columns", .name = "w", .tag = .uint },
    },
};

pub const Wait: Endpoint = .{
    .path = "/containers/{f}/wait",
    .query = &.{
        .{ .field = "condition", .name = "condition", .tag = .string },
    },
};

pub const Start: Endpoint = .{
    .path = "/containers/{f}/start",
    .query = &.{
        .{ .field = "detach_keys", .name = "detachKeys", .tag = .string },
    },
};

pub const Restart: Endpoint = .{
    .path = "/containers/{f}/restart",
    .query = &.{
        .{ .field = "signal", .name = "signal", .tag = .string },
        .{ .field = "timeout_seconds", .name = "t", .tag = .int },
    },
};

pub const Remove: Endpoint = .{
    .path = "/containers/{f}",
    .query = &.{
        .{ .field = "force", .name = "force", .tag = .boolean },
        .{ .field = "volumes", .name = "v", .tag = .boolean },
        .{ .field = "link", .name = "link", .tag = .boolean },
    },
};

pub const Rename: Endpoint = .{
    .path = "/containers/{f}/rename",
    .query = &.{
        .{ .field = "name", .name = "name", .tag = .string },
    },
};

pub const Pause: Endpoint = .{
    .path = "/containers/{f}/pause",
};

pub const Prune: Endpoint = .{
    .path = "/containers/prune",
    .query = &.{
        .{ .field = "filters", .name = "filters", .tag = .string },
    },
};

pub const Archive: Endpoint = .{
    .path = "/containers/{f}/archive",
    .query = &.{
        .{ .field = "path", .name = "path", .tag = .string },
    },
};

pub const UploadArchive: Endpoint = .{
    .path = "/containers/{f}/archive",
    .query = &.{
        .{ .field = "path", .name = "path", .tag = .string },
        .{ .field = "no_overwrite_dir_non_dir", .name = "noOverwriteDirNonDir", .tag = .boolean },
        .{ .field = "copy_uid_gid", .name = "copyUIDGID", .tag = .boolean },
    },
};

pub const Get: Endpoint = .{
    .path = "/containers/{f}/json",
};

pub const Create: Endpoint = .{
    .path = "/containers/create",
    .query = &.{
        .{ .field = "name", .name = "name", .tag = .string },
    },
};

pub const Stop: Endpoint = .{
    .path = "/containers/{f}/stop",
    .query = &.{
        .{ .field = "signal", .name = "signal", .tag = .string },
        .{ .field = "timeout_signal", .name = "t", .tag = .int },
    },
};

pub const Unpause: Endpoint = .{
    .path = "/containers/{f}/unpause",
};

pub const Kill: Endpoint = .{
    .path = "/containers/{f}/kill",
    .query = &.{
        .{ .field = "signal", .name = "signal", .tag = .string },
    },
};
