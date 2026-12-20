const std = @import("std");
const Options = @import("options.zig").Options;
const Client = @import("../../engine/client.zig").Client;
const registry = @import("../../engine/images/registry.zig");

const Allocator = std.mem.Allocator;

pub fn resolveImage(
    client: *Client,
    a: Allocator,
    reference: []const u8,
    options: Options,
) ![]const u8 {
    const local = client.images().local();
    if (options.image_pull == .missing) {
        if (local.get(reference, .{})) |inspected| {
            defer inspected.deinit();
            return a.dupe(u8, inspected.value.Id orelse return error.InvalidDaemonResponse);
        } else |err| {
            if (err != error.NotFound) return err;
        }
    }

    try pullImage(client, reference, options.auth);
    const inspected = try local.get(reference, .{});
    defer inspected.deinit();
    return a.dupe(u8, inspected.value.Id orelse return error.InvalidDaemonResponse);
}

fn pullImage(client: *Client, reference: []const u8, auth: registry.Auth) !void {
    // An omitted tag means all tags to Engine. Untagged references use latest.
    var repository = reference;
    var tag: []const u8 = "latest";
    if (std.mem.findScalarLast(u8, reference, '@')) |at| {
        repository = reference[0..at];
        tag = reference[at + 1 ..];
    } else if (std.mem.findScalarLast(u8, reference, ':')) |colon| {
        const slash = std.mem.findScalarLast(u8, reference, '/');
        if (slash == null or colon > slash.?) {
            repository = reference[0..colon];
            tag = reference[colon + 1 ..];
        }
    }

    try client.images().registry().pull(repository, .{
        .tag = tag,
        .auth = auth,
    }, QuietProgress{});
}

const QuietProgress = struct {
    pub fn onProgress(
        _: QuietProgress,
        _: registry.ProgressEvent,
    ) !void {}
};
