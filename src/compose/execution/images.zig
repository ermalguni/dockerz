const std = @import("std");
const Options = @import("options.zig").Options;
const engine_client = @import("../../engine/client.zig");
const Client = engine_client.Client;
const registry = @import("../../engine/images/registry.zig");
const builder = @import("../../engine/images/builder.zig");
const model = @import("../model.zig");
const Report = @import("report.zig").Report;
const build_context = @import("build_context.zig");

const Allocator = std.mem.Allocator;

pub fn resolveImage(
    client: *Client,
    a: Allocator,
    reference: []const u8,
    options: Options,
) ![]const u8 {
    const local = client.images().local();
    if (options.image_pull == .missing) {
        if (local.get(reference, .{})) |inspected| {
            defer inspected.deinit();
            return a.dupe(u8, inspected.value.Id orelse return error.InvalidDaemonResponse);
        } else |err| {
            if (err != error.NotFound) return err;
        }
    }

    try pullImage(client, reference, options.auth);
    const inspected = try local.get(reference, .{});
    defer inspected.deinit();
    return a.dupe(u8, inspected.value.Id orelse return error.InvalidDaemonResponse);
}

pub fn imageReference(allocator: Allocator, project: []const u8, service: model.Service) ![]const u8 {
    if (service.image) |image| return image;
    const tag = try std.mem.concat(allocator, u8, &.{ project, "-", service.name });
    return std.ascii.lowerString(tag, tag);
}

pub fn buildImage(
    client: *Client,
    report: *Report,
    service: model.Service,
    reference: []const u8,
    options: @import("options.zig").BuildOptions,
) ![]const u8 {
    const arena = report.arena.allocator();
    var diagnostic: engine_client.RequestDiagnostic = .{};
    defer diagnostic.deinit();
    const images = client.requestScope(&diagnostic).images();
    var progress: BuildProgress = .{ .arena = arena };

    return buildAndInspect(images, client, service.build.?, reference, options, &progress) catch |err| {
        const message = progress.message orelse if (diagnostic.docker_error) |details|
            if (details.message) |text| try arena.dupe(u8, text) else null
        else
            null;
        report.build_failure = .{ .service = try arena.dupe(u8, service.name), .message = message };
        return err;
    };
}

fn buildAndInspect(
    images: @import("../../engine/images/root.zig").Images,
    client: *Client,
    build: model.Build,
    reference: []const u8,
    options: @import("options.zig").BuildOptions,
    progress: *BuildProgress,
) ![]const u8 {
    const root = options.context_dir orelse return error.MissingBuildContextDir;
    const allocator = client.allocator;
    const dockerfile = if (build.dockerfile) |path|
        try std.fs.path.resolveAllocPosix(allocator, &.{path})
    else
        "Dockerfile";
    defer if (build.dockerfile != null) allocator.free(dockerfile);

    var args: std.json.ObjectMap = .empty;
    defer args.deinit(allocator);
    try args.ensureTotalCapacity(allocator, @intCast(build.args.len));
    for (build.args) |arg| args.putAssumeCapacityNoClobber(arg.name, .{ .string = arg.value.? });
    const args_json = if (args.count() != 0)
        try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = args }, .{})
    else
        null;
    defer if (args_json) |json| allocator.free(json);

    {
        var archive = try build_context.pack(allocator, client.io, .{
            .root = root,
            .context = build.context,
            .dockerfile = dockerfile,
            .max_bytes = options.max_context_bytes,
        });
        defer archive.deinit();
        try images.builder().build(.{ .archive = archive.written() }, .{
            .dockerfile = if (build.dockerfile != null) dockerfile else null,
            .tags = &.{reference},
            .build_args = args_json,
            .target = build.target,
            .no_cache = build.no_cache,
            .pull = build.pull,
            .registry_config = options.registry_config,
        }, progress);
    }

    const inspected = try images.local().get(reference, .{});
    defer inspected.deinit();
    const id = inspected.value.Id orelse return error.InvalidDaemonResponse;
    if (id.len == 0) return error.InvalidDaemonResponse;
    return progress.arena.dupe(u8, id);
}

const BuildProgress = struct {
    arena: Allocator,
    message: ?[]const u8 = null,

    pub fn onProgress(self: *BuildProgress, event: builder.BuildEvent) !void {
        const detail = if (event.errorDetail) |details| details.message else null;
        if (detail orelse event.@"error") |message| self.message = try self.arena.dupe(u8, message);
    }
};

fn pullImage(client: *Client, reference: []const u8, auth: registry.Auth) !void {
    // An omitted tag means all tags to Engine. Untagged references use latest.
    var repository = reference;
    var tag: []const u8 = "latest";
    if (std.mem.findScalarLast(u8, reference, '@')) |at| {
        repository = reference[0..at];
        tag = reference[at + 1 ..];
    } else if (std.mem.findScalarLast(u8, reference, ':')) |colon| {
        const slash = std.mem.findScalarLast(u8, reference, '/');
        if (slash == null or colon > slash.?) {
            repository = reference[0..colon];
            tag = reference[colon + 1 ..];
        }
    }

    try client.images().registry().pull(repository, .{
        .tag = tag,
        .auth = auth,
    }, QuietProgress{});
}

const QuietProgress = struct {
    pub fn onProgress(
        _: QuietProgress,
        _: registry.ProgressEvent,
    ) !void {}
};
