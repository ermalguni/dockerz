const std = @import("std");
const dusty = @import("dusty");

pub fn consume(
    comptime Event: type,
    response: *dusty.ClientResponse,
    allocator: std.mem.Allocator,
    failure: anyerror,
    handler: anytype,
) !void {
    var buffer: [8192]u8 = undefined;
    var body = try response.reader(&buffer);
    var line: std.Io.Writer.Allocating = .init(allocator);
    defer line.deinit();

    while (true) {
        line.clearRetainingCapacity();
        const eof = eof: {
            _ = body.interface.streamDelimiter(&line.writer, '\n') catch |err| switch (err) {
                error.EndOfStream => break :eof true,
                error.ReadFailed => return body.err orelse err,
                else => return err,
            };
            body.interface.toss(1);
            break :eof false;
        };

        const bytes = std.mem.trim(u8, line.written(), " \t\r");
        if (bytes.len != 0) {
            const event = try std.json.parseFromSlice(Event, allocator, bytes, .{
                .ignore_unknown_fields = true,
            });
            defer event.deinit();

            if (@TypeOf(handler) != @TypeOf(null)) try handler.onProgress(event.value);
            if (event.value.@"error" != null or event.value.errorDetail != null) return failure;
        }
        if (eof) return;
    }
}
