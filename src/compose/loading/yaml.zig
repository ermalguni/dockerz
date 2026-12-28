const std = @import("std");
const Yaml = @import("yaml").Yaml;
const interpolation = @import("interpolation.zig");

const Scope = enum {
    project,
    services,
    service,
    resources,
    resource,
    attachments,
    attachment,
    entries,
    entry,
    plain,

    fn extensions(self: Scope) bool {
        return switch (self) {
            .project, .service, .resource, .attachment, .entry => true,
            else => false,
        };
    }

    fn child(self: Scope, key: []const u8) Scope {
        return switch (self) {
            .project => if (std.mem.eql(u8, key, "services")) .services else if (std.mem.eql(u8, key, "networks") or std.mem.eql(u8, key, "volumes")) .resources else .plain,
            .services => .service,
            .resources => .resource,
            .service => if (std.mem.eql(u8, key, "networks") or
                std.mem.eql(u8, key, "depends_on"))
                .attachments
            else if (std.mem.eql(u8, key, "ports") or std.mem.eql(u8, key, "volumes") or
                std.mem.eql(u8, key, "env_file"))
                .entries
            else if (std.mem.eql(u8, key, "healthcheck"))
                .entry
            else
                .plain,
            .attachments => .attachment,
            else => .plain,
        };
    }
};

pub fn interpolate(
    allocator: std.mem.Allocator,
    root: *Yaml.Value,
    options: @import("root.zig").InterpolationOptions,
) !void {
    if (options.diagnostic) |diagnostic| {
        diagnostic.len = 0;
        diagnostic.field_len = 0;
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    for (options.variables) |variable| {
        if ((try seen.getOrPut(allocator, variable.name)).found_existing) {
            return error.DuplicateInterpolationVariable;
        }
    }

    var walk: InterpolationWalk = .{
        .allocator = allocator,
        .variables = options.variables,
        .diagnostic = options.diagnostic,
    };
    try walk.visit(root, .project, 0, 0);
}

const InterpolationWalk = struct {
    allocator: std.mem.Allocator,
    variables: []const interpolation.Variable,
    diagnostic: ?*interpolation.Diagnostic,
    remaining_bytes: usize = 8 * 1024 * 1024,
    path: [1024]u8 = undefined,

    fn recordPath(self: *InterpolationWalk, length: usize) void {
        const diagnostic = self.diagnostic orelse return;
        @memcpy(diagnostic.field_buffer[0..length], self.path[0..length]);
        diagnostic.field_len = length;
    }

    fn extendPath(self: *InterpolationWalk, length: usize, comptime format: []const u8, args: anytype) usize {
        if (self.diagnostic == null) return 0;
        const segment = std.fmt.bufPrint(self.path[length..], format, args) catch return length;
        return length + segment.len;
    }

    fn visit(self: *InterpolationWalk, value: *Yaml.Value, scope: Scope, depth: usize, path_len: usize) anyerror!void {
        if (depth > 64) {
            self.recordPath(path_len);
            return error.InterpolationTooDeep;
        }
        switch (value.*) {
            .map => |*map| for (map.keys(), map.values()) |key, *child| {
                if (scope.extensions() and std.mem.startsWith(u8, key, "x-")) continue;
                const length = self.extendPath(path_len, "{s}{s}", .{ if (path_len == 0) "" else ".", key });
                try self.visit(child, scope.child(key), depth + 1, length);
            },
            .list => |list| for (list, 0..) |*child, index| {
                const length = self.extendPath(path_len, "[{d}]", .{index});
                try self.visit(child, if (scope == .entries) .entry else .plain, depth + 1, length);
            },
            .scalar => |text| {
                if (std.mem.indexOfScalar(u8, text, '$') == null) return;
                const expanded = interpolation.expand(self.allocator, text, self.variables, self.diagnostic) catch |err| {
                    self.recordPath(path_len);
                    return err;
                };
                errdefer self.allocator.free(expanded);
                if (expanded.len > self.remaining_bytes) {
                    self.recordPath(path_len);
                    return error.InterpolationTooLarge;
                }
                self.remaining_bytes -= expanded.len;
                self.allocator.free(text);
                value.* = .{ .scalar = expanded };
            },
            .null, .boolean => {},
        }
    }
};

pub fn scalar(value: Yaml.Value) ![]const u8 {
    return value.asScalar() orelse return error.ExpectedScalar;
}

pub fn mappingOrEmpty(value: Yaml.Value) !Yaml.Map {
    if (value == .null) return .{};

    return value.asMap() orelse error.ExpectedMapping;
}

pub fn boolean(value: Yaml.Value) !bool {
    const text_value = try scalar(value);

    if (std.ascii.eqlIgnoreCase(text_value, "true")) return true;
    if (std.ascii.eqlIgnoreCase(text_value, "false")) return false;

    return error.ExpectedBoolean;
}

pub fn parseStrings(
    allocator: std.mem.Allocator,
    value: Yaml.Value,
) ![]const []const u8 {
    const list = value.asList() orelse return error.ExpectedList;
    const result = try allocator.alloc([]u8, list.len);

    for (list, 0..) |item, index| {
        result[index] = try allocator.dupe(
            u8,
            try scalar(item),
        );
    }

    return result;
}

pub fn checkFields(
    map: Yaml.Map,
    allowed: []const []const u8,
) !void {
    var iterator = map.iterator();

    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;

        if (std.mem.startsWith(u8, key, "x-")) continue;

        for (allowed) |field| {
            if (std.mem.eql(u8, key, field)) break;
        } else {
            return error.UnsupportedComposeField;
        }
    }
}
