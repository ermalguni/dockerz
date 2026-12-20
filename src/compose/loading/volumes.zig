const std = @import("std");
const Yaml = @import("yaml").Yaml;
const model = @import("../model.zig");
const yaml = @import("yaml.zig");

pub fn parseVolumes(
    a: std.mem.Allocator,
    project_name: []const u8,
    value: Yaml.Value,
) ![]const model.Volume {
    const declarations = try yaml.mappingOrEmpty(value);
    if (declarations.count() == 0) return &.{};

    const result = try a.alloc(model.Volume, declarations.count());
    var iterator = declarations.iterator();
    for (result) |*volume| {
        const entry = iterator.next().?;
        const map = try yaml.mappingOrEmpty(entry.value_ptr.*);
        try yaml.checkFields(map, &.{ "external", "name", "driver" });

        const external = if (map.get("external")) |field| try yaml.boolean(field) else false;
        if (map.get("driver")) |field| {
            if (external) return error.InvalidExternalVolume;
            if (!std.mem.eql(u8, try yaml.scalar(field), "local"))
                return error.UnsupportedVolumeDriver;
        }

        const key = try a.dupe(u8, entry.key_ptr.*);
        const name = if (map.get("name")) |field|
            try a.dupe(u8, try yaml.scalar(field))
        else if (external)
            key
        else
            try a.print("{s}_{s}", .{ project_name, key });
        volume.* = .{
            .key = key,
            .engine_name = name,
            .configuration = if (external) .external else .managed,
        };
    }
    return result;
}

pub const MountOptions = struct {
    volumes: []const model.Volume,
    bind_base_dir: ?[]const u8,
};

pub fn parseMounts(
    a: std.mem.Allocator,
    value: Yaml.Value,
    options: MountOptions,
) ![]const model.Mount {
    const entries = value.asList() orelse return error.InvalidServiceVolumes;
    if (entries.len == 0) return &.{};

    const result = try a.alloc(model.Mount, entries.len);
    for (entries, result) |entry, *mount| {
        mount.* = if (entry.asMap()) |map|
            try parseLong(a, map, options)
        else if (entry.asScalar()) |text|
            try parseShort(a, text, options)
        else
            return error.InvalidMount;
    }
    return result;
}

fn parseLong(a: std.mem.Allocator, map: Yaml.Map, options: MountOptions) !model.Mount {
    try yaml.checkFields(map, &.{ "type", "source", "target", "read_only" });
    const kind = try yaml.scalar(map.get("type") orelse return error.InvalidMount);
    const source = try yaml.scalar(map.get("source") orelse return error.InvalidMount);
    const target = try yaml.scalar(map.get("target") orelse return error.InvalidMount);
    const read_only = if (map.get("read_only")) |field| try yaml.boolean(field) else false;
    return .{
        .source = if (std.mem.eql(u8, kind, "volume"))
            .{ .volume_index = try findVolume(options.volumes, source) }
        else if (std.mem.eql(u8, kind, "bind"))
            .{ .bind = try bindSource(a, source, options.bind_base_dir) }
        else
            return error.UnsupportedMountType,
        .target = try mountTarget(a, target),
        .read_only = read_only,
    };
}

fn parseShort(a: std.mem.Allocator, text: []const u8, options: MountOptions) !model.Mount {
    var parts = std.mem.splitScalar(u8, text, ':');
    const source = parts.first();
    const target = parts.next() orelse return error.InvalidMount;
    if (source.len == 0) return error.InvalidMount;
    const read_only = if (parts.next()) |mode| blk: {
        if (parts.next() != null) return error.InvalidMount;
        if (std.mem.eql(u8, mode, "ro")) break :blk true;
        if (std.mem.eql(u8, mode, "rw")) break :blk false;
        return error.InvalidMountMode;
    } else false;
    return .{
        .source = if (isShortBind(source))
            .{ .bind = try bindSource(a, source, options.bind_base_dir) }
        else
            .{ .volume_index = try findVolume(options.volumes, source) },
        .target = try mountTarget(a, target),
        .read_only = read_only,
    };
}

fn isShortBind(source: []const u8) bool {
    return std.fs.path.isAbsolutePosix(source) or
        std.mem.startsWith(u8, source, "./") or std.mem.startsWith(u8, source, "../") or
        std.mem.eql(u8, source, ".") or std.mem.eql(u8, source, "..");
}

fn findVolume(volumes: []const model.Volume, key: []const u8) !usize {
    for (volumes, 0..) |volume, index| {
        if (std.mem.eql(u8, volume.key, key)) return index;
    }
    return error.UnknownVolume;
}

fn bindSource(a: std.mem.Allocator, source: []const u8, base_dir: ?[]const u8) ![]const u8 {
    if (source.len == 0 or std.mem.findAny(u8, source, "\x00\\") != null)
        return error.InvalidBindSource;
    if (std.fs.path.isAbsolutePosix(source)) return a.dupe(u8, source);

    const base = base_dir orelse return error.MissingBindBaseDir;
    if (!model.isAbsoluteMountPath(base)) return error.InvalidBindBaseDir;
    return std.fs.path.resolveAllocPosix(a, &.{ base, source });
}

fn mountTarget(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (!model.isAbsoluteMountPath(path)) return error.InvalidMountTarget;
    const target = try std.fs.path.resolveAllocPosix(a, &.{path});
    if (target.len <= 1) return error.InvalidMountTarget;
    return target;
}
