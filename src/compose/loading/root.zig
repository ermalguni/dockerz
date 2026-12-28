const std = @import("std");

const Yaml = @import("yaml").Yaml;

const model = @import("../model.zig");
const checkFields = @import("yaml.zig").checkFields;
const findNetworkIndex = @import("networks.zig").findNetworkIndex;
const mappingOrEmpty = @import("yaml.zig").mappingOrEmpty;
const parseNetwork = @import("networks.zig").parseNetwork;
const parseService = @import("services.zig").parseService;
const parseVolumes = @import("volumes.zig").parseVolumes;
const referencesDefaultNetwork = @import("networks.zig").referencesDefaultNetwork;
const scalar = @import("yaml.zig").scalar;

pub const Variable = @import("interpolation.zig").Variable;

pub const InterpolationDiagnostic = @import("interpolation.zig").Diagnostic;
pub const EnvFileOptions = @import("env_file.zig").Options;

pub const InterpolationOptions = struct {
    variables: []const Variable = &.{},
    diagnostic: ?*InterpolationDiagnostic = null,
};

pub const Options = struct {
    name: ?[]const u8 = null,
    fallback_name: ?[]const u8 = null,
    /// Absolute daemon-host path used to resolve relative bind sources.
    bind_base_dir: ?[]const u8 = null,
    interpolation: ?InterpolationOptions = null,
    /// Enables reading service env_file declarations from the caller's filesystem.
    env_files: ?EnvFileOptions = null,
};

pub fn load(
    gpa: std.mem.Allocator,
    source: []const u8,
    options: Options,
) !model.LoadedProject {
    const allowed_fields: []const []const u8 = &.{
        "name",
        "services",
        "networks",
        "volumes",
        "version",
    };

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const allocator = arena.allocator();

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const yaml_allocator = scratch.allocator();
    var yaml: Yaml = .{ .source = source };
    defer yaml.deinit(yaml_allocator);
    try yaml.load(yaml_allocator);

    if (yaml.docs.items.len != 1) return error.ExpectedOneDocument;

    const root = yaml.docs.items[0].asMap() orelse return error.ExpectedMapping;

    try checkFields(root, allowed_fields);

    if (options.interpolation) |interpolation| {
        try @import("yaml.zig").interpolate(yaml_allocator, &yaml.docs.items[0], interpolation);
    }

    // the version field is discardable
    if (root.get("version")) |value| _ = try scalar(value);

    // project name
    const declared_name = if (root.getEntry("name")) |value|
        try scalar(value.value_ptr.*)
    else
        null;

    const name = try allocator.dupe(u8, options.name orelse declared_name orelse options.fallback_name orelse return error.MissingProjectName);

    if (!model.isValidProjectName(name)) return error.InvalidProjectName;

    // network handling
    const network_declarations = try mappingOrEmpty(
        root.get("networks") orelse .null,
    );
    var networks = try std.ArrayList(model.Network).initCapacity(allocator, network_declarations.count() + 1);
    var network_iterator = network_declarations.iterator();

    while (network_iterator.next()) |entry| {
        networks.appendAssumeCapacity(
            try parseNetwork(
                allocator,
                name,
                entry.key_ptr.*,
                entry.value_ptr.*,
            ),
        );
    }

    const volumes = try parseVolumes(allocator, name, root.get("volumes") orelse .null);

    // services
    const services_map = (root.get("services") orelse return error.MissingServices).asMap() orelse return error.ExpectedMap;
    const services = try allocator.alloc(
        model.Service,
        services_map.count(),
    );

    var needs_default = false;
    var service_iterator = services_map.iterator();

    while (service_iterator.next()) |entry| {
        const service = entry.value_ptr.asMap() orelse return error.ExpectedServiceMapping;

        if (service.get("network_mode") != null) continue;
        if (try referencesDefaultNetwork(service.get("networks"))) {
            needs_default = true;
        }
    }

    if (needs_default and findNetworkIndex(networks.items, "default") == null) {
        networks.appendAssumeCapacity(
            try parseNetwork(
                allocator,
                name,
                "default",
                .null,
            ),
        );
    }

    service_iterator = services_map.iterator();
    var service_index: usize = 0;

    while (service_iterator.next()) |entry| {
        services[service_index] = try parseService(
            allocator,
            entry.key_ptr.*,
            entry.value_ptr.*,
            networks.items,
            .{
                .gpa = gpa,
                .mounts = .{ .volumes = volumes, .bind_base_dir = options.bind_base_dir },
                .env_files = options.env_files,
                .variables = if (options.interpolation) |settings| settings.variables else &.{},
            },
        );
        service_index += 1;
    }

    const project: model.Project = .{
        .name = name,
        .services = services,
        .networks = networks.items,
        .volumes = volumes,
    };

    try project.validate(gpa);

    return .{
        .arena = arena,
        .value = project,
    };
}

test "Compose env_file scalar is service-local and separate from YAML interpolation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "config", .default_dir);
    const dir = try tmp.dir.openDir(io, "config", .{});
    defer dir.close(io);
    const data = "\xef\xbb\xbfexport TAG: env\nTAG=file\nAPP=${TAG}-app\n";
    try dir.writeFile(io, .{ .sub_path = "app.env", .data = data });
    var loaded = try load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  job:
        \\    image: "alpine:${TAG}"
        \\    env_file: app.env
        \\  other:
        \\    image: busybox
        \\    env_file: []
    , .{
        .env_files = .{ .io = io, .dir = dir, .max_file_bytes = data.len },
        .interpolation = .{ .variables = &.{.{ .name = "TAG", .value = "project" }} },
    });
    defer loaded.deinit();
    const expected: []const model.EnvironmentEntry = &.{
        .{ .name = "TAG", .value = "file" },
        .{ .name = "APP", .value = "project-app" },
    };
    try std.testing.expectEqualStrings("alpine:project", loaded.value.services[0].image.?);
    try std.testing.expectEqualDeep(expected, loaded.value.services[0].environment);
    try std.testing.expectEqual(@as(usize, 0), loaded.value.services[1].environment.len);
}

test "Compose env_file rejects missing required files, invalid input and oversized files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.env", .data = "KEY='unclosed" });
    try tmp.dir.writeFile(io, .{ .sub_path = "nul.env", .data = "KEY=a\x00b" });
    const suffix = "name: demo\nservices:\n  app:\n    image: alpine\n    env_file:";
    const missing = suffix ++ " missing.env\n";
    const options: Options = .{ .env_files = .{ .io = io, .dir = tmp.dir } };

    try std.testing.expectError(error.MissingEnvFileOptions, load(allocator, missing, .{}));
    try std.testing.expectError(error.FileNotFound, load(allocator, missing, options));
    try std.testing.expectError(error.UnclosedEnvFileQuote, load(
        allocator,
        suffix ++ "\n      - path: bad.env\n        required: false\n",
        options,
    ));
    try std.testing.expectError(error.InvalidEnvFile, load(allocator, suffix ++ " nul.env\n", options));
    try std.testing.expectError(error.InvalidEnvFilePath, load(allocator, suffix ++ " ''\n", options));
    try std.testing.expectError(error.UnsupportedEnvFileFormat, load(
        allocator,
        suffix ++ "\n      - path: missing.env\n        format: yaml\n",
        options,
    ));
    try std.testing.expectError(error.EnvFileTooLarge, load(
        allocator,
        suffix ++ " bad.env\n",
        .{ .env_files = .{ .io = io, .dir = tmp.dir, .max_file_bytes = 4 } },
    ));
    try std.testing.expectError(error.DuplicateEnvironment, load(
        allocator,
        missing ++ "    environment: [KEY=first, KEY=second]\n",
        options,
    ));
}

test "Compose build loads short and long forms with existing interpolation" {
    var loaded = try load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  job:
        \\    build: .
        \\  web:
        \\    image: example/web:dev
        \\    build:
        \\      context: ${CONTEXT:-web}
        \\      dockerfile: docker/Devfile
        \\      target: development
        \\      args:
        \\        MODE: ${MODE:-debug}
        \\      no_cache: true
        \\      pull: false
    , .{ .interpolation = .{} });
    defer loaded.deinit();
    try std.testing.expectEqualStrings(".", loaded.value.services[0].build.?.context);
    try std.testing.expectEqual(null, loaded.value.services[0].image);
    const web = loaded.value.services[1];
    try std.testing.expectEqualStrings("example/web:dev", web.image.?);
    try std.testing.expectEqualStrings("web", web.build.?.context);
    try std.testing.expectEqualStrings("docker/Devfile", web.build.?.dockerfile.?);
    try std.testing.expectEqualStrings("development", web.build.?.target.?);
    try std.testing.expectEqualStrings("MODE", web.build.?.args[0].name);
    try std.testing.expectEqualStrings("debug", web.build.?.args[0].value.?);
    try std.testing.expectEqual(true, web.build.?.no_cache.?);
    try std.testing.expectEqual(false, web.build.?.pull.?);
}

test "Compose build rejects invalid or unsupported definitions before execution" {
    const source = "name: demo\nservices:\n  web:\n";
    const cases = .{
        .{ "    command: echo\n", error.MissingImage },
        .{ "    image: ''\n    build: .\n", error.InvalidImageReference },
        .{ "    build: ''\n", error.InvalidBuildContext },
        .{ "    build: ../outside\n", error.InvalidBuildContext },
        .{ "    build:\n      dockerfile: ../Dockerfile\n", error.InvalidBuildDockerfile },
        .{ "    build:\n      args: [MODE]\n", error.MissingBuildArgValue },
        .{ "    build:\n      args: [MODE=dev, MODE=prod]\n", error.DuplicateBuildArg },
        .{ "    build:\n      secrets: [token]\n", error.UnsupportedComposeField },
    };
    inline for (cases) |case| {
        try std.testing.expectError(case[1], load(std.testing.allocator, source ++ case[0], .{}));
    }
}

test "Compose container name validates resolved scalars and effective uniqueness" {
    const allocator = std.testing.allocator;
    const prefix = "name: demo\nservices:\n  web:\n    image: nginx\n    container_name: ";
    const other = "\n  db:\n    image: redis\n";
    var loaded = try load(allocator, prefix ++ "${NAME}" ++ other, .{
        .interpolation = .{ .variables = &.{.{ .name = "NAME", .value = "My_web.2" }} },
    });
    defer loaded.deinit();
    try std.testing.expectEqualStrings("My_web.2", loaded.value.services[0].container_name.?);
    try std.testing.expectEqual(null, loaded.value.services[1].container_name);

    inline for (.{ "''", "null", "-bad", "x", "bad/name", "\n      - one", "\n      bad: name" }) |bad| {
        try std.testing.expectError(error.InvalidContainerName, load(allocator, prefix ++ bad ++ "\n", .{}));
    }
    try std.testing.expectError(error.DuplicateContainerNames, load(allocator, prefix ++ "demo-db-1" ++ other, .{}));
    try std.testing.expectError(error.DuplicateContainerNames, load(
        allocator,
        prefix ++ "shared-name" ++ other ++ "    container_name: shared-name\n",
        .{},
    ));
}

test "Compose interpolation resolves values without rewriting YAML keys or extensions" {
    const source =
        \\name: demo
        \\services:
        \\  web:
        \\    image: "nginx:${TAG}"
        \\    x-unused: "${MISSING}"
        \\    environment:
        \\      $KEY: "${VALUE}"
        \\      x-feature: "${VALUE}"
    ;
    var loaded = try load(std.testing.allocator, source, .{
        .interpolation = .{ .variables = &.{
            .{ .name = "TAG", .value = "stable" },
            .{ .name = "VALUE", .value = "a: #b\nc" },
        } },
    });
    defer loaded.deinit();
    const service = loaded.value.services[0];
    try std.testing.expectEqualStrings("nginx:stable", service.image.?);
    try std.testing.expectEqualStrings("$KEY", service.environment[0].name);
    try std.testing.expectEqualStrings("a: #b\nc", service.environment[0].value.?);
    try std.testing.expectEqualStrings("a: #b\nc", service.environment[1].value.?);
}

test "Compose interpolation is opt-in and reports a field path" {
    const source =
        \\name: demo
        \\services:
        \\  web:
        \\    image: "nginx:$TAG"
    ;
    var loaded = try load(std.testing.allocator, source, .{});
    defer loaded.deinit();
    try std.testing.expectEqualStrings("nginx:$TAG", loaded.value.services[0].image.?);

    var diagnostic: InterpolationDiagnostic = .{};
    try std.testing.expectError(error.MissingVariable, load(std.testing.allocator, source, .{
        .interpolation = .{ .diagnostic = &diagnostic },
    }));
    try std.testing.expectEqualStrings("services.web.image", diagnostic.fieldPath());
}

test "Compose interpolation owns resolved data and parses resolved ports" {
    const allocator = std.testing.allocator;
    const source = try allocator.dupe(u8,
        \\name: demo
        \\services:
        \\  web:
        \\    image: "nginx:$TAG"
        \\    ports:
        \\      - "${PORT:-8080}:80"
        \\    environment:
        \\      - TAG
    );
    defer allocator.free(source);
    const tag = try allocator.dupe(u8, "stable");
    defer allocator.free(tag);

    var loaded = try load(allocator, source, .{
        .interpolation = .{ .variables = &.{.{ .name = "TAG", .value = tag }} },
    });
    defer loaded.deinit();
    @memset(source, 0);
    @memset(tag, 0);

    const service = loaded.value.services[0];
    try std.testing.expectEqualStrings("nginx:stable", service.image.?);
    try std.testing.expectEqual(8080, service.ports[0].published.?);
    try std.testing.expectEqual(80, service.ports[0].target);
    try std.testing.expectEqual(null, service.environment[0].value);
}

test "Compose interpolation rejects duplicate variables and bounds total expansion" {
    const allocator = std.testing.allocator;
    const source =
        \\name: demo
        \\services:
        \\  web:
        \\    image: nginx
        \\    command: [$BIG, $BIG, $BIG, $BIG, $BIG, $BIG, $BIG, $BIG, $BIG]
    ;
    try std.testing.expectError(error.DuplicateInterpolationVariable, load(allocator, source, .{
        .interpolation = .{ .variables = &.{
            .{ .name = "BIG", .value = "a" },
            .{ .name = "BIG", .value = "b" },
        } },
    }));

    const big = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(big);
    @memset(big, 'x');
    var diagnostic: InterpolationDiagnostic = .{};
    try std.testing.expectError(error.InterpolationTooLarge, load(allocator, source, .{
        .interpolation = .{
            .variables = &.{.{ .name = "BIG", .value = big }},
            .diagnostic = &diagnostic,
        },
    }));
    try std.testing.expectEqualStrings("services.web.command[8]", diagnostic.fieldPath());
}

test "Compose depends_on normalizes short and long forward references" {
    const allocator = std.testing.allocator;
    const source = try allocator.dupe(u8,
        \\name: demo
        \\services:
        \\  short:
        \\    image: alpine
        \\    depends_on: [db]
        \\  long:
        \\    image: alpine
        \\    depends_on:
        \\      db:
        \\        condition: service_started
        \\        required: true
        \\        restart: false
        \\  db:
        \\    image: alpine
    );
    var loaded = load(allocator, source, .{}) catch |err| {
        allocator.free(source);
        return err;
    };
    allocator.free(source);
    defer loaded.deinit();

    const services = loaded.value.services;
    try std.testing.expectEqualDeep(
        @as([]const model.Dependency, &.{.{ .service = "db" }}),
        services[0].depends_on,
    );
    try std.testing.expectEqualDeep(services[0].depends_on, services[1].depends_on);
    try std.testing.expectEqual(@as(usize, 0), services[2].depends_on.len);
}

test "Compose depends_on orders chains and shared prerequisites deterministically" {
    const allocator = std.testing.allocator;
    var loaded = try load(allocator,
        \\name: demo
        \\services:
        \\  web:
        \\    image: alpine
        \\    depends_on: [cache, api]
        \\  api:
        \\    image: alpine
        \\    depends_on: [db]
        \\  cache:
        \\    image: alpine
        \\    depends_on: [db]
        \\  db:
        \\    image: alpine
        \\  worker:
        \\    image: alpine
    , .{});
    defer loaded.deinit();
    const order = (try loaded.value.validateAndOrderServices(allocator)) orelse
        return error.MissingServiceOrder;
    defer allocator.free(order);
    try std.testing.expectEqualSlices(usize, &.{ 3, 4, 1, 2, 0 }, order);
}

test "Compose depends_on rejects invalid graphs during loading" {
    const prefix =
        \\name: demo
        \\services:
        \\  web:
        \\    image: alpine
        \\
    ;
    for ([_]struct { suffix: []const u8, expected: anyerror }{
        .{ .suffix = "    depends_on: [missing]\n", .expected = error.UnknownServiceDependency },
        .{ .suffix = "    depends_on: [web]\n", .expected = error.SelfServiceDependency },
        .{
            .suffix = "    depends_on: [db, db]\n  db:\n    image: alpine\n",
            .expected = error.DuplicateServiceDependency,
        },
        .{
            .suffix = "    depends_on: [db]\n  db:\n    image: alpine\n    depends_on: [web]\n" ++
                "  independent:\n    image: alpine\n",
            .expected = error.ServiceDependencyCycle,
        },
    }) |case| {
        const allocator = std.testing.allocator;
        const source = try std.mem.concat(allocator, u8, &.{ prefix, case.suffix });
        defer allocator.free(source);
        try std.testing.expectError(case.expected, load(allocator, source, .{}));
    }
}

test "Compose depends_on rejects unsupported conditions and malformed declarations" {
    const prefix =
        \\name: demo
        \\services:
        \\  db:
        \\    image: alpine
        \\  web:
        \\    image: alpine
        \\
    ;
    const dependency = "    depends_on:\n      db:\n";
    const started = "        condition: service_started\n";
    for ([_]struct { suffix: []const u8, expected: anyerror }{
        .{ .suffix = "    depends_on: db\n", .expected = error.InvalidDependsOn },
        .{ .suffix = dependency ++ "        required: true\n", .expected = error.MissingDependencyCondition },
        .{ .suffix = dependency ++ "        condition: service_ready\n", .expected = error.UnsupportedDependencyCondition },
        .{ .suffix = dependency ++ started ++ "        required: maybe\n", .expected = error.ExpectedBoolean },
        .{ .suffix = dependency ++ started ++ "        typo: false\n", .expected = error.UnsupportedComposeField },
    }) |case| {
        const allocator = std.testing.allocator;
        const source = try std.mem.concat(allocator, u8, &.{ prefix, case.suffix });
        defer allocator.free(source);
        try std.testing.expectError(case.expected, load(allocator, source, .{}));
    }
}

test "Compose healthcheck normalizes commands, timing, and inheritance" {
    const allocator = std.testing.allocator;
    var loaded = try load(allocator,
        \\name: demo
        \\services:
        \\  shell:
        \\    image: alpine
        \\    healthcheck:
        \\      test: "test -f /tmp/ready"
        \\      interval: 1m2.5s
        \\      timeout: .5s
        \\      retries: 3
        \\      start_period: 2s500ms
        \\      start_interval: 100ms
        \\      x-comment: "${UNSET}"
        \\  exec:
        \\    image: alpine
        \\    healthcheck:
        \\      test: [CMD, test, -f, /ready]
        \\  disabled:
        \\    image: alpine
        \\    healthcheck:
        \\      disable: true
        \\  none:
        \\    image: alpine
        \\    healthcheck:
        \\      test: [NONE]
        \\  inherited:
        \\    image: alpine
        \\    healthcheck:
        \\      interval: 2s
        \\  empty:
        \\    image: alpine
        \\    healthcheck: {}
    , .{ .interpolation = .{} });
    defer loaded.deinit();
    const services = loaded.value.services;
    try std.testing.expectEqualDeep(model.Healthcheck{
        .test_command = &.{ "CMD-SHELL", "test -f /tmp/ready" },
        .interval_ns = 62_500_000_000,
        .timeout_ns = 500_000_000,
        .retries = 3,
        .start_period_ns = 2_500_000_000,
        .start_interval_ns = 100_000_000,
    }, services[0].healthcheck.?);
    try std.testing.expectEqualDeep(
        @as([]const []const u8, &.{ "CMD", "test", "-f", "/ready" }),
        services[1].healthcheck.?.test_command.?,
    );
    try std.testing.expectEqualDeep(services[2].healthcheck, services[3].healthcheck);
    try std.testing.expectEqualDeep(model.Healthcheck{ .interval_ns = 2_000_000_000 }, services[4].healthcheck.?);
    try std.testing.expectEqual(null, services[5].healthcheck);
}

test "Compose healthcheck rejects invalid probe commands and timings before deployment" {
    const allocator = std.testing.allocator;
    const prefix = "name: demo\nservices:\n  web:\n    image: alpine\n    healthcheck:\n";
    for ([_]struct { suffix: []const u8, expected: anyerror }{
        .{ .suffix = "      test: [CMD]\n", .expected = error.InvalidHealthcheckTest },
        .{ .suffix = "      test: [CMD-SHELL, a, b]\n", .expected = error.InvalidHealthcheckTest },
        .{ .suffix = "      test: [NONE, a]\n", .expected = error.InvalidHealthcheckTest },
        .{ .suffix = "      interval: -1s\n", .expected = error.InvalidHealthcheckDuration },
        .{ .suffix = "      timeout: 999us\n", .expected = error.InvalidHealthcheckDuration },
        .{ .suffix = "      start_period: 99999999999h\n", .expected = error.InvalidHealthcheckDuration },
        .{ .suffix = "      retries: -1\n", .expected = error.InvalidHealthcheckRetries },
    }) |case| {
        const source = try std.mem.concat(allocator, u8, &.{ prefix, case.suffix });
        defer allocator.free(source);
        try std.testing.expectError(case.expected, load(allocator, source, .{}));
    }
}

test "Compose depends_on validates optional edges and still orders present services" {
    const allocator = std.testing.allocator;
    const source =
        \\name: demo
        \\services:
        \\  web:
        \\    image: alpine
        \\    depends_on:
        \\      missing:
        \\        condition: service_healthy
        \\        required: false
        \\      db:
        \\        condition: service_completed_successfully
        \\        required: false
        \\        restart: true
        \\  db:
        \\    image: alpine
    ;
    var loaded = try load(allocator, source, .{});
    defer loaded.deinit();
    const order = (try loaded.value.validateAndOrderServices(allocator)).?;
    defer allocator.free(order);
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, order);
    try std.testing.expectError(error.ServiceDependencyCycle, load(
        allocator,
        source ++ "\n    depends_on: [web]",
        .{},
    ));
}

test "Compose external network preserves explicit and implicit names" {
    var loaded = try load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  web:
        \\    image: alpine
        \\    networks: [shared, upstream]
        \\networks:
        \\  shared:
        \\    external: true
        \\    name: outside
        \\  upstream:
        \\    external: true
    , .{});
    defer loaded.deinit();

    const networks = loaded.value.networks;
    try std.testing.expectEqualStrings("outside", networks[0].engine_name);
    try std.testing.expectEqualStrings("upstream", networks[1].engine_name);
    for (networks) |network| try std.testing.expect(network.configuration == .external);
}

test "explicit default resolves before implicit user and owns source data" {
    const allocator = std.testing.allocator;

    const source = try allocator.dupe(u8,
        \\name: demo
        \\services:
        \\  explicit:
        \\    image: nginx
        \\    networks: [default]
        \\  implicit:
        \\    image: busybox
    );

    var loaded = load(allocator, source, .{}) catch |err| {
        allocator.free(source);
        return err;
    };
    allocator.free(source);
    defer loaded.deinit();

    const project = loaded.value;

    try std.testing.expectEqualStrings("demo", project.name);
    try std.testing.expectEqualStrings(
        "explicit",
        project.services[0].name,
    );
    try std.testing.expectEqualStrings(
        "nginx",
        project.services[0].image,
    );

    const explicit = project.services[0].networks[0].network_index;
    const implicit = project.services[1].networks[0].network_index;

    try std.testing.expectEqual(explicit, implicit);
    try std.testing.expectEqualStrings(
        "default",
        project.networks[explicit].key,
    );
    try std.testing.expectEqualStrings(
        "demo_default",
        project.networks[explicit].engine_name,
    );
}

test "Compose network mode bypasses project default attachments" {
    const allocator = std.testing.allocator;
    var loaded = try load(allocator,
        \\name: demo
        \\services:
        \\  gateway:
        \\    image: alpine
        \\    network_mode: bridge
        \\    ports: ['8080:80']
        \\  host-app:
        \\    image: alpine
        \\    network_mode: host
        \\  offline:
        \\    image: alpine
        \\    network_mode: none
        \\  sidecar:
        \\    image: alpine
        \\    network_mode: 'service:gateway'
        \\  external:
        \\    image: alpine
        \\    network_mode: 'container:other.app'
    , .{});
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 0), loaded.value.networks.len);
    const modes = [_]model.NetworkMode{
        .bridge, .host, .none, .{ .service = "gateway" }, .{ .container = "other.app" },
    };
    for (loaded.value.services, modes) |service, mode| {
        try std.testing.expectEqualDeep(mode, service.network_mode.?);
        try std.testing.expectEqual(@as(usize, 0), service.networks.len);
    }
}

test "Compose network mode orders implicit and explicit dependencies with overlap" {
    const allocator = std.testing.allocator;
    var loaded = try load(allocator,
        \\name: demo
        \\services:
        \\  frontend:
        \\    image: alpine
        \\    network_mode: 'service:sidecar'
        \\    depends_on: [cache]
        \\  sidecar:
        \\    image: alpine
        \\    network_mode: 'service:database'
        \\    depends_on: [database]
        \\  cache:
        \\    image: alpine
        \\  database:
        \\    image: alpine
        \\    network_mode: bridge
    , .{});
    defer loaded.deinit();
    const order = (try loaded.value.validateAndOrderServices(allocator)) orelse
        return error.MissingServiceOrder;
    defer allocator.free(order);
    try std.testing.expectEqualSlices(usize, &.{ 2, 3, 1, 0 }, order);
    try std.testing.expectEqual(@as(usize, 1), loaded.value.networks.len);
    try std.testing.expectEqualStrings("demo_default", loaded.value.networks[0].engine_name);
    try std.testing.expectEqual(@as(usize, 0), loaded.value.services[2].networks[0].network_index);

    var invalid = loaded.value.services[0];
    invalid.networks = loaded.value.services[2].networks;
    var project = loaded.value;
    project.services = &.{invalid};
    try std.testing.expectError(error.ConflictingServiceNetworks, project.validate(allocator));
}

test "Compose network mode rejects malformed combinations and invalid dependencies" {
    const allocator = std.testing.allocator;
    const prefix = "name: demo\nservices:\n  web:\n    image: alpine\n    network_mode: ";
    const db = "  db:\n    image: alpine\n";
    for ([_]struct { suffix: []const u8, expected: anyerror }{
        .{ .suffix = "null\n", .expected = error.InvalidNetworkMode },
        .{ .suffix = "[host]\n", .expected = error.InvalidNetworkMode },
        .{ .suffix = "default\n", .expected = error.InvalidNetworkMode },
        .{ .suffix = "'service:'\n", .expected = error.InvalidNetworkMode },
        .{ .suffix = "'container:bad/name'\n", .expected = error.InvalidNetworkMode },
        .{ .suffix = "'container:-bad'\n", .expected = error.InvalidNetworkMode },
        .{ .suffix = "host\n    networks: null\n", .expected = error.ConflictingServiceNetworks },
        .{ .suffix = "bridge\n    networks: []\n", .expected = error.ConflictingServiceNetworks },
        .{ .suffix = "none\n    networks: [default]\n", .expected = error.ConflictingServiceNetworks },
        .{ .suffix = "host\n    ports: [80]\n", .expected = error.ConflictingNetworkModePorts },
        .{
            .suffix = "'service:db'\n    ports: [80]\n" ++ db,
            .expected = error.ConflictingNetworkModePorts,
        },
        .{
            .suffix = "'container:db'\n    ports: [80]\n",
            .expected = error.ConflictingNetworkModePorts,
        },
        .{ .suffix = "'service:missing'\n", .expected = error.UnknownServiceDependency },
        .{ .suffix = "'service:web'\n", .expected = error.SelfServiceDependency },
        .{
            .suffix = "'service:db'\n    depends_on: [db, db]\n" ++ db,
            .expected = error.DuplicateServiceDependency,
        },
        .{
            .suffix = "'service:db'\n" ++ db ++ "    depends_on: [web]\n",
            .expected = error.ServiceDependencyCycle,
        },
    }) |case| {
        const source = try std.mem.concat(allocator, u8, &.{ prefix, case.suffix });
        defer allocator.free(source);
        try std.testing.expectError(case.expected, load(allocator, source, .{}));
    }
}

test "Compose restart loader accepts supported policies and normalizes unlimited retries" {
    const cases = [_]struct { field: []const u8, policy: model.RestartPolicy }{
        .{ .field = "", .policy = .no },
        .{ .field = "    restart: \"no\"\n", .policy = .no },
        .{ .field = "    restart: always\n", .policy = .always },
        .{ .field = "    restart: unless-stopped\n", .policy = .unless_stopped },
        .{ .field = "    restart: on-failure\n", .policy = .{ .on_failure = null } },
        .{ .field = "    restart: on-failure:0\n", .policy = .{ .on_failure = null } },
        .{ .field = "    restart: \"on-failure:3\"\n", .policy = .{ .on_failure = 3 } },
        .{ .field = "    restart: on-failure:4294967295\n", .policy = .{
            .on_failure = std.math.maxInt(u32),
        } },
    };

    const allocator = std.testing.allocator;
    for (cases) |case| {
        const source = try allocator.print(
            "name: demo\nservices:\n  web:\n    image: nginx\n{s}",
            .{case.field},
        );
        defer allocator.free(source);
        var loaded = try load(allocator, source, .{});
        defer loaded.deinit();
        try std.testing.expectEqualDeep(case.policy, loaded.value.services[0].restart);
    }
}

test "Compose restart loader rejects malformed policies" {
    const allocator = std.testing.allocator;
    for ([_][]const u8{
        "unknown",
        "always:3",
        "\"on-failure:\"",
        "on-failure:-1",
        "on-failure:+1",
        "on-failure:1_0",
        "on-failure:4294967296",
        "\"\"",
        "null",
        "[always]",
    }) |text| {
        const source = try allocator.print(
            "name: demo\nservices:\n  web:\n    image: nginx\n    restart: {s}\n",
            .{text},
        );
        defer allocator.free(source);
        try std.testing.expectError(error.InvalidRestartPolicy, load(allocator, source, .{}));
    }
}

test "Compose ports loader normalizes short and long publishing syntax" {
    var loaded = try load(std.testing.allocator,
        \\name: demo
        \\services:
        \\  web:
        \\    image: nginx
        \\    ports:
        \\      - 80
        \\      - "65535:443"
        \\      - "127.0.0.1:8080:80/tcp"
        \\      - "[0:0:0:0:0:0:0:1]:0:53/udp"
        \\      - "::1:5353:53/udp"
        \\  alternate:
        \\    image: nginx
        \\    ports:
        \\      - target: 80
        \\      - target: 443
        \\        published: "65535"
        \\      - target: 80
        \\        published: 8080
        \\        host_ip: 127.0.0.1
        \\      - target: 53
        \\        published: 0
        \\        host_ip: "::1"
        \\        protocol: udp
        \\      - target: 53
        \\        published: 5353
        \\        host_ip: "::1"
        \\        protocol: udp
    , .{});
    defer loaded.deinit();
    const loopback: model.Port.HostIp = .{ .ip6 = @as([15]u8, @splat(0)) ++ [1]u8{1} };
    const expected: []const model.Port = &.{
        .{ .target = 80 },
        .{ .target = 443, .published = 65535 },
        .{ .target = 80, .published = 8080, .host_ip = .{ .ip4 = .{ 127, 0, 0, 1 } } },
        .{ .target = 53, .protocol = .udp, .host_ip = loopback },
        .{ .target = 53, .published = 5353, .protocol = .udp, .host_ip = loopback },
    };
    try std.testing.expectEqualDeep(expected, loaded.value.services[0].ports);
    try std.testing.expectEqualDeep(expected, loaded.value.services[1].ports);
}

test "Compose ports loader rejects malformed, unsupported, and duplicate bindings" {
    const cases = [_]struct { field: []const u8, err: anyerror = error.InvalidPort }{
        .{ .field = "    ports: 80\n", .err = error.InvalidPorts },
        .{ .field = "    ports:\n      - \"0\"\n" },
        .{ .field = "    ports:\n      - \"65536:80\"\n" },
        .{ .field = "    ports:\n      - \"80:65536\"\n" },
        .{ .field = "    ports:\n      - \"8000-8001:80\"\n" },
        .{ .field = "    ports:\n      - \"80/sctp\"\n" },
        .{ .field = "    ports:\n      - \"[::1:8080:80\"\n" },
        .{ .field = "    ports:\n      - \"bad-host:8080:80\"\n" },
        .{ .field = "    ports:\n      - \"127.0.0.1:8080:\"\n" },
        .{ .field = "    ports:\n      - published: 8080\n" },
        .{ .field = "    ports:\n      - target: 80\n        host_ip: \"fe80::1%lo\"\n" },
        .{
            .field = "    ports:\n      - target: 80\n        mode: ingress\n",
            .err = error.UnsupportedComposeField,
        },
        .{
            .field = "    ports:\n      - \"80\"\n      - target: 80\n        published: 0\n",
            .err = error.DuplicatePort,
        },
        .{
            .field = "    ports:\n      - \"[::1]:8080:80\"\n      - \"[0:0:0:0:0:0:0:1]:8080:80\"\n",
            .err = error.DuplicatePort,
        },
    };
    const allocator = std.testing.allocator;
    for (cases) |case| {
        const source = try allocator.print(
            "name: demo\nservices:\n  web:\n    image: nginx\n{s}",
            .{case.field},
        );
        defer allocator.free(source);
        try std.testing.expectError(case.err, load(allocator, source, .{}));
    }
}

test "Compose volumes loader owns names and normalizes mounts for multiple services" {
    const allocator = std.testing.allocator;
    const source = try allocator.dupe(u8,
        \\name: demo
        \\services:
        \\  job:
        \\    image: alpine
        \\    volumes:
        \\      - "data:/var/lib/data"
        \\      - "./config:/etc/app/:ro"
        \\      - type: volume
        \\        source: shared
        \\        target: /export
        \\        read_only: true
        \\  reader:
        \\    image: alpine
        \\    volumes:
        \\      - type: bind
        \\        source: ../backup
        \\        target: /backup
        \\      - "data:/incoming:ro"
        \\      - "/absolute/input:/input:rw"
        \\volumes:
        \\  data:
        \\  shared:
        \\    name: shared_volume
        \\    external: true
        \\  cache:
        \\    driver: local
        \\    name: named_cache
        \\  archive:
        \\    external: true
    );
    const result = load(allocator, source, .{ .bind_base_dir = "/project/app/" });
    allocator.free(source);
    var loaded = try result;
    defer loaded.deinit();

    try std.testing.expectEqualDeep(@as([]const model.Volume, &.{
        .{ .key = "data", .engine_name = "demo_data" },
        .{ .key = "shared", .engine_name = "shared_volume", .configuration = .external },
        .{ .key = "cache", .engine_name = "named_cache" },
        .{ .key = "archive", .engine_name = "archive", .configuration = .external },
    }), loaded.value.volumes);
    try std.testing.expectEqualDeep(@as([]const model.Mount, &.{
        .{ .source = .{ .volume_index = 0 }, .target = "/var/lib/data" },
        .{ .source = .{ .bind = "/project/app/config" }, .target = "/etc/app", .read_only = true },
        .{ .source = .{ .volume_index = 1 }, .target = "/export", .read_only = true },
    }), loaded.value.services[0].mounts);
    try std.testing.expectEqualDeep(@as([]const model.Mount, &.{
        .{ .source = .{ .bind = "/project/backup" }, .target = "/backup" },
        .{ .source = .{ .volume_index = 0 }, .target = "/incoming", .read_only = true },
        .{ .source = .{ .bind = "/absolute/input" }, .target = "/input" },
    }), loaded.value.services[1].mounts);
}

test "Compose volumes loader rejects unsafe or unsupported declarations" {
    const mount_field = "    volumes:\n";
    const declarations = "volumes:\n  data:\n";
    const cases = [_]struct {
        body: []const u8,
        err: anyerror,
        base: ?[]const u8 = null,
    }{
        .{ .body = mount_field ++ "      - \"/data\"\n", .err = error.InvalidMount },
        .{ .body = mount_field ++ "      - \"missing:/data\"\n", .err = error.UnknownVolume },
        .{
            .body = mount_field ++ "      - \"data:/data:z\"\n" ++ declarations,
            .err = error.InvalidMountMode,
        },
        .{
            .body = mount_field ++ "      - \"data:relative\"\n" ++ declarations,
            .err = error.InvalidMountTarget,
        },
        .{
            .body = mount_field ++ "      - \"data:/data/..\"\n" ++ declarations,
            .err = error.InvalidMountTarget,
        },
        .{
            .body = mount_field ++ "      - \"data:/data\"\n      - \"/path:/data/.\"\n" ++ declarations,
            .err = error.DuplicateMountTarget,
        },
        .{ .body = mount_field ++ "      - \"./data:/data\"\n", .err = error.MissingBindBaseDir },
        .{
            .body = mount_field ++ "      - \"./data:/data\"\n",
            .base = "relative",
            .err = error.InvalidBindBaseDir,
        },
        .{
            .body = "volumes:\n  data:\n    external: true\n    driver: local\n",
            .err = error.InvalidExternalVolume,
        },
        .{
            .body = "volumes:\n  data:\n    driver: custom\n",
            .err = error.UnsupportedVolumeDriver,
        },
        .{
            .body = "volumes:\n  data:\n    driver_opts:\n      type: nfs\n",
            .err = error.UnsupportedComposeField,
        },
        .{
            .body = "volumes:\n  data:\n    name: _invalid\n",
            .err = error.InvalidVolumeName,
        },
        .{
            .body = declarations ++ "  other:\n    name: demo_data\n",
            .err = error.DuplicateVolumeNames,
        },
    };
    const allocator = std.testing.allocator;
    for (cases) |case| {
        const source = try allocator.print(
            "name: demo\nservices:\n  job:\n    image: alpine\n{s}",
            .{case.body},
        );
        defer allocator.free(source);
        try std.testing.expectError(case.err, load(allocator, source, .{ .bind_base_dir = case.base }));
    }
}
