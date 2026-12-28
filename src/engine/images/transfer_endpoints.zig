const Endpoint = @import("../http.zig").Endpoint;

pub const Load: Endpoint = .{
    .path = "/images/load",
    .query = &.{
        .{ .field = "quiet", .name = "quiet", .tag = .boolean },
        .{ .field = "platforms", .name = "platform", .tag = .strings },
    },
};

pub const Save: Endpoint = .{
    .path = "/images/{f}/get",
    .query = &.{
        .{ .field = "platforms", .name = "platform", .tag = .strings },
    },
};

pub const SaveMany: Endpoint = .{
    .path = "/images/get",
    .query = &.{
        .{ .field = "names", .name = "names", .tag = .strings },
        .{ .field = "platforms", .name = "platform", .tag = .strings },
    },
};
