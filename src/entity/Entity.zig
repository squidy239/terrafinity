const std = @import("std");

const World = @import("../world/World.zig");
const EntityRegistry = @import("EntityRegistry.zig");

const Entity = @This();

/// The opaque entity body, which `update` and `unload` cast back to their concrete type.
pub const Implementation = opaque {};

/// Canceled unwinds the pass as a cancellation. Any other error is fatal to the game.
pub const UpdateError = error{ Canceled, Unrecoverable, OutOfMemory };

/// Handed to every update. Call reschedule to run again later or delete it. A bare return parks it.
pub const UpdateContext = struct {
    io: std.Io,
    world: *World,
    allocator: std.mem.Allocator,
    /// Watermark of the running drain.
    now_ns: u64,
    uuid: Handle,
    registry: *EntityRegistry,

    /// Re-arms from the drain watermark. The registry applies it after the update, so zero lands on the next drain.
    pub fn reschedule(self: UpdateContext, delay_ms: u64) void {
        _ = self.registry.rescheduleAt(self.io, self.uuid, self.now_ns, delay_ms);
    }

    pub fn delete(self: UpdateContext) void {
        _ = self.registry.markDeleted(self.io, self.uuid);
    }
};

uuid: Handle,
ptr: *Implementation,
ref_count: std.atomic.Value(u32),
deleted: std.atomic.Value(bool) = .init(false),
timer_slot: u32,
vtable: Interface,

pub const Interface = struct {
    /// Call ctx.reschedule to keep running, or ctx.delete it to be reaped. A bare return parks it.
    update: ?*const fn (ptr: *Implementation, ctx: UpdateContext) UpdateError!void = null,
    /// Frees the implementation. Must not acquire locks held where the entity system runs.
    unload: *const fn (ptr: *Implementation, io: std.Io, world: *World, uuid: Handle, allocator: std.mem.Allocator) void,
};

/// An unload that only destroys the `T` behind the implementation pointer.
pub fn DestroyUnload(comptime T: type) type {
    return struct {
        pub fn unload(ptr: *Implementation, _: std.Io, _: *World, _: Handle, allocator: std.mem.Allocator) void {
            allocator.destroy(@as(*T, @ptrCast(@alignCast(ptr))));
        }
    };
}

pub inline fn keyFromValue(self: *const @This()) Handle {
    return self.uuid;
}

pub fn addRef(self: *@This()) void {
    _ = self.ref_count.fetchAdd(1, .seq_cst);
}

pub fn release(self: *@This()) void {
    _ = self.ref_count.fetchSub(1, .seq_cst);
}

/// Flags deletion. The entity unloads once unreferenced.
pub fn markDeleted(self: *@This()) void {
    self.deleted.store(true, .seq_cst);
}

/// Weak reference to a resident entity. `EntityRegistry.getAndAddRef` resolves it, and the returned `*Entity` carries
/// a caller-owned reference. A handle alone does not keep the entity resident.
pub const Handle = u64;

test {
    std.testing.refAllDecls(@This());
}
