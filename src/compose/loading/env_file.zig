const std = @import("std");
const Yaml = @import("yaml").Yaml;
const model = @import("../model.zig");
const interpolation = @import("interpolation.zig");
const yaml = @import("yaml.zig");

pub const Options = struct {
    io: std.Io,
    /// Borrowed for load(). Relative paths resolve from this directory; it is not a sandbox.
    dir: std.Io.Dir,
    max_file_bytes: usize = 1024 * 1024,
};

const Allocator = std.mem.Allocator;
const Bindings = std.StringArrayHashMapUnmanaged(?[]const u8);
const horizontal_space = " \t";
const Format = enum { dotenv, raw };

const File = struct {
    path: []const u8,
    required: bool = true,
    format: Format = .dotenv,
};

const Lookup = struct {
    variables: []const interpolation.Variable,
    files: *Bindings,
    explicit: *const Bindings,
    pub const missing_as_empty = true;

    pub fn get(self: Lookup, name: []const u8) ?[]const u8 {
        if (interpolation.lookup(self.variables, name)) |value| return value;
        if (self.files.get(name)) |value| return value;
        return self.explicit.get(name) orelse null;
    }
};

/// Resolve files in declaration order, then overlay the explicitly declared environment.
/// Temporary data borrows from the file contents until only the merged bindings are copied.
pub fn resolve(
    allocator: Allocator,
    scratch: Allocator,
    declaration: Yaml.Value,
    explicit: []const model.EnvironmentEntry,
    variables: []const interpolation.Variable,
    options: ?Options,
) ![]model.EnvironmentEntry {
    var inline_values: Bindings = .empty;
    try inline_values.ensureTotalCapacity(scratch, explicit.len);
    for (explicit) |entry| {
        const binding = inline_values.getOrPutAssumeCapacity(entry.name);
        if (binding.found_existing) return error.DuplicateEnvironment;
        binding.value_ptr.* = entry.value;
    }

    var values: Bindings = .empty;
    const lookup: Lookup = .{ .variables = variables, .files = &values, .explicit = &inline_values };
    if (declaration.asScalar()) |path| {
        try loadFile(scratch, .{ .path = path }, options, lookup);
    } else if (declaration.asList()) |list| {
        for (list) |entry| try loadFile(scratch, try parseFile(entry), options, lookup);
    } else return error.InvalidEnvFileDeclaration;

    for (inline_values.keys(), inline_values.values()) |name, value| {
        try values.put(scratch, name, value);
    }
    if (values.count() == 0) return &.{};

    const result = try allocator.alloc(model.EnvironmentEntry, values.count());
    for (values.keys(), values.values(), result) |name, value, *entry| {
        entry.* = .{
            .name = try allocator.dupe(u8, name),
            .value = if (value) |text| try allocator.dupe(u8, text) else null,
        };
    }
    return result;
}

fn parseFile(value: Yaml.Value) !File {
    if (value.asScalar()) |path| return .{ .path = path };
    const map = value.asMap() orelse return error.InvalidEnvFileDeclaration;
    try yaml.checkFields(map, &.{ "path", "required", "format" });
    const path = map.get("path") orelse return error.InvalidEnvFilePath;
    return .{
        .path = path.asScalar() orelse return error.InvalidEnvFilePath,
        .required = if (map.get("required")) |required| try yaml.boolean(required) else true,
        .format = if (map.get("format")) |format| format: {
            if (std.mem.eql(u8, try yaml.scalar(format), "raw")) break :format .raw;
            return error.UnsupportedEnvFileFormat;
        } else .dotenv,
    };
}

fn loadFile(
    scratch: Allocator,
    file: File,
    options: ?Options,
    lookup: Lookup,
) !void {
    if (file.path.len == 0 or std.mem.findScalar(u8, file.path, 0) != null) {
        return error.InvalidEnvFilePath;
    }
    const settings = options orelse return error.MissingEnvFileOptions;
    const bytes = settings.dir.readFileAlloc(
        settings.io,
        file.path,
        scratch,
        .limited(settings.max_file_bytes +| 1),
    ) catch |err| switch (err) {
        error.FileNotFound => if (file.required) return err else return,
        error.StreamTooLong => return error.EnvFileTooLarge,
        else => return err,
    };
    if (std.mem.findScalar(u8, bytes, 0) != null) return error.InvalidEnvFile;
    try parse(scratch, bytes, file.format, lookup);
}

fn parse(
    scratch: Allocator,
    bytes: []const u8,
    format: Format,
    lookup: Lookup,
) !void {
    var remaining = if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes;
    var expansion_budget: usize = 8 * 1024 * 1024;
    while (remaining.len != 0) {
        const source = std.mem.trimStart(u8, remaining, horizontal_space);
        const end = std.mem.findScalar(u8, source, '\n') orelse source.len;
        var line = withoutCarriageReturn(source[0..end]);
        remaining = afterLine(source, end);
        if (line.len == 0 or line[0] == '#') continue;
        if (format == .dotenv and std.mem.startsWith(u8, line, "export") and
            line.len > "export".len and isHorizontalSpace(line["export".len]))
        {
            line = std.mem.trimStart(u8, line["export".len..], horizontal_space);
        }

        const separator = std.mem.findAny(u8, line, if (format == .raw) "=" else "=:");
        const key = std.mem.trimEnd(u8, line[0 .. separator orelse line.len], horizontal_space);
        if (key.len == 0) return error.InvalidEnvFileName;
        for (key) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "_.-[]", byte) == null) {
                return error.InvalidEnvFileName;
            }
        }
        const split = separator orelse {
            try lookup.files.put(scratch, key, null);
            continue;
        };

        const raw = line[split + 1 ..];
        if (format == .raw) {
            try lookup.files.put(scratch, key, raw);
            continue;
        }

        var value = std.mem.trimStart(u8, raw, horizontal_space);
        var expand = true;
        if (value.len != 0 and (value[0] == '\'' or value[0] == '"')) {
            const quote = value[0];
            const start = value.ptr - source.ptr;
            const quoted = try parseQuoted(scratch, source[start..], quote);
            value = quoted.value;
            expand = quote == '"';
            const tail = source[start + quoted.consumed ..];
            const tail_end = std.mem.findScalar(u8, tail, '\n') orelse tail.len;
            const comment = std.mem.trim(
                u8,
                withoutCarriageReturn(tail[0..tail_end]),
                horizontal_space,
            );
            if (comment.len != 0 and comment[0] != '#') return error.InvalidEnvFileTrailingText;
            remaining = afterLine(tail, tail_end);
        } else {
            value = unquoted(value, value.len != raw.len);
        }
        if (expand and std.mem.findScalar(u8, value, '$') != null) {
            value = try interpolation.expandWithLookup(scratch, value, lookup, null);
            if (value.len > expansion_budget) return error.EnvFileExpansionTooLarge;
            expansion_budget -= value.len;
        }
        try lookup.files.put(scratch, key, value);
    }
}

fn withoutCarriageReturn(line: []const u8) []const u8 {
    return if (line.len != 0 and line[line.len - 1] == '\r') line[0 .. line.len - 1] else line;
}

fn afterLine(source: []const u8, end: usize) []const u8 {
    return if (end < source.len) source[end + 1 ..] else &.{};
}

fn isHorizontalSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t';
}

fn unquoted(value: []const u8, leading_space: bool) []const u8 {
    var previous_is_space = leading_space;
    for (value, 0..) |byte, index| {
        if (byte == '#' and previous_is_space) {
            return std.mem.trimEnd(u8, value[0..index], horizontal_space);
        }
        previous_is_space = isHorizontalSpace(byte);
    }
    return std.mem.trimEnd(u8, value, horizontal_space);
}

fn parseQuoted(
    scratch: Allocator,
    source: []const u8,
    quote: u8,
) !struct { value: []const u8, consumed: usize } {
    var start: usize = 1;
    var index: usize = 1;
    var output: std.ArrayList(u8) = .empty;
    while (index < source.len) : (index += 1) {
        const byte = source[index];
        if (byte == quote) {
            if (start == 1) return .{ .value = source[1..index], .consumed = index + 1 };
            try output.appendSlice(scratch, source[start..index]);
            return .{ .value = output.items, .consumed = index + 1 };
        }
        if (index + 1 == source.len) continue;
        const next = source[index + 1];
        const replacement: []const u8 = if (byte == '\r' and next == '\n') "\n" else if (byte == '\\')
            if (next == quote) source[index + 1 ..][0..1] else if (quote == '"') switch (next) {
                'a' => "\x07",
                'b' => "\x08",
                'f' => "\x0c",
                'n' => "\n",
                'r' => "\r",
                't' => "\t",
                'v' => "\x0b",
                '\\' => "\\",
                '$' => "$$", // Keep an escaped dollar literal through interpolation.
                else => continue,
            } else if (next == '\\') {
                index += 1;
                continue;
            } else continue
        else
            continue;
        try output.appendSlice(scratch, source[start..index]);
        try output.appendSlice(scratch, replacement);
        index += 1;
        start = index + 1;
    }
    return error.UnclosedEnvFileQuote;
}
