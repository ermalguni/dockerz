const std = @import("std");

pub const models = @import("generated/models.zig");
pub const Client = @import("client.zig").Client;
pub const ClientConfig = @import("client.zig").ClientConfig;
pub const ApiVersionPolicy = @import("client.zig").ApiVersionPolicy;
pub const TransportConfig = @import("client.zig").TransportConfig;
pub const RequestDiagnostic = @import("client.zig").RequestDiagnostic;
pub const RequestScope = @import("client.zig").RequestScope;
pub const discoverClientConfig = @import("discovery.zig").discoverClientConfig;
pub const DiscoverOptions = @import("discovery.zig").DiscoverOptions;
pub const DiscoveredClientConfig = @import("discovery.zig").DiscoveredClientConfig;
pub const DiscoverySource = @import("discovery.zig").Source;
pub const filters = @import("filters.zig");
pub const FilterBuilder = filters.FilterBuilder;
pub const auth = @import("auth.zig");
pub const RegistryAuth = auth.Auth;
pub const RegistryAuthEntry = auth.RegistryAuthEntry;
pub const RegistryConfigBuilder = auth.RegistryConfigBuilder;
pub const DockerAuthStore = auth.DockerAuthStore;
pub const parseDockerConfigAuths = auth.parseDockerConfigAuths;
pub const HostConfigBuilder = containers.HostConfigBuilder;
pub const HostConfigSpec = containers.HostConfigSpec;
pub const NetworkingConfigBuilder = containers.NetworkingConfigBuilder;
pub const StringMapBuilder = containers.StringMapBuilder;

pub const Version = @import("system/version.zig").Version;
pub const supported_versions = @import("system/version.zig").supported_versions;

pub const containers = @import("containers/root.zig");
pub const networks = @import("networks/root.zig");
pub const volumes = @import("volumes/root.zig");
pub const images = @import("images/root.zig");
pub const system = @import("system/root.zig");

test {
    std.testing.refAllDecls(Client);
    std.testing.refAllDecls(Version);
    std.testing.refAllDecls(containers.Containers);
    std.testing.refAllDecls(networks.Networks);
    std.testing.refAllDecls(volumes.Volumes);
    std.testing.refAllDecls(images.Images);
    std.testing.refAllDecls(images.local_api.Local);
    std.testing.refAllDecls(images.registry_api.Registry);
    std.testing.refAllDecls(images.builder_api.Builder);
    std.testing.refAllDecls(images.transfer_api.Transfer);
    std.testing.refAllDecls(system.System);

    _ = @import("transport/tcp.zig");
    _ = @import("transport/unix.zig");
    _ = @import("discovery.zig");
    _ = @import("filters.zig");
    _ = @import("auth.zig");
    _ = @import("containers/builders.zig");
}
