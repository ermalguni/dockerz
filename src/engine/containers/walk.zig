const std = @import("std");

pub const Options = struct {
    max_entries: usize = 10_000,
    max_path_bytes: usize = 4096,
    max_stderr_bytes: usize = 4096,
    timeout: std.Io.Timeout = .none,
};

pub const Listing = struct {
    paths: []const []const u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const PathCollectorWriter = struct {
    interface: std.Io.Writer,
    pending: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    paths: *std.ArrayList([]const u8),
    max_entries: usize,
    max_path_bytes: usize,
    collect_err: ?anyerror = null,

    pub fn init(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        paths: *std.ArrayList([]const u8),
        buffer: []u8,
        max_entries: usize,
        max_path_bytes: usize,
    ) PathCollectorWriter {
        return .{
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
            .gpa = gpa,
            .arena = arena,
            .paths = paths,
            .max_entries = max_entries,
            .max_path_bytes = max_path_bytes,
        };
    }

    pub fn deinit(self: *PathCollectorWriter) void {
        self.pending.deinit(self.gpa);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *PathCollectorWriter = @fieldParentPtr("interface", w);
        self.feed(w.buffered()) catch |err| {
            self.collect_err = err;
            return error.WriteFailed;
        };
        w.end = 0;

        var written: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            self.feed(slice) catch |err| {
                self.collect_err = err;
                return error.WriteFailed;
            };
            written += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            self.feed(pattern) catch |err| {
                self.collect_err = err;
                return error.WriteFailed;
            };
            written += pattern.len;
        }
        return written;
    }

    fn feed(self: *PathCollectorWriter, bytes: []const u8) !void {
        var rest = bytes;
        while (std.mem.findScalar(u8, rest, 0)) |nul_index| {
            const chunk = rest[0..nul_index];
            if (self.paths.items.len >= self.max_entries) return error.TooManyDirectoryEntries;

            if (self.pending.items.len == 0) {
                if (chunk.len > self.max_path_bytes) return error.PathTooLong;
                try self.paths.append(self.gpa, try self.arena.dupe(u8, chunk));
            } else {
                if (self.pending.items.len + chunk.len > self.max_path_bytes) return error.PathTooLong;
                try self.pending.appendSlice(self.gpa, chunk);
                try self.paths.append(self.gpa, try self.arena.dupe(u8, self.pending.items));
                self.pending.clearRetainingCapacity();
            }
            rest = rest[nul_index + 1 ..];
        }

        if (rest.len > 0) {
            if (self.pending.items.len + rest.len > self.max_path_bytes) return error.PathTooLong;
            try self.pending.appendSlice(self.gpa, rest);
        }
    }
};

pub fn mapFindError(stderr: []const u8) anyerror {
    if (std.mem.find(u8, stderr, "No such file or directory") != null) return error.PathNotFound;
    if (std.mem.find(u8, stderr, "Not a directory") != null) return error.NotDirectory;
    if (std.mem.find(u8, stderr, "Permission denied") != null) return error.PermissionDenied;
    if (std.mem.find(u8, stderr, "not found") != null) return error.FindNotInstalled;
    return error.DirectoryListingFailed;
}

test "PathCollectorWriter splits NUL-delimited full paths across chunks" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(gpa);

    var buf: [16]u8 = undefined;
    var writer = PathCollectorWriter.init(gpa, arena.allocator(), &paths, &buf, 10, 256);
    defer writer.deinit();

    try writer.interface.writeAll("/etc/hos");
    try writer.interface.writeAll("ts\x00/etc/new\nline\x00");
    try writer.interface.flush();

    try std.testing.expectEqual(@as(usize, 2), paths.items.len);
    try std.testing.expectEqualStrings("/etc/hosts", paths.items[0]);
    try std.testing.expectEqualStrings("/etc/new\nline", paths.items[1]);
}

test "mapFindError maps common find stderr messages" {
    try std.testing.expectEqual(error.PathNotFound, mapFindError("find: '/nope': No such file or directory\n"));
    try std.testing.expectEqual(error.PermissionDenied, mapFindError("find: '/root': Permission denied\n"));
    try std.testing.expectEqual(error.NotDirectory, mapFindError("find: '/etc/hosts': Not a directory\n"));
    try std.testing.expectEqual(error.DirectoryListingFailed, mapFindError("find: unknown failure\n"));
}
