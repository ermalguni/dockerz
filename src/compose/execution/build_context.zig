const std = @import("std");
const dockerignore = @import("dockerignore.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub fn pack(allocator: Allocator, io: std.Io, options: struct {
    root: Dir,
    context: []const u8,
    dockerfile: []const u8,
    max_bytes: usize,
}) !std.Io.Writer.Allocating {
    const context = try openUnder(io, options.root, options.context);
    defer context.close(io);
    const dockerfile_dir = try openUnder(
        io,
        context,
        std.fs.path.dirnamePosix(options.dockerfile) orelse ".",
    );
    defer dockerfile_dir.close(io);
    const basename = std.fs.path.basenamePosix(options.dockerfile);
    const info = dockerfile_dir.statFile(io, basename, .{ .follow_symlinks = false }) catch |err|
        return if (err == error.FileNotFound) error.BuildDockerfileNotFound else err;
    if (info.kind != .file) return error.InvalidBuildDockerfile;

    var scratch: std.heap.ArenaAllocator = .init(allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const specific_ignore = try std.mem.concat(arena, u8, &.{ basename, ".dockerignore" });
    const ignore = (try readIgnore(arena, io, dockerfile_dir, specific_ignore)) orelse
        (try readIgnore(arena, io, context, ".dockerignore")) orelse "";
    const rules = try dockerignore.parse(arena, ignore);
    const has_negation = for (rules) |rule| {
        if (rule.negated) break true;
    } else false;

    var output: LimitedOutput = .{ .allocator = allocator, .limit_bytes = options.max_bytes };
    errdefer allocator.free(output.writer.buffer);
    var walker: Walker = .{
        .io = io,
        .dockerfile = options.dockerfile,
        .rules = rules,
        .has_negation = has_negation,
        .tar = .{ .underlying_writer = &output.writer },
    };
    walker.walk(context, 0, 0) catch |err| return output.failure orelse err;
    if (!walker.found_dockerfile) return error.BuildDockerfileNotFound;
    walker.tar.finishPedantically() catch |err| return output.failure orelse err;
    var archive: std.Io.Writer.Allocating = .initOwnedSlice(allocator, output.writer.buffer);
    archive.writer.end = output.writer.end;
    return archive;
}

/// The validated path is opened one component at a time so even an intermediate
/// symlink cannot send content from outside the caller's directory.
fn openUnder(io: std.Io, root: Dir, path: []const u8) !Dir {
    const options: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
    var dir = try root.openDir(io, ".", options);
    errdefer dir.close(io);
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".")) continue;
        const child = try dir.openDir(io, component, options);
        dir.close(io);
        dir = child;
    }
    return dir;
}

fn readIgnore(arena: Allocator, io: std.Io, dir: Dir, name: []const u8) !?[]const u8 {
    const info = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err|
        return if (err == error.FileNotFound) null else err;
    if (info.kind != .file) return error.InvalidDockerignore;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false });
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return @as([]const u8, reader.interface.allocRemaining(arena, .limited(64 * 1024)) catch |err|
        return if (err == error.StreamTooLong) error.DockerignoreTooLarge else err);
}

const Walker = struct {
    io: std.Io,
    dockerfile: []const u8,
    rules: []const dockerignore.Rule,
    has_negation: bool,
    tar: std.tar.Writer,
    path_buffer: [Dir.max_path_bytes]u8 = undefined,
    found_dockerfile: bool = false,

    fn walk(self: *Walker, dir: Dir, parent_len: usize, depth: u8) anyerror!void {
        if (depth == 128) return error.BuildContextTooDeep;
        var entries = dir.iterate();
        while (try entries.next(self.io)) |entry| {
            const start = if (parent_len == 0) 0 else parent_len + 1;
            if (start + entry.name.len > self.path_buffer.len) return error.NameTooLong;
            if (parent_len != 0) self.path_buffer[parent_len] = '/';
            @memcpy(self.path_buffer[start..][0..entry.name.len], entry.name);
            const path = self.path_buffer[0 .. start + entry.name.len];
            const is_dockerfile = std.mem.eql(u8, path, self.dockerfile);
            const excluded = !is_dockerfile and dockerignore.excludes(self.rules, path);
            switch (entry.kind) {
                .directory => {
                    const contains_dockerfile = self.dockerfile.len > path.len and
                        self.dockerfile[path.len] == '/' and
                        std.mem.startsWith(u8, self.dockerfile, path);
                    if (excluded and !self.has_negation and !contains_dockerfile) continue;
                    const child = try dir.openDir(self.io, entry.name, .{
                        .iterate = true,
                        .follow_symlinks = false,
                    });
                    defer child.close(self.io);
                    if (!excluded) {
                        const info = try child.stat(self.io);
                        try self.tar.writeDir(path, .{ .mode = mode(info, 0o755) });
                    }
                    try self.walk(child, path.len, depth + 1);
                },
                .file => {
                    if (excluded) continue;
                    try self.writeFile(dir, entry.name, path);
                    if (is_dockerfile) self.found_dockerfile = true;
                },
                .sym_link => {
                    if (excluded) continue;
                    if (is_dockerfile) return error.InvalidBuildDockerfile;
                    var link: [Dir.max_path_bytes]u8 = undefined;
                    const len = try dir.readLink(self.io, entry.name, &link);
                    try self.tar.writeLink(path, link[0..len], .{ .mode = 0o777 });
                },
                else => if (!excluded) return error.UnsupportedBuildContextEntry,
            }
        }
    }

    fn writeFile(self: *Walker, dir: Dir, name: []const u8, path: []const u8) !void {
        const file = try dir.openFile(self.io, name, .{
            .follow_symlinks = false,
            .allow_directory = false,
        });
        defer file.close(self.io);
        const info = try file.stat(self.io);
        if (info.kind != .file) return error.UnsupportedBuildContextEntry;
        var buffer: [8192]u8 = undefined;
        var reader = file.reader(self.io, &buffer);
        self.tar.writeFileStream(path, info.size, &reader.interface, .{
            .mode = mode(info, 0o644),
        }) catch |err| return if (err == error.ReadFailed) reader.err orelse err else err;
    }
};

fn mode(info: std.Io.File.Stat, fallback: u32) u32 {
    if (comptime @hasDecl(std.Io.File.Permissions, "toMode")) return info.permissions.toMode() & 0o777;
    return fallback;
}

test "Compose build context prefers Dockerfile-specific ignore rules" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "Devfile", .data = "FROM scratch\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".dockerignore", .data = "visible.txt\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Devfile.dockerignore", .data = "hidden.txt\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "visible.txt", .data = "visible" });
    try tmp.dir.writeFile(io, .{ .sub_path = "hidden.txt", .data = "hidden" });
    var archive = try pack(allocator, io, .{
        .root = tmp.dir,
        .context = ".",
        .dockerfile = "Devfile",
        .max_bytes = 8192,
    });
    defer archive.deinit();
    var reader: std.Io.Reader = .fixed(archive.written());
    var name_buffer: [512]u8 = undefined;
    var link_buffer: [512]u8 = undefined;
    var entries: std.tar.Iterator = .init(&reader, .{
        .file_name_buffer = &name_buffer,
        .link_name_buffer = &link_buffer,
    });
    var found = false;
    while (try entries.next()) |entry| {
        try std.testing.expect(!std.mem.eql(u8, entry.name, "hidden.txt"));
        if (std.mem.eql(u8, entry.name, "visible.txt")) found = true;
    }
    try std.testing.expect(found);
}

test "Compose build context refuses a symlinked Dockerfile" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "target", .data = "FROM scratch\n" });
    try tmp.dir.symLink(io, "target", "Dockerfile", .{});
    try std.testing.expectError(error.InvalidBuildDockerfile, pack(std.testing.allocator, io, .{
        .root = tmp.dir,
        .context = ".",
        .dockerfile = "Dockerfile",
        .max_bytes = 8192,
    }));
}

const LimitedOutput = struct {
    allocator: Allocator,
    limit_bytes: usize,
    failure: ?anyerror = null,
    writer: std.Io.Writer = .{
        .buffer = &.{},
        .vtable = &.{ .drain = drain, .rebase = rebase, .flush = std.Io.Writer.noopFlush },
    },

    fn drain(writer: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        try rebase(writer, 0, std.Io.Writer.countSplat(data, splat));
        return writer.writeSplat(data, splat);
    }

    fn rebase(writer: *std.Io.Writer, _: usize, minimum_unused: usize) std.Io.Writer.Error!void {
        const self: *LimitedOutput = @fieldParentPtr("writer", writer);
        const used = writer.end;
        if (minimum_unused > self.limit_bytes - used) {
            self.failure = error.BuildContextTooLarge;
            return error.WriteFailed;
        }
        const capacity = @min(self.limit_bytes, @max(used + minimum_unused, used +| (used / 2 + 4096)));
        writer.buffer = self.allocator.realloc(writer.buffer, capacity) catch |err| {
            self.failure = err;
            return error.WriteFailed;
        };
    }
};
