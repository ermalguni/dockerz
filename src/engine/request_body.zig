const std = @import("std");

pub const Reader = struct {
    reader: *std.Io.Reader,
    /// Number of bytes to send. Null sends a chunked body, reading until EOF.
    content_length: ?u64 = null,
    /// Rejects a known oversized body before connecting, or stops an oversized chunked upload.
    max_bytes: ?u64 = null,

    pub fn write(self: Reader, writer: *std.Io.Writer) !void {
        var buffer: [8192]u8 = undefined;
        if (self.content_length) |length| {
            var remaining = length;
            while (remaining != 0) {
                const chunk = buffer[0..@intCast(@min(buffer.len, remaining))];
                if (try self.reader.readSliceShort(chunk) != chunk.len) {
                    return error.TruncatedRequestBody;
                }
                try writer.writeAll(chunk);
                remaining -= chunk.len;
            }
            return;
        }

        var remaining = self.max_bytes orelse std.math.maxInt(u64);
        while (remaining != 0) {
            const chunk = buffer[0..@intCast(@min(buffer.len, remaining))];
            const count = try self.reader.readSliceShort(chunk);
            if (count != 0) {
                try writer.print("{x}\r\n", .{count});
                try writer.writeAll(chunk[0..count]);
                try writer.writeAll("\r\n");
            }
            if (count < chunk.len) break;
            remaining -= count;
        } else {
            if (self.reader.peekByte()) |_| {
                return error.RequestBodyTooLarge;
            } else |err| switch (err) {
                error.EndOfStream => {},
                else => return err,
            }
        }
        try writer.writeAll("0\r\n\r\n");
    }
};
