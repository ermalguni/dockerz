const http = @import("../http.zig");
const Endpoint = http.Endpoint;

pub const List: Endpoint = .{
    .path = "/containers/json",
    .query = &.{
        .{ .field = "all", .name = "all", .tag = .boolean },
        .{ .field = "limit", .name = "limit", .tag = .uint },
        .{ .field = "filters", .name = "filters", .tag = .string },
    },
};

pub const Top: Endpoint = .{
    .path = "/containers/{f}/top",
    .query = &.{
        .{ .field = "ps_args", .name = "ps_args", .tag = .string },
    },
};

pub const Changes: Endpoint = .{ .path = "/containers/{f}/changes" };

pub const Export: Endpoint = .{ .path = "/containers/{f}/export" };

pub const Update: Endpoint = .{ .path = "/containers/{f}/update" };

pub const Stats: Endpoint = .{
    .path = "/containers/{f}/stats",
    .query = &.{
        .{ .field = "stream", .name = "stream", .tag = .boolean },
        .{ .field = "one_shot", .name = "one-shot", .tag = .boolean },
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

const attach_query: []const http.QueryField = &.{
    .{ .field = "detach_keys", .name = "detachKeys", .tag = .string },
    .{ .field = "logs", .name = "logs", .tag = .boolean },
    .{ .field = "stream", .name = "stream", .tag = .boolean },
    .{ .field = "stdin", .name = "stdin", .tag = .boolean },
    .{ .field = "stdout", .name = "stdout", .tag = .boolean },
    .{ .field = "stderr", .name = "stderr", .tag = .boolean },
};

pub const Attach: Endpoint = .{ .path = "/containers/{f}/attach", .query = attach_query };
pub const AttachWebSocket: Endpoint = .{
    .path = "/containers/{f}/attach/ws",
    .query = attach_query,
};
pub const Resize: Endpoint = .{
    .path = "/containers/{f}/resize",
    .query = &.{
        .{ .field = "rows", .name = "h", .tag = .uint },
        .{ .field = "columns", .name = "w", .tag = .uint },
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
