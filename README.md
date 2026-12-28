# dockerz

Docker bindings for Zig

## Docker Compose support

The Compose loader accepts a single YAML document from memory and returns an arena-owned `LoadedProject`. The caller supplies the YAML and calls `LoadedProject.deinit()` when finished.

Supported fields:

- Project: `name`, `services`, `networks`, `volumes`.
- Service: `image`, `build`, `container_name`, `command`, `environment`, `env_file`, `networks`, `network_mode`, `restart`, `ports`, `volumes`, `healthcheck`, `depends_on`.
- Service runtime: `entrypoint`, `working_dir`, `user`, `hostname`, `domainname`, `tty`, `stdin_open`, `stop_signal`, `stop_grace_period`, `init`, `labels`, `extra_hosts`, `dns`, `expose`, `links`, `deploy.resources`, `shm_size`, `privileged`, `cap_add`, `cap_drop`, `read_only`, `sysctls`, `ulimits`.
- Network: `name`, `driver`, `internal`, `external`.
- Service network attachment: `aliases`.
- Named volume: `name`, `external`, `driver` (managed volumes support `local` only).

Each service requires `image` or `build`. Managed networks currently support only the `bridge` driver. External networks reference existing Docker networks; loading does not check their existence.

Commands accept string or list form. Environment entries and service networks accept mapping or list form. Services without `networks` or `network_mode` use the project's default network.

### Service runtime settings

`entrypoint` accepts a string split into arguments or a list of arguments. An
omitted or `null` value inherits the image entrypoint; `[]` or `""` clears it.
When overriding the entrypoint, specify `command` if it needs arguments from
the image’s default command.

`stop_signal` and `stop_grace_period` set Docker’s per-container stop defaults.
Docker accepts a whole number of seconds, so `2.5s` becomes `2s`. An explicit
signal or grace period in `ExecutionOptions.stop` overrides the stored default
when dockerz stops the container.

`labels` and `sysctls` accept maps or lists of `key=value` strings. Bare labels
have empty values. User labels cannot use `com.docker.compose.*` or a configured
ownership label key. `extra_hosts` accepts a map or a list of `host=IP` (or
`host:IP`) strings, including IPv6 literals and `host-gateway`. `dns` accepts an
IP address or a list of addresses. `expose` takes a list of container ports or
ranges, such as `"8000-8002/udp"`; it does not publish ports on the host.

`links` accepts `service` or `service:alias`. A linked service must share a
network with its dependent. Links also order creation, startup, and teardown.
On user-defined networks, links are scoped to the shared networks; prefer
network aliases for new stacks.

`deploy.resources.limits` supports `cpus`, `memory`, and `pids`;
`deploy.resources.reservations` supports `memory`. Nonzero CPU reservations
require Swarm and are rejected. Memory and `shm_size` accept bytes or binary
unit suffixes such as `128m` and `1.5GiB`. `ulimits` accepts a single limit or a
`soft`/`hard` pair per name; `-1` means unlimited. The daemon determines which
limits, capabilities, and sysctls its platform supports.

Changes to runtime settings use the existing container replacement policy.

### Network mode

Set `network_mode` instead of service-level `networks`:

- `bridge` uses Docker's built-in bridge rather than the project's default network.
- `host` uses the daemon host's network; support depends on the daemon platform.
- `none` gives the container no external network connectivity.
- `service:db` shares the `db` service's network namespace and implicitly orders it before the dependent. Use `downProject()` for dependency-ordered teardown.
- `container:my-db` shares the network namespace of an already running container by name or ID. Compose does not manage that container.

Do not set `ports` with `host` or either namespace-sharing mode. For namespace sharing, publish ports on the container whose network namespace is shared.

`restart` accepts `"no"` (the default), `always`, `unless-stopped`, `on-failure`,
or `on-failure:N` (for example, `on-failure:3`). An omitted or zero retry limit
allows unlimited retries. Docker applies this policy when the container exits.
If an existing service container has a different restart policy, `Executor.up()`
reports `ConfigurationChanged` rather than updating or replacing the container.

`ports` publishes individual TCP or UDP ports. Use quoted short entries
(`"127.0.0.1:8080:80/tcp"`, `"[::1]:8080:80"`, or `"80"` for an assigned
host port), or long entries with `target` and optional `published`, `host_ip`,
and `protocol` fields. TCP is the default. Omitting the published port or
setting it to `0` lets Docker pick one. Omitting `host_ip` uses Docker's default
binding, which can expose the port on all host interfaces. Port ranges and
Swarm publishing options are not supported. Changing a published port on an
existing service reports `ConfigurationChanged`; reordering entries does not.

### Compose volumes and bind mounts

Declare named volumes under top-level `volumes`. A managed volume defaults to
`<project>_<key>`; use `name` to set the exact Docker name. An `external: true`
volume must already exist and uses its key as the Docker name unless `name` is
set. `up()` rejects managed name collisions and does not adopt external volumes.

Service mounts accept `data:/data[:ro|rw]`, `/host/path:/target[:ro|rw]`, or long
form with `type: volume|bind`, `source`, `target`, and optional `read_only`.
Relative binds require an explicit `LoadOptions.bind_base_dir` on the daemon host.
A bind source must already exist; unlike Docker Compose short syntax, dockerz
does not create missing host directories. Anonymous mounts, Windows paths,
driver options, and mount sub-options are not supported.

Plain `Executor.down()` and failed `up()` preserve named volumes. The
`Report.ensured_volumes` list names managed volumes confirmed by `up()`, including
ones that already existed. To **delete volume data**, explicitly call
`Executor.downWithVolumes(project, options)`. It removes only declared volumes
with matching ownership labels, never forces removal, and skips volume deletion
if a project container could not be removed. External volumes and bind paths are
never removed. Serialize operations for the same project: Docker doesn’t provide
an atomic inspect-and-delete operation.

Project-name precedence is an explicit caller override, the document's `name`, then a caller-provided fallback. Directory-name discovery is not performed.

Unsupported behavior-bearing fields are rejected. Extension fields prefixed with `x-` are ignored when checking configuration fields. The obsolete top-level `version` field is accepted but has no effect.

### Container names in Compose

Set `container_name: my-web` on a service to use that exact Docker name.
Without it, the name is `<project>-<service>-1`. `depends_on` and the default
network alias still use the YAML service key. Names must be unique on the
daemon; Compose rejects duplicate effective names within the project.

If adding, changing, or removing `container_name` would rename an existing
owned container, `up()` reports `ContainerNameChanged`, even with replacement
enabled. To apply the new name, run `downProject()` and then `up()`. This
interrupts the project but preserves its named volumes.

### Healthchecks and service readiness

Use `healthcheck` to override a service image’s probe. `test` accepts a shell
command string or a list starting with `CMD`, `CMD-SHELL`, or `NONE`.
`disable: true` and `test: [NONE]` turn off the probe. Omitted settings inherit
from the image. `interval`, `timeout`, `start_period`, and `start_interval`
take durations such as `500ms` or `1m30s`; `retries` takes an integer.
`start_interval` requires Engine API 1.44 or newer. Changing a healthcheck on an
existing container follows the normal `container_replacement` policy.

```yaml
name: demo
services:
  web:
    image: nginx
    depends_on:
      cache:
        condition: service_healthy
      migrate:
        condition: service_completed_successfully
  cache:
    image: redis
    healthcheck:
      test: [CMD, redis-cli, ping]
      interval: 2s
      timeout: 1s
      retries: 5
  migrate:
    image: example/migrate:1
```

`depends_on: [cache]` is shorthand for `service_started`: Docker has accepted
the dependency’s start, but the application may not be ready.
`service_healthy` requires Docker to report `healthy` using a service or image
probe and fails if the dependency is unhealthy, has no probe, or exits.
`service_completed_successfully` waits for the dependency to exit with code
zero. A later `up()` can start an exited job again; use an idempotent migration.

`up()` checks readiness before **starting** a dependent; it may already have
created its container. The defaults are 120 seconds per readiness wait and a
200 ms polling interval. Set `ExecutionOptions.dependency_timeout` and
`.dependency_poll_interval` to tune them. A required readiness failure goes
through normal rollback. `Report.dependency_failure` names both services and
the error. With `required: false`, an absent or unready dependency is recorded
in `Report.dependency_warnings` instead. This does not suppress errors creating
or starting a service in the project, or unexpected daemon errors.

`restart: true` on a dependency edge restarts a reused dependent after `up()`
explicitly replaces or restarts its dependency and the condition is satisfied.
It does not react to autonomous Docker restarts. Rollback restores replaced
containers but cannot undo a restart already performed on a reused container.

Unknown required, duplicate, self-referencing, and cyclic dependencies fail
validation. When constructing a `compose.Service` in Zig, use dependency
records such as `.depends_on = &.{.{ .service = "cache" }}`.

Use `Executor.downProject(project, options)` to remove dependents before
their dependencies while preserving volumes. `Executor.downWithVolumes()`
uses the same order before removing eligible volumes. Both remove owned
containers absent from the model first, in discovery order.
`Executor.down(project_name, options)` has no dependency graph and retains
discovery order.

Loading only constructs and validates the project; it does not create Docker resources.

### YAML parser limitations

The pinned YAML dependency currently rejects some valid nested flow mappings, including `services: {web: {image: nginx}}`. Use block mappings for Compose declarations.

### Replacing owned containers

Set `ExecutionOptions.container_replacement` to `.on_config_change` to replace an owned container whose desired configuration changes. The default, `.reject`, continues to report `ConfigurationChanged`. Serialize `up()` and `down()` per project, including across deployer processes.

Replacement can interrupt service. Docker accepting the new start does not prove application readiness. Named volumes are preserved, but container writable layers are discarded after successful replacement, and rollback does not undo writes to shared storage.

If `Report.replacement_recovery` is non-empty, inspect the canonical container name and the reported backup ID before retrying. An opt-in `up()` refuses to proceed while a reserved backup name is occupied. A backup deletion failure after successful starts leaves the new containers running; do not treat it as permission to tear them down.

To check port rebinding and named-volume retention on a local Docker daemon, run
`zig build test -Ddocker-integration=true -Dtest-filter='Compose replacement integration'`.
The test uses Alpine 3.21 and 3.22 and creates and removes an isolated test project.

### Building service images

Use `build: .` for a local context with a `Dockerfile`, or use the long form:

```yaml
name: demo
services:
  web:
    image: example/web:dev
    build:
      context: ./web
      dockerfile: docker/Devfile
      args:
        MODE: development
      target: dev
      no_cache: false
      pull: false
```

Pass the Compose file’s directory as a borrowed `std.Io.Dir` to `up()`:

```zig
var report = executor.up(loaded.value, .{
    .build = .{ .context_dir = project_dir },
    .container_replacement = .on_config_change,
});
defer report.deinit();
```

Paths are relative POSIX paths beneath `project_dir`; `dockerfile` is relative
to the build context. Absolute paths, parent traversal, and symlinked context
directories or Dockerfiles are rejected. The context is packed on the client
and uploaded to the daemon, so a remote daemon does not need the same files.
`.dockerignore` filters the archive before upload; `<Dockerfile>.dockerignore`
takes precedence when present. The selected Dockerfile is always included.
The completed archive is buffered in memory, with a default 64 MiB limit per
build. Set `.build.max_context_bytes` to change it.

A service with `build` submits a build on each `up()` and uses Docker’s layer
cache unless `no_cache: true` is set. If `image` is present, it names the build
output; otherwise the tag is the lowercase `<project>-<service>`. The
`.image_pull` execution option only applies to image-only services. Use
`build.pull: true` to refresh Dockerfile base images, and
`.build.registry_config` for private base-image credentials.

`up()` resolves the resulting image ID before changing containers. The same
image ID and configuration reuse the existing container; a changed image
requires `.container_replacement = .on_config_change`. On a build failure,
`report.build_failure` names the service and includes Docker’s message when
available. Build output images are not removed by `down()`.

The builder uses Docker’s classic `/build` backend. `args` accepts mapping or
`KEY=value` list form and does not inherit values from the host environment.
Remote contexts, `pull_policy`, and BuildKit-specific Compose fields such as
`secrets` and `ssh` are not supported.

### Refreshing a mutable image tag

For image-only services, `up()` uses a cached image and pulls only when it is missing. To check for updates to a tag such as `myapp:stable` each time you deploy:

```zig
var report = executor.up(project, .{
    .image_pull = .always,
    .container_replacement = .on_config_change,
});
defer report.deinit();
```

Each distinct image reference is pulled once during preflight. If Docker resolves the tag to the same image ID and the service configuration is unchanged, the container is reused. A changed image ID requires the replacement opt-in shown above; a pull or image inspection failure aborts before any container is stopped. The application still decides when to call `up()`.

### Environment handling

Interpolation is opt-in. Pass values from your application to resolve YAML values such as `image: "nginx:${TAG}"` before validation:

```zig
var loaded = try compose.load(allocator, source, .{
    .name = "demo",
    .interpolation = .{
        .variables = &.{.{ .name = "TAG", .value = "stable" }},
    },
});
defer loaded.deinit();
```

Omitting `.interpolation` leaves dollar expressions unchanged. Passing `.interpolation = .{}` enables defaults and escaping with no supplied variables. Unlike Docker Compose, an unresolved `$VAR` or `${VAR}` returns `error.MissingVariable` instead of warning and substituting an empty string. Use `${VAR:-default}` to fall back for both missing and empty values, or `${VAR-default}` to fall back only when missing. Use `$$` for a literal dollar with interpolation enabled.

With an optional `.interpolation.diagnostic`, callers can read `text()` and `fieldPath()` after an expansion error without exposing resolved values.

The loader does not read process variables or discover a project `.env` file. Pass a
project interpolation value into a container explicitly with `TAG: "${TAG}"`
under `environment`; bare `environment` entries do not inherit interpolation values.

#### Service `env_file`

Use `env_file: ./app.env` or a list of files. A list can mix paths and mappings:

```yaml
services:
  app:
    image: myapp
    env_file:
      - ./defaults.env
      - path: ./local.env
        required: false
      - path: ./literal.env
        format: raw
    environment:
      LOG_LEVEL: info
```

Pass the directory containing the Compose file to `compose.load`:

```zig
var loaded = try compose.load(allocator, source, .{
    .name = "demo",
    .env_files = .{ .io = io, .dir = compose_dir },
});
defer loaded.deinit();
```

The loader reads files from the application's filesystem, not the Docker daemon.
Relative paths are resolved from `compose_dir`; absolute paths are allowed.
The directory is not a sandbox: enable file access only for trusted Compose input.
Each file is limited to 1 MiB by default; set `.env_files.max_file_bytes` to change it.
`required: false` skips a missing file, but malformed or unreadable files still fail.

Later files override earlier files. Inline `environment` wins over every file,
including explicit empty values and bare or null entries that unset a variable.
Normal files support `KEY=value`, `KEY: value`, bare keys to unset, comments, and
quoted values. Unquoted and double-quoted values expand variables from caller
interpolation settings, preceding file assignments, and inline service values,
in that order. Unresolved simple references become empty; single-quoted values
do not expand. `format: raw` preserves everything after `=`, including quotes,
whitespace, and dollar signs.

File values affect only the service's container environment. They do not feed
back into YAML interpolation. `load` snapshots the merged values; reload the
Compose source after editing an env file before calling `up()` again.

#### Parsing supplied `.env` contents

If your application already has the file contents, parse them separately and pass the result to the loader:

```zig
var diagnostic: compose.DotEnvDiagnostic = .{};
var parsed = try compose.parseDotEnv(allocator, dotenv_bytes, .{
    .diagnostic = &diagnostic,
});
defer parsed.deinit();

var loaded = try compose.load(allocator, source, .{
    .name = "demo",
    .interpolation = .{ .variables = parsed.variables },
});
defer loaded.deinit();
```

The parser accepts `KEY=value` assignments, empty values, single- or double-quoted values on one line, and LF or CRLF line endings. `#` begins a comment at the start of a line or after whitespace outside quotes. Dollar signs and backslashes are literal; this is not the Docker Compose CLI’s `.env` format. Duplicate names and malformed assignments return an error; if supplied, `diagnostic.line` gives the one-based line number without exposing the value.

The application decides where to get the bytes and how to merge file values with other settings. The parsed result owns its variables, and the loaded project owns its resolved configuration.

### Engine errors, restart deadlines, and TLS

Use a caller-owned diagnostic when you need the HTTP status and Docker's message. The operation still returns its usual Zig error. If reading or decoding the error body fails, `details_error` preserves that failure alongside the HTTP status.

```zig
var diagnostic: engine.RequestDiagnostic = .{};
defer diagnostic.deinit();

const inspected = client.requestScope(&diagnostic).containers().get(id) catch |err| {
    if (diagnostic.docker_error) |details| {
        if (details.message) |message| std.log.err("Docker inspect failed: {s}", .{message});
    }
    return err;
};
defer inspected.deinit();
```

Create a fresh scope for each operation. Starting another scope with the same diagnostic clears its previous message; other requests do not touch it. An interactive exec session does not retain the diagnostic used to open it. For subsequent session requests, pass an optional diagnostic to `session.exitCode(diagnostic)` or in `session.resize()` options. WebSocket handshake errors do not expose Docker's HTTP response through this API.

Select an exact API version or call `connect()` before sharing a client between tasks. Use an allocator that supports the calling tasks, give each overlapping operation its own diagnostic, and finish requests and close streams and sessions before deinitializing the client.

`RestartOptions.timeout_seconds` controls Docker's stop grace period. `RestartOptions.timeout` independently controls the HTTP deadline and defaults to `.none`, matching stop operations.

TCP transport uses HTTP when `tls` is null and HTTPS when it is configured. An empty TLS configuration uses system CA trust. Custom CAs and mutual-TLS client certificates are supported. TLS paths and directory handles are borrowed and must remain valid for the client's lifetime.
With the pinned TLS dependency, use a DNS hostname matching the server certificate. An IP-SAN-only connection was observed to fail hostname validation. Server verification remains enabled by default.

### API version and response limits

By default, `Client.init()` performs no network I/O. Call `client.connect()` to
negotiate the highest API version supported by both dockerz and the daemon.
Set `.api_version = .{ .exact = version }` to use that version immediately:
`connect()` then does nothing, and there is no `/version` probe or fallback.
Pins outside dockerz's supported range (`1.40`–`1.55`) fail at initialization
with `error.UnsupportedApiVersion`. The daemon can still reject the pin when
you send a request. Unversioned endpoints such as `system().version()` remain
available.

```zig
var client = try engine.Client.init(allocator, io, .{
    .api_version = .{ .exact = .{ .major = 1, .minor = 47 } },
    .response_body_limit = 32 * 1024 * 1024,
    .error_body_limit = 64 * 1024,
});
defer client.deinit();
```

`response_body_limit` defaults to 8 MiB for buffered success bodies.
`error_body_limit` defaults to 1 MiB for diagnostic bodies. An oversized
success returns `error.ResponseTooLarge`; an oversized error keeps its usual
HTTP error and sets `details_error` to `error.ResponseTooLarge` if you requested
diagnostics. `Client.RequestOptions.max_body_bytes` can lower either limit for
one call; some endpoints already set a smaller cap. These limits don't cap
bytes read through a streaming response's reader or an upgraded session.

### Environment and Docker context discovery

Use `engine.discoverClientConfig` to resolve daemon transport and TLS settings from `DOCKER_HOST`, `DOCKER_TLS_VERIFY`, `DOCKER_TLS`, `DOCKER_CERT_PATH`, `DOCKER_CONTEXT`, `DOCKER_CONFIG`, and Docker CLI context metadata under `contexts/meta` and `contexts/tls`:

```zig
var discovered = try engine.discoverClientConfig(allocator, io, .{
    .environ = init.environ,
});
defer discovered.deinit();

var client = try engine.Client.init(allocator, io, discovered.config);
defer client.deinit();
```

Precedence matches the Docker CLI: explicit `host` override, `DOCKER_HOST`, explicit `context` override, `DOCKER_CONTEXT`, `currentContext` in `<docker_config_dir>/config.json`, then `default_unix_socket` (`/var/run/docker.sock`). Keep `discovered` alive until after `client.deinit()` because `Client` borrows the discovered TLS file paths. `ssh://` and Windows named-pipe hosts are not supported and return `error.UnsupportedDockerHostScheme`.

### Configurable ownership labels

The Compose executor uses Docker labels to identify resources it manages and detect configuration changes. Configure label keys through `compose.ExecutionOptions.labels`; omitted fields retain their defaults.

| Field     | Default key                  | Value                                                    |
| --------- | ---------------------------- | -------------------------------------------------------- |
| `managed` | `io.dockerz.managed`         | `"true"`                                                 |
| `project` | `com.docker.compose.project` | Project name                                             |
| `service` | `com.docker.compose.service` | Service name; applied to containers                      |
| `network` | `com.docker.compose.network` | Logical Compose network key; applied to managed networks |
| `volume`  | `com.docker.compose.volume`  | Logical Compose volume key; applied to managed volumes   |
| `hash`    | `com.dockerz.config-hash`    | Configuration hash                                       |

For example, override the managed and configuration-hash keys while retaining the standard Compose keys:

```zig
const options: compose.ExecutionOptions = .{
    .labels = .{
        .managed = "com.example.managed",
        .hash = "com.example.config-hash",
    },
};

var report = executor.up(loaded.value, options);
defer report.deinit();
try checkReport(&report);
```

Pass the same label configuration when tearing down the project:

```zig
var report = executor.down(project_name, options);
defer report.deinit();
try checkReport(&report);
```

These options customize label keys, not their values. Use distinct, non-empty keys. Custom strings are borrowed and must remain valid throughout the operation.

Keep label configuration consistent across application runs. Changing keys does not migrate or relabel existing resources: `up()` may report ownership collisions or configuration changes, and `down()` may no
longer discover resources created with previous keys.

External networks and volumes are not labeled or adopted as managed resources.

## Public API

The library exposes two feature namespaces:

- `dockerz.engine`: Docker client, configuration, API models, version information, and resource-specific APIs.
- `dockerz.compose`: project loading, project models, execution options, the executor, and execution reports.

### Container names in the Engine API

Pass `.{ .name = "my-web" }` as the second argument to
`client.containers().create(request, options)`. Pass `.{}` to let Docker
generate a name. The name is a query parameter, separate from the JSON request.
Docker reports an occupied name as `error.Conflict`.

### Typed HostConfig, NetworkingConfig, and Filters

Use `engine.HostConfigBuilder`, `engine.NetworkingConfigBuilder`, and `engine.StringMapBuilder` instead of manually assembling `std.json.Value` maps for `containers().create()`:

```zig
var host = try engine.HostConfigBuilder.fromSpec(allocator, .{
    .network_mode = .host,
    .restart_policy = .unless_stopped,
    .port_bindings = &.{
        .{ .container_port = 80, .host_ip = "127.0.0.1", .host_port = 8080 },
    },
});
defer host.deinit();

const created = try client.containers().create(.{
    .config = .{
        .Image = "alpine",
        .ExposedPorts = host.exposedPorts(),
    },
    .host_config = host.value(),
}, .{});
defer created.deinit();
```

`NetworkMode` also accepts `.bridge`, `.none`, `.{ .named = "my-net" }`, and `.{ .container = "donor" }` (`service:<name>` is Compose syntax only).

List, search, prune, and event options accept typed `.filter` structs (such as `.{ .statuses = &.{ .running }, .labels = &.{ .{ .key = "env", .value = "prod" } } }`) alongside raw `.filters` JSON strings, or `engine.FilterBuilder` for custom keys. Do not pass both `.filter` and `.filters` on the same call.

For `pull`, `push`, and `build`, construct credentials with `engine.RegistryAuth.credentials(...)`, pass `registry_config` entries to `BuildOptions`, or parse Docker CLI `"auths"` with `engine.parseDockerConfigAuths(allocator, config_json_bytes)`.

### Container logs

`client.containers().logs(id, options, output)` streams logs into caller-provided
`std.Io.Writer`s. Supply `.stdout`, `.stderr`, or both in `output` to select
channels. The client inspects the container to detect TTY mode unless you pass
`.format = .raw` or `.format = .multiplexed`. TTY logs are merged and require a
stdout writer.

Use `.follow = true` to keep reading until Docker closes the stream. Follow mode
flushes output as it arrives; otherwise the caller flushes the writers. `timeout`
covers only the logs response headers, not the streamed body.

### Container attach

`client.containers().attach(id, options)` connects to the container’s main
process. By default it streams live stdout and stderr. Set `.stdin = true` to
send input through `session.writer().?`, and flush after writing. The container
must have been created with `OpenStdin` to accept input. Set `.logs = true` to
replay existing output, or combine it with `.stream = false` for replay only.

Use `session.copyOutput(.{ .stdout = out, .stderr = err })` to stream and separate
output. A TTY merges both channels into stdout. `session.reader()` exposes the
wire bytes instead. Resize the container TTY with
`client.containers().resize(id, .{ .rows = 24, .columns = 80 })`.

`attachWebSocket(id, options)` offers the same attachment via WebSocket, with
merged output. Use `send(bytes)` for stdin and `receive()` for output. Each
returned slice is valid until the next receive; `null` means the session ended.
With API versions before 1.42, Docker ignores WebSocket channel flags, so all
three channels must be requested explicitly.

Keep the client alive until the session is closed. Stop reading and writing
before calling `session.deinit()`. Attach does not start a new process or
forward terminal signals automatically.

For a live smoke test using an Alpine image already on the local daemon:
`DOCKERZ_TEST_IMAGE=alpine:3.22 zig build test -Ddocker-integration=true -Dtest-filter='integration: container attach'`.

### Container processes

Use `client.containers().top(id, .{})` to list running processes. Set
`.ps_args = "-o pid,args"` to select columns, or leave it unset to use Docker's
default (`-ef`). `result.value.Titles` gives the column names and
`result.value.Processes` contains rows of strings in that order. The caller
owns the parsed result and must call `deinit()`. Windows daemons do not support
this endpoint.

### Container filesystem changes

Use `client.containers().changes(id, .{})` to list paths changed in the
container’s writable layer since creation. Each entry has a `Path` and a
`Kind`: `0` for modified, `1` for added, and `2` for deleted. The result
contains paths only, not file contents or changes inside mounted volumes.
Call `deinit()` on the parsed result when done.

### Updating a container

Use `client.containers().update(id, request, .{})` to change resource limits
or restart policy without recreating the container. For example:

```zig
const result = try client.containers().update(id, .{
    .resources = .{ .Memory = 256 * 1024 * 1024 },
    .restart_policy = .{ .Name = "unless-stopped" },
}, .{});
defer result.deinit();
```

Unset fields are omitted. Docker validates whether a setting can be changed
on the target daemon. Check `result.value.Warnings` even when the call succeeds.

### Container filesystem export

Use `client.containers().exportFilesystem(id, writer, .{})` to stream the
container filesystem as a tar archive. This is equivalent to `docker export`:
it excludes mounted volume contents and does not produce an image archive.
Set `.max_archive_bytes` to cap the download. The caller owns and flushes the
writer; an error can leave partial output. The timeout covers response headers
only.

### Container stats

Use `client.containers().stats(id, .{})` to inspect one resource-usage sample.
The caller owns the parsed result and must call `deinit()`. Set `.one_shot = true`
to skip waiting for a second sampling cycle; previous CPU counters may be absent.

Use `client.containers().streamStats(id, .{}, handler)` for continuous monitoring.
The handler's `onStats(sample)` returns `!bool`: return `false` to stop. Sample
data is borrowed until the callback returns. The stream limits each JSON line to
256 KiB by default; adjust `max_sample_bytes` if needed. The stream timeout
covers response headers only. Stats are Docker's raw counters, and available
fields depend on the daemon and host.

### Container exec

`client.containers().exec(id, options, output)` runs `options.command` in a
running container. Pass an argument list (including the executable); Docker
does not invoke a shell unless you request one. The call accepts environment
entries, a user, and a working directory. It flushes stdout and stderr to the
supplied writers as bytes arrive and discards channels without writers.

A nonzero exit code is a return value. Use `execInteractive` for a new process
with an attached TTY and stdin. The timeout applies to each HTTP request,
not the command’s runtime or its output.

Use `execDetached(id, options)` to start a command and return without waiting
for it to finish. Detached commands have no attached stdin, stdout, stderr,
or TTY. The caller owns the returned exec ID and must call `deinit()` on the
parsed result. Pass `result.value.Id` to `execStatus(exec_id, timeout)` to
check whether the command is running and read its exit code once available.

To run the live logs and exec smoke tests, set `DOCKERZ_TEST_IMAGE` to an image
already on the local daemon with `/bin/sh` and `sleep`, then run
`zig build test -Ddocker-integration=true`. Neither test pulls an image.

### Loading image archives

Use `client.images().transfer().load(archive_bytes, .{}, null)` to load images
and tags from a `docker save` archive without a registry. Use
`loadReader(.{ .reader = reader }, .{}, null)` to stream an archive from a file
or pipe without loading it into memory. To receive progress, pass a handler
with `onProgress(event) !void` instead of `null`.
Event data is borrowed until the callback returns. Docker can report an error
inside an HTTP 200 response; `load` returns `error.ImageLoadFailed` in that case,
even when progress callbacks are disabled.

Set `.quiet = true` to suppress progress details. To load specific platforms on
daemons that support platform selection, pass `.platforms` as JSON-encoded OCI
platform objects, for example `"{\"os\":\"linux\",\"architecture\":\"arm64\"}"`.

### BuildKit callback sessions

`client.images().builder().openSession(.{ .id = id, .methods = methods })`
opens Docker’s `/session` endpoint and upgrades it to raw HTTP/2 (`h2c`).
Supply a unique ID and the full gRPC method paths your server implements.
Keep the session open while calling `builder.build(context, .{
.version = "2", .session_id = id }, progress)` on a separate Engine request.

Run your gRPC server over the session’s `reader()` and `writer()` before
starting the build. Docker acts as the gRPC client. This API provides the
connection and method advertisement; your application supplies the gRPC
server, health responses, and any secret, SSH, or file-sync providers. Stop
session I/O before calling `deinit()`, and keep the Engine client alive until
then. The session timeout covers only the upgrade handshake.

This uses Docker Engine’s deprecated `/session` endpoint. It does not connect
directly to standalone `buildkitd` or to daemons that have removed `/session`.

### Streaming request bodies

For raw Engine requests, set `Client.RequestOptions.payload_reader` instead of
`payload`. Pass a `*std.Io.Reader` and optionally `content_length` for a
fixed-length upload; otherwise the client sends HTTP chunked encoding until
EOF. If a length is specified, the client sends exactly that many bytes and
returns `error.TruncatedRequestBody` if the source ends early. `max_bytes`
optionally caps a reader upload. A chunked upload that exceeds the cap may
already have sent part of the body. Reader requests are never automatically
retried or redirected.

Image builds accept `.archive_reader` as a build context. Container
`uploadArchiveReader` also streams directly; its `max_archive_bytes` limit
still returns `error.ArchiveTooLarge`.

### Compose executor

Connect an Engine client before passing it to `compose.Executor`. The executor borrows the client; the caller retains ownership.

`Executor.up()` and `Executor.down()` return reports. Inspect `failure` and `cleanup_errors.items`, then call `Report.deinit()`. Deinitializing a report releases memory only; explicit `down()` performs project teardown.

Implementation directories are not part of the supported public API. The old top-level Client and executor namespaces have been removed.

Following is an example to use the API:

```zig
const std = @import("std");
const dockerz = @import("dockerz");

const engine = dockerz.engine;
const compose = dockerz.compose;

pub fn startProject(
   allocator: std.mem.Allocator,
   client: *engine.Client,
   yaml: []const u8,
) !void {
   var loaded = try compose.load(
       allocator,
       yaml,
       .{ .name = "demo" },
   );
   defer loaded.deinit();

   const executor: compose.Executor = .{
       .client = client,
   };

   var report = executor.up(loaded.value, .{});
   defer report.deinit();

   try checkReport(&report);
}

pub fn removeProject(
   client: *engine.Client,
   project_name: []const u8,
) !void {
   const executor: compose.Executor = .{
       .client = client,
   };

   var report = executor.down(project_name, .{
       .stop = .{ .timeout_signal = 10 },
   });
   defer report.deinit();

   try checkReport(&report);
}

fn checkReport(report: *const compose.Report) !void {
   for (report.cleanup_errors.items) |issue| {
       std.debug.print(
           "{s} {s} {s}: {s}\n",
           .{
               @tagName(issue.kind),
               issue.id,
               @tagName(issue.operation),
               @errorName(issue.err),
           },
       );
   }

   if (report.failure) |err| return err;
}
```
