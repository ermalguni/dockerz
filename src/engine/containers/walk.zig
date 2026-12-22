const std = @import("std");
const directory = @import("directory.zig");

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

/// Collects NUL-delimited `<type>\t<size>\t<path_or_name>\0` records emitted by `listDirectoryExec`.
pub const EntryCollectorWriter = struct {
    interface: std.Io.Writer,
    pending: std.ArrayList(u8) = .empty,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    entries: *std.ArrayList(directory.Entry),
    max_entries: usize,
    max_path_bytes: usize,
    collect_err: ?anyerror = null,

    const record_prefix_slack = 32;

    pub fn init(
        gpa: std.mem.Allocator,
        arena: std.mem.Allocator,
        entries: *std.ArrayList(directory.Entry),
        buffer: []u8,
        max_entries: usize,
        max_path_bytes: usize,
    ) EntryCollectorWriter {
        return .{
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
            .gpa = gpa,
            .arena = arena,
            .entries = entries,
            .max_entries = max_entries,
            .max_path_bytes = max_path_bytes,
        };
    }

    pub fn deinit(self: *EntryCollectorWriter) void {
        self.pending.deinit(self.gpa);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *EntryCollectorWriter = @fieldParentPtr("interface", w);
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

    fn feed(self: *EntryCollectorWriter, bytes: []const u8) !void {
        const max_record_bytes = self.max_path_bytes + record_prefix_slack;
        var rest = bytes;
        while (std.mem.findScalar(u8, rest, 0)) |nul_index| {
            const chunk = rest[0..nul_index];
            if (self.pending.items.len == 0) {
                try self.appendRecord(chunk);
            } else {
                if (self.pending.items.len + chunk.len > max_record_bytes) return error.PathTooLong;
                try self.pending.appendSlice(self.gpa, chunk);
                try self.appendRecord(self.pending.items);
                self.pending.clearRetainingCapacity();
            }
            rest = rest[nul_index + 1 ..];
        }

        if (rest.len > 0) {
            if (self.pending.items.len + rest.len > max_record_bytes) return error.PathTooLong;
            try self.pending.appendSlice(self.gpa, rest);
        }
    }

    fn appendRecord(self: *EntryCollectorWriter, record: []const u8) !void {
        if (self.entries.items.len >= self.max_entries) return error.TooManyDirectoryEntries;

        const tab1 = std.mem.findScalar(u8, record, '\t') orelse return error.InvalidDirectoryEntry;
        const after_tab1 = record[tab1 + 1 ..];
        const rel_tab2 = std.mem.findScalar(u8, after_tab1, '\t') orelse return error.InvalidDirectoryEntry;
        const tab2 = tab1 + 1 + rel_tab2;

        const kind_str = record[0..tab1];
        const size_str = record[tab1 + 1 .. tab2];
        const raw_path = record[tab2 + 1 ..];

        const trimmed = std.mem.trimEnd(u8, raw_path, "/");
        const name = if (std.mem.findScalarLast(u8, trimmed, '/')) |slash|
            trimmed[slash + 1 ..]
        else
            trimmed;
        if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
            return error.InvalidDirectoryEntry;
        if (name.len > self.max_path_bytes) return error.PathTooLong;

        const kind: directory.Entry.Kind = if (kind_str.len == 1) switch (kind_str[0]) {
            'f' => .file,
            'd' => .directory,
            'l' => .symlink,
            's' => .special,
            'u' => .unknown,
            else => .unknown,
        } else .unknown;

        const size_bytes: ?u64 = if (size_str.len == 0)
            null
        else
            std.fmt.parseInt(u64, size_str, 10) catch null;

        try self.entries.append(self.gpa, .{
            .name = try self.arena.dupe(u8, name),
            .kind = kind,
            .size_bytes = size_bytes,
        });
    }
};

/// Captures up to `buffer.len` bytes and silently discards overflow so noisy stderr never fails exec.
pub const BoundedWriter = struct {
    interface: std.Io.Writer,
    storage: []u8,
    len: usize = 0,

    pub fn init(storage: []u8, io_buffer: []u8) BoundedWriter {
        return .{
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = io_buffer,
            },
            .storage = storage,
        };
    }

    pub fn buffered(self: *BoundedWriter) []const u8 {
        self.flushRemaining();
        return self.storage[0..self.len];
    }

    fn flushRemaining(self: *BoundedWriter) void {
        self.append(self.interface.buffered());
        self.interface.end = 0;
    }

    fn append(self: *BoundedWriter, bytes: []const u8) void {
        const room = self.storage.len - self.len;
        const n = @min(room, bytes.len);
        if (n > 0) {
            @memcpy(self.storage[self.len .. self.len + n], bytes[0..n]);
            self.len += n;
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *BoundedWriter = @fieldParentPtr("interface", w);
        self.append(w.buffered());
        w.end = 0;

        var written: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            self.append(slice);
            written += slice.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            self.append(pattern);
            written += pattern.len;
        }
        return written;
    }
};

pub fn mapFindError(stderr: []const u8) anyerror {
    if (std.mem.find(u8, stderr, "No such file or directory") != null) return error.PathNotFound;
    if (std.mem.find(u8, stderr, "Not a directory") != null) return error.NotDirectory;
    if (std.mem.find(u8, stderr, "Permission denied") != null) return error.PermissionDenied;
    if (std.mem.find(u8, stderr, "not found") != null) return error.FindNotInstalled;
    return error.DirectoryListingFailed;
}

pub fn mapExecError(exit_code: i64, stderr: []const u8) anyerror {
    if (exit_code == 126 or exit_code == 127) return error.ShellNotInstalled;
    if (std.mem.find(u8, stderr, "OCI runtime") != null) return error.ShellNotInstalled;
    if (std.mem.find(u8, stderr, "No such file or directory") != null) return error.PathNotFound;
    if (std.mem.find(u8, stderr, "Not a directory") != null) return error.NotDirectory;
    if (std.mem.find(u8, stderr, "Permission denied") != null) return error.PermissionDenied;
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

test "EntryCollectorWriter parses typed records across chunks including weird filenames" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var entries: std.ArrayList(directory.Entry) = .empty;
    defer entries.deinit(gpa);

    var buf: [16]u8 = undefined;
    var writer = EntryCollectorWriter.init(gpa, arena.allocator(), &entries, &buf, 10, 256);
    defer writer.deinit();

    try writer.interface.writeAll("f\t42\t/etc/hos");
    try writer.interface.writeAll("ts\x00d\t\t/etc/sub\x00l\t\tlink\x00s\t\tfifo\x00");
    try writer.interface.writeAll("x\t\tweird\tname\n'\x00");
    try writer.interface.flush();

    try std.testing.expectEqual(@as(usize, 5), entries.items.len);

    try std.testing.expectEqualStrings("hosts", entries.items[0].name);
    try std.testing.expectEqual(directory.Entry.Kind.file, entries.items[0].kind);
    try std.testing.expectEqual(@as(?u64, 42), entries.items[0].size_bytes);

    try std.testing.expectEqualStrings("sub", entries.items[1].name);
    try std.testing.expectEqual(directory.Entry.Kind.directory, entries.items[1].kind);
    try std.testing.expectEqual(@as(?u64, null), entries.items[1].size_bytes);

    try std.testing.expectEqualStrings("link", entries.items[2].name);
    try std.testing.expectEqual(directory.Entry.Kind.symlink, entries.items[2].kind);

    try std.testing.expectEqualStrings("fifo", entries.items[3].name);
    try std.testing.expectEqual(directory.Entry.Kind.special, entries.items[3].kind);

    try std.testing.expectEqualStrings("weird\tname\n'", entries.items[4].name);
    try std.testing.expectEqual(directory.Entry.Kind.unknown, entries.items[4].kind);
}

test "EntryCollectorWriter enforces max_entries and rejects malformed records" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var entries: std.ArrayList(directory.Entry) = .empty;
    defer entries.deinit(gpa);

    var buf: [64]u8 = undefined;
    var writer = EntryCollectorWriter.init(gpa, arena.allocator(), &entries, &buf, 1, 256);
    defer writer.deinit();

    try writer.interface.writeAll("f\t1\ta\x00");
    try writer.interface.flush();
    try writer.interface.writeAll("f\t2\tb\x00");
    try std.testing.expectError(error.WriteFailed, writer.interface.flush());
    try std.testing.expectEqual(@as(?anyerror, error.TooManyDirectoryEntries), writer.collect_err);

    entries.clearRetainingCapacity();
    var writer2 = EntryCollectorWriter.init(gpa, arena.allocator(), &entries, &buf, 10, 256);
    defer writer2.deinit();
    try writer2.interface.writeAll("badrecord\x00");
    try std.testing.expectError(error.WriteFailed, writer2.interface.flush());
    try std.testing.expectEqual(@as(?anyerror, error.InvalidDirectoryEntry), writer2.collect_err);
}

test "BoundedWriter caps stored stderr and discards overflow" {
    var storage: [5]u8 = undefined;
    var io_buf: [4]u8 = undefined;
    var writer = BoundedWriter.init(&storage, &io_buf);
    try writer.interface.writeAll("abcdefghi");
    try writer.interface.flush();
    try std.testing.expectEqualStrings("abcde", writer.buffered());
}

test "mapFindError and mapExecError map common stderr messages" {
    try std.testing.expectEqual(error.PathNotFound, mapFindError("find: '/nope': No such file or directory\n"));
    try std.testing.expectEqual(error.PermissionDenied, mapFindError("find: '/root': Permission denied\n"));
    try std.testing.expectEqual(error.NotDirectory, mapFindError("find: '/etc/hosts': Not a directory\n"));
    try std.testing.expectEqual(error.DirectoryListingFailed, mapFindError("find: unknown failure\n"));

    try std.testing.expectEqual(error.ShellNotInstalled, mapExecError(127, "not found\n"));
    try std.testing.expectEqual(error.ShellNotInstalled, mapExecError(126, "OCI runtime exec failed\n"));
    try std.testing.expectEqual(error.PathNotFound, mapExecError(1, "sh: /nope: No such file or directory\n"));
    try std.testing.expectEqual(error.NotDirectory, mapExecError(1, "sh: /etc/hosts: Not a directory\n"));
    try std.testing.expectEqual(error.PermissionDenied, mapExecError(1, "sh: /root: Permission denied\n"));
}
