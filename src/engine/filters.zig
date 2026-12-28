const std = @import("std");

pub const LabelFilter = struct {
    key: []const u8,
    value: ?[]const u8 = null,
};

pub const KeyValues = struct {
    key: []const u8,
    values: []const []const u8,
};

pub const ContainerStatus = enum {
    created,
    restarting,
    running,
    removing,
    paused,
    exited,
    dead,
};

pub const HealthStatus = enum {
    starting,
    healthy,
    unhealthy,
    none,
};

pub const NetworkScope = enum {
    local,
    swarm,
    global,
};

pub const NetworkType = enum {
    custom,
    builtin,
};

pub const EventType = enum {
    container,
    image,
    volume,
    network,
    daemon,
    plugin,
    node,
    service,
    secret,
    config,
    builder,
};

pub const ContainerFilters = struct {
    ids: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    statuses: []const ContainerStatus = &.{},
    healths: []const HealthStatus = &.{},
    ancestors: []const []const u8 = &.{},
    networks: []const []const u8 = &.{},
    volumes: []const []const u8 = &.{},
    exited: []const i32 = &.{},
    is_task: ?bool = null,
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: ContainerFilters) bool {
        return self.ids.len == 0 and
            self.names.len == 0 and
            self.statuses.len == 0 and
            self.healths.len == 0 and
            self.ancestors.len == 0 and
            self.networks.len == 0 and
            self.volumes.len == 0 and
            self.exited.len == 0 and
            self.is_task == null and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: ContainerFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        try builder.addMany("id", self.ids);
        try builder.addMany("name", self.names);
        for (self.statuses) |s| try builder.add("status", @tagName(s));
        for (self.healths) |h| try builder.add("health", @tagName(h));
        try builder.addMany("ancestor", self.ancestors);
        try builder.addMany("network", self.networks);
        try builder.addMany("volume", self.volumes);
        for (self.exited) |code| try builder.addInt("exited", code);
        if (self.is_task) |v| try builder.addBool("is-task", v);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const ContainerPruneFilters = struct {
    until: ?[]const u8 = null,
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: ContainerPruneFilters) bool {
        return self.until == null and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: ContainerPruneFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        if (self.until) |v| try builder.add("until", v);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const ImageFilters = struct {
    dangling: ?bool = null,
    references: []const []const u8 = &.{},
    before: []const []const u8 = &.{},
    since: []const []const u8 = &.{},
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: ImageFilters) bool {
        return self.dangling == null and
            self.references.len == 0 and
            self.before.len == 0 and
            self.since.len == 0 and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: ImageFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        if (self.dangling) |v| try builder.addBool("dangling", v);
        try builder.addMany("reference", self.references);
        try builder.addMany("before", self.before);
        try builder.addMany("since", self.since);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const ImagePruneFilters = struct {
    dangling: ?bool = null,
    until: ?[]const u8 = null,
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: ImagePruneFilters) bool {
        return self.dangling == null and
            self.until == null and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: ImagePruneFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        if (self.dangling) |v| try builder.addBool("dangling", v);
        if (self.until) |v| try builder.add("until", v);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const RegistrySearchFilters = struct {
    is_official: ?bool = null,
    stars: ?u32 = null,
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: RegistrySearchFilters) bool {
        return self.is_official == null and
            self.stars == null and
            self.extra.len == 0;
    }

    pub fn writeJson(self: RegistrySearchFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        if (self.is_official) |v| try builder.addBool("is-official", v);
        if (self.stars) |v| try builder.addInt("stars", v);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const BuildCachePruneFilters = struct {
    until: ?[]const u8 = null,
    ids: []const []const u8 = &.{},
    parents: []const []const u8 = &.{},
    types: []const []const u8 = &.{},
    descriptions: []const []const u8 = &.{},
    inuse: ?bool = null,
    shared: ?bool = null,
    private: ?bool = null,
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: BuildCachePruneFilters) bool {
        return self.until == null and
            self.ids.len == 0 and
            self.parents.len == 0 and
            self.types.len == 0 and
            self.descriptions.len == 0 and
            self.inuse == null and
            self.shared == null and
            self.private == null and
            self.extra.len == 0;
    }

    pub fn writeJson(self: BuildCachePruneFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        if (self.until) |v| try builder.add("until", v);
        try builder.addMany("id", self.ids);
        try builder.addMany("parent", self.parents);
        try builder.addMany("type", self.types);
        try builder.addMany("description", self.descriptions);
        if (self.inuse) |v| try builder.addBool("inuse", v);
        if (self.shared) |v| try builder.addBool("shared", v);
        if (self.private) |v| try builder.addBool("private", v);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const NetworkFilters = struct {
    ids: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    drivers: []const []const u8 = &.{},
    scopes: []const NetworkScope = &.{},
    types: []const NetworkType = &.{},
    dangling: ?bool = null,
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: NetworkFilters) bool {
        return self.ids.len == 0 and
            self.names.len == 0 and
            self.drivers.len == 0 and
            self.scopes.len == 0 and
            self.types.len == 0 and
            self.dangling == null and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: NetworkFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        try builder.addMany("id", self.ids);
        try builder.addMany("name", self.names);
        try builder.addMany("driver", self.drivers);
        for (self.scopes) |s| try builder.add("scope", @tagName(s));
        for (self.types) |t| try builder.add("type", @tagName(t));
        if (self.dangling) |v| try builder.addBool("dangling", v);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const NetworkPruneFilters = struct {
    until: ?[]const u8 = null,
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: NetworkPruneFilters) bool {
        return self.until == null and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: NetworkPruneFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        if (self.until) |v| try builder.add("until", v);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const VolumeFilters = struct {
    names: []const []const u8 = &.{},
    drivers: []const []const u8 = &.{},
    dangling: ?bool = null,
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: VolumeFilters) bool {
        return self.names.len == 0 and
            self.drivers.len == 0 and
            self.dangling == null and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: VolumeFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        try builder.addMany("name", self.names);
        try builder.addMany("driver", self.drivers);
        if (self.dangling) |v| try builder.addBool("dangling", v);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const VolumePruneFilters = struct {
    all: ?bool = null,
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: VolumePruneFilters) bool {
        return self.all == null and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: VolumePruneFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        if (self.all) |v| try builder.addBool("all", v);
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

pub const EventFilters = struct {
    types: []const EventType = &.{},
    events: []const []const u8 = &.{},
    containers: []const []const u8 = &.{},
    images: []const []const u8 = &.{},
    volumes: []const []const u8 = &.{},
    networks: []const []const u8 = &.{},
    daemons: []const []const u8 = &.{},
    scopes: []const NetworkScope = &.{},
    labels: []const LabelFilter = &.{},
    exclude_labels: []const LabelFilter = &.{},
    extra: []const KeyValues = &.{},

    pub fn isEmpty(self: EventFilters) bool {
        return self.types.len == 0 and
            self.events.len == 0 and
            self.containers.len == 0 and
            self.images.len == 0 and
            self.volumes.len == 0 and
            self.networks.len == 0 and
            self.daemons.len == 0 and
            self.scopes.len == 0 and
            self.labels.len == 0 and
            self.exclude_labels.len == 0 and
            self.extra.len == 0;
    }

    pub fn writeJson(self: EventFilters, allocator: std.mem.Allocator, writer: *std.Io.Writer) !void {
        var builder = FilterBuilder.init(allocator);
        defer builder.deinit();

        for (self.types) |t| try builder.add("type", @tagName(t));
        try builder.addMany("event", self.events);
        try builder.addMany("container", self.containers);
        try builder.addMany("image", self.images);
        try builder.addMany("volume", self.volumes);
        try builder.addMany("network", self.networks);
        try builder.addMany("daemon", self.daemons);
        for (self.scopes) |s| try builder.add("scope", @tagName(s));
        try builder.addLabels("label", self.labels);
        try builder.addLabels("label!", self.exclude_labels);
        try builder.addExtras(self.extra);

        try builder.writeJson(writer);
    }
};

/// Dynamic builder for Docker Engine `filters` JSON query strings (`{"key":["val",...]}`).
pub const FilterBuilder = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.StringArrayHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,

    pub fn init(allocator: std.mem.Allocator) FilterBuilder {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *FilterBuilder) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn isEmpty(self: *const FilterBuilder) bool {
        return self.entries.count() == 0;
    }

    pub fn add(self: *FilterBuilder, key: []const u8, value: []const u8) !void {
        if (key.len == 0) return error.InvalidFilterKey;
        const a = self.arena.allocator();
        const owned_key = try a.dupe(u8, key);
        const owned_value = try a.dupe(u8, value);

        const gop = try self.entries.getOrPut(a, owned_key);
        if (!gop.found_existing) {
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.append(a, owned_value);
    }

    pub fn addMany(self: *FilterBuilder, key: []const u8, values: []const []const u8) !void {
        for (values) |value| try self.add(key, value);
    }

    pub fn addBool(self: *FilterBuilder, key: []const u8, value: bool) !void {
        try self.add(key, if (value) "true" else "false");
    }

    pub fn addInt(self: *FilterBuilder, key: []const u8, value: anytype) !void {
        const a = self.arena.allocator();
        const formatted = try a.print("{d}", .{value});
        try self.add(key, formatted);
    }

    pub fn addLabel(self: *FilterBuilder, key: []const u8, value: ?[]const u8) !void {
        if (key.len == 0) return error.InvalidFilterKey;
        const a = self.arena.allocator();
        const formatted = if (value) |v|
            try a.print("{s}={s}", .{ key, v })
        else
            try a.dupe(u8, key);
        try self.add("label", formatted);
    }

    pub fn excludeLabel(self: *FilterBuilder, key: []const u8, value: ?[]const u8) !void {
        if (key.len == 0) return error.InvalidFilterKey;
        const a = self.arena.allocator();
        const formatted = if (value) |v|
            try a.print("{s}={s}", .{ key, v })
        else
            try a.dupe(u8, key);
        try self.add("label!", formatted);
    }

    fn addLabels(self: *FilterBuilder, filter_key: []const u8, labels: []const LabelFilter) !void {
        const a = self.arena.allocator();
        for (labels) |label| {
            if (label.key.len == 0) return error.InvalidFilterKey;
            const formatted = if (label.value) |v|
                try a.print("{s}={s}", .{ label.key, v })
            else
                try a.dupe(u8, label.key);
            try self.add(filter_key, formatted);
        }
    }

    fn addExtras(self: *FilterBuilder, extras: []const KeyValues) !void {
        for (extras) |entry| {
            try self.addMany(entry.key, entry.values);
        }
    }

    pub fn writeJson(self: *const FilterBuilder, writer: *std.Io.Writer) !void {
        var json: std.json.Stringify = .{ .writer = writer };
        try json.beginObject();
        var it = self.entries.iterator();
        while (it.next()) |entry| {
            try json.objectField(entry.key_ptr.*);
            try json.beginArray();
            for (entry.value_ptr.items) |value| {
                try json.write(value);
            }
            try json.endArray();
        }
        try json.endObject();
    }

    pub fn toJsonAlloc(self: *const FilterBuilder, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try self.writeJson(&out.writer);
        return out.toOwnedSlice();
    }
};

pub const ResolvedFilter = union(enum) {
    none,
    borrowed: []const u8,
    owned: []u8,

    pub fn slice(self: ResolvedFilter) ?[]const u8 {
        return switch (self) {
            .none => null,
            .borrowed => |s| s,
            .owned => |s| s,
        };
    }

    pub fn deinit(self: ResolvedFilter, allocator: std.mem.Allocator) void {
        switch (self) {
            .owned => |s| allocator.free(s),
            .none, .borrowed => {},
        }
    }
};

pub fn resolve(
    allocator: std.mem.Allocator,
    raw_json: ?[]const u8,
    typed: anytype,
) !ResolvedFilter {
    if (raw_json != null and typed != null) return error.ConflictingFilters;
    if (raw_json) |raw| return .{ .borrowed = raw };
    if (typed) |value| {
        if (value.isEmpty()) return .none;
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try value.writeJson(allocator, &out.writer);
        return .{ .owned = try out.toOwnedSlice() };
    }
    return .none;
}

test "FilterBuilder encodes keys, booleans, ints, labels, and escapes JSON" {
    const allocator = std.testing.allocator;
    var fb = FilterBuilder.init(allocator);
    defer fb.deinit();

    try fb.addLabel("com.example.env", "prod");
    try fb.addLabel("quoted\"key", "a\\b");
    try fb.excludeLabel("deprecated", null);
    try fb.addBool("dangling", true);
    try fb.addInt("exited", 137);

    const json = try fb.toJsonAlloc(allocator);
    defer allocator.free(json);

    try std.testing.expectEqualStrings(
        "{\"label\":[\"com.example.env=prod\",\"quoted\\\"key=a\\\\b\"],\"label!\":[\"deprecated\"],\"dangling\":[\"true\"],\"exited\":[\"137\"]}",
        json,
    );
}

test "resolve handles typed, raw, empty, and conflicting filters" {
    const allocator = std.testing.allocator;

    const empty = try resolve(allocator, null, @as(?ContainerFilters, .{}));
    defer empty.deinit(allocator);
    try std.testing.expect(empty == .none);

    const raw = try resolve(allocator, "{\"status\":[\"running\"]}", @as(?ContainerFilters, null));
    defer raw.deinit(allocator);
    try std.testing.expectEqualStrings("{\"status\":[\"running\"]}", raw.slice().?);

    try std.testing.expectError(
        error.ConflictingFilters,
        resolve(allocator, "{}", @as(?ContainerFilters, .{ .statuses = &.{.running} })),
    );

    const typed = try resolve(allocator, null, @as(?ContainerFilters, .{
        .statuses = &.{ .running, .paused },
        .healths = &.{.healthy},
        .exited = &.{0},
        .is_task = false,
        .labels = &.{.{ .key = "app", .value = "web" }},
    }));
    defer typed.deinit(allocator);

    try std.testing.expectEqualStrings(
        "{\"status\":[\"running\",\"paused\"],\"health\":[\"healthy\"],\"exited\":[\"0\"],\"is-task\":[\"false\"],\"label\":[\"app=web\"]}",
        typed.slice().?,
    );
}
