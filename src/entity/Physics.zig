const std = @import("std");

const zm = @import("zm");

const World = @import("../world/World.zig");
const Chunk = @import("../world/Chunk.zig");
const Block = World.Block;

/// A moving box. Its owner drives it from one thread, so it needs no locks.
pub const Body = struct {
    pos: @Vector(3, f64),
    velocity: @Vector(3, f64) = @splat(0),
    /// Downward acceleration in blocks per second squared.
    gravity: f64 = 20.0,
    mover: Mover,
    last_update: std.Io.Timestamp,

    /// Which forces act on the body this step.
    pub const Rules = struct {
        /// Gravity, the drag and buoyancy of surrounding fluid, and the fall speed cap.
        gravity: bool,
        collisions: bool,
        /// Clears the velocity after the move, so motion lasts one step.
        zero_velocity: bool,
        /// Pushes the body up through a buoyant fluid this step.
        swim_up: bool = false,
    };

    /// Largest integration step, so a late update cannot fling the body.
    pub const max_step_s: f64 = 0.1;
    /// Fastest fall speed, in blocks per second.
    const terminal_speed: f64 = 60.0;

    /// Advances the body by the time since its last update, at most `max_step_s`. Blocks come from `reader`, which a
    /// step without gravity or collisions never reads.
    pub fn update(self: *Body, io: std.Io, allocator: std.mem.Allocator, reader: *World.Reader, rules: Rules) !void {
        const now: std.Io.Timestamp = .now(io, .awake);
        const elapsed = @as(f64, @floatFromInt(self.last_update.durationTo(now).nanoseconds)) / std.time.ns_per_s;
        self.last_update = now;
        const delta_t = @min(elapsed, max_step_s);

        if (rules.gravity) {
            const medium = try self.mover.mediumAt(io, allocator, self.pos, reader);
            if (medium.fluid_fraction > 0) self.applyFluid(medium, rules.swim_up, delta_t);
            self.velocity[1] = @max(self.velocity[1], -terminal_speed);
            self.velocity[1] -= self.gravity * delta_t;
        }
        defer if (rules.zero_velocity) {
            self.velocity = @splat(0);
        };
        if (rules.collisions) {
            try self.mover.moveAndCollide(io, allocator, self, delta_t, reader);
        } else {
            self.pos += self.velocity * @as(@Vector(3, f64), @splat(delta_t));
        }
    }

    /// Buoyancy lifts with the submerged fraction and drag drains every axis. The swim clamp only applies to a
    /// buoyant fluid, so leaves slow the fall instead of holding the body at swim speed.
    fn applyFluid(self: *Body, medium: Mover.Medium, swim_up: bool, dt_s: f64) void {
        const properties = medium.fluid;
        const buoyancy = medium.buoyant();
        const velocity = &self.velocity;
        const drag: @Vector(3, f64) = @splat(@min(1.0, properties.drag * dt_s * medium.fluid_fraction));
        velocity[1] += self.gravity * buoyancy * dt_s;
        velocity.* -= velocity.* * drag;
        if (buoyancy <= 0) return;
        if (swim_up) velocity[1] = @min(velocity[1] + properties.swim_accel * dt_s, properties.swim_speed);
        velocity[1] = std.math.clamp(velocity[1], -properties.swim_speed, properties.swim_speed);
    }
};

/// A body's box and step state, which moves the body and resolves its collisions.
pub const Mover = struct {
    /// Downward probe that decides whether the body rests on something.
    pub const ground_probe: f64 = 0.02;
    /// Extra clearance on a step probe so a raised box does not graze a ceiling.
    pub const skin: f64 = 0.001;
    /// Caps the separation loop when a wedged body cannot fully separate.
    pub const max_resolve_iterations: u32 = 8;
    /// Largest substep, independent of body size.
    pub const max_substep_size: f64 = 0.4;
    /// Floor on a substep, so a tiny body still advances.
    const min_substep_size: f64 = 0.001;
    /// Caps substeps because a fast flyer covers many blocks per update.
    pub const max_substeps: u32 = 4096;

    const CellIter = struct {
        lo: World.BlockPos,
        hi: World.BlockPos,
        at: World.BlockPos,

        fn next(self: *CellIter) ?World.BlockPos {
            self.at[2] += 1;
            if (self.at[2] > self.hi[2]) {
                self.at[2] = self.lo[2];
                self.at[1] += 1;
                if (self.at[1] > self.hi[1]) {
                    self.at[1] = self.lo[1];
                    self.at[0] += 1;
                }
            }
            if (@reduce(.Or, self.at > self.hi)) return null;
            return self.at;
        }
    };

    bounding_box: zm.AABB(3, f64),
    /// Rise the body climbs automatically when a horizontal move hits a wall.
    step_height: f64 = 1.0,
    /// Rate the body climbs a step, so the rise reads as motion, not a teleport.
    step_climb_speed: f64 = 20.0,
    /// Absolute Y the body climbs toward while stepping up. Null when idle.
    climb_target_y: ?f64 = null,

    /// Body box centered on the position, sized in blocks. Width spans X and Z, height spans Y.
    pub fn boxFor(width: f64, height: f64) zm.AABB(3, f64) {
        const half_width = width / 2;
        const half_height = height / 2;
        return .init(
            .{ .data = .{ -half_width, -half_height, -half_width } },
            .{ .data = .{ half_width, half_height, half_width } },
        );
    }

    /// Integrates in size-aware substeps and resolves one axis at a time, so only
    /// the blocked axis loses velocity and short rises become automatic steps.
    fn moveAndCollide(self: *@This(), io: std.Io, allocator: std.mem.Allocator, physics: *Body, delta_t: f64, reader: *World.Reader) !void {
        self.advanceClimb(physics, delta_t);

        const max_move: @Vector(3, f64) = @splat(self.maxSubstep(World.cellSize(reader.world.standardLevel())));
        var remaining = physics.velocity * @as(@Vector(3, f64), @splat(delta_t));
        var substeps: u32 = 0;
        while (!std.meta.eql(remaining, @Vector(3, f64){ 0, 0, 0 }) and substeps < max_substeps) : (substeps += 1) {
            const step = std.math.clamp(remaining, -max_move, max_move);
            remaining -= step;
            inline for (0..3) |axis| {
                try self.moveAxis(io, allocator, &physics.pos, &physics.velocity, axis, step[axis], reader);
            }
        }
    }

    /// Substeps shrink with the body so a small or fast mover cannot tunnel, while
    /// a large, slow one is not over-stepped. No substep crosses half of a `cell_size` cell, so a one-cell wall stops it.
    fn maxSubstep(self: *const @This(), cell_size: f64) f64 {
        const min_extent = @reduce(.Min, @as(@Vector(3, f64), self.bounding_box.size().data));
        return @max(@min(max_substep_size, @min(min_extent, cell_size) / 2), min_substep_size);
    }

    fn moveAxis(self: *@This(), io: std.Io, allocator: std.mem.Allocator, pos: *@Vector(3, f64), velocity: *@Vector(3, f64), comptime axis: usize, amount: f64, reader: *World.Reader) !void {
        if (amount == 0) return;
        pos.*[axis] += amount;
        if (!try self.pushOut(io, allocator, pos, axis, amount, reader)) return;
        // Start a step only while not rising, so a jump is never captured by one.
        if (axis != 1 and velocity.*[1] <= 0 and try self.tryStepUp(io, allocator, pos.*, axis, amount, reader)) return;
        velocity.*[axis] = 0;
    }

    /// Pushes the body, which was clear before it moved `moved` along `axis`, out of the solid blocks it moved into.
    /// Only the slab its leading face swept can hold them, so a large box reads that slab instead of its volume.
    fn pushOut(self: *@This(), io: std.Io, allocator: std.mem.Allocator, pos: *@Vector(3, f64), comptime axis: usize, moved: f64, reader: *World.Reader) !bool {
        const level = reader.world.standardLevel();
        const face = if (moved > 0) self.highCorner(pos.*)[axis] else self.lowCorner(pos.*)[axis];
        const slab: [2]i64 = .{
            World.cellIndex(level, @min(face, face - moved)) - 1,
            World.cellIndex(level, @max(face, face - moved)) + 1,
        };
        var pushed = false;
        var iteration: u32 = 0;
        while (iteration < max_resolve_iterations) : (iteration += 1) {
            const push = try self.deepestPushOnAxis(io, allocator, pos.*, axis, slab, reader);
            if (push == 0) break;
            pushed = true;
            pos.*[axis] += push;
        }
        return pushed;
    }

    /// Raises the body toward a pending step target, clearing the vertical velocity while it
    /// climbs so gravity cannot fight the rise and the step stays smooth.
    fn advanceClimb(self: *@This(), physics: *Body, delta_t: f64) void {
        const target = self.climb_target_y orelse return;
        physics.velocity[1] = 0;
        const raised = @min(target, physics.pos[1] + self.step_climb_speed * delta_t);
        physics.pos[1] = raised;
        if (raised >= target) self.climb_target_y = null;
    }

    /// Detects a step ahead: when the raised, forward-moved body is clear and ground
    /// lies within `step_height`, records a climb target instead of teleporting up.
    fn tryStepUp(self: *@This(), io: std.Io, allocator: std.mem.Allocator, pos: @Vector(3, f64), comptime axis: usize, amount: f64, reader: *World.Reader) !bool {
        // A climb already in progress keeps the body rising. Do not recompute it.
        if (self.climb_target_y != null) return true;

        var raised = pos;
        const rise = self.step_height + skin;
        raised[1] += rise;
        if (try self.collides(io, allocator, raised, reader)) return false;

        raised[axis] += amount;
        if (try self.collides(io, allocator, raised, reader)) return false;

        var landing = raised;
        landing[1] -= rise;
        if (!try self.pushOut(io, allocator, &landing, 1, -rise, reader)) return false;
        if (landing[1] <= pos[1]) return false;
        self.climb_target_y = landing[1];
        return true;
    }

    /// A wall beside the feet is not ground: only a collidable block within the probe depth counts.
    /// Only the bottom slab can hold one, so a large box reads that slab instead of its volume.
    pub fn isSupported(self: *const @This(), io: std.Io, allocator: std.mem.Allocator, pos: @Vector(3, f64), reader: *World.Reader) !bool {
        const level = reader.world.standardLevel();
        const probe = pos - @Vector(3, f64){ 0, ground_probe, 0 };
        const low = self.lowCorner(pos)[1];
        const slab: [2]i64 = .{ World.cellIndex(level, low - ground_probe) - 1, World.cellIndex(level, low) + 1 };
        return self.solidIn(io, allocator, probe, self.slabCells(level, probe, 1, slab), reader);
    }

    pub fn collides(self: *const @This(), io: std.Io, allocator: std.mem.Allocator, pos: @Vector(3, f64), reader: *World.Reader) !bool {
        return self.solidIn(io, allocator, pos, self.overlappingCells(reader.world.standardLevel(), pos), reader);
    }

    fn solidIn(self: *const @This(), io: std.Io, allocator: std.mem.Allocator, pos: @Vector(3, f64), cells_in: CellIter, reader: *World.Reader) !bool {
        const level = reader.world.standardLevel();
        var cells = cells_in;
        while (cells.next()) |block_pos| {
            if (self.blockOverlap(level, block_pos, pos) == null) continue;
            const block = try reader.getBlock(io, allocator, block_pos, level);
            if (block.isSolid()) return true;
        }
        return false;
    }

    /// The fluid the body box sits in, volume-weighted over the fluid blocks it overlaps.
    pub const Medium = struct {
        /// Fraction of the body box inside fluid blocks, 0..1.
        fluid_fraction: f64 = 0,
        /// Every property averaged by volume over the overlapped fluid blocks. Zero when dry.
        fluid: Block.FluidProperties = zeroed(),

        /// Buoyancy weighted by the submerged fraction.
        pub fn buoyant(self: Medium) f64 {
            return self.fluid.buoyancy * self.fluid_fraction;
        }

        /// Whether the body floats too deep to jump. A dry body never does.
        pub fn blocksJump(self: Medium) bool {
            return self.fluid_fraction > 0 and self.buoyant() >= self.fluid.max_jump_submersion;
        }

        /// Walk speed divides by this.
        pub fn walkSlowdown(self: Medium) f64 {
            return 1 + self.fluid.walk_slowdown * self.fluid_fraction;
        }

        fn zeroed() Block.FluidProperties {
            var properties: Block.FluidProperties = undefined;
            inline for (@typeInfo(Block.FluidProperties).@"struct".field_names) |name| @field(properties, name) = 0;
            return properties;
        }
    };

    /// Measures the fluid the body box sits in. It drives swim, wade, and canopy drag.
    pub fn mediumAt(self: *const @This(), io: std.Io, allocator: std.mem.Allocator, pos: @Vector(3, f64), reader: *World.Reader) !Medium {
        const body_volume = @reduce(.Mul, self.highCorner(pos) - self.lowCorner(pos));
        if (body_volume <= 0) return .{};

        const field_names = @typeInfo(Block.FluidProperties).@"struct".field_names;
        var fluid_volume: f64 = 0;
        var sums: Block.FluidProperties = Medium.zeroed();
        const cell_level = reader.world.standardLevel();
        const cell_size = World.cellSize(cell_level);
        var cells = self.overlappingCells(cell_level, pos);
        while (cells.next()) |block_pos| {
            var overlap = self.blockOverlap(cell_level, block_pos, pos) orelse continue;
            const block = try reader.getBlock(io, allocator, block_pos, cell_level);
            const props = block.fluidProperties() orelse continue;
            // A partial fluid level fills only the bottom of its cell.
            if (block.fluidLevel()) |level| if (level < Block.max_fluid_level) {
                const bottom = World.cellCenter(cell_level, block_pos)[1] - 0.5 * cell_size;
                const top = bottom + cell_size * @as(f64, @floatFromInt(level)) / Block.max_fluid_level;
                overlap[1] = @min(self.highCorner(pos)[1], top) - @max(self.lowCorner(pos)[1], bottom);
                if (overlap[1] <= 0) continue;
            };
            const volume = @reduce(.Mul, overlap);
            fluid_volume += volume;
            inline for (field_names) |name| @field(sums, name) += @field(props, name) * volume;
        }
        if (fluid_volume <= 0) return .{};
        inline for (field_names) |name| @field(sums, name) /= fluid_volume;
        return .{ .fluid_fraction = @min(fluid_volume / body_volume, 1), .fluid = sums };
    }

    /// The deepest push along `axis` out of a solid block overlapping the body within cells `slab` on that axis.
    fn deepestPushOnAxis(self: *const @This(), io: std.Io, allocator: std.mem.Allocator, pos: @Vector(3, f64), comptime axis: usize, slab: [2]i64, reader: *World.Reader) !f64 {
        const level = reader.world.standardLevel();
        var best: f64 = 0;
        var cells = self.slabCells(level, pos, axis, slab);
        while (cells.next()) |block_pos| {
            const push = self.pushForBlockOnAxis(level, block_pos, pos, axis);
            if (@abs(push) <= @abs(best)) continue;
            const block = try reader.getBlock(io, allocator, block_pos, level);
            if (block.isSolid()) best = push;
        }
        return best;
    }

    /// Per-axis overlap of the body and a cell of `level`, or null when any axis has no overlap.
    fn blockOverlap(self: *const @This(), level: i32, block_pos: World.BlockPos, pos: @Vector(3, f64)) ?@Vector(3, f64) {
        const block_center = World.cellCenter(level, block_pos);
        const half: @Vector(3, f64) = @splat(0.5 * World.cellSize(level));
        const overlap = @min(self.highCorner(pos), block_center + half) - @max(self.lowCorner(pos), block_center - half);
        if (@reduce(.Or, overlap <= @as(@Vector(3, f64), @splat(0)))) return null;
        return overlap;
    }

    fn pushForBlockOnAxis(self: *const @This(), level: i32, block_pos: World.BlockPos, pos: @Vector(3, f64), comptime axis: usize) f64 {
        const overlap = self.blockOverlap(level, block_pos, pos) orelse return 0;
        const self_center = (self.lowCorner(pos)[axis] + self.highCorner(pos)[axis]) * 0.5;
        const block_center = World.cellCenter(level, block_pos)[axis];
        return if (self_center < block_center) -overlap[axis] else overlap[axis];
    }

    fn lowCorner(self: *const @This(), pos: @Vector(3, f64)) @Vector(3, f64) {
        return pos + self.bounding_box.min.data;
    }

    fn highCorner(self: *const @This(), pos: @Vector(3, f64)) @Vector(3, f64) {
        return pos + self.bounding_box.max.data;
    }

    /// Cells the body can overlap, plus a one-cell shell, so a contact on the boundary still counts. Each axis
    /// bounds from the box's own corners, not from its largest extent.
    fn overlappingCells(self: *const @This(), level: i32, pos: @Vector(3, f64)) CellIter {
        const one: @Vector(3, i64) = @splat(1);
        const first = World.cellAt(level, self.lowCorner(pos)) - one;
        const last = World.cellAt(level, self.highCorner(pos)) + one;
        // The first `next` advances before yielding, so start one step behind.
        return .{ .lo = first, .hi = last, .at = first - @Vector(3, i64){ 0, 0, 1 } };
    }

    /// `overlappingCells` limited to cells `slab` on `axis`.
    fn slabCells(self: *const @This(), level: i32, pos: @Vector(3, f64), comptime axis: usize, slab: [2]i64) CellIter {
        var cells = self.overlappingCells(level, pos);
        cells.lo[axis] = @max(cells.lo[axis], slab[0]);
        cells.hi[axis] = @min(cells.hi[axis], slab[1]);
        cells.at = cells.lo - @Vector(3, i64){ 0, 0, 1 };
        return cells;
    }
};

const testing = std.testing;

fn testMover(width: f64, height: f64) Mover {
    return .{ .bounding_box = Mover.boxFor(width, height) };
}

fn testBody(io: std.Io, width: f64, height: f64, pos: @Vector(3, f64), velocity: @Vector(3, f64)) Body {
    return .{ .pos = pos, .velocity = velocity, .mover = testMover(width, height), .last_update = .now(io, .awake) };
}

const free_flight: Body.Rules = .{ .gravity = false, .collisions = false, .zero_velocity = false };
const walking: Body.Rules = .{ .gravity = false, .collisions = true, .zero_velocity = false };

/// `below` fills chunks under y = 0, and a `band` of `band_height` layers sits on
/// it over world x in [0, 16). Everything else is air.
fn BandSource(comptime below: World.Block, comptime band: World.Block, comptime band_height: usize) type {
    return struct {
        fn getBlocks(_: World.ChunkSource, _: std.Io, _: std.mem.Allocator, _: *World, blocks: *Chunk.Encoding, chunk_pos: World.ChunkPos, grid_buffer: *align(Chunk.Encoding.GridAlignment) [World.ChunkSize][World.ChunkSize][World.ChunkSize]World.Block) error{ Unrecoverable, OutOfMemory, Canceled }!?World.ChunkSource.GetBlocksMetadata {
            if (chunk_pos.position[1] != 0) {
                blocks.* = .{ .uniform = if (chunk_pos.position[1] < 0) below else .air };
                return .{ .structures = false };
            }
            const base_x: i64 = @as(i64, chunk_pos.position[0]) * World.ChunkSize;
            for (grid_buffer, 0..) |*plane, x| {
                const world_x = base_x + @as(i64, @intCast(x));
                for (plane, 0..) |*column, y| {
                    column.* = @splat(if (y < band_height and world_x >= 0 and world_x < 16) band else .air);
                }
            }
            blocks.* = .{ .grid = grid_buffer };
            return .{ .structures = false };
        }
    };
}

/// Installs a single chunk source on a testing world. The other slots stay empty.
fn setTestSource(world: *World, get_blocks: anytype) void {
    world.chunk_sources = .{ .{
        .data = undefined,
        .getBlocks = get_blocks,
        .placeStructures = null,
        .save = null,
        .getTerrainHeight = null,
        .deinit = null,
    }, null, null, null };
}

// A thin mover that substeps by `max_substep_size` would tunnel through one-block walls.
test "Mover substep follows the smallest extent" {
    const small = testMover(0.2, 0.2);
    try std.testing.expectApproxEqAbs(@as(f64, 0.1), small.maxSubstep(1), 1e-9);

    const big = testMover(4, 16);
    try std.testing.expectApproxEqAbs(Mover.max_substep_size, big.maxSubstep(1), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0 / 32.0), big.maxSubstep(1.0 / 16.0), 1e-9);
}

test "Mover push direction and overlap" {
    const mover = testMover(1, 4);

    // Body centered on the origin with a block directly below: push out upward.
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), mover.pushForBlockOnAxis(0, .{ 0, -1, 0 }, .{ 0, 0, 0 }, 1), 1e-9);
    // A block overhead pushes down.
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), mover.pushForBlockOnAxis(0, .{ 0, 1, 0 }, .{ 0, 0, 0 }, 1), 1e-9);
    // A block two cells to the side does not overlap on X.
    try std.testing.expectEqual(@as(f64, 0), mover.pushForBlockOnAxis(0, .{ 5, 0, 0 }, .{ 0, 0, 0 }, 1));
    // A level -1 cell is half a block wide: cell 0 spans -0.5 to 0, so the body overlaps its upper half.
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), mover.pushForBlockOnAxis(-1, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 1), 1e-9);
}

test "Gravity" {
    const io = testing.io;
    const allocator = testing.allocator;

    var world: World = undefined;
    var generator: World.DefaultGenerator = undefined;
    try World.makeTestingWorld(&world, &generator, allocator, 256, 256);
    defer generator.terrain_height_cache.deinit(allocator);
    defer world.deinit(io, allocator);
    // Gravity also measures the fluid around the body, so the body needs a world to read.
    setTestSource(&world, BandSource(.air, .air, 0).getBlocks);
    var reader = World.Reader{ .world = &world };
    defer reader.clear(io);

    var body = testBody(io, 1, 1, .{ 0, 8, 0 }, @splat(0));
    try io.sleep(.fromMilliseconds(10), .awake);
    try body.update(io, allocator, &reader, .{ .gravity = true, .collisions = false, .zero_velocity = false });
    try testing.expect(body.velocity[1] < 0);
}

test "Body update without collisions" {
    var body = testBody(testing.io, 1, 1, @splat(0), .{ 4, 0, 0 });
    // Without gravity or collisions the step reads no blocks, so the reader's world stays unread.
    var reader = World.Reader{ .world = undefined };

    // Backdate 50ms so pos advances by velocity * ~0.05. Collisions stay off, so the `undefined` world is never dereferenced.
    body.last_update.nanoseconds -|= std.time.ns_per_s / 20;
    const before: std.Io.Timestamp = body.last_update;
    try body.update(testing.io, testing.allocator, &reader, free_flight);
    try testing.expect(body.last_update.nanoseconds > before.nanoseconds);

    // About 50 ms at 4 blocks per second, with slack for scheduler delay.
    try testing.expect(body.pos[0] > 0.1);
    try testing.expect(body.pos[0] < 0.5);
    try testing.expect(body.pos[1] == 0);
    try testing.expect(body.pos[2] == 0);

    // Clamp: backdate 1s so the step uses velocity * 0.1. Collisions stay off, so the code never dereferences the world.
    const clamped_base = body.pos[0];
    body.last_update.nanoseconds -|= std.time.ns_per_s;
    try body.update(testing.io, testing.allocator, &reader, free_flight);
    const clamped_step = body.pos[0] - clamped_base;
    try testing.expect(clamped_step > 0.3);
    try testing.expect(clamped_step < 0.5);
}

test "Mover lands on a flat floor and reports support" {
    const io = testing.io;
    const allocator = testing.allocator;

    var world: World = undefined;
    var generator: World.DefaultGenerator = undefined;
    try World.makeTestingWorld(&world, &generator, allocator, 256, 256);
    defer generator.terrain_height_cache.deinit(allocator);
    defer world.deinit(io, allocator);

    // Solid below the y = 0 chunk boundary, air above, so the floor top sits at y = -0.5.
    setTestSource(&world, BandSource(.stone, .air, 0).getBlocks);

    var body = testBody(io, 1, 2, .{ 0.5, 0.6, 0.5 }, .{ 0, -5, 0 });

    var reader = World.Reader{ .world = &world };
    defer reader.clear(io);

    body.last_update.nanoseconds -|= std.time.ns_per_s / 20;
    try body.update(io, allocator, &reader, walking);

    // Feet stop on the block top at y = -0.5, so the center rests at y = 0.5.
    try testing.expectApproxEqAbs(@as(f64, 0.5), body.pos[1], 0.03);

    try testing.expect(try body.mover.isSupported(io, allocator, body.pos, &reader));
    try testing.expect(!try body.mover.collides(io, allocator, body.pos, &reader));
    try testing.expect(!try body.mover.isSupported(io, allocator, .{ 0.5, 3, 0.5 }, &reader));
}

test "Mover climb advances at a bounded rate" {
    var body = testBody(std.testing.io, 1, 2, @splat(0), .{ 0, -9, 0 });
    body.mover.climb_target_y = 0.5;

    body.mover.advanceClimb(&body, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2), body.pos[1], 1e-9);
    try std.testing.expectEqual(@as(f64, 0), body.velocity[1]);
    try std.testing.expect(body.mover.climb_target_y != null);

    // Reaching the target settles exactly on it and clears the climb.
    body.mover.advanceClimb(&body, 1.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), body.pos[1], 1e-9);
    try std.testing.expectEqual(@as(?f64, null), body.mover.climb_target_y);
}

test "Mover steps up a one-block rise" {
    const io = testing.io;
    const allocator = testing.allocator;

    var world: World = undefined;
    var generator: World.DefaultGenerator = undefined;
    try World.makeTestingWorld(&world, &generator, allocator, 256, 256);
    defer generator.terrain_height_cache.deinit(allocator);
    defer world.deinit(io, allocator);

    // Floor below the y = 0 chunk boundary, and a one-block plateau over world x in [0, 16).
    setTestSource(&world, BandSource(.stone, .stone, 1).getBlocks);

    var body = testBody(io, 1, 2, .{ -2, 0.5, 0.5 }, .{ 4, 0, 0 });
    var reader = World.Reader{ .world = &world };
    defer reader.clear(io);

    var frames: u32 = 0;
    while (body.pos[0] < 1.0 and frames < 400) : (frames += 1) {
        body.last_update.nanoseconds -|= std.time.ns_per_s / 60;
        try body.update(io, allocator, &reader, walking);
    }

    // Walked into the rise, climbed it, and kept going along the top at y = 1.5.
    try testing.expect(body.pos[0] >= 1.0);
    try testing.expectApproxEqAbs(@as(f64, 1.5), body.pos[1], 0.05);
}

test "Mover medium measures fluid and leaf overlap" {
    const io = testing.io;
    const allocator = testing.allocator;

    var world: World = undefined;
    var generator: World.DefaultGenerator = undefined;
    try World.makeTestingWorld(&world, &generator, allocator, 256, 256);
    defer generator.terrain_height_cache.deinit(allocator);
    defer world.deinit(io, allocator);

    // Water below the chunk boundary, a leaf band in the y = 0 chunk's lowest layers.
    setTestSource(&world, BandSource(.water_16, .leaves, 4).getBlocks);

    const mover = testMover(1, 2);
    var reader = World.Reader{ .world = &world };
    defer reader.clear(io);

    // Box spans y = [-1.5, 0.5]: half in water below -0.5, half in leaves above.
    const pos = @Vector(3, f64){ 0, -0.5, 0 };
    const medium = try mover.mediumAt(io, allocator, pos, &reader);
    // Both halves are fluid, so the blended buoyancy is half of water's 1 and the
    // drag averages water's 8 with leaves' 32.
    try testing.expectApproxEqAbs(@as(f64, 1.0), medium.fluid_fraction, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 0.5), medium.fluid.buoyancy, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 20), medium.fluid.drag, 1e-9);

    // Neither water nor leaves blocks the body or counts as ground.
    try testing.expect(!try mover.collides(io, allocator, pos, &reader));
    try testing.expect(!try mover.isSupported(io, allocator, pos, &reader));
}

test {
    std.testing.refAllDecls(@This());
}
