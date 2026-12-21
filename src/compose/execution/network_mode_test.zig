const std = @import("std");
const builtin = @import("builtin");
const Client = @import("../../engine/client.zig").Client;
const loading = @import("../loading/root.zig");
const Executor = @import("root.zig").Executor;

test "Compose network mode integration shares loopback after donor replacement" {
    if (!@import("test_options").docker_integration or builtin.os.tag != .linux)
        return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    var name_buffer: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buffer, "dockerz-net-{x}", .{
        std.mem.readInt(u64, &nonce, .little),
    });
    const source =
        \\services:
        \\  reader:
        \\    image: alpine:3.22
        \\    network_mode: "service:donor"
        \\    command: [sleep, "120"]
        \\  donor:
        \\    image: busybox:1.37
        \\    network_mode: none
        \\    command:
        \\      - /bin/sh
        \\      - -c
        \\      - "printf %s ${MARKER} >/tmp/index.html; exec busybox httpd -f -p 127.0.0.1:8080 -h /tmp"
    ;

    var client = try Client.init(allocator, io, .{});
    defer client.deinit();
    try client.connect();
    const executor: Executor = .{ .client = &client };
    const options: @import("options.zig").Options = .{
        .container_replacement = .on_config_change,
        .stop = .{ .timeout_signal = 0 },
    };

    var first = try loading.load(allocator, source, .{
        .name = name,
        .interpolation = .{ .variables = &.{.{ .name = "MARKER", .value = "original" }} },
    });
    defer first.deinit();
    errdefer {
        var cleanup = executor.downProject(first.value, options);
        cleanup.deinit();
    }

    var original = executor.up(first.value, .{});
    defer original.deinit();
    if (original.failure) |err| return err;
    try std.testing.expectEqual(2, original.created_containers.items.len);
    const old_reader = original.created_containers.items[1].value.Id;
    try expectLoopback(&client, old_reader, "original");

    var second = try loading.load(allocator, source, .{
        .name = name,
        .interpolation = .{ .variables = &.{.{ .name = "MARKER", .value = "replacement" }} },
    });
    defer second.deinit();
    var replacement = executor.up(second.value, options);
    defer replacement.deinit();
    if (replacement.failure) |err| return err;
    try std.testing.expectEqual(2, replacement.created_containers.items.len);
    try std.testing.expectError(error.NotFound, client.containers().get(old_reader));
    try expectLoopback(&client, replacement.created_containers.items[1].value.Id, "replacement");

    var cleanup = executor.downProject(second.value, options);
    defer cleanup.deinit();
    if (cleanup.failure) |err| return err;
    try std.testing.expectEqual(0, cleanup.cleanup_errors.items.len);
}

fn expectLoopback(client: *Client, id: []const u8, expected: []const u8) !void {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const status = try client.containers().exec(id, .{
        .command = &.{
            "/bin/sh", "-c",
            \\for i in 1 2 3; do
            \\  wget -q -T 1 -O - http://127.0.0.1:8080/ && exit 0
            \\  sleep 1
            \\done
            \\exit 1
        },
    }, .{ .stdout = &output.writer });
    try std.testing.expectEqual(0, status);
    try std.testing.expectEqualStrings(expected, output.written());
}
