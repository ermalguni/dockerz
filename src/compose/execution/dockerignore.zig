const std = @import("std");

pub const Rule = struct {
    pattern: union(enum) { prefix: []const u8, glob: []const Token },
    negated: bool,
};

const Token = union(enum) {
    literal: u8,
    any_rune,
    star,
    globstar,
    directories,
    class: struct {
        ranges: []const Range,
        negated: bool,
    },
};

const Range = struct { first: u21, last: u21 };

pub fn parse(arena: std.mem.Allocator, source: []const u8) ![]const Rule {
    const text = if (std.mem.startsWith(u8, source, "\xef\xbb\xbf")) source[3..] else source;
    var rules: std.ArrayList(Rule) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "#")) continue;
        var pattern = std.mem.trim(u8, line, " \t\r");
        if (pattern.len == 0) continue;
        const negated = pattern[0] == '!';
        if (negated) {
            pattern = std.mem.trim(u8, pattern[1..], " \t\r");
            if (pattern.len == 0) return error.InvalidDockerignore;
        }
        if (pattern.len > std.Io.Dir.max_path_bytes or std.mem.findScalar(u8, pattern, 0) != null)
            return error.InvalidDockerignore;
        const clean = try std.fs.path.resolveAllocPosix(arena, &.{pattern});
        pattern = std.mem.trimStart(u8, clean, "/");
        if (pattern.len == 0 or std.mem.eql(u8, pattern, ".")) continue;
        try rules.append(arena, .{
            .pattern = if (std.mem.findAny(u8, pattern, "*?[\\") != null)
                .{ .glob = try tokenize(arena, pattern) }
            else
                .{ .prefix = pattern },
            .negated = negated,
        });
    }
    return rules.items;
}

/// The last matching rule wins. A rule also matches the descendants of a matching path.
pub fn excludes(rules: []const Rule, path: []const u8) bool {
    for (0..rules.len) |index| {
        const rule = rules[rules.len - 1 - index];
        const matched = switch (rule.pattern) {
            .prefix => |prefix| std.mem.startsWith(u8, path, prefix) and
                (path.len == prefix.len or path[prefix.len] == '/'),
            .glob => |tokens| matches(tokens, path),
        };
        if (matched) return !rule.negated;
    }
    return false;
}

fn tokenize(arena: std.mem.Allocator, pattern: []const u8) ![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var bytes = pattern;
    while (bytes.len != 0) {
        const byte = bytes[0];
        bytes = bytes[1..];
        const token: Token = switch (byte) {
            '?' => .any_rune,
            '*' => blk: {
                if (!std.mem.startsWith(u8, bytes, "*")) break :blk .star;
                bytes = bytes[1..];
                if (!std.mem.startsWith(u8, bytes, "/")) break :blk .globstar;
                bytes = bytes[1..];
                break :blk .directories;
            },
            '[' => try parseClass(arena, &bytes),
            '\\' => .{ .literal = try takeByte(&bytes) },
            else => .{ .literal = byte },
        };
        try tokens.append(arena, token);
    }
    return tokens.items;
}

fn parseClass(arena: std.mem.Allocator, bytes: *[]const u8) !Token {
    const negated = std.mem.startsWith(u8, bytes.*, "^");
    if (negated) bytes.* = bytes.*[1..];
    var ranges: std.ArrayList(Range) = .empty;
    while (!std.mem.startsWith(u8, bytes.*, "]")) {
        const first = try classRune(bytes);
        const last = if (std.mem.startsWith(u8, bytes.*, "-")) blk: {
            bytes.* = bytes.*[1..];
            break :blk try classRune(bytes);
        } else first;
        if (first > last) return error.InvalidDockerignore;
        try ranges.append(arena, .{ .first = first, .last = last });
    }
    if (ranges.items.len == 0) return error.InvalidDockerignore;
    bytes.* = bytes.*[1..];
    return .{ .class = .{ .ranges = ranges.items, .negated = negated } };
}

fn classRune(bytes: *[]const u8) !u21 {
    if (bytes.*.len == 0) return error.InvalidDockerignore;
    switch (bytes.*[0]) {
        '\\' => bytes.* = bytes.*[1..],
        '-', ']' => return error.InvalidDockerignore,
        else => {},
    }
    if (bytes.*.len == 0) return error.InvalidDockerignore;
    const rune = readRune(bytes.*);
    if (!rune.valid) return error.InvalidDockerignore;
    bytes.* = bytes.*[rune.len..];
    return rune.value;
}

const Rune = struct { value: u21, len: usize, valid: bool };

fn readRune(bytes: []const u8) Rune {
    const invalid: Rune = .{ .value = 0xfffd, .len = 1, .valid = false };
    const len = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return invalid;
    if (len > bytes.len) return invalid;
    const value = std.unicode.utf8Decode(bytes[0..len]) catch return invalid;
    return .{ .value = value, .len = len, .valid = true };
}

fn takeByte(bytes: *[]const u8) !u8 {
    if (bytes.*.len == 0) return error.InvalidDockerignore;
    const byte = bytes.*[0];
    bytes.* = bytes.*[1..];
    return byte;
}

fn matches(tokens: []const Token, path: []const u8) bool {
    // Two rows suffice: each position depends only on the next token or the next byte.
    var rows: [2][std.Io.Dir.max_path_bytes + 1]bool = undefined;
    var next = rows[0][0 .. path.len + 1];
    var row = rows[1][0 .. path.len + 1];
    for (path, 0..) |byte, index| next[index] = byte == '/';
    next[path.len] = true;
    var remaining = tokens.len;
    while (remaining != 0) {
        remaining -= 1;
        const token = tokens[remaining];
        row[path.len] = switch (token) {
            .star, .globstar, .directories => next[path.len],
            else => false,
        };
        var directory_match = false;
        var index = path.len;
        while (index != 0) {
            index -= 1;
            const byte = path[index];
            row[index] = switch (token) {
                .literal => |expected| byte == expected and next[index + 1],
                .any_rune => byte != '/' and next[index + readRune(path[index..]).len],
                .class => |class| blk: {
                    if (byte == '/') break :blk false;
                    const rune = readRune(path[index..]);
                    if (!next[index + rune.len]) break :blk false;
                    for (class.ranges) |range| {
                        if (rune.value >= range.first and rune.value <= range.last)
                            break :blk !class.negated;
                    }
                    break :blk class.negated;
                },
                .star => next[index] or (byte != '/' and row[index + 1]),
                .globstar => next[index] or row[index + 1],
                .directories => blk: {
                    directory_match = directory_match or (byte == '/' and next[index + 1]);
                    break :blk next[index] or directory_match;
                },
            };
        }
        std.mem.swap([]bool, &next, &row);
    }
    return next[0];
}
