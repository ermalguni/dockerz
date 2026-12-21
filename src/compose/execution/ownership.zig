const std = @import("std");

const Value = std.json.Value;
const Allocator = std.mem.Allocator;

pub const Labels = struct {
    managed: []const u8 = "io.dockerz.managed",
    project: []const u8 = "com.docker.compose.project",
    service: []const u8 = "com.docker.compose.service",
    network: []const u8 = "com.docker.compose.network",
    hash: []const u8 = "com.dockerz.config-hash",
    volume: []const u8 = "com.docker.compose.volume",

    pub fn validate(self: Labels) !void {
        const keys = [_][]const u8{
            self.managed, self.project, self.service, self.network, self.hash, self.volume,
        };
        for (keys, 0..) |key, index| {
            if (key.len == 0) return error.InvalidOwnershipLabels;
            for (keys[0..index]) |previous| {
                if (std.mem.eql(u8, key, previous)) return error.InvalidOwnershipLabels;
            }
        }
    }
};

pub fn stringField(value: Value, key: []const u8) ?[]const u8 {
    if (value != .object) return null;

    const field = value.object.get(key) orelse return null;

    return if (field == .string) field.string else null;
}

pub fn eq(actual: ?[]const u8, expected: []const u8) bool {
    return std.mem.eql(u8, actual orelse return false, expected);
}

pub fn labelIs(
    value: ?Value,
    key: []const u8,
    expected: []const u8,
) bool {
    return eq(stringField(value orelse return false, key), expected);
}

pub fn isOwned(
    labels: Labels,
    value: ?Value,
    project: []const u8,
    kind: []const u8,
) bool {
    return labelIs(value, labels.managed, "true") and
        labelIs(value, labels.project, project) and
        (stringField(value.?, kind) orelse return false).len != 0;
}

pub fn projectFilters(a: Allocator, labels: Labels, project: []const u8) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, .{
        .label = [_][]const u8{
            try a.print("{s}=true", .{labels.managed}),
            try a.print("{s}={s}", .{ labels.project, project }),
        },
    }, .{});
}

pub fn setLabels(
    labels: Labels,
    a: Allocator,
    project: []const u8,
    kind: []const u8,
    name: []const u8,
    hash: []const u8,
) !Value {
    var result: Value = .{ .object = .empty };

    try result.object.put(a, labels.managed, .{ .string = "true" });
    try result.object.put(a, labels.project, .{ .string = project });
    try result.object.put(a, kind, .{ .string = name });
    try result.object.put(a, labels.hash, .{ .string = hash });

    return result;
}

test "ownership uses configured keys and rejects foreign resources" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const custom: Labels = .{
        .managed = "example.managed",
        .project = "example.project",
        .service = "example.service",
        .network = "example.network",
        .hash = "example.hash",
    };

    for ([_]Labels{ .{}, custom }) |labels| {
        var value = try setLabels(
            labels,
            a,
            "demo",
            labels.network,
            "default",
            "hash",
        );

        try std.testing.expect(
            isOwned(labels, value, "demo", labels.network),
        );
        try std.testing.expect(
            labelIs(value, labels.network, "default"),
        );
        try std.testing.expect(labelIs(value, labels.hash, "hash"));
        try std.testing.expect(
            !isOwned(labels, value, "other", labels.network),
        );
        try std.testing.expect(
            !isOwned(labels, value, "demo", labels.service),
        );
        try std.testing.expect(
            !isOwned(labels, null, "demo", labels.network),
        );

        try value.object.put(a, labels.network, .{ .string = "" });
        try std.testing.expect(
            !isOwned(labels, value, "demo", labels.network),
        );

        try value.object.put(a, labels.network, .{ .string = "default" });
        try value.object.put(a, labels.managed, .{ .string = "false" });
        try std.testing.expect(
            !isOwned(labels, value, "demo", labels.network),
        );
    }

    const value = try setLabels(
        custom,
        a,
        "demo",
        custom.service,
        "web",
        "hash",
    );

    try std.testing.expect(
        isOwned(custom, value, "demo", custom.service),
    );
    try std.testing.expect(
        !isOwned(.{}, value, "demo", custom.service),
    );
    try std.testing.expect(value.object.get("io.dockerz.managed") == null);
}
