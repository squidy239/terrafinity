//! Where a world's player spawns: the configured search area and the point found in it, saved as `file` in the
//! world folder. The generator proposes columns, and the scan here fixes the feet height in the loaded world.

const std = @import("std");

const EntityTypes = @import("entity/EntityTypes.zig");
const Physics = @import("entity/Physics.zig");
const utils = @import("libs/utils.zig");
const generator_loader = @import("world/generator_loader.zig");
const World = @import("world/World.zig");

const WorldSpawn = @This();

const Vec3d = @Vector(3, f64);

/// The spawn's path inside the world folder.
pub const file = "config/Spawn.zon";

center: Vec3d = .{ 0, 0, 0 },
/// Radius of the search area, in blocks.
range: u32 = 0,
mode: EntityTypes.Player.GameMode = .Spectator,
/// The canonical spawn, valid once `found`.
pos: Vec3d = .{ 0, 0, 0 },
found: bool = false,

/// What a search reads: the world to scan, the generator that proposes columns, and the player's body size.
pub const Search = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    world: *World,
    generator: generator_loader.GeneratorInstance,
    player_width: f32,
    player_height: f32,
};

const scan_above: f64 = 512;
const scan_below: f64 = 1024;
const max_nudges: u32 = 8;
/// Open water within this many blocks above the ground rejects a spawn.
const wet_depth: f64 = 4;
const rounds: u32 = 64;
// Attempt budgets double as search reach (rings advance per sample):
// phase 1 roams far for the canonical pick, phase 2 stays near home.
const phase1_attempts: u32 = 128;
const phase2_attempts: u32 = 64;

const Resolution = union(enum) { ok: Vec3d, ocean, no_ground, blocked };

/// Picks the canonical spawn once and saves it into `world_path`, then searches deterministically around it on
/// later joins.
pub fn resolve(self: *WorldSpawn, search: Search, world_path: []const u8) !Vec3d {
    const radius: f64 = @floatFromInt(self.range);
    if (self.found) {
        // Same radius on retry: growing it would abandon the island.
        if (try tryRounds(search, self.pos, radius, phase2_attempts, 2)) |pos| return pos;
        // No fallback spawn exists, so degrade to the canonical point itself.
        std.log.warn("spawn phase 2 exhausted, degrading to canonical spawn", .{});
        return self.pos;
    }
    const pos = try tryRounds(search, self.center, radius, phase1_attempts, 1) orelse {
        std.log.err("spawn phase 1 failed: all tested spawn locations blocked around {d:.1}, {d:.1}, {d:.1}", .{ self.center[0], self.center[1], self.center[2] });
        return error.GeneratorSpawnFailed;
    };
    std.log.info("spawn phase 1 accepted {d:.1}, {d:.1}, {d:.1}", .{ pos[0], pos[1], pos[2] });
    self.pos = pos;
    self.found = true;
    try self.save(search.io, world_path);
    return pos;
}

/// Forgets the found spawn so the next world load searches again, and saves that into `world_path`.
pub fn reset(self: *WorldSpawn, io: std.Io, world_path: []const u8) !void {
    self.pos = .{ 0, 0, 0 };
    self.found = false;
    try self.save(io, world_path);
}

fn save(self: WorldSpawn, io: std.Io, world_path: []const u8) !void {
    var world_folder = try std.Io.Dir.cwd().openDir(io, world_path, .{});
    defer world_folder.close(io);
    try utils.saveZon(io, world_folder, file, self);
}

/// Runs one propose-plus-resolve batch for either phase. An abstention fails hard: without a proposed column there is no next candidate.
fn tryRounds(search: Search, center: [3]f64, radius: f64, attempts: u32, phase: u8) !?Vec3d {
    const generator = search.generator;
    for (0..rounds) |round| {
        // The round index is the nonce, so a world spawns at the same place every start while retries still sample new columns.
        const spot = generator.generator.api.propose_spawn(generator.instance, &center, radius, attempts, round);
        if (!spot.found) {
            std.log.err("spawn phase {d} round {d}: generator abstained", .{ phase, round });
            return error.GeneratorSpawnFailed;
        }
        const resolved = try resolveColumn(search, spot.pos[0], spot.pos[2], spot.pos[1]);
        switch (resolved) {
            .ok => |pos| return pos,
            .ocean, .no_ground, .blocked => std.log.warn("spawn phase {d} round {d}: {s} at candidate {d:.1}, {d:.1}, {d:.1}", .{ phase, round, @tagName(resolved), spot.pos[0], spot.pos[1], spot.pos[2] }),
        }
    }
    return null;
}

/// Resolves one proposed column to feet. The hint Y ignores erosion and structures, so scan down for solid ground
/// with clear air above it.
fn resolveColumn(search: Search, x: f64, z: f64, y_hint: f64) !Resolution {
    const io = search.io;
    const height: f64 = @floatCast(search.player_height);
    const half_height = height / 2;
    // The clamp keeps the float-to-int cast defined for a config that names a negative height.
    const level = search.world.standardLevel();
    const cell_size = World.cellSize(level);
    const required_air: u64 = @intFromFloat(@ceil(@max(search.player_height, 1.0) / cell_size));
    const wet_window: u64 = @intFromFloat(@ceil(wet_depth / cell_size));
    const mover = Physics.Mover{ .bounding_box = Physics.Mover.boxFor(@floatCast(search.player_width), height) };
    var reader = World.Reader{ .world = search.world };
    defer reader.clear(io);
    const column = World.cellAt(level, .{ x, y_hint, z });
    // Erosion shifts analytic estimates by hundreds of blocks, so scan a wide window.
    var y = World.cellAt(level, .{ x, y_hint + scan_above, z })[1];
    const bottom = World.cellAt(level, .{ x, y_hint - scan_below, z })[1];
    var air_run: u64 = 0;
    // Cells since the last liquid cell of the air run.
    var since_liquid: u64 = std.math.maxInt(u64);
    var saw_liquid = false;
    while (y >= bottom) : (y -= 1) {
        const block = try reader.getBlock(io, search.allocator, .{ column[0], y, column[2] }, level);
        // Only buoyant fluids read as open water. A leaf canopy must not reject a spawn.
        const liquid = if (block.fluidProperties()) |props| props.buoyancy > 0 else false;
        if (liquid) saw_liquid = true;
        if (!block.isSolid()) {
            air_run += 1;
            since_liquid = if (liquid) 0 else since_liquid +| 1;
            continue;
        }
        if (air_run >= required_air) {
            // A liquid within `wet_depth` above the ground marks open water, not a landing.
            if (since_liquid < wet_window) return .ocean;
            // The box overlaps neighbor columns, so nudge up on slopes instead of rejecting the spot.
            const ground_top = World.cellCenter(level, .{ 0, y, 0 })[1] + 0.5 * cell_size;
            var feet = Vec3d{ x, ground_top + half_height + 0.01, z };
            for (0..max_nudges + 1) |_| {
                if (!try mover.collides(io, search.allocator, feet, &reader)) break;
                feet[1] += 1.0;
            } else return .blocked;
            return .{ .ok = feet };
        }
        air_run = 0;
        since_liquid = std.math.maxInt(u64);
    }
    return if (saw_liquid) .ocean else .no_ground;
}

test {
    std.testing.refAllDecls(@This());
}
