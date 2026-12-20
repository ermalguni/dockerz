const std = @import("std");
const Variable = @import("loading/root.zig").Variable;

pub const ParsedDotEnv = struct {
    arena: std.heap.ArenaAllocator,
    variables: []const Variable,

    pub fn deinit(self: *ParsedDotEnv) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const DotEnvDiagnostic = struct {
    /// One-based line number, or null when the error is not tied to a line.
    line: ?usize = null,
};

pub const DotEnvOptions = struct {
    diagnostic: ?*DotEnvDiagnostic = null,
};

/// Parses literal assignments from memory. The result owns all names and values.
pub fn parseDotEnv(
    gpa: std.mem.Allocator,
    source: []const u8,
    options: DotEnvOptions,
) !ParsedDotEnv {
    if (options.diagnostic) |diagnostic| diagnostic.line = null;

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();
    var entries: std.ArrayList(Variable) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);

    var remaining = source;
    var line_number: usize = 0;
    while (remaining.len != 0) {
        line_number += 1;
        const newline = std.mem.findScalar(u8, remaining, '\n');
        const line = if (newline) |end|
            remaining[0..if (end > 0 and remaining[end - 1] == '\r') end - 1 else end]
        else
            remaining;
        remaining = if (newline) |end| remaining[end + 1 ..] else &.{};

        const entry = (parseLine(line) catch |err| {
            if (options.diagnostic) |diagnostic| diagnostic.line = line_number;
            return err;
        }) orelse continue;
        if ((try seen.getOrPut(gpa, entry.name)).found_existing) {
            if (options.diagnostic) |diagnostic| diagnostic.line = line_number;
            return error.DuplicateDotEnvName;
        }

        try entries.append(allocator, .{
            .name = try allocator.dupe(u8, entry.name),
            .value = try allocator.dupe(u8, entry.value),
        });
    }

    return .{ .arena = arena, .variables = entries.items };
}

fn nameStart(byte: u8) bool {
    return std.ascii.isAlphabetic(byte) or byte == '_';
}

const horizontal_space = " \t";

/// Parses one line without its LF or CRLF terminator. Returned slices borrow the line.
fn parseLine(line: []const u8) !?Variable {
    if (std.mem.findAny(u8, line, "\x00\r\n") != null) return error.InvalidDotEnvLine;
    const trimmed = std.mem.trimStart(u8, line, horizontal_space);
    if (trimmed.len == 0 or trimmed[0] == '#') return null;

    const separator = std.mem.findScalar(u8, trimmed, '=') orelse
        return error.ExpectedDotEnvAssignment;
    const name = std.mem.trimEnd(u8, trimmed[0..separator], horizontal_space);
    if (name.len == 0 or !nameStart(name[0])) return error.InvalidDotEnvName;
    for (name[1..]) |byte| {
        if (!nameStart(byte) and !std.ascii.isDigit(byte)) return error.InvalidDotEnvName;
    }

    return .{ .name = name, .value = try parseValue(trimmed[separator + 1 ..]) };
}

fn parseValue(raw: []const u8) ![]const u8 {
    const value = std.mem.trimStart(u8, raw, horizontal_space);
    if (value.len == 0) return value;

    if (value[0] == '\'' or value[0] == '"') {
        const closing = 1 + (std.mem.findScalar(u8, value[1..], value[0]) orelse
            return error.UnclosedDotEnvQuote);
        const tail = value[closing + 1 ..];
        const trimmed_tail = std.mem.trimStart(u8, tail, horizontal_space);
        if (trimmed_tail.len != 0 and
            (tail.len == trimmed_tail.len or trimmed_tail[0] != '#'))
        {
            return error.UnexpectedDotEnvTrailingText;
        }
        return value[1..closing];
    }

    var previous_is_space = raw.len != value.len;
    for (value, 0..) |byte, index| {
        if (byte == '#' and previous_is_space) {
            return std.mem.trimEnd(u8, value[0..index], horizontal_space);
        }
        previous_is_space = byte == ' ' or byte == '\t';
    }
    return std.mem.trimEnd(u8, value, horizontal_space);
}

test "Compose dotenv parses mixed line endings and owns entries" {
    const allocator = std.testing.allocator;
    const source = try allocator.dupe(u8, "# header\r\n\r\nTAG=stable\r\nEMPTY=\nTOKEN=${TAG}");
    defer allocator.free(source);
    var parsed = try parseDotEnv(allocator, source, .{});
    defer parsed.deinit();
    @memset(source, 0);

    const expected: []const Variable = &.{
        .{ .name = "TAG", .value = "stable" },
        .{ .name = "EMPTY", .value = "" },
        .{ .name = "TOKEN", .value = "${TAG}" },
    };
    try std.testing.expectEqual(expected.len, parsed.variables.len);
    for (expected, parsed.variables) |want, got| {
        try std.testing.expectEqualStrings(want.name, got.name);
        try std.testing.expectEqualStrings(want.value, got.value);
    }
}

test "Compose dotenv reports duplicate and malformed line numbers" {
    const allocator = std.testing.allocator;
    var diagnostic: DotEnvDiagnostic = .{};
    const options: DotEnvOptions = .{ .diagnostic = &diagnostic };
    try std.testing.expectError(error.DuplicateDotEnvName, parseDotEnv(
        allocator,
        "TAG=first\r\n# comment\n\r\nTAG=second\n",
        options,
    ));
    try std.testing.expectEqual(@as(?usize, 4), diagnostic.line);
    try std.testing.expectError(error.InvalidDotEnvLine, parseDotEnv(
        allocator,
        "TAG=first\r\nBROKEN=value\r",
        options,
    ));
    try std.testing.expectEqual(@as(?usize, 2), diagnostic.line);
    var parsed = try parseDotEnv(allocator, "", options);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(?usize, null), diagnostic.line);
    try std.testing.expectEqual(@as(usize, 0), parsed.variables.len);
}

test "Compose dotenv literal line grammar" {
    const cases = [_]struct { line: []const u8, name: []const u8, value: []const u8 }{
        .{ .line = " TAG = stable \t", .name = "TAG", .value = "stable" },
        .{ .line = "EMPTY=", .name = "EMPTY", .value = "" },
        .{ .line = "EMPTY= # comment", .name = "EMPTY", .value = "" },
        .{ .line = "TOKEN=abc$123==", .name = "TOKEN", .value = "abc$123==" },
        .{ .line = "VALUE=a#b", .name = "VALUE", .value = "a#b" },
        .{ .line = "VALUE=a # b", .name = "VALUE", .value = "a" },
        .{ .line = "VALUE=#b", .name = "VALUE", .value = "#b" },
        .{ .line = "VALUE=\"  a # b  \" # note", .name = "VALUE", .value = "  a # b  " },
        .{ .line = "VALUE='${TAG}\\n'", .name = "VALUE", .value = "${TAG}\\n" },
    };
    for (cases) |case| {
        const entry = (try parseLine(case.line)).?;
        try std.testing.expectEqualStrings(case.name, entry.name);
        try std.testing.expectEqualStrings(case.value, entry.value);
    }
    try std.testing.expectEqual(null, try parseLine(" \t"));
    try std.testing.expectEqual(null, try parseLine(" # note"));
}

test "Compose dotenv rejects malformed literal lines" {
    try std.testing.expectError(error.ExpectedDotEnvAssignment, parseLine("EMPTY"));
    try std.testing.expectError(error.InvalidDotEnvName, parseLine("1TAG=value"));
    try std.testing.expectError(error.UnclosedDotEnvQuote, parseLine("TAG='value"));
    try std.testing.expectError(error.UnexpectedDotEnvTrailingText, parseLine("TAG='value' more"));
    try std.testing.expectError(error.UnexpectedDotEnvTrailingText, parseLine("TAG='value'#note"));
    try std.testing.expectError(error.InvalidDotEnvLine, parseLine("TAG=a\x00b"));
    try std.testing.expectError(error.InvalidDotEnvLine, parseLine("TAG=a\rb"));
}
