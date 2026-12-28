const std = @import("std");
pub const Variable = struct {
    name: []const u8,
    value: []const u8,
};

pub const Diagnostic = struct {
    buffer: [1024]u8 = undefined,
    len: usize = 0,
    field_buffer: [1024]u8 = undefined,
    field_len: usize = 0,

    pub fn fieldPath(self: *const Diagnostic) []const u8 {
        return self.field_buffer[0..self.field_len];
    }

    pub fn text(self: *const Diagnostic) []const u8 {
        return self.buffer[0..self.len];
    }

    fn set(
        self: *Diagnostic,
        comptime fmt: []const u8,
        args: anytype,
    ) void {
        const message = std.fmt.bufPrint(
            &self.buffer,
            fmt,
            args,
        ) catch {
            self.len = 0;
            return;
        };

        self.len = message.len;
    }
};

pub fn lookup(
    environment: []const Variable,
    name: []const u8,
) ?[]const u8 {
    for (environment) |entry| {
        if (std.mem.eql(u8, entry.name, name))
            return entry.value;
    }

    return null;
}

pub fn expand(
    allocator: std.mem.Allocator,
    input: []const u8,
    environment: []const Variable,
    diagnostic: ?*Diagnostic,
) ![]const u8 {
    return expandWithLookup(allocator, input, VariableLookup{ .variables = environment }, diagnostic);
}

const VariableLookup = struct {
    variables: []const Variable,
    const missing_as_empty = false;

    pub fn get(self: VariableLookup, name: []const u8) ?[]const u8 {
        return lookup(self.variables, name);
    }
};

pub fn expandWithLookup(
    allocator: std.mem.Allocator,
    input: []const u8,
    environment: anytype,
    diagnostic: ?*Diagnostic,
) ![]const u8 {
    if (diagnostic) |d| d.len = 0;

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);

    expandInto(
        allocator,
        input,
        environment,
        diagnostic,
        &output,
        0,
        0,
    ) catch |err| {
        if (diagnostic) |d| {
            if (d.len == 0) d.set("{s}", .{@errorName(err)});
        }
        return err;
    };

    return output.toOwnedSlice(allocator);
}

fn invalidExpression(diagnostic: ?*Diagnostic, offset: usize) error{InvalidInterpolation} {
    if (diagnostic) |d| d.set("invalid variable expression at byte {d}", .{offset});
    return error.InvalidInterpolation;
}

fn nameStart(character: u8) bool {
    return std.ascii.isAlphabetic(character) or character == '_';
}

fn nameChar(character: u8) bool {
    return nameStart(character) or std.ascii.isDigit(character);
}

fn append(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    value: []const u8,
) !void {
    if (value.len > 1024 * 1024 -| output.items.len)
        return error.InterpolationTooLarge;

    try output.appendSlice(allocator, value);
}

fn expandInto(
    allocator: std.mem.Allocator,
    input: []const u8,
    environment: anytype,
    diagnostic: ?*Diagnostic,
    output: *std.ArrayList(u8),
    depth: usize,
    base_offset: usize,
) anyerror!void {
    if (depth > 32) return error.InterpolationTooDeep;

    var i: usize = 0;

    while (i < input.len) {
        if (input[i] != '$') {
            const start = i;

            while (i < input.len and input[i] != '$') : (i += 1) {}

            try append(allocator, output, input[start..i]);
            continue;
        }

        const expression_offset = base_offset + i;
        i += 1;

        if (i < input.len and input[i] == '$') {
            try append(allocator, output, "$");
            i += 1;
            continue;
        }

        const braced = i < input.len and input[i] == '{';
        if (braced) i += 1;

        if (i == input.len or !nameStart(input[i])) {
            if (!braced) {
                try append(allocator, output, "$");
                continue;
            }

            return invalidExpression(diagnostic, expression_offset);
        }

        const start = i;
        while (i < input.len and nameChar(input[i])) : (i += 1) {}

        const name = input[start..i];
        const value = environment.get(name);

        if (braced and i == input.len) return invalidExpression(diagnostic, expression_offset);

        if (!braced or input[i] == '}') {
            const resolved = value orelse if (@TypeOf(environment).missing_as_empty) "" else {
                if (diagnostic) |d| d.set("missing variable {s} at byte {d}", .{ name, expression_offset });
                return error.MissingVariable;
            };
            try append(allocator, output, resolved);
            if (braced) i += 1;
            continue;
        }

        const colon = input[i] == ':';
        if (colon) i += 1;

        if (i == input.len or
            std.mem.findScalar(u8, "-?+", input[i]) == null)
        {
            return invalidExpression(diagnostic, expression_offset);
        }

        const operator = input[i];
        i += 1;

        const word_start = i;
        var nesting: usize = 0;

        while (i < input.len) : (i += 1) {
            if (input[i] == '$' and i + 1 < input.len) {
                if (input[i + 1] == '$') {
                    if (i + 2 < input.len and input[i + 2] == '{') {
                        nesting += 1;
                        i += 2;
                    } else {
                        i += 1;
                    }

                    continue;
                }

                if (input[i + 1] == '{') {
                    nesting += 1;
                    i += 1;
                    continue;
                }
            }

            if (input[i] == '}') {
                if (nesting == 0) break;
                nesting -= 1;
            }
        }

        if (i == input.len) return invalidExpression(diagnostic, expression_offset);

        const word = input[word_start..i];
        i += 1;

        const present = value != null and
            (!colon or value.?.len != 0);

        switch (operator) {
            '-' => if (present) {
                try append(allocator, output, value.?);
            } else {
                try expandInto(
                    allocator,
                    word,
                    environment,
                    diagnostic,
                    output,
                    depth + 1,
                    base_offset + word_start,
                );
            },
            '+' => if (present) {
                try expandInto(
                    allocator,
                    word,
                    environment,
                    diagnostic,
                    output,
                    depth + 1,
                    base_offset + word_start,
                );
            },
            '?' => if (present) {
                try append(allocator, output, value.?);
            } else {
                if (diagnostic) |d| {
                    d.set("required variable {s} at byte {d}", .{ name, expression_offset });
                }
                return error.RequiredVariable;
            },
            else => unreachable,
        }
    }
}

test "Compose interpolation distinguishes missing, empty, and literal values" {
    const allocator = std.testing.allocator;
    const variables: []const Variable = &.{
        .{ .name = "EMPTY", .value = "" },
        .{ .name = "SECRET", .value = "private-value" },
    };
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(error.MissingVariable, expand(allocator, "$MISSING", variables, &diagnostic));
    try std.testing.expectError(error.MissingVariable, expand(allocator, "${MISSING}", variables, &diagnostic));
    try std.testing.expectError(error.RequiredVariable, expand(allocator, "${EMPTY:?${SECRET}}", variables, &diagnostic));
    try std.testing.expectEqualStrings("required variable EMPTY at byte 0", diagnostic.text());

    const expanded = try expand(
        allocator,
        "${EMPTY-default}:${EMPTY:-${MISSING-default}}:${SECRET:+set}:$$MISSING",
        variables,
        &diagnostic,
    );
    defer allocator.free(expanded);
    try std.testing.expectEqualStrings(":default:set:$MISSING", expanded);
    try std.testing.expectEqualStrings("", diagnostic.text());
}

test "Compose interpolation reports nested syntax offsets" {
    var diagnostic: Diagnostic = .{};
    try std.testing.expectError(
        error.InvalidInterpolation,
        expand(std.testing.allocator, "x${OUTER:-${INNER!}}", &.{}, &diagnostic),
    );
    try std.testing.expectEqualStrings("invalid variable expression at byte 10", diagnostic.text());
}

/// Splits arguments without executing a shell or expanding variables.
pub fn splitCommand(
    allocator: std.mem.Allocator,
    input: []const u8,
) ![]const []const u8 {
    var words: std.ArrayList([]const u8) = .empty;

    errdefer {
        for (words.items) |word| allocator.free(word);
        words.deinit(allocator);
    }

    var word: std.ArrayList(u8) = .empty;
    defer word.deinit(allocator);

    var quote: enum { none, single, double } = .none;
    var started = false;
    var i: usize = 0;

    while (i < input.len) : (i += 1) {
        const character = input[i];

        if (character == 0) return error.InvalidCommand;

        if (quote == .none and std.ascii.isWhitespace(character)) {
            if (started) {
                try words.ensureUnusedCapacity(allocator, 1);
                words.appendAssumeCapacity(
                    try allocator.dupe(u8, word.items),
                );

                word.clearRetainingCapacity();
                started = false;
            }

            continue;
        }

        if (quote != .double and character == '\'') {
            quote = if (quote == .single) .none else .single;
            started = true;
            continue;
        }

        if (quote != .single and character == '"') {
            quote = if (quote == .double) .none else .double;
            started = true;
            continue;
        }

        if (quote != .single and character == '\\') {
            if (i + 1 == input.len)
                return error.UnterminatedCommandEscape;

            const next = input[i + 1];

            if (quote == .none or
                std.mem.findScalar(u8, "$`\"\\\n", next) != null)
            {
                i += 1;

                if (next != '\n') {
                    try word.append(allocator, next);
                    started = true;
                }

                continue;
            }
        }

        try word.append(allocator, character);
        started = true;
    }

    if (quote != .none) return error.UnterminatedCommandQuote;

    if (started) {
        try words.ensureUnusedCapacity(allocator, 1);
        words.appendAssumeCapacity(
            try allocator.dupe(u8, word.items),
        );
    }

    return words.toOwnedSlice(allocator);
}
