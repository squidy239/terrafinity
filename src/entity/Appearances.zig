//! The appearance of every visible entity. Updates on drain tasks write it, and the frame copies it out to pose
//! the entities. `mutex` is a leaf lock: nothing else is taken while it is held.

const std = @import("std");

const Entity = @import("Entity.zig");
const Appearance = @import("EntityTypes.zig").Appearance;

const Appearances = @This();

mutex: std.Io.Mutex = .init,
map: std.AutoArrayHashMapUnmanaged(Entity.Handle, Appearance) = .empty,

pub fn deinit(self: *Appearances, allocator: std.mem.Allocator) void {
    self.map.deinit(allocator);
}

pub fn set(self: *Appearances, io: std.Io, allocator: std.mem.Allocator, uuid: Entity.Handle, appearance: Appearance) error{OutOfMemory}!void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    try self.map.put(allocator, uuid, appearance);
}

pub fn remove(self: *Appearances, io: std.Io, uuid: Entity.Handle) void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    _ = self.map.swapRemove(uuid);
}

/// Replaces `out`'s contents with every appearance posed at `now_ns`.
pub fn pose(self: *Appearances, io: std.Io, allocator: std.mem.Allocator, now_ns: u64, style: Appearance.Style, out: *std.ArrayList(VoxelObject)) error{OutOfMemory}!void {
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);
    try out.resize(allocator, self.map.count());
    for (self.map.values(), out.items) |appearance, *object| object.* = appearance.voxelObject(now_ns, style);
}

test {
    std.testing.refAllDecls(@This());
}

const VoxelObject = @import("../Renderer/VoxelObject.zig");

fn testAppearance(height: f64) Appearance {
    return .{ .voxel_cube = .{ .falling = .{
        .position = .{ 0, height, 0 },
        .velocity = @splat(0),
        .gravity = 0,
        .at_ns = 0,
        .spin = .{ .start_ns = 0, .initial = VoxelObject.identity },
        .size = 1,
    } } };
}

fn setSnapshotRemove(allocator: std.mem.Allocator) !void {
    const io = std.testing.io;
    var appearances: Appearances = .{};
    defer appearances.deinit(allocator);
    var out: std.ArrayList(VoxelObject) = .empty;
    defer out.deinit(allocator);

    try appearances.set(io, allocator, 1, testAppearance(1));
    try appearances.set(io, allocator, 2, testAppearance(2));
    // A second set replaces the entry instead of adding one.
    try appearances.set(io, allocator, 1, testAppearance(3));
    appearances.remove(io, 2);
    try appearances.pose(io, allocator, 0, .{}, &out);
    try std.testing.expectEqual(1, out.items.len);
    try std.testing.expectEqual(@as(f64, 3), out.items[0].position[1]);
}

test "Appearances set, snapshot, and remove survive every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, setSnapshotRemove, .{});
}
