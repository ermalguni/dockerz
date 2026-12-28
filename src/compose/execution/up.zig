const std = @import("std");
const Client = @import("../../engine/client.zig").Client;
const composeModel = @import("../model.zig");
const Options = @import("options.zig").Options;
const Report = @import("report.zig").Report;
const cleanup = @import("cleanup.zig");
const images = @import("images.zig");
const ownership = @import("ownership.zig");
const configuration = @import("configuration.zig");
const volumes = @import("volumes.zig");
const containers = @import("../../engine/containers/root.zig");
const readiness = @import("readiness.zig");
const runtime_config = @import("runtime.zig");

const Value = std.json.Value;

const NetworkPlan = configuration.NetworkPlan;
const digest = configuration.digest;
const environment = configuration.environment;
const canonicalAttachments = configuration.canonicalAttachments;
const checkAttachments = configuration.checkAttachments;
const setLabels = ownership.setLabels;
const eq = ownership.eq;
const isOwned = ownership.isOwned;
const labelIs = ownership.labelIs;
const stringField = ownership.stringField;

const ServicePlan = struct {
    name: []const u8,
    action: union(enum) {
        create,
        reuse: []const u8,
        replace: Replacement,
    },
    request: containers.ContainerCreateRequest,
    network_donor: ?usize,
    change: enum { none, created, updated } = .none,
};

const Replacement = struct {
    id: []const u8,
    backup_name: []const u8,
    was_running: bool,
    stopped: bool = false,
    renamed: bool = false,
    uncertain: enum { none, stop_or_rename, create } = .none,
};

const PendingReplacement = struct {
    name: []const u8,
    backup: Replacement,
};

pub fn up(
    client: *Client,
    project: composeModel.Project,
    options: Options,
) Report {
    var report: Report = .{
        .arena = .init(client.allocator),
    };

    apply(client, project, options, &report) catch |err| {
        report.failure = err;
    };

    return report;
}

fn apply(
    client: *Client,
    project: composeModel.Project,
    options: Options,
    report: *Report,
) !void {
    const service_order = try project.validateAndOrderServices(client.allocator);
    defer if (service_order) |order| client.allocator.free(order);

    const labels = options.labels;
    try labels.validate();
    var by_name: std.StringHashMapUnmanaged(usize) = .empty;
    defer by_name.deinit(client.allocator);
    for (project.services, 0..) |service, index| {
        if (service_order != null) try by_name.put(client.allocator, service.name, index);
        try runtime_config.validateLabels(service.runtime.labels, labels);
        if (service.healthcheck) |health| {
            if (health.start_interval_ns != 0) {
                const version = client.negotiated_version orelse return error.ApiVersionNotNegotiated;
                if (version.order(.{ .major = 1, .minor = 44 }) == .lt)
                    return error.HealthcheckStartIntervalUnsupported;
            }
        }
        for (service.depends_on) |dependency| {
            if (dependency.condition == .service_started) continue;
            if (options.dependency_timeout.nanoseconds <= 0 or
                options.dependency_poll_interval.nanoseconds <= 0)
                return error.InvalidDependencyTiming;
        }
    }

    const a = report.arena.allocator();
    // Resolve external donors before image pulls or project resource mutations.
    const external_modes = try resolveExternalNetworkModes(client, a, project.services);
    const missing_volumes = try volumes.prepare(client, project, labels, report);
    const network_label = labels.network;
    const hash_label = labels.hash;
    const service_label = labels.service;

    try report.cleanup_errors.ensureTotalCapacity(a, 2 * project.services.len + project.networks.len);
    try report.created_containers.ensureTotalCapacity(a, project.services.len);
    if (options.container_replacement == .on_config_change) {
        try report.replacement_recovery.ensureTotalCapacity(a, project.services.len);
    }
    try report.created_networks.ensureTotalCapacity(a, project.networks.len);

    const networks = try a.alloc(NetworkPlan, project.networks.len);
    const services = try a.alloc(ServicePlan, project.services.len);

    for (project.networks, networks) |network, *plan| {
        plan.* = .{
            .id = null,
            .labels = null,
        };

        if (network.configuration == .managed) {
            const hash = try digest(a, .{
                project.name,
                network.key,
                network.engine_name,
                network.configuration.managed,
            });

            plan.labels = try setLabels(
                labels,
                a,
                project.name,
                network_label,
                network.key,
                hash,
            );
        }

        const existing_network = client.networks().get(
            network.engine_name,
            .{},
        ) catch |err| {
            if (err != error.NotFound) return err;

            if (network.configuration == .external) return error.ExternalNetworkNotFound;

            continue;
        };
        defer existing_network.deinit();

        const network_value = existing_network.value;

        if (!eq(network_value.Name, network.engine_name)) return error.NetworkNameCollision;

        if (network.configuration == .managed) {
            if (!isOwned(labels, network_value.Labels, project.name, network_label) or
                !labelIs(network_value.Labels, network_label, network.key))
            {
                return error.NetworkNameCollision;
            }

            if (!labelIs(network_value.Labels, hash_label, stringField(plan.labels.?, hash_label).?) or
                !eq(network_value.Driver, network.configuration.managed.driver) or (network_value.Internal orelse false) != network.configuration.managed.internal)
            {
                return error.ConfigurationChanged;
            }
        }

        plan.id = try a.dupe(
            u8,
            network_value.Id orelse return error.InvalidDaemonResponse,
        );
    }

    // Inspect donors first so a replacement or creation propagates through the plan
    // without mutating resources or resolving service references to obsolete IDs.
    var replacement_count: usize = 0;
    var resolved_images: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer resolved_images.deinit(client.allocator);
    for (0..services.len) |position| {
        const index = if (service_order) |order| order[position] else position;
        const service = project.services[index];
        const plan = &services[index];
        const image_ref = try images.imageReference(a, project.name, service);
        const image = if (service.build != null)
            try images.buildImage(client, report, service, image_ref, options.build)
        else image: {
            const entry = try resolved_images.getOrPut(client.allocator, image_ref);
            if (!entry.found_existing) {
                entry.value_ptr.* = try images.resolveImage(client, a, image_ref, options);
            }
            break :image entry.value_ptr.*;
        };
        const env = try environment(a, service.environment);
        const attachments = try canonicalAttachments(a, service, project.networks);
        const donor: ?usize = if (service.network_mode) |mode| switch (mode) {
            .service => |name| by_name.get(name).?,
            else => null,
        } else null;
        const network_mode: ?[]const u8 = if (service.network_mode) |mode| switch (mode) {
            .bridge, .host, .none => @tagName(mode),
            .container => |reference| external_modes.get(reference).?,
            .service => switch (services[donor.?].action) {
                .reuse => |id| try configuration.containerNetworkMode(a, id),
                .create, .replace => null,
            },
        } else attachments[0].name;

        const restart = configuration.restartPolicy(service.restart);
        const healthcheck = configuration.configureHealthcheck(service.healthcheck);
        const runtime = try runtime_config.canonical(a, service.runtime);
        const ports = try configuration.canonicalPorts(a, service.ports);
        const mounts = try configuration.configureMounts(a, service.mounts, project.volumes);
        const identity = .{
            project.name,
            service.name,
            image_ref,
            image,
            service.command,
            env,
            attachments,
        };
        // Keep existing hashes for services without runtime overrides. Hash declared
        // links and modes, not Docker IDs, and check if their targets will be replaced.
        const hash = if (!runtime.isEmpty())
            try digest(a, identity ++ .{.{
                .runtime = runtime,
                .healthcheck = healthcheck,
                .network_mode = service.network_mode,
                .mounts = mounts,
                .ports = ports,
                .restart = restart,
            }})
        else if (healthcheck) |health|
            try digest(a, identity ++ .{.{
                .healthcheck = health,
                .network_mode = service.network_mode,
                .mounts = mounts,
                .ports = ports,
                .restart = restart,
            }})
        else if (service.network_mode) |mode|
            try digest(a, identity ++ .{.{
                .network_mode = mode,
                .mounts = mounts,
                .ports = ports,
                .restart = restart,
            }})
        else if (mounts) |configured|
            try digest(a, identity ++ .{.{ .mounts = configured, .ports = ports, .restart = restart }})
        else if (ports.len != 0)
            try digest(a, identity ++ .{.{ .ports = ports, .restart = restart }})
        else if (restart) |policy|
            try digest(a, identity ++ .{policy})
        else
            try digest(a, identity);

        var host: Value = .{ .object = .empty };
        try host.object.put(a, "NetworkMode", if (network_mode) |mode|
            .{ .string = mode }
        else
            .null);
        if (restart) |policy| {
            try host.object.put(a, "RestartPolicy", try policy.toJson(a));
        }
        const exposed_ports = try configuration.configurePorts(a, ports, &host);
        if (mounts) |configured| try host.object.put(a, "Mounts", configured);
        try runtime_config.applyHost(a, runtime, &host.object);

        const effective_name = try composeModel.effectiveContainerName(a, project.name, service);
        // Replacement recovery can outlive a caller-owned project.
        const plan_name = if (service.container_name != null and options.container_replacement == .on_config_change)
            try a.dupe(u8, effective_name)
        else
            effective_name;

        plan.* = .{
            .name = plan_name,

            .action = .create,
            .request = .{
                .config = .{
                    .Image = image,
                    .Cmd = service.command,
                    .Env = env,
                    .Healthcheck = healthcheck,
                    .ExposedPorts = exposed_ports,
                    .Labels = try setLabels(
                        labels,
                        a,
                        project.name,
                        service_label,
                        service.name,
                        hash,
                    ),
                },
                .host_config = host,
                .networking_config = if (service.network_mode == null)
                    try configuration.configureNetworking(a, attachments)
                else
                    null,
            },
            .network_donor = if (network_mode == null) donor.? else null,
        };
        try runtime_config.applyConfig(a, runtime, &plan.request.config);
        const links_changed = if (runtime.links.len != 0)
            try configureLinks(a, project, runtime.links, by_name, services, plan)
        else
            false;

        const backup_name = if (options.container_replacement == .on_config_change) blk: {
            const name = try a.print("{s}-dockerz-rollback", .{plan.name});
            if (client.containers().get(name)) |backup| {
                defer backup.deinit();
                const id = try a.dupe(u8, backup.value.Id orelse return error.InvalidDaemonResponse);
                recordRecovery(report, plan.name, id);
                return error.ContainerBackupNameCollision;
            } else |err| {
                if (err != error.NotFound) return err;
            }
            break :blk name;
        } else null;

        const inspected = client.containers().get(
            plan.name,
        ) catch |err| {
            if (err == error.NotFound) continue;
            return err;
        };
        defer inspected.deinit();

        const value = inspected.value;
        if (service.container_name != null) {
            const actual_name = value.Name orelse return error.InvalidDaemonResponse;
            const normalized = if (std.mem.startsWith(u8, actual_name, "/")) actual_name[1..] else actual_name;
            if (!eq(normalized, plan.name)) return error.ContainerNameCollision;
        }
        const config = value.Config orelse
            return error.ContainerNameCollision;

        if (!isOwned(labels, config.Labels, project.name, service_label) or
            !labelIs(config.Labels, service_label, service.name))
        {
            return error.ContainerNameCollision;
        }

        const mode_changed = if (service.network_mode != null)
            if (network_mode) |mode| !eq(
                stringField(value.HostConfig orelse .null, "NetworkMode"),
                mode,
            ) else true
        else
            false;
        if (!labelIs(config.Labels, hash_label, hash) or
            !eq(value.Image, image) or mode_changed or links_changed)
        {
            if (options.container_replacement == .reject) return error.ConfigurationChanged;
            const state = value.State orelse return error.InvalidDaemonResponse;
            if (state.Paused == true or state.Restarting == true) return error.ContainerNotReadyForReplacement;
            plan.action = .{ .replace = .{
                .id = try a.dupe(u8, value.Id orelse return error.InvalidDaemonResponse),
                .backup_name = backup_name.?,
                .was_running = state.Running orelse return error.InvalidDaemonResponse,
            } };
            replacement_count += 1;
            continue;
        }

        try configuration.checkRestartPolicy(value.HostConfig, restart);
        if (service.network_mode == null) try checkAttachments(value, service, project, networks);

        plan.action = .{ .reuse = try a.dupe(u8, value.Id orelse return error.InvalidDaemonResponse) };
    }

    // A name miss can mean the service was renamed, not that it is new.
    for (services) |plan| {
        if (plan.action == .create) {
            const existing = try client.containers().list(.{
                .all = true,
                .filters = try ownership.projectFilters(a, labels, project.name),
            });
            defer existing.deinit();
            for (existing.value) |container| {
                if (!isOwned(labels, container.Labels, project.name, service_label)) continue;
                for (project.services, services) |service, candidate| {
                    if (candidate.action == .create and labelIs(container.Labels, service_label, service.name))
                        return error.ContainerNameChanged;
                }
            }
            break;
        }
    }

    const pending = try a.alloc(PendingReplacement, replacement_count);
    var pending_count: usize = 0;
    errdefer {
        var index = report.created_containers.items.len;
        while (index > 0) {
            index -= 1;
            cleanup.removeContainer(client, report.created_containers.items[index].value.Id, options, report);
        }

        // Backups were recorded in create order; restore dependencies first.
        for (pending[0..pending_count]) |entry| {
            restore(client, entry, report);
        }

        index = if (report.replacement_recovery.items.len == 0) report.created_networks.items.len else 0;
        while (index > 0) {
            index -= 1;
            cleanup.removeNetwork(client, report.created_networks.items[index].value.Id, report);
        }
    }

    // Leave named volume data intact if bring-up fails after this point.
    try volumes.create(client, project.name, labels, missing_volumes, report);

    for (project.networks, networks) |network, *plan| {
        if (plan.id != null) continue;

        const config = network.configuration.managed;
        const created = try client.networks().create(.{
            .Name = network.engine_name,
            .Driver = config.driver,
            .Internal = config.internal,
            .Labels = plan.labels,
        });

        report.created_networks.appendAssumeCapacity(created);
        plan.id = created.value.Id;
    }

    for (0..services.len) |position| {
        const index = if (service_order) |order| order[position] else position;
        const plan = &services[index];
        if (plan.network_donor) |donor| {
            const id = services[donor].action.reuse;
            plan.request.host_config.?.object.getPtr("NetworkMode").?.* = .{
                .string = try configuration.containerNetworkMode(a, id),
            };
        }
        var replacement: ?*PendingReplacement = null;
        if (plan.action == .replace) {
            const entry = &pending[pending_count];
            entry.* = .{ .name = plan.name, .backup = plan.action.replace };
            pending_count += 1;
            replacement = entry;

            entry.backup.uncertain = .stop_or_rename;
            if (entry.backup.was_running) {
                try client.containers().stop(entry.backup.id, options.stop);
                entry.backup.stopped = true;
            }
            try client.containers().rename(entry.backup.id, entry.backup.backup_name);
            entry.backup.renamed = true;
            entry.backup.uncertain = .create;
        }

        if (plan.action != .reuse) {
            const created = try client.containers().create(
                plan.request,
                .{ .name = plan.name },
            );

            report.created_containers.appendAssumeCapacity(created);
            if (replacement) |entry| {
                entry.backup.uncertain = .none;
            }
            plan.change = if (replacement != null) .updated else .created;
            plan.action = .{ .reuse = created.value.Id };
        }
    }

    const engine = client.containers();
    for (0..services.len) |position| {
        const index = if (service_order) |order| order[position] else position;
        const service = &project.services[index];
        const plan = &services[index];
        var restart = false;
        for (service.depends_on) |dependency| {
            const target = if (by_name.get(dependency.service)) |found| &services[found] else null;
            const result: anyerror!void = if (target) |prerequisite|
                readiness.wait(engine, prerequisite.action.reuse, dependency.condition, options)
            else
                error.DependencyMissing;
            result catch |err| {
                const fatal = dependency.required or !readiness.isUnavailable(err);
                try report.recordDependency(service.name, dependency.service, err, fatal);
                if (fatal) return err;
                continue;
            };
            if (dependency.restart and target.?.change == .updated) restart = true;
        }

        if (restart and plan.change == .none) {
            try engine.restart(plan.action.reuse, .{
                .signal = options.stop.signal,
                .timeout_seconds = options.stop.timeout_signal,
                .timeout = options.stop.timeout,
            });
            plan.change = .updated;
        } else {
            try engine.start(plan.action.reuse, .{});
        }
    }

    // Delete dependent backups first so Docker can release their donors.
    while (pending_count > 0) {
        pending_count -= 1;
        const entry = pending[pending_count];
        client.containers().remove(entry.backup.id, .{}) catch |err| {
            if (err != error.NotFound) {
                recordRecovery(report, entry.name, entry.backup.id);
                report.record(.{
                    .kind = .container,
                    .id = entry.backup.id,
                    .operation = .remove,
                    .err = err,
                });
            }
        };
    }
}

fn configureLinks(
    a: std.mem.Allocator,
    project: composeModel.Project,
    links: []const @import("../runtime.zig").Link,
    by_name: std.StringHashMapUnmanaged(usize),
    plans: []const ServicePlan,
    plan: *ServicePlan,
) !bool {
    var host_links: std.json.Array = try .initCapacity(a, links.len);
    var changed = false;
    for (links) |link| {
        const index = by_name.get(link.service).?;
        const target = plans[index];
        changed = changed or target.action != .reuse;
        const wire: Value = .{ .string = try a.print("{s}:{s}", .{ target.name, link.alias }) };
        host_links.appendAssumeCapacity(wire);

        // On user-defined networks Docker uses endpoint links for scoped aliases.
        if (plan.request.networking_config) |*networking| {
            const endpoints = &networking.EndpointsConfig.?.object;
            for (project.services[index].networks) |attachment| {
                const name = project.networks[attachment.network_index].engine_name;
                const endpoint = endpoints.getPtr(name) orelse continue;
                const entry = try endpoint.object.getOrPut(a, "Links");
                if (!entry.found_existing) entry.value_ptr.* = .{ .array = .init(a) };
                try entry.value_ptr.array.append(wire);
            }
        }
    }
    try plan.request.host_config.?.object.put(a, "Links", .{ .array = host_links });
    return changed;
}

fn resolveExternalNetworkModes(
    client: *Client,
    a: std.mem.Allocator,
    services: []const composeModel.Service,
) !std.StringHashMapUnmanaged([]const u8) {
    var modes: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (services) |service| {
        const mode = service.network_mode orelse continue;
        if (mode != .container) continue;
        const reference = mode.container;
        const entry = try modes.getOrPut(a, reference);
        if (entry.found_existing) continue;

        const donor = client.containers().get(reference) catch |err| switch (err) {
            error.NotFound => return error.ExternalContainerNotFound,
            else => return err,
        };
        defer donor.deinit();
        const id = donor.value.Id orelse return error.InvalidDaemonResponse;
        if (id.len == 0) return error.InvalidDaemonResponse;
        const state = donor.value.State orelse return error.InvalidDaemonResponse;
        const running = state.Running orelse return error.InvalidDaemonResponse;
        if (!running or state.Restarting == true)
            return error.ExternalContainerNotRunning;

        entry.value_ptr.* = try configuration.containerNetworkMode(a, id);
    }
    return modes;
}

fn recordRecovery(report: *Report, name: []const u8, id: []const u8) void {
    report.replacement_recovery.appendAssumeCapacity(.{ .container_name = name, .backup_id = id });
}

fn restore(client: *Client, entry: PendingReplacement, report: *Report) void {
    if (restoreOriginal(client, entry)) |failure| {
        recordRecovery(report, entry.name, entry.backup.id);
        report.record(.{
            .kind = .container,
            .id = entry.backup.id,
            .operation = failure.operation,
            .err = failure.err,
        });
    }
}

const RestoreFailure = struct {
    operation: ReportOperation,
    err: anyerror,

    const ReportOperation = @import("report.zig").CleanupError.Operation;
};

fn restoreOriginal(client: *Client, entry: PendingReplacement) ?RestoreFailure {
    var renamed = entry.backup.renamed;
    var stopped = entry.backup.stopped;
    switch (entry.backup.uncertain) {
        .none => {},
        .stop_or_rename => {
            const original = client.containers().get(entry.backup.id) catch |err|
                return .{ .operation = .inspect, .err = err };
            defer original.deinit();
            const name = original.value.Name orelse
                return .{ .operation = .inspect, .err = error.InvalidDaemonResponse };
            const running = if (original.value.State) |state| state.Running else null;
            stopped = entry.backup.was_running and !(running orelse
                return .{ .operation = .inspect, .err = error.InvalidDaemonResponse });
            const normalized = if (std.mem.startsWith(u8, name, "/")) name[1..] else name;
            renamed = std.mem.eql(u8, normalized, entry.backup.backup_name);
            if (!renamed and !std.mem.eql(u8, normalized, entry.name))
                return .{ .operation = .inspect, .err = error.ContainerNameCollision };
        },
        .create => {
            if (client.containers().get(entry.name)) |existing| {
                existing.deinit();
                return .{ .operation = .inspect, .err = error.ContainerReplacementUncertain };
            } else |err| {
                if (err != error.NotFound) return .{ .operation = .inspect, .err = err };
            }
        },
    }

    if (renamed) {
        client.containers().rename(entry.backup.id, entry.name) catch |err| {
            return .{ .operation = .rename, .err = err };
        };
    }

    if (stopped) {
        client.containers().start(entry.backup.id, .{}) catch |err| {
            return .{ .operation = .start, .err = err };
        };
    }
    return null;
}
