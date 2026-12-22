const std = @import("std");

pub const Options = struct {
    max_archive_bytes: usize,
    max_entries: usize,
    /// Applies to response headers. Cancel the enclosing std.Io task to stop body reads.
    timeout: std.Io.Timeout = .none,
};

pub const Entry = struct {
    pub const Kind = enum { file, directory, symlink, hardlink, special, unknown };

    name: []const u8,
    kind: Kind,
    size_bytes: ?u64 = null,
};

pub const Listing = struct {
    entries: []const Entry,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Listing) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub fn read(gpa: std.mem.Allocator, source: *std.Io.Reader, options: Options) !Listing {
    var buffer: [512]u8 = undefined;
    var limited = source.limited(.limited(options.max_archive_bytes), &buffer);
    var listing = Listing{ .entries = &.{}, .arena = .init(gpa) };
    errdefer listing.deinit();
    const result = collect(gpa, listing.arena.allocator(), &limited.interface, options.max_entries);
    if (limited.remaining == .nothing) {
        if (source.peekByte()) |_| {
            return error.ResponseTooLarge;
        } else |err| switch (err) {
            error.EndOfStream => {},
            else => return err,
        }
    }
    listing.entries = try result;
    return listing;
}

fn collect(
    gpa: std.mem.Allocator,
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    max_entries: usize,
) ![]const Entry {
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(gpa);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var diagnostics: std.tar.Diagnostics = .{ .allocator = scratch.allocator() };
    var name_buffer: [4096]u8 = undefined;
    var link_buffer: [4096]u8 = undefined;
    var tar: std.tar.Iterator = .init(reader, .{
        .file_name_buffer = &name_buffer,
        .link_name_buffer = &link_buffer,
        .diagnostics = &diagnostics,
    });
    const first = (try tar.next()) orelse return error.NotDirectory;
    if (diagnostics.errors.items.len != 0 or first.kind != .directory) return error.NotDirectory;
    // Docker can emit an empty or slash-only root header when archiving "/".
    const root = if (first.name.len == 0 or std.mem.eql(u8, first.name, "/"))
        ""
    else
        try allocator.dupe(u8, try memberName(first.name));
    if (std.mem.findScalar(u8, root, '/') != null) return error.InvalidArchivePath;

    while (true) {
        const file = try tar.next();
        for (diagnostics.errors.items) |diagnostic| {
            const info = diagnostic.unsupported_file_type;
            const kind: Entry.Kind = switch (info.file_type) {
                .hard_link => .hardlink,
                .character_special, .block_special, .fifo => .special,
                else => return error.TarUnsupportedHeader,
            };
            try append(gpa, allocator, &entries, root, max_entries, info.file_name, kind, null);
        }
        _ = scratch.reset(.free_all);
        diagnostics.errors = .empty;
        const entry = file orelse break;
        try append(gpa, allocator, &entries, root, max_entries, entry.name, switch (entry.kind) {
            .file => .file,
            .directory => .directory,
            .sym_link => .symlink,
        }, if (entry.kind == .file) entry.size else null);
    }
    const end = try reader.takeArray(512);
    if (!std.mem.allEqual(u8, end, 0)) return error.InvalidArchiveEnd;
    _ = try reader.discardRemaining();
    return allocator.dupe(Entry, entries.items);
}

fn memberName(raw: []const u8) ![]const u8 {
    if (std.mem.eql(u8, raw, "./")) return "";
    const name = std.mem.trimEnd(u8, if (std.mem.startsWith(u8, raw, "./")) raw[2..] else raw, "/");
    if (name.len == 0 or std.mem.findScalar(u8, name, 0) != null) return error.InvalidArchivePath;
    if (std.mem.eql(u8, name, ".")) return "";
    var components = std.mem.splitScalar(u8, name, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or
            std.mem.eql(u8, component, "..")) return error.InvalidArchivePath;
    }
    return name;
}

fn append(
    gpa: std.mem.Allocator,
    allocator: std.mem.Allocator,
    entries: *std.ArrayList(Entry),
    root: []const u8,
    max_entries: usize,
    raw_name: []const u8,
    kind: Entry.Kind,
    size_bytes: ?u64,
) !void {
    const name = try memberName(raw_name);
    const child = if (root.len == 0) name else child: {
        if (!std.mem.startsWith(u8, name, root) or name.len <= root.len or
            name[root.len] != '/') return error.InvalidArchivePath;
        break :child name[root.len + 1 ..];
    };
    if (child.len == 0) return error.InvalidArchivePath;
    if (std.mem.findScalar(u8, child, '/') != null) return;
    if (entries.items.len == max_entries) return error.TooManyDirectoryEntries;
    try entries.append(gpa, .{
        .name = try allocator.dupe(u8, child),
        .kind = kind,
        .size_bytes = size_bytes,
    });
}
