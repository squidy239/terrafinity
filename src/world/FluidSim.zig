//! Moves fluid between blocks with a cellular automaton: each visited fluid block reads only its direct neighbors and
//! the blocks below its sides, falls into any room below, then gives each side neighbor that stands at least
//! `min_difference` levels lower half the difference, up to `max_levels_moved` levels each, pouring straight into the
//! block below a side that is air over a drop. Volume is conserved exactly, and fluid comes to rest with at
//! most a one-level step between neighbors.
//!
//! An update visits a frontier of blocks, never a whole chunk: a loaded or edited chunk is marked (`markChunk`) and
//! seeded once, and every move adds the blocks whose reads it changed, so work follows the water and crosses chunk
//! borders without a pass of lag. Water that settles leaves the frontier, so an update with nothing to do costs
//! nothing.

const FluidSim = @This();

const std = @import("std");

const tracy = @import("tracy");

const Block = @import("Block.zig").Block;
const World = @import("World.zig");
const ChunkStreamer = @import("../ChunkStreamer.zig");

/// Fluid moves between two blocks only when their surfaces differ by at least this many levels: a one-level
/// difference can only swap sides, so moving it would trade a level back and forth forever.
pub const min_difference = 2;

const full: u32 = Block.max_fluid_level;

/// The rules one update runs with, from the game options.
pub const Rules = struct {
    /// The most levels one block moves into each direct neighbor per update.
    max_levels_moved: u32 = full,
    /// Raises a fluid block one level when at least `infinite_neighbors` of its sides stand exactly one level higher,
    /// without lowering them, so fluid between them refills forever.
    infinite: bool = false,
};
/// The sides one level higher that refill a block under `Rules.infinite`.
const infinite_neighbors = 2;
const up: World.BlockPos = .{ 0, 1, 0 };
const sides = [_]World.BlockPos{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 } };
/// The chunks touching a chunk, so seeding can tell whether a uniform chunk's face is free to move.
const touching = [_]@Vector(3, i32){ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 }, .{ 0, 1, 0 }, .{ 0, -1, 0 } };

/// The level whose chunks simulate (`World.WorldConfig.standard_level`); chunks of other levels never move fluid.
level: i32 = 0,
active_mutex: std.Io.Mutex = .init,
/// Chunks a load or edit marked, seeded by the next update.
marked: std.AutoArrayHashMapUnmanaged(World.ChunkPos, void) = .empty,
/// Blocks whose fluid may move next, as the blocks a move's readers touch.
frontier: BlockSet = .{},
/// The chunks the running update took, which have left `marked` and `frontier` but are not done, so `queuedChunks`
/// does not read zero for the length of every update.
in_flight: usize = 0,
/// Flips every update, so blocks of one layer that compete for the same fluid take turns being visited first and
/// water does not drift to one side (`orderVisits`).
reverse: bool = false,

pub fn deinit(self: *FluidSim, gpa: std.mem.Allocator) void {
    self.marked.deinit(gpa);
    self.frontier.deinit(gpa);
    self.* = undefined;
}

/// Marks one chunk for seeding: the next update adds its fluid blocks that can move to the frontier. Any thread;
/// chunk loads and the edit callback call it.
pub fn markChunk(self: *FluidSim, io: std.Io, gpa: std.mem.Allocator, chunk_pos: World.ChunkPos) !void {
    if (chunk_pos.level != self.level) return;
    self.active_mutex.lockUncancelable(io);
    defer self.active_mutex.unlock(io);
    try self.marked.put(gpa, chunk_pos, {});
}

/// How many chunks wait for an update or are in the running one: marked chunks to seed plus frontier chunks with
/// blocks that may move.
pub fn queuedChunks(self: *FluidSim, io: std.Io) usize {
    self.active_mutex.lockUncancelable(io);
    defer self.active_mutex.unlock(io);
    return self.marked.count() + self.frontier.count() + self.in_flight;
}

/// How much of `fluid` `target` can take: the room left in air or in fluid of the same kind, or null for anything else.
fn room(fluid: Block, target: Block) ?u32 {
    if (target == .air) return full;
    if (!target.isSameFluid(fluid)) return null;
    return full - target.fluidLevel().?;
}

/// The block an air or water block becomes after its water level changes by `change`.
fn changedBlock(old: Block, change: i32) Block {
    const level: i32 = @as(i32, old.fluidLevel() orelse 0) + change;
    std.debug.assert(level >= 0 and level <= full);
    return Block.fluidAt(.water_16, @intCast(level));
}

/// One bit per block of a chunk, indexed [x][y] with bit z.
const BlockBits = [World.ChunkSize][World.ChunkSize]u32;
/// One x plane of `BlockBits`, indexed by y.
const Plane = @Vector(World.ChunkSize, u32);

comptime {
    if (World.ChunkSize != 32) @compileError("a chunk column of blocks fits in a u32");
}

/// A set of blocks as one bit per block, kept per chunk, so adding and taking cost bit operations.
const BlockSet = struct {
    chunks: std.AutoArrayHashMapUnmanaged(World.ChunkPos, *BlockBits) = .empty,
    /// The chunk of the last add, since adds cluster.
    last: ?struct { position: @Vector(3, i32), bits: *BlockBits } = null,

    fn deinit(self: *BlockSet, gpa: std.mem.Allocator) void {
        self.clear(gpa);
        self.chunks.deinit(gpa);
    }

    /// Empties the set.
    fn clear(self: *BlockSet, gpa: std.mem.Allocator) void {
        for (self.chunks.values()) |bits| gpa.destroy(bits);
        self.chunks.clearRetainingCapacity();
        self.last = null;
    }

    /// How many chunks hold blocks.
    fn count(self: *const BlockSet) usize {
        return self.chunks.count();
    }

    /// Adds one block of the level-0 chunks the tests simulate in.
    fn add(self: *BlockSet, gpa: std.mem.Allocator, pos: World.BlockPos) !void {
        const local: @Vector(3, usize) = @intCast(@mod(pos, @as(World.BlockPos, @splat(World.ChunkSize))));
        const bits = try self.chunkBits(gpa, .fromLocalBlockPos(pos, 0));
        bits[local[0]][local[1]] |= @as(u32, 1) << @intCast(local[2]);
    }

    fn chunkBits(self: *BlockSet, gpa: std.mem.Allocator, chunk_pos: World.ChunkPos) !*BlockBits {
        if (self.last) |last| if (@reduce(.And, last.position == chunk_pos.position)) return last.bits;
        const bits = self.chunks.get(chunk_pos) orelse created: {
            try self.chunks.ensureUnusedCapacity(gpa, 1);
            const created = try gpa.create(BlockBits);
            created.* = @splat(@splat(0));
            self.chunks.putAssumeCapacity(chunk_pos, created);
            break :created created;
        };
        self.last = .{ .position = chunk_pos.position, .bits = bits };
        return bits;
    }

    /// Adds every block whose visit reads a block of `bits`: the block itself, the one above, its four sides, and the
    /// sides of the one above, which read it as the block below their side. Those are the direct readers of the
    /// blocks and of the blocks above them, which a block in the top layer finds in the chunk above.
    fn addReadersOfChunk(self: *BlockSet, gpa: std.mem.Allocator, chunk_pos: World.ChunkPos, bits: *const BlockBits) !void {
        var raised: BlockBits = undefined;
        var top: BlockBits = @splat(@splat(0));
        for (&raised, &top, bits) |*raised_plane, *top_plane, plane_columns| {
            const plane: Plane = plane_columns;
            raised_plane.* = plane | std.simd.shiftElementsRight(plane, 1, 0);
            top_plane[0] = plane_columns[World.ChunkSize - 1];
        }
        try self.addDirectReaders(gpa, chunk_pos, &raised);
        if (!std.mem.allEqual(u32, std.mem.bytesAsSlice(u32, std.mem.asBytes(&top)), 0)) try self.addDirectReaders(gpa, chunk_pos.add(.{ 0, 1, 0 }), &top);
    }

    /// Adds the blocks a visit reads directly: each block of `bits`, the one above, and its four sides.
    fn addDirectReaders(self: *BlockSet, gpa: std.mem.Allocator, chunk_pos: World.ChunkPos, bits: *const BlockBits) !void {
        const own = try self.chunkBits(gpa, chunk_pos);
        for (bits, own, 0..) |plane_columns, *own_plane, x| {
            const plane: Plane = plane_columns;
            // Only the block above is a reader of its own below, never the block below of its above.
            var readers = plane | plane << @splat(1) | plane >> @splat(1) | std.simd.shiftElementsRight(plane, 1, 0);
            if (x > 0) readers |= bits[x - 1];
            if (x + 1 < World.ChunkSize) readers |= bits[x + 1];
            own_plane.* = @as(Plane, own_plane.*) | readers;
            // The shifts along z cross into the chunks beside it.
            try self.orPlane(gpa, chunk_pos.add(.{ 0, 0, 1 }), x, plane >> @splat(31));
            try self.orPlane(gpa, chunk_pos.add(.{ 0, 0, -1 }), x, plane << @splat(31));
        }
        // A reader of a block on one of the four side faces or the top face lies in the chunk across it.
        try self.orPlane(gpa, chunk_pos.add(.{ -1, 0, 0 }), World.ChunkSize - 1, bits[0]);
        try self.orPlane(gpa, chunk_pos.add(.{ 1, 0, 0 }), 0, bits[World.ChunkSize - 1]);
        for (bits, 0..) |plane, x| {
            if (plane[World.ChunkSize - 1] != 0) (try self.chunkBits(gpa, chunk_pos.add(.{ 0, 1, 0 })))[x][0] |= plane[World.ChunkSize - 1];
        }
    }

    /// ORs `readers` into plane `x` of the chunk at `chunk_pos`, adding the chunk only when a bit is set.
    fn orPlane(self: *BlockSet, gpa: std.mem.Allocator, chunk_pos: World.ChunkPos, x: usize, readers: Plane) !void {
        if (!@reduce(.Or, readers != @as(Plane, @splat(0)))) return;
        const plane = &(try self.chunkBits(gpa, chunk_pos))[x];
        plane.* = @as(Plane, plane.*) | readers;
    }

    /// Appends every block to `out` and empties the set.
    fn take(self: *BlockSet, gpa: std.mem.Allocator, out: *std.ArrayList(World.BlockPos)) !void {
        while (self.chunks.count() > 0) {
            const entry = self.chunks.fetchSwapRemove(self.chunks.keys()[self.chunks.count() - 1]).?;
            defer gpa.destroy(entry.value);
            if (self.last) |last| {
                if (last.bits == entry.value) self.last = null;
            }
            try appendBits(entry.key, entry.value, gpa, out);
        }
    }

    fn appendBits(chunk_pos: World.ChunkPos, bits: *const BlockBits, gpa: std.mem.Allocator, out: *std.ArrayList(World.BlockPos)) !void {
        const origin = chunk_pos.toLocalBlockPos();
        for (bits, 0..) |plane, x| for (plane, 0..) |column, y| {
            var mask = column;
            while (mask != 0) : (mask &= mask - 1) {
                try out.append(gpa, origin + World.BlockPos{ @intCast(x), @intCast(y), @ctz(mask) });
            }
        };
    }
};

/// One visit of `pos`: it falls into the room below, else gives every side neighbor that stands at least
/// `min_difference` levels lower half the difference, up to `max_move` levels each. A side that is air over a drop
/// falls straight into the block below it instead, as much as that block has room for, so water pours over an edge in one
/// move and never hangs in the air beside the edge, which would fill and empty on alternate updates. Reads only the
/// block, its six direct neighbors, and the blocks below its sides, and writes into `state` as it goes, so a block
/// visited later in the pass sees the moves.
fn visit(state: anytype, rules: Rules, pos: World.BlockPos) !void {
    const max_move = rules.max_levels_moved;
    var cell = state.get(pos) orelse return;
    var level: u32 = cell.fluidLevel() orelse return;
    const source = cell.isFluidSource();
    if (rules.infinite and !source and level < full and refills(state, cell, level, pos)) {
        level += 1;
        cell = Block.fluidAt(.water_16, @intCast(level));
        try state.write(pos, cell);
    }
    if (state.get(pos - up)) |under| if (room(cell, under)) |space| if (space > 0) {
        return shift(state, source, pos, level, pos - up, under, @min(@min(level, space), max_move));
    };
    for (sides) |side| {
        var target = pos + side;
        var neighbor = state.get(target) orelse continue;
        var pours = false;
        if (neighbor == .air) if (state.get(target - up)) |drop| if (room(cell, drop)) |drop_space| if (drop_space > 0) {
            target -= up;
            neighbor = drop;
            pours = true;
        };
        const space = room(cell, neighbor) orelse continue;
        const other: u32 = neighbor.fluidLevel() orelse 0;
        // Pouring over an edge is falling: the block below the side lies a whole block lower, so its level says nothing
        // about which surface is higher, and comparing the two levels left one-block cliffs of water at rest.
        if (!pours and other + min_difference > level) continue;
        const amount = @min(@min(if (pours) level else (level - other) / 2, space), max_move);
        if (amount == 0) continue;
        try shift(state, source, pos, level, target, neighbor, amount);
        if (!source) level -= amount;
    }
}

/// Whether at least `infinite_neighbors` sides of the fluid block at `pos` hold the same fluid exactly one level
/// above `level`. A source counts as full.
fn refills(state: anytype, cell: Block, level: u32, pos: World.BlockPos) bool {
    var higher: u32 = 0;
    for (sides) |side| {
        const neighbor = state.get(pos + side) orelse continue;
        if (neighbor.isSameFluid(cell) and (neighbor.fluidLevel() orelse continue) == level + 1) higher += 1;
    }
    return higher >= infinite_neighbors;
}

/// Moves `amount` levels of fluid from `from` into the block `target`, and records both. A source gives without
/// draining, so it has no block to rewrite.
fn shift(state: anytype, source: bool, from: World.BlockPos, level: u32, to: World.BlockPos, target: Block, amount: u32) !void {
    std.debug.assert(amount > 0);
    try state.write(to, changedBlock(target, @intCast(amount)));
    if (!source) try state.write(from, Block.fluidAt(.water_16, @intCast(level - amount)));
}

/// The blocks an update works on. The first read of a chunk copies it, so every read of a block in one update agrees
/// even if the world evicts the chunk meanwhile, and later reads cost an array index. A chunk the world has not
/// cached reads as null, which counts as solid; an update never loads or generates one.
const Snapshot = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    world: *World,
    /// The load range: a chunk it does not keep reads as missing, so no fluid moves into, out of, or inside it.
    view: ChunkStreamer.View,
    /// Every chunk read so far: its copy, or null where the world had none cached.
    grids: std.AutoHashMapUnmanaged(World.ChunkPos, ?Copy) = .empty,
    /// The last chunk read, since most reads stay in one chunk.
    last: ?struct { position: @Vector(3, i32), copy: ?Copy } = null,
    /// The first error a read hit; it read as null, and `update` returns it after the pass.
    failure: ?anyerror = null,

    const Grid = struct {
        blocks: [World.ChunkSize][World.ChunkSize][World.ChunkSize]Block,
        /// The blocks this update wrote, allocated on the first write; null while it wrote none.
        written: ?*BlockBits = null,
    };

    /// A chunk's blocks, and the block it is uniform in, which seeding uses to skip its buried inside.
    const Copy = struct {
        grid: *Grid,
        uniform: ?Block = null,
    };

    fn deinit(self: *Snapshot) void {
        var it = self.grids.valueIterator();
        while (it.next()) |copy| if (copy.*) |owned| {
            if (owned.grid.written) |bits| self.gpa.destroy(bits);
            self.gpa.destroy(owned.grid);
        };
        self.grids.deinit(self.gpa);
    }

    pub fn get(self: *Snapshot, pos: World.BlockPos) ?Block {
        const copy = self.chunk(.fromLocalBlockPos(pos, self.view.settings.standard_level)) orelse return null;
        return cell(copy.grid, pos).*;
    }

    /// Writes `block` at `pos`, which `get` read as a block, so its chunk is already copied, and records the block as
    /// changed for the flush and the next frontier.
    pub fn write(self: *Snapshot, pos: World.BlockPos, block: Block) !void {
        const grid = (self.chunk(.fromLocalBlockPos(pos, self.view.settings.standard_level)) orelse unreachable).grid;
        const local: @Vector(3, usize) = @intCast(@mod(pos, @as(World.BlockPos, @splat(World.ChunkSize))));
        grid.blocks[local[0]][local[1]][local[2]] = block;
        const bits = grid.written orelse created: {
            const created = try self.gpa.create(BlockBits);
            created.* = @splat(@splat(0));
            grid.written = created;
            break :created created;
        };
        bits[local[0]][local[1]] |= @as(u32, 1) << @intCast(local[2]);
    }

    fn chunk(self: *Snapshot, chunk_pos: World.ChunkPos) ?Copy {
        if (self.last) |last| if (@reduce(.And, last.position == chunk_pos.position)) return last.copy;
        const copy = self.grids.get(chunk_pos) orelse self.read(chunk_pos) catch |err| {
            self.failure = self.failure orelse err;
            return null;
        };
        self.last = .{ .position = chunk_pos.position, .copy = copy };
        return copy;
    }

    fn read(self: *Snapshot, chunk_pos: World.ChunkPos) !?Copy {
        try self.grids.ensureUnusedCapacity(self.gpa, 1);
        const source = (if (self.view.keeps(chunk_pos)) try self.world.fetchChunk(self.io, chunk_pos) else null) orelse {
            self.grids.putAssumeCapacity(chunk_pos, null);
            return null;
        };
        defer source.release();
        const grid = try self.gpa.create(Grid);
        errdefer self.gpa.destroy(grid);
        try source.lockShared(self.io);
        defer source.unlockShared(self.io);
        var copy: Copy = .{ .grid = grid };
        grid.* = .{ .blocks = switch (source.encoding) {
            .uniform => |block| blk: {
                copy.uniform = block;
                break :blk @splat(@splat(@splat(block)));
            },
            .grid => |blocks| blocks.*,
        } };
        self.grids.putAssumeCapacity(chunk_pos, copy);
        return copy;
    }

    /// The block a chunk is uniform in, or null when it holds a grid or the world has none cached. Reads the chunk
    /// without copying it, so a seed can skip a face without paying for the chunk beside it.
    fn uniformIn(self: *Snapshot, chunk_pos: World.ChunkPos) ?Block {
        if (self.grids.get(chunk_pos)) |copy| return if (copy) |owned| owned.uniform else null;
        const source = self.world.fetchChunk(self.io, chunk_pos) catch |err| {
            self.failure = self.failure orelse err;
            return null;
        } orelse return null;
        defer source.release();
        source.lockShared(self.io) catch |err| {
            self.failure = self.failure orelse err;
            return null;
        };
        defer source.unlockShared(self.io);
        return switch (source.encoding) {
            .uniform => |block| block,
            .grid => null,
        };
    }

    fn cell(grid: *Grid, pos: World.BlockPos) *Block {
        const local: @Vector(3, usize) = @intCast(@mod(pos, @as(World.BlockPos, @splat(World.ChunkSize))));
        return &grid.blocks[local[0]][local[1]][local[2]];
    }
};

/// One z row of a chunk's block ids.
const Row = @Vector(World.ChunkSize, Block.Tag);
/// Stands in for a block the snapshot reads as missing, which gives no room.
const wall: Block.Tag = @backingInt(Block.stone);

/// The z row starting at `pos`, or walls where the snapshot has no chunk.
fn rowAt(blocks: *Snapshot, pos: World.BlockPos) Row {
    const copy = blocks.chunk(.fromLocalBlockPos(pos, blocks.view.settings.standard_level)) orelse return @splat(wall);
    const local: @Vector(3, usize) = @intCast(@mod(pos, @as(World.BlockPos, @splat(World.ChunkSize))));
    return @bitCast(copy.grid.blocks[local[0]][local[1]]);
}

/// Bit z set where `neighbor` gives the fluid in `cell` room: air, or fluid with another id. This runs over raw ids,
/// so it says yes for a pair that the exact rule leaves alone (a source beside full water), never no.
fn roomBits(cell: Row, neighbor: Row) u32 {
    const air: u32 = @bitCast(neighbor == @as(Row, @splat(@backingInt(Block.air))));
    const other: u32 = @bitCast(neighbor != cell);
    return air | fluidBits(neighbor) & other;
}

/// Bit z set where `row` holds fluid, as `Block.isFluid`.
fn fluidBits(row: Row) u32 {
    return @bitCast(Block.baseVector(World.ChunkSize, row) == @as(Row, @splat(@backingInt(Block.water_16))));
}

/// Adds every fluid block of `chunk_pos` that can move to `active`, in x, y, z order. A chunk uniform in air or in
/// one fluid level has nothing movable inside it, and when every chunk it touches is uniform in the same block its
/// faces cannot move either, so most of an accepted sea seeds nothing. A fluid block can move when the block below or
/// a side gives it room; each row tests all 32 blocks against its five neighbor rows at once, and the rest of a lake
/// or sea is never added to the frontier.
fn seedChunk(blocks: *Snapshot, gpa: std.mem.Allocator, chunk_pos: World.ChunkPos, active: *std.ArrayList(World.BlockPos)) !void {
    const copy = blocks.chunk(chunk_pos) orelse return;
    if (copy.uniform) |block| {
        if (!block.isFluid()) return;
        for (touching) |offset| {
            if (blocks.uniformIn(chunk_pos.add(offset)) != block) break;
        } else return;
    }
    const origin = chunk_pos.toLocalBlockPos();
    for (copy.grid.blocks, 0..) |plane, x| for (plane, 0..) |blocks_row, y| {
        const row: Row = @bitCast(blocks_row);
        const fluid = fluidBits(row);
        if (fluid == 0) continue;
        const start = origin + World.BlockPos{ @intCast(x), @intCast(y), 0 };
        // Only read across a z face when the block beside it holds fluid, so seeding copies no chunk it does not need.
        const before = if (fluid & 1 != 0) rowAt(blocks, start - World.BlockPos{ 0, 0, World.ChunkSize })[World.ChunkSize - 1] else wall;
        const after = if (fluid >> 31 != 0) rowAt(blocks, start + World.BlockPos{ 0, 0, World.ChunkSize })[0] else wall;
        var movable = fluid & (roomBits(row, rowAt(blocks, start - up)) | roomBits(row, std.simd.shiftElementsRight(row, 1, before)) |
            roomBits(row, std.simd.shiftElementsLeft(row, 1, after)));
        for (sides[0..2]) |side| movable |= fluid & roomBits(row, rowAt(blocks, start + side));
        while (movable != 0) : (movable &= movable - 1) try active.append(gpa, start + World.BlockPos{ 0, 0, @ctz(movable) });
    };
}

/// Runs one update: seeds every marked chunk and visits every frontier block under `rules`, written through one
/// editor flush.
pub fn update(self: *FluidSim, io: std.Io, gpa: std.mem.Allocator, world: *World, view: ChunkStreamer.View, rules: Rules) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "fluidUpdate" });
    defer zone.end();

    var scan: std.ArrayList(World.ChunkPos) = .empty;
    defer scan.deinit(gpa);
    var active: std.ArrayList(World.BlockPos) = .empty;
    defer active.deinit(gpa);
    try self.takeWork(io, gpa, &scan, &active);
    // An update that ends before handing on its frontier, early or on an error, still ends its in-flight count.
    defer {
        self.active_mutex.lockUncancelable(io);
        self.in_flight = 0;
        self.active_mutex.unlock(io);
    }
    if (scan.items.len == 0 and active.items.len == 0) return;

    var blocks: Snapshot = .{ .io = io, .gpa = gpa, .world = world, .view = view };
    defer blocks.deinit();
    for (scan.items) |chunk_pos| try seedChunk(&blocks, gpa, chunk_pos, &active);

    const visits = active.items[0..orderVisits(active.items, self.reverse)];
    self.reverse = !self.reverse;
    for (visits) |pos| try visit(&blocks, rules, pos);
    if (blocks.failure) |err| return err;

    // The blocks this update wrote wait in the frontier for the next update: every block whose visit reads one.
    var moved = false;
    {
        self.active_mutex.lockUncancelable(io);
        defer self.active_mutex.unlock(io);
        // From here the next update's work counts through `frontier`.
        self.in_flight = 0;
        var it = blocks.grids.iterator();
        while (it.next()) |entry| {
            const copy = entry.value_ptr.* orelse continue;
            const written = copy.grid.written orelse continue;
            moved = true;
            try self.frontier.addReadersOfChunk(gpa, entry.key_ptr.*, written);
        }
    }
    if (!moved) return;

    var editor: World.Editor = .{ .world = world, .temp_allocator = gpa, .source = .own };
    defer editor.clear();
    var it = blocks.grids.iterator();
    while (it.next()) |entry| {
        const copy = entry.value_ptr.* orelse continue;
        const written = copy.grid.written orelse continue;
        const origin = entry.key_ptr.toLocalBlockPos();
        for (written, 0..) |plane, x| for (plane, 0..) |column, y| {
            var mask = column;
            while (mask != 0) : (mask &= mask - 1) {
                const z: usize = @ctz(mask);
                try editor.placeBlock(copy.grid.blocks[x][y][z], origin + World.BlockPos{ @intCast(x), @intCast(y), @intCast(z) }, view.settings.standard_level);
            }
        };
    }
    try editor.flush(io, gpa);
}

/// Orders an update's visits from the lowest layer up, so water running down a slope, a staircase, or a falling column
/// moves the same way every update and holds a steady level in every block: each block gives into a block below that
/// has already passed its own water on. Within a layer, where blocks compete for the same water, `reverse` flips the
/// order every update so that water does not drift to one side. A block both seeded and in the frontier would move
/// twice, past `max_levels_moved`, so each block is visited once: returns the first `len` of `active` to visit.
fn orderVisits(active: []World.BlockPos, reverse: bool) usize {
    std.mem.sort(World.BlockPos, active, reverse, struct {
        fn before(descending: bool, a: World.BlockPos, b: World.BlockPos) bool {
            if (a[1] != b[1]) return a[1] < b[1];
            const first, const second = if (descending) .{ b, a } else .{ a, b };
            return first[0] < second[0] or first[0] == second[0] and first[2] < second[2];
        }
    }.before);
    var len: usize = 0;
    for (active) |pos| {
        if (len > 0 and @reduce(.And, active[len - 1] == pos)) continue;
        active[len] = pos;
        len += 1;
    }
    return len;
}

/// Takes every marked chunk to seed and every frontier block to visit.
fn takeWork(self: *FluidSim, io: std.Io, gpa: std.mem.Allocator, scan: *std.ArrayList(World.ChunkPos), active: *std.ArrayList(World.BlockPos)) !void {
    self.active_mutex.lockUncancelable(io);
    defer self.active_mutex.unlock(io);
    const taken = self.marked.count() + self.frontier.count();
    try scan.appendSlice(gpa, self.marked.keys());
    self.marked.clearRetainingCapacity();
    try self.frontier.take(gpa, active);
    self.in_flight = taken;
}

/// A few blocks in a map, for the tests. Anything not in it is solid.
const TestBlocks = struct {
    map: std.AutoHashMapUnmanaged(World.BlockPos, Block) = .empty,
    /// Every block the last visit wrote, as `Snapshot.write` records them.
    written: BlockSet = .{},

    pub fn get(self: *const TestBlocks, pos: World.BlockPos) ?Block {
        return self.map.get(pos);
    }

    /// Writes a setup block, which is not part of an update's output.
    fn set(self: *TestBlocks, pos: World.BlockPos, block: Block) !void {
        try self.map.put(std.testing.allocator, pos, block);
    }

    /// The state `visit` writes through: the new block, recorded as changed.
    fn write(self: *TestBlocks, pos: World.BlockPos, block: Block) !void {
        try self.set(pos, block);
        try self.written.add(std.testing.allocator, pos);
    }

    /// One update over every fluid block, as `FluidSim.update` visits them. Returns whether anything moved.
    fn update(self: *TestBlocks, reverse: bool, max_move: u32) !bool {
        const gpa = std.testing.allocator;
        self.written.clear(gpa);
        var active: std.ArrayList(World.BlockPos) = .empty;
        defer active.deinit(gpa);
        var it = self.map.keyIterator();
        while (it.next()) |pos| if (self.get(pos.*)) |block| if (block.isFluid()) try active.append(gpa, pos.*);
        for (active.items[0..orderVisits(active.items, reverse)]) |pos| try visit(self, .{ .max_levels_moved = max_move }, pos);
        return self.written.count() > 0;
    }

    /// One update over only the blocks in `frontier`, as `FluidSim.update` visits them, which then hands the readers
    /// of every block it wrote to `frontier` for the next. Returns whether anything moved.
    fn updateFrontier(self: *TestBlocks, frontier: *BlockSet, reverse: bool, max_move: u32) !bool {
        const gpa = std.testing.allocator;
        self.written.clear(gpa);
        var active: std.ArrayList(World.BlockPos) = .empty;
        defer active.deinit(gpa);
        try frontier.take(gpa, &active);
        for (active.items[0..orderVisits(active.items, reverse)]) |pos| try visit(self, .{ .max_levels_moved = max_move }, pos);
        for (self.written.chunks.keys(), self.written.chunks.values()) |chunk_pos, bits| try frontier.addReadersOfChunk(gpa, chunk_pos, bits);
        return self.written.count() > 0;
    }

    /// Updates until nothing moves, failing past `max_updates`.
    fn settle(self: *TestBlocks, max_move: u32, max_updates: usize) !void {
        var updates: usize = 0;
        while (try self.update(updates % 2 == 1, max_move)) : (updates += 1) try std.testing.expect(updates < max_updates);
    }

    fn volume(self: TestBlocks) u32 {
        var sum: u32 = 0;
        var it = self.map.valueIterator();
        while (it.next()) |block| sum += block.fluidLevel() orelse 0;
        return sum;
    }

    fn level(self: TestBlocks, pos: World.BlockPos) u32 {
        return self.get(pos).?.fluidLevel() orelse 0;
    }

    fn deinit(self: *TestBlocks) void {
        self.written.deinit(std.testing.allocator);
        self.map.deinit(std.testing.allocator);
    }
};

test "a placed block of water falls before it spreads, then comes to rest level" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    for (0..9) |x| for (0..9) |z| try blocks.set(.{ @intCast(x), 0, @intCast(z) }, .air);
    try blocks.set(.{ 4, 1, 4 }, .water_16);
    try blocks.set(.{ 4, 2, 4 }, .air);
    _ = try blocks.update(false, full);
    // The block over air pours down first, keeping its whole volume.
    try std.testing.expectEqual(Block.water_16, blocks.get(.{ 4, 0, 4 }).?);
    try std.testing.expectEqual(Block.air, blocks.get(.{ 4, 1, 4 }).?);
    try blocks.settle(full, 100);
    try std.testing.expectEqual(16, blocks.volume());
    // The water ends as a film of one or two levels over the floor, with none left above it.
    try std.testing.expectEqual(Block.air, blocks.get(.{ 4, 1, 4 }).?);
    try std.testing.expectEqual(Block.air, blocks.get(.{ 4, 2, 4 }).?);
    for (0..9) |x| for (0..9) |z| try std.testing.expect(blocks.level(.{ @intCast(x), 0, @intCast(z) }) <= 2);
}

test "water poured down a slope of steps runs into the basin at its foot" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    // A channel down a slope of steps: x 0 to 5 with its floor one block lower every two, open up to y 3, ending in a
    // basin two deep at x 6.
    for (0..7) |x| {
        const floor_y: i64 = if (x == 6) -1 else 3 - @as(i64, @intCast(x / 2));
        var y = floor_y;
        while (y <= 3) : (y += 1) try blocks.set(.{ @intCast(x), y, 0 }, .air);
    }
    try blocks.set(.{ 0, 3, 0 }, .water_16);
    try blocks.set(.{ 1, 3, 0 }, .water_16);
    try blocks.settle(full, 200);
    try std.testing.expectEqual(32, blocks.volume());
    try std.testing.expect(blocks.level(.{ 6, -1, 0 }) > 0);
}

test "flat water comes to rest within one level, losing nothing" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    // Four full blocks at one end of a flat channel 20 long, so the volume does not split evenly.
    const length = 20;
    for (0..length) |x| try blocks.set(.{ @intCast(x), 0, 0 }, if (x < 4) .water_16 else .air);
    try blocks.settle(full, 1000);
    try std.testing.expectEqual(64, blocks.volume());
    for (0..length - 1) |x| {
        const here = blocks.level(.{ @intCast(x), 0, 0 });
        const next = blocks.level(.{ @intCast(x + 1), 0, 0 });
        try std.testing.expect(@max(here, next) - @min(here, next) <= 1);
    }
}

test "an update moves at most the levels it is given" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    try blocks.set(.{ 0, 0, 0 }, .water_16);
    try blocks.set(.{ 1, 0, 0 }, .air);
    _ = try blocks.update(false, 2);
    try std.testing.expectEqual(Block.water_14, blocks.get(.{ 0, 0, 0 }).?);
    try std.testing.expectEqual(Block.water_2, blocks.get(.{ 1, 0, 0 }).?);
    try std.testing.expectEqual(16, blocks.volume());
}

test "a source fills a channel without draining" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    try blocks.set(.{ 0, 0, 0 }, .water_source);
    for (1..6) |x| try blocks.set(.{ @intCast(x), 0, 0 }, .air);
    var updates: usize = 0;
    while (try blocks.update(updates % 2 == 1, full)) : (updates += 1) {
        try std.testing.expectEqual(Block.water_source, blocks.get(.{ 0, 0, 0 }).?);
        try std.testing.expect(updates < 2000);
    }
    // Water a source feeds comes to rest one level at a time, and the channel drains no further.
    for (1..6) |x| {
        const here = blocks.level(.{ @intCast(x), 0, 0 });
        try std.testing.expect(here > 0 and blocks.level(.{ @intCast(x - 1), 0, 0 }) - here <= 1);
    }
}

test "water on a ledge flows over it and falls" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    // A full block on a ledge, with a drop of two blocks beside it.
    try blocks.set(.{ 0, 2, 0 }, .water_16);
    for (0..3) |y| try blocks.set(.{ 1, @intCast(y), 0 }, .air);
    try blocks.settle(full, 100);
    // The whole block pours over the edge into the pit, since falling water does not stop at a film.
    try std.testing.expectEqual(Block.water_16, blocks.get(.{ 1, 0, 0 }).?);
    try std.testing.expectEqual(16, blocks.volume());
}

test "water a block above a lower surface pours down onto it whatever their levels" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    // An upper pool cell at level 8 on a ledge beside the air over a lower pool at level 10: one block lower, so its
    // higher level must not hold the upper water back.
    try blocks.set(.{ 0, 1, 0 }, .water_8);
    try blocks.set(.{ 1, 1, 0 }, .air);
    try blocks.set(.{ 1, 0, 0 }, .water_10);
    try std.testing.expect(try blocks.update(false, full));
    try std.testing.expectEqual(Block.water_2, blocks.get(.{ 0, 1, 0 }).?);
    try std.testing.expectEqual(Block.water_16, blocks.get(.{ 1, 0, 0 }).?);
}

test "infinite fluid raises a block between two higher sides without lowering them" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    try blocks.set(.{ -1, 0, 0 }, .water_9);
    try blocks.set(.{ 0, 0, 0 }, .water_8);
    try blocks.set(.{ 1, 0, 0 }, .water_9);
    try visit(&blocks, .{}, .{ 0, 0, 0 });
    try std.testing.expectEqual(0, blocks.written.count());
    try visit(&blocks, .{ .infinite = true }, .{ 0, 0, 0 });
    try std.testing.expectEqual(27, blocks.volume());
}

test "water resting one level above its neighbor stays put" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    try blocks.set(.{ 0, 0, 0 }, .water_8);
    try blocks.set(.{ 1, 0, 0 }, .water_7);
    try std.testing.expect(!try blocks.update(false, full));
    try std.testing.expectEqual(Block.water_8, blocks.get(.{ 0, 0, 0 }).?);
    try std.testing.expectEqual(Block.water_7, blocks.get(.{ 1, 0, 0 }).?);
}

test "a move leaves its blocks and their readers for the next update" {
    const gpa = std.testing.allocator;
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    try blocks.set(.{ 0, 0, 0 }, .water_16);
    try blocks.set(.{ 1, 0, 0 }, .air);
    try visit(&blocks, .{}, .{ 0, 0, 0 });
    var next: BlockSet = .{};
    defer next.deinit(gpa);
    for (blocks.written.chunks.keys(), blocks.written.chunks.values()) |chunk_pos, bits| try next.addReadersOfChunk(gpa, chunk_pos, bits);
    var out: std.ArrayList(World.BlockPos) = .empty;
    defer out.deinit(gpa);
    try blocks.written.take(gpa, &out);
    try std.testing.expectEqual(2, out.items.len);
    out.clearRetainingCapacity();
    try next.take(gpa, &out);
    // The moved and the touched block, with each one's two blocks above and the four sides of it and of the one above,
    // less the readers they share: eight in their layer, eight in the layer above, and two in the one above that.
    try std.testing.expectEqual(18, out.items.len);
}

test "an update that visits only its frontier leaves no water that could still move" {
    const gpa = std.testing.allocator;
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    // A pool on a ledge across a chunk border, a cliff six blocks tall, a staircase down from its foot, and a basin.
    for (28..44) |x| for (0..3) |z| {
        const floor: i64 = if (x < 34) 10 else if (x < 38) 4 - @as(i64, @intCast(x - 34)) else -2;
        var y = floor;
        while (y <= 12) : (y += 1) try blocks.set(.{ @intCast(x), y, @intCast(z) }, if (x < 32 and y <= 11) .water_16 else .air);
    };
    var frontier: BlockSet = .{};
    defer frontier.deinit(gpa);
    var it = blocks.map.iterator();
    while (it.next()) |entry| if (entry.value_ptr.isFluid()) try frontier.add(gpa, entry.key_ptr.*);
    const volume = blocks.volume();
    var updates: usize = 0;
    while (try blocks.updateFrontier(&frontier, updates % 2 == 1, full)) : (updates += 1) try std.testing.expect(updates < 2000);
    try std.testing.expectEqual(volume, blocks.volume());
    // Visiting every block finds nothing the frontier missed.
    try std.testing.expect(!try blocks.update(updates % 2 == 1, full));
}

test "water poured down a staircase coats every step at a steady level" {
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    // A source on a landing, five steps each one block lower, and a deep drain at the foot that never fills.
    try blocks.set(.{ 0, 5, 0 }, .water_source);
    for (1..6) |x| {
        var y: i64 = 5 - @as(i64, @intCast(x));
        while (y <= 5) : (y += 1) try blocks.set(.{ @intCast(x), y, 0 }, .air);
    }
    var y: i64 = -1000;
    while (y <= 5) : (y += 1) try blocks.set(.{ 6, y, 0 }, .air);
    var levels: [5]u32 = undefined;
    for (0..100) |pass| {
        _ = try blocks.update(pass % 2 == 1, full);
        for (&levels, 1..) |*step_level, x| {
            const step: i64 = 5 - @as(i64, @intCast(x));
            // Nothing hangs in the air over a drop.
            try std.testing.expectEqual(0, blocks.level(.{ @intCast(x), step + 1, 0 }));
            // Once the flow reaches the foot, every step keeps its film from one update to the next.
            if (pass > 50) try std.testing.expectEqual(step_level.*, blocks.level(.{ @intCast(x), step, 0 }));
            step_level.* = blocks.level(.{ @intCast(x), step, 0 });
        }
    }
    for (levels) |step_level| try std.testing.expect(step_level > 0);
}

test "a move across a chunk border leaves both chunks for the next update" {
    const gpa = std.testing.allocator;
    var blocks: TestBlocks = .{};
    defer blocks.deinit();
    // A full block in the last column of chunk 0, with room in the first column of chunk 1.
    try blocks.set(.{ 31, 0, 0 }, .water_16);
    try blocks.set(.{ 32, 0, 0 }, .air);
    try visit(&blocks, .{}, .{ 31, 0, 0 });
    var next: BlockSet = .{};
    defer next.deinit(gpa);
    for (blocks.written.chunks.keys(), blocks.written.chunks.values()) |chunk_pos, bits| try next.addReadersOfChunk(gpa, chunk_pos, bits);
    var out: std.ArrayList(World.BlockPos) = .empty;
    defer out.deinit(gpa);
    try next.take(gpa, &out);
    // The moved block and its readers in the neighbor chunk all wait for the next update.
    var moved = false;
    var crossed = false;
    for (out.items) |pos| {
        moved = moved or @reduce(.And, pos == World.BlockPos{ 31, 0, 0 });
        crossed = crossed or pos[0] >= World.ChunkSize;
    }
    try std.testing.expect(moved and crossed);
}

test "an update takes marked and frontier chunks, leaving the rest for the next" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var sim: FluidSim = .{};
    defer sim.deinit(gpa);
    var scan: std.ArrayList(World.ChunkPos) = .empty;
    defer scan.deinit(gpa);
    var active: std.ArrayList(World.BlockPos) = .empty;
    defer active.deinit(gpa);

    // Only finest-level chunks simulate.
    try sim.markChunk(io, gpa, .{ .level = 1, .position = @splat(0) });
    try std.testing.expectEqual(0, sim.queuedChunks(io));
    try sim.markChunk(io, gpa, .{ .level = sim.level, .position = @splat(0) });
    try std.testing.expectEqual(1, sim.marked.count());
    try sim.takeWork(io, gpa, &scan, &active);
    try std.testing.expectEqual(1, scan.items.len);
    // The taken chunk still counts as queued until its update ends.
    try std.testing.expectEqual(0, sim.marked.count());
    try std.testing.expectEqual(1, sim.queuedChunks(io));
}

test "BlockSet takes every block and adds readers" {
    const gpa = std.testing.allocator;
    var set: BlockSet = .{};
    defer set.deinit(gpa);
    try set.add(gpa, .{ 0, 0, 0 });
    try set.add(gpa, .{ 0, 5, 0 });
    try set.add(gpa, .{ 40, 0, 0 });
    var out: std.ArrayList(World.BlockPos) = .empty;
    defer out.deinit(gpa);
    try set.take(gpa, &out);
    try std.testing.expectEqual(0, set.count());
    try std.testing.expectEqual(3, out.items.len);

    var other: BlockSet = .{};
    defer other.deinit(gpa);
    try other.add(gpa, .{ 0, 0, 0 });
    try other.add(gpa, .{ 0, 9, 0 });
    for (other.chunks.keys(), other.chunks.values()) |chunk_pos, bits| try set.addReadersOfChunk(gpa, chunk_pos, bits);
    out.clearRetainingCapacity();
    try set.take(gpa, &out);
    // Each block, the two above it, and the four sides of it and of the one above.
    try std.testing.expectEqual(22, out.items.len);
}

test "BlockSet checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, blockSetAddDrain, .{});
    try std.testing.checkAllAllocationFailures(std.testing.allocator, blockSetAddReaders, .{});
}

fn blockSetAddDrain(gpa: std.mem.Allocator) !void {
    var set: BlockSet = .{};
    defer set.deinit(gpa);
    for ([_]World.BlockPos{ .{ 0, 0, 0 }, .{ 40, -3, 7 }, .{ 0, 0, 0 } }) |pos| try set.add(gpa, pos);
    var out: std.ArrayList(World.BlockPos) = .empty;
    defer out.deinit(gpa);
    try set.take(gpa, &out);
    try std.testing.expectEqual(2, out.items.len);
}

fn blockSetAddReaders(gpa: std.mem.Allocator) !void {
    var set: BlockSet = .{};
    defer set.deinit(gpa);
    var other: BlockSet = .{};
    defer other.deinit(gpa);
    try other.add(gpa, .{ 0, 0, 0 });
    try other.add(gpa, .{ 40, -3, 7 });
    for (other.chunks.keys(), other.chunks.values()) |chunk_pos, bits| try set.addReadersOfChunk(gpa, chunk_pos, bits);
    var out: std.ArrayList(World.BlockPos) = .empty;
    defer out.deinit(gpa);
    try set.take(gpa, &out);
    // Each block's 11 readers, as in "BlockSet takes whole chunks at a time and adds readers".
    try std.testing.expectEqual(22, out.items.len);
}

test {
    std.testing.refAllDecls(@This());
}
