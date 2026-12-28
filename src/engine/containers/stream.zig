const std = @import("std");

pub const Format = enum { raw, multiplexed };

pub const Output = struct {
    stdout: ?*std.Io.Writer = null,
    stderr: ?*std.Io.Writer = null,
};

pub fn copy(
    response: *@import("dusty").ClientResponse,
    format: Format,
    output: Output,
    flush_output: bool,
) !void {
    var buffer: [8192]u8 = undefined;
    var body = try response.reader(&buffer);
    copyBody(&body.interface, format, output, flush_output) catch |err| switch (err) {
        error.ReadFailed => return body.err orelse err,
        else => return err,
    };
}

// The reader must have room for the eight-byte Docker frame header.
pub fn copyBody(
    reader: *std.Io.Reader,
    format: Format,
    output: Output,
    flush_output: bool,
) !void {
    if (format == .raw) {
        return copyPayload(reader, output.stdout, null, flush_output);
    }

    while (true) {
        // EOF is valid only between frames, not partway through a header or payload.
        _ = reader.peek(1) catch |err| switch (err) {
            error.EndOfStream => return,
            else => return err,
        };
        const header = reader.takeArray(8) catch |err| switch (err) {
            error.EndOfStream => return error.TruncatedDockerFrame,
            else => return err,
        };
        if (!std.mem.eql(u8, header[1..4], &.{ 0, 0, 0 })) return error.InvalidDockerFrame;
        const writer = switch (header[0]) {
            0, 1 => output.stdout,
            2 => output.stderr,
            3 => return error.DockerStreamSystemError,
            else => return error.InvalidDockerFrame,
        };
        const payload_bytes = std.mem.readInt(u32, header[4..8], .big);
        try copyPayload(reader, writer, payload_bytes, flush_output);
    }
}

fn copyPayload(
    reader: *std.Io.Reader,
    writer: ?*std.Io.Writer,
    payload_bytes: ?u32,
    flush_output: bool,
) !void {
    var remaining = payload_bytes;
    while (remaining == null or remaining.? != 0) {
        const limit: std.Io.Limit = if (remaining) |bytes|
            .limited(@min(bytes, 8192))
        else
            .unlimited;
        const count = (if (writer) |w| reader.stream(w, limit) else reader.discard(limit)) catch |err|
            switch (err) {
                error.EndOfStream => {
                    if (remaining != null) return error.TruncatedDockerFrame;
                    return;
                },
                else => return err,
            };
        if (remaining) |*bytes| bytes.* -= @intCast(count);
        if (flush_output and count != 0) {
            if (writer) |w| try w.flush();
        }
    }
}
