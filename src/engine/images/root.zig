const RequestScope = @import("../client.zig").RequestScope;
pub const local_api = @import("local.zig");
pub const registry_api = @import("registry.zig");
pub const builder_api = @import("builder.zig");
pub const transfer_api = @import("transfer.zig");

pub const Images = struct {
    scope: RequestScope,

    pub fn local(self: Images) local_api.Local {
        return .{ .scope = self.scope };
    }

    pub fn registry(self: Images) registry_api.Registry {
        return .{ .scope = self.scope };
    }

    pub fn builder(self: Images) builder_api.Builder {
        return .{ .scope = self.scope };
    }

    pub fn transfer(self: Images) transfer_api.Transfer {
        return .{ .scope = self.scope };
    }
};
