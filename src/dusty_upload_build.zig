const std = @import("std");

// Keep Dusty's connection pool, TLS, deadlines, and response parser. Patch the
// pinned release in the build cache for streaming uploads and a response hook.
pub fn configure(b: *std.Build, dependency: *std.Build.Dependency) *std.Build.Module {
    const module = b.allocator.create(std.Build.Module) catch @panic("OOM");
    module.* = dependency.module("dusty").*;
    module.cached_graph = .{ .modules = &.{}, .names = &.{} };
    const source = patchedClient(b, dependency) catch |err|
        std.process.fatal("cannot patch the pinned Dusty client: {s}", .{@errorName(err)});

    const overlay = b.addWriteFiles();
    const src = overlay.addCopyDirectory(dependency.path("src"), "src", .{
        .exclude_extensions = &.{"client.zig"},
    });
    _ = overlay.add("src/client.zig", source);
    _ = overlay.addCopyFile(b.path("src/engine/request_body.zig"), "src/dockerz_request_body.zig");
    module.root_source_file = src.path(b, "root.zig");
    return module;
}

fn patchedClient(b: *std.Build, dependency: *std.Build.Dependency) ![]const u8 {
    const io = b.graph.io;
    const file = try dependency.builder.root.openFile(io, "src/client.zig", .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    const source = try reader.interface.allocRemaining(b.allocator, .limited(1024 * 1024));
    var output: std.Io.Writer.Allocating = .init(b.allocator);
    defer output.deinit();
    var remaining = @as([]const u8, source);
    for (patches) |patch| {
        const index = std.mem.find(u8, remaining, patch.before) orelse return error.UnsupportedDustySource;
        try output.writer.writeAll(remaining[0..index]);
        try output.writer.writeAll(patch.after);
        remaining = remaining[index + patch.before.len ..];
    }
    try output.writer.writeAll(remaining);
    return output.toOwnedSlice();
}

const patches = [_]struct { before: []const u8, after: []const u8 }{
    .{
        .before = "pub const FetchOptions = struct {\n",
        .after =
        \\pub const FetchOptions = struct {
        \\    pub const BodyReader = @import("dockerz_request_body.zig").Reader;
        \\    body_reader: ?BodyReader = null,
        \\    /// Handles the response in place of default buffering, under the fetch deadline.
        \\    response_handler: ?struct {
        \\        context: *const anyopaque,
        \\        run: *const fn (*const anyopaque, *ClientResponse) anyerror!void,
        \\    } = null,
        \\
        ,
    },
    .{
        .before = "        const max_redirects = options.max_redirects orelse self.config.max_redirects;",
        .after =
        \\        if (options.body_reader) |body| {
        \\            if (options.body != null) return error.ConflictingRequestBodies;
        \\            if (body.content_length) |length| {
        \\                if (body.max_bytes) |max| {
        \\                    if (length > max) return error.RequestBodyTooLarge;
        \\                }
        \\            }
        \\        }
        \\        const max_redirects = if (options.body_reader != null) 0 else
        \\            options.max_redirects orelse self.config.max_redirects;
        ,
    },
    .{
        .before = "        if (!state.options.stream) _ = try response.body();",
        .after =
        \\        if (state.options.response_handler) |handler| {
        \\            handler.run(handler.context, &response) catch |err| {
        \\                // Use normal response cleanup so Connection: close is respected.
        \\                conn_released = true;
        \\                response.deinit();
        \\                return err;
        \\            };
        \\        } else if (!state.options.stream) {
        \\            _ = try response.body();
        \\        }
        ,
    },
    .{
        .before = "            .body = state.options.body,",
        .after =
        \\            .body = state.options.body,
        \\            .body_reader = state.options.body_reader,
        ,
    },
    .{
        .before = "fn isReplayable(options: FetchOptions) bool {",
        .after =
        \\fn isReplayable(options: FetchOptions) bool {
        \\    if (options.body_reader != null) return false;
        ,
    },
    .{
        .before = "    body: ?[]const u8 = null,\n    decompress: bool = true,",
        .after =
        \\    body: ?[]const u8 = null,
        \\    body_reader: ?FetchOptions.BodyReader = null,
        \\    decompress: bool = true,
        ,
    },
    .{
        .before = "    if (opts.body) |b| {\n        try writer.print(\"Content-Length: {d}\\r\\n\", .{b.len});",
        .after =
        \\    if (opts.body_reader) |body| {
        \\        if (body.content_length) |length| {
        \\            try writer.print("Content-Length: {d}\r\n", .{length});
        \\        } else {
        \\            try writer.writeAll("Transfer-Encoding: chunked\r\n");
        \\        }
        \\    } else if (opts.body) |b| {
        \\        try writer.print("Content-Length: {d}\r\n", .{b.len});
        ,
    },
    .{
        .before = "            if (std.ascii.eqlIgnoreCase(entry.key, \"Content-Length\")) continue;",
        .after =
        \\            if (std.ascii.eqlIgnoreCase(entry.key, "Content-Length")) continue;
        \\            if (opts.body_reader != null and
        \\                std.ascii.eqlIgnoreCase(entry.key, "Transfer-Encoding")) continue;
        ,
    },
    .{
        .before = "    // Body\n    if (opts.body) |b| {",
        .after =
        \\    // Body
        \\    if (opts.body_reader) |body| {
        \\        try body.write(writer);
        \\    } else if (opts.body) |b| {
        ,
    },
};
