//! Greedy chunk mesher: builds exposure bit planes, merges equal-material runs, packs meshlets.

const std = @import("std");

const Block = @import("../world/Block.zig").Block;
const Chunk = @import("../world/Chunk.zig");
const ChunkSize = Chunk.ChunkSize;
const meshlet = @import("meshlet.zig");
const Direction = meshlet.Direction;

const Row = @Int(.unsigned, ChunkSize);
const TagRow = @Vector(ChunkSize, Block.Tag);
const Position = @Vector(3, i32);
const directions = std.enums.values(Direction);
const side_directions = [_]Direction{ .xplus, .xminus, .zplus, .zminus };
const group_directions = directions[0..meshlet.direction_count].* ++ [_]Direction{.yplus};
const block_indexer = std.enums.EnumIndexer(Block);
const GrassBlocks = std.EnumSet(Block);
const Pass = enum { @"opaque", transparent };

pub const Output = struct {
    meshes: std.enums.EnumArray(Pass, meshlet.Mesh) = .initFill(.{}),

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        for (&self.meshes.values) |*mesh_value| mesh_value.deinit(allocator);
    }

    pub fn get(self: *const Output, pass: Pass) *const meshlet.Mesh {
        return self.meshes.getPtrConst(pass);
    }
};

const Grid = [ChunkSize][ChunkSize][ChunkSize]Block.Tag;
const BlockGrid = [ChunkSize][ChunkSize][ChunkSize]Block;
const Slab = [ChunkSize][ChunkSize]Row;
const Planes = [meshlet.direction_count]Slab;

const Exposure = struct {
    planes: std.enums.EnumArray(Pass, Planes),
    fluid_candidates: Slab,
    /// Bits over z of the cells that grow grass, by x then y, and its transpose, by z then x.
    grass_rows: Slab,
    grass_by_z: Slab,
};

const CellMasks = struct {
    same_x: Slab,
    same_y: Slab,
    same_z: Slab,
    same_x_by_z: Slab,
    same_y_by_z: Slab,
};

const FaceRecord = struct {
    face: meshlet.Face,
    entry: meshlet.PaletteEntry,
};

const Groups = [meshlet.group_count]std.ArrayList(FaceRecord);

const Blocks = struct {
    grid: *const BlockGrid,
    neighbor_faces: *const [6]Chunk.Encoding.Face,

    fn at(self: Blocks, position: Position) ?Block {
        const outside = (position < @as(Position, @splat(0))) != (position >= @as(Position, @splat(ChunkSize)));
        switch (std.simd.countTrues(outside)) {
            0 => {
                const inside: @Vector(3, usize) = @intCast(position);
                return self.grid[inside[0]][inside[1]][inside[2]];
            },
            1 => {},
            else => return null,
        }
        const axis = std.simd.firstTrue(outside).?;
        const coords: [3]i32 = position;
        const direction: Direction = @fromBackingInt(@as(u3, axis) * 2 + @intFromBool(coords[axis] < 0));
        const face_axes = meshlet.axes(direction);
        return switch (self.neighbor_faces[@backingInt(direction)]) {
            .uniform => |block| block,
            .grid => |*face_grid| face_grid[@intCast(coords[face_axes.u])][@intCast(coords[face_axes.v])],
        };
    }

    fn next(self: Blocks, position: Position, direction: Direction) Block {
        return self.at(position + direction.direction()).?;
    }
};

pub fn mesh(allocator: std.mem.Allocator, encoding: Chunk.Encoding, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, grass: GrassBlocks, noalias output: *Output) !void {
    errdefer for (&output.meshes.values) |*mesh_value| {
        mesh_value.words.clearRetainingCapacity();
        mesh_value.* = .{ .words = mesh_value.words };
    };

    switch (encoding) {
        .grid => |grid| try meshGrid(allocator, .{ .grid = grid, .neighbor_faces = neighbor_faces }, grass, output),
        .uniform => |block| if (block.isVisible()) try meshUniform(allocator, block, neighbor_faces, grass, output),
    }
}

/// A uniform chunk can only expose faces or step walls on its six boundary planes, so the scan skips the interior.
fn meshUniform(
    allocator: std.mem.Allocator,
    block: Block,
    neighbor_faces: *const [6]Chunk.Encoding.Face,
    grass: GrassBlocks,
    output: *Output,
) !void {
    var groups: std.enums.EnumArray(Pass, Groups) = .initFill(@splat(.empty));
    defer for (&groups.values) |*pass_groups| for (pass_groups) |*group| group.deinit(allocator);
    const pass: Pass = if (block.isTransparent()) .transparent else .@"opaque";
    const block_base: TagRow = @splat(@backingInt(block.base()));
    const normal_entry = paletteEntry(block, 0);
    inline for (directions) |direction| {
        var rows: [ChunkSize]Row = undefined;
        for (&rows, 0..) |*row, u| {
            const neighbor_row = getNeighborVec(direction, neighbor_faces, u);
            row.* = openMaskWithBase(block_base, neighbor_row);
            if (!block.isFluid() or direction == .yplus or direction == .yminus) continue;
            for (@as([ChunkSize]Block.Tag, neighbor_row), 0..) |tag, v| {
                const entry = stepEntry(block, @fromBackingInt(tag)) orelse continue;
                try groups.getPtr(.transparent)[@backingInt(direction)].append(allocator, cellRecord(direction, entry, cellPosition(direction, boundaryLayer(direction), u, v)));
            }
        }
        try mergeLayer(allocator, UniformLayer{ .index = boundaryLayer(direction), .entry = normal_entry }, &rows, &groups.getPtr(pass)[@backingInt(direction)]);
    }

    if (pass == .@"opaque" and grass.contains(block)) {
        const cells = &groups.getPtr(.@"opaque")[meshlet.grass_group];
        inline for (grass_directions) |direction| for (0..ChunkSize) |u| {
            const neighbor_row = getNeighborVec(direction, neighbor_faces, u);
            const neighbor_tags: [ChunkSize]Block.Tag = neighbor_row;
            var bits = openMaskWithBase(block_base, neighbor_row);
            while (bits != 0) : (bits &= bits - 1) {
                const v = @ctz(bits);
                const outside: Block = @fromBackingInt(neighbor_tags[v]);
                const position = cellPosition(direction, boundaryLayer(direction), u, v);
                if (grassRecord(block, direction, outside, position)) |record| try cells.append(allocator, record);
            }
        };
    }

    for (std.enums.values(Pass)) |mesh_pass| try pack(allocator, groups.getPtr(mesh_pass), output.meshes.getPtr(mesh_pass));
}

fn boundaryLayer(direction: Direction) usize {
    return if (@backingInt(direction) & 1 == 0) ChunkSize - 1 else 0;
}

fn meshGrid(allocator: std.mem.Allocator, blocks: Blocks, grass: GrassBlocks, output: *Output) !void {
    const cells = std.mem.bytesAsValue(Grid, std.mem.asBytes(blocks.grid));
    var masks: CellMasks = undefined;
    computeCellMasks(cells, blocks.neighbor_faces, &masks);
    var exposure: Exposure = undefined;
    computeExposure(cells, blocks.neighbor_faces, &masks, grass, &exposure);

    var groups: std.enums.EnumArray(Pass, Groups) = .initFill(@splat(.empty));
    defer for (&groups.values) |*pass_groups| for (pass_groups) |*group| group.deinit(allocator);
    // Grass only grows at some surfaces, so most chunks have no grass cell to scan for.
    var grass_bits: Row = 0;
    for (&exposure.grass_rows) |*plane| grass_bits |= @reduce(.Or, @as(@Vector(ChunkSize, Row), plane.*));
    if (grass_bits != 0) for (grass_directions) |direction| {
        try appendGrassCells(allocator, blocks, direction, &exposure, &groups.getPtr(.@"opaque")[meshlet.grass_group]);
    };
    for (std.enums.values(Pass)) |pass| {
        inline for (directions, exposure.planes.getPtr(pass), groups.getPtr(pass)[0..meshlet.direction_count]) |direction, *layers, *group| {
            for (layers, 0..) |*rows, layer| {
                // Most layers hold no face, and merging an empty one appends nothing.
                if (@reduce(.Or, @as(@Vector(ChunkSize, Row), rows.*)) == 0) continue;
                try mergeLayer(allocator, Layer(direction){ .blocks = blocks, .masks = &masks, .index = layer }, rows, group);
            }
        }
    }
    try appendFluidFaces(allocator, blocks, &exposure.fluid_candidates, groups.getPtr(.transparent));
    for (std.enums.values(Pass)) |pass| try pack(allocator, groups.getPtr(pass), output.meshes.getPtr(pass));
}

const grass_directions = [_]Direction{ .yplus, .xplus, .xminus, .zplus, .zminus };

/// The grass cell of an exposed face of `block` that opens onto `outside`, or null when blades cannot grow there.
inline fn grassRecord(block: Block, direction: Direction, outside: Block, position: Position) ?FaceRecord {
    if (outside.isVisible() and !outside.isFluid()) return null;
    const entry: meshlet.GrassEntry = .{ .texture = textureIndex(block), .direction = direction, .water_level = outside.fluidLevel() orelse 0 };
    return cellRecord(.yplus, @bitCast(entry), position);
}

fn appendGrassCells(allocator: std.mem.Allocator, blocks: Blocks, direction: Direction, exposure: *const Exposure, cells: *std.ArrayList(FaceRecord)) !void {
    const layers = &exposure.planes.getPtrConst(.@"opaque")[@backingInt(direction)];
    for (layers, 0..) |*rows, layer| for (rows, 0..) |row, u| {
        const grass_bits = switch (direction) {
            .xplus, .xminus => exposure.grass_rows[layer][u],
            .yplus, .yminus => exposure.grass_rows[u][layer],
            .zplus, .zminus => exposure.grass_by_z[layer][u],
        };
        var bits = row & grass_bits;
        while (bits != 0) : (bits &= bits - 1) {
            const position = cellPosition(direction, layer, u, @ctz(bits));
            const coords: @Vector(3, usize) = @intCast(position);
            const block = blocks.grid[coords[0]][coords[1]][coords[2]];
            if (grassRecord(block, direction, blocks.next(position, direction), position)) |record| try cells.append(allocator, record);
        }
    };
}

/// The tags of one row of a neighbor face, indexed by the cell's `y` for the x faces and its `x` for the others.
inline fn getNeighborVec(comptime direction: Direction, neighbor_faces: *const [6]Chunk.Encoding.Face, row: usize) TagRow {
    switch (neighbor_faces[@backingInt(direction)]) {
        .uniform => |block| return @splat(@backingInt(block)),
        .grid => |*face_grid| return @bitCast(face_grid[row]),
    }
}

inline fn openMaskWithBase(center_base: TagRow, neighbor: TagRow) Row {
    const differs: Row = @bitCast(center_base != Block.baseVector(ChunkSize, neighbor));
    const see_through: Row = @bitCast(Block.isTransparentVector(ChunkSize, neighbor));
    return differs & see_through;
}

inline fn openMask(center: TagRow, neighbor: TagRow) Row {
    return openMaskWithBase(Block.baseVector(ChunkSize, center), neighbor);
}

inline fn cellRow(cells: *const Grid, x: usize, y: usize) TagRow {
    return @bitCast(cells[x][y]);
}

inline fn neighborRows(cells: *const Grid, neighbor_faces: *const [6]Chunk.Encoding.Face, x: usize, y: usize) [meshlet.direction_count]TagRow {
    const center = cellRow(cells, x, y);
    const zplus_face: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x);
    const zminus_face: [ChunkSize]Block.Tag = getNeighborVec(.zminus, neighbor_faces, x);
    return .{
        if (x == ChunkSize - 1) getNeighborVec(.xplus, neighbor_faces, y) else cellRow(cells, x + 1, y),
        if (x == 0) getNeighborVec(.xminus, neighbor_faces, y) else cellRow(cells, x - 1, y),
        if (y == ChunkSize - 1) getNeighborVec(.yplus, neighbor_faces, x) else cellRow(cells, x, y + 1),
        if (y == 0) getNeighborVec(.yminus, neighbor_faces, x) else cellRow(cells, x, y - 1),
        std.simd.shiftElementsLeft(center, 1, zplus_face[y]),
        std.simd.shiftElementsRight(center, 1, zminus_face[y]),
    };
}

inline fn fluidCandidates(center: TagRow, beside: [meshlet.direction_count]TagRow) Row {
    var partial_beside: Row = 0;
    inline for (side_directions) |direction| partial_beside |= @bitCast(Block.isPartialFluidVector(ChunkSize, beside[@backingInt(direction)]));
    const fluid: Row = @bitCast(Block.isFluidVector(ChunkSize, center));
    const partial: Row = @bitCast(Block.isPartialFluidVector(ChunkSize, center));
    return partial | (fluid & partial_beside);
}

fn computeCellMasks(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias masks: *CellMasks) void {
    for (0..ChunkSize) |x| {
        const zplus_face: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x);
        for (0..ChunkSize) |y| {
            const center = cellRow(cells, x, y);
            masks.same_x[x][y] = if (x == ChunkSize - 1) 0 else @bitCast(center == cellRow(cells, x + 1, y));
            masks.same_y[x][y] = if (y == ChunkSize - 1) 0 else @bitCast(center == cellRow(cells, x, y + 1));
            masks.same_z[x][y] = @bitCast(center == std.simd.shiftElementsLeft(center, 1, zplus_face[y]));
        }
        for (transpose(masks.same_x[x]), transpose(masks.same_y[x]), &masks.same_x_by_z, &masks.same_y_by_z) |x_bits, y_bits, *x_rows, *y_rows| {
            x_rows[x] = x_bits;
            y_rows[x] = y_bits;
        }
    }
}

/// A face is open when its cell draws, the neighbor is see-through, and the two differ in base block:
/// two different raw ids share a base only when both are fluid.
inline fn openBits(visible: Row, fluid: Row, neighbor_transparent: Row, neighbor_fluid: Row, same: Row) Row {
    return visible & neighbor_transparent & ~same & ~(fluid & neighbor_fluid);
}

fn grassRow(center: TagRow, grass: GrassBlocks) Row {
    var row: Row = 0;
    var members = grass.iterator();
    while (members.next()) |block| row |= @bitCast(center == @as(TagRow, @splat(@backingInt(block))));
    return row;
}

fn computeExposure(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias masks: *const CellMasks, grass: GrassBlocks, noalias exposure: *Exposure) void {
    var visible_rows: Slab = undefined;
    var transparent_rows: Slab = undefined;
    var fluid_rows: Slab = undefined;
    for (&visible_rows, &transparent_rows, &fluid_rows, 0..) |*visible_plane, *transparent_plane, *fluid_plane, x| {
        for (visible_plane, transparent_plane, fluid_plane, 0..) |*visible_row, *transparent_row, *fluid_row, y| {
            const center = cellRow(cells, x, y);
            visible_row.* = @bitCast(Block.isVisibleVector(ChunkSize, center));
            transparent_row.* = @bitCast(Block.isTransparentVector(ChunkSize, center));
            fluid_row.* = @bitCast(Block.isFluidVector(ChunkSize, center));
        }
    }

    for (0..ChunkSize) |x| {
        var z_masks: std.enums.EnumArray(Pass, [2][ChunkSize]Row) = undefined;
        for (0..ChunkSize) |y| {
            const visible = visible_rows[x][y];
            const transparent = transparent_rows[x][y];
            const fluid = fluid_rows[x][y];
            // An invisible row needs no neighbors, and a row without fluid has no fluid candidates.
            var opens: [meshlet.direction_count]Row = @splat(0);
            exposure.fluid_candidates[x][y] = 0;
            exposure.grass_rows[x][y] = 0;
            if (visible != 0) {
                const center = cellRow(cells, x, y);
                exposure.grass_rows[x][y] = grassRow(center, grass);
                inline for (.{ Direction.xplus, Direction.xminus }) |direction| {
                    const index = @backingInt(direction);
                    const step = if (direction == .xplus) x + 1 else x -% 1;
                    opens[index] = if (step < ChunkSize)
                        openBits(visible, fluid, transparent_rows[step][y], fluid_rows[step][y], masks.same_x[@min(x, step)][y])
                    else
                        openMask(center, getNeighborVec(direction, neighbor_faces, y)) & visible;
                }
                inline for (.{ Direction.yplus, Direction.yminus }) |direction| {
                    const index = @backingInt(direction);
                    const step = if (direction == .yplus) y + 1 else y -% 1;
                    opens[index] = if (step < ChunkSize)
                        openBits(visible, fluid, transparent_rows[x][step], fluid_rows[x][step], masks.same_y[x][@min(y, step)])
                    else
                        openMask(center, getNeighborVec(direction, neighbor_faces, x)) & visible;
                }
                const zplus_tags: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x);
                const zminus_tags: [ChunkSize]Block.Tag = getNeighborVec(.zminus, neighbor_faces, x);
                const zplus_face: Block = @fromBackingInt(zplus_tags[y]);
                const zminus_face: Block = @fromBackingInt(zminus_tags[y]);
                const top_lane: Row = 1 << ChunkSize - 1;
                opens[@backingInt(Direction.zplus)] = openBits(
                    visible,
                    fluid,
                    transparent >> 1 | if (zplus_face.isTransparent()) top_lane else 0,
                    fluid >> 1 | if (zplus_face.isFluid()) top_lane else 0,
                    masks.same_z[x][y],
                );
                const first_lane_same: Row = @intFromBool(center[0] == @backingInt(zminus_face));
                opens[@backingInt(Direction.zminus)] = openBits(
                    visible,
                    fluid,
                    transparent << 1 | @intFromBool(zminus_face.isTransparent()),
                    fluid << 1 | @intFromBool(zminus_face.isFluid()),
                    masks.same_z[x][y] << 1 | first_lane_same,
                );
                if (fluid != 0) exposure.fluid_candidates[x][y] = fluidCandidates(center, neighborRows(cells, neighbor_faces, x, y));
            }
            inline for (directions, opens) |direction, open| {
                const direction_index = @backingInt(direction);
                inline for (std.enums.values(Pass)) |pass| {
                    const mask = open & if (pass == .transparent) transparent else ~transparent;
                    const planes = exposure.planes.getPtr(pass);
                    switch (direction) {
                        .xplus, .xminus => planes[direction_index][x][y] = mask,
                        .yplus, .yminus => planes[direction_index][y][x] = mask,
                        .zplus, .zminus => z_masks.getPtr(pass)[direction_index - @backingInt(Direction.zplus)][y] = mask,
                    }
                }
            }
        }
        for (std.enums.values(Pass)) |pass| {
            for (z_masks.getPtr(pass), [2]Direction{ .zplus, .zminus }) |*z_rows, direction| {
                for (&exposure.planes.getPtr(pass)[@backingInt(direction)], transpose(z_rows.*)) |*rows, y_bits| rows[x] = y_bits;
            }
        }
        for (&exposure.grass_by_z, transpose(exposure.grass_rows[x])) |*rows, y_bits| rows[x] = y_bits;
    }
}

/// Skips the work for an all-zero matrix, which most mask planes are.
fn transpose(matrix: [ChunkSize]Row) [ChunkSize]Row {
    if (@reduce(.Or, @as(@Vector(ChunkSize, Row), matrix)) == 0) return @splat(0);
    const Vec = @Vector(ChunkSize, i32);
    const lanes = comptime std.simd.iota(i32, ChunkSize);
    var rows: @Vector(ChunkSize, Row) = matrix;
    comptime var width = ChunkSize / 2;
    inline while (width > 0) : (width /= 2) {
        const low_lanes = comptime (lanes & @as(Vec, @splat(width))) == @as(Vec, @splat(0));
        const partners = comptime lanes ^ @as(Vec, @splat(width));
        const low_bits: Row = @bitCast(low_lanes);
        const shift: @Vector(ChunkSize, std.math.Log2Int(Row)) = @splat(width);
        const swapped = @shuffle(Row, rows, undefined, partners);
        const low = @select(Row, low_lanes, rows, swapped);
        const high = @select(Row, low_lanes, swapped, rows);
        const delta = ((low >> shift) ^ high) & @as(@Vector(ChunkSize, Row), @splat(low_bits));
        rows ^= @select(Row, low_lanes, delta << shift, delta);
    }
    return rows;
}

fn cellPosition(direction: Direction, layer: usize, u: usize, v: usize) Position {
    const face_axes = meshlet.axes(direction);
    var position: [3]i32 = undefined;
    position[face_axes.normal] = @intCast(layer);
    position[face_axes.u] = @intCast(u);
    position[face_axes.v] = @intCast(v);
    return position;
}

fn cellRecord(direction: Direction, entry: meshlet.PaletteEntry, position: Position) FaceRecord {
    const face_axes = meshlet.axes(direction);
    const coords: [3]i32 = position;
    return .{ .entry = entry, .face = .{
        .u = @intCast(coords[face_axes.u]),
        .v = @intCast(coords[face_axes.v]),
        .layer = @intCast(coords[face_axes.normal]),
        .u_extent_minus_one = 0,
        .v_extent_minus_one = 0,
        .palette_index = 0,
    } };
}

fn Layer(comptime direction: Direction) type {
    return struct {
        blocks: Blocks,
        masks: *const CellMasks,
        index: usize,

        /// A greedy layer is always inside the main chunk; avoid the general neighbor-aware lookup.
        fn entryAt(self: @This(), u: usize, v: usize) meshlet.PaletteEntry {
            return paletteEntry(switch (direction) {
                .xplus, .xminus => self.blocks.grid[self.index][u][v],
                .yplus, .yminus => self.blocks.grid[u][self.index][v],
                .zplus, .zminus => self.blocks.grid[u][v][self.index],
            }, 0);
        }

        fn sameU(self: @This(), u: usize) Row {
            return switch (direction) {
                .xplus, .xminus => self.masks.same_y[self.index][u],
                .yplus, .yminus => self.masks.same_x[u][self.index],
                .zplus, .zminus => self.masks.same_x_by_z[self.index][u],
            };
        }

        fn sameV(self: @This(), u: usize) Row {
            return switch (direction) {
                .xplus, .xminus => self.masks.same_z[self.index][u],
                .yplus, .yminus => self.masks.same_z[u][self.index],
                .zplus, .zminus => self.masks.same_y_by_z[self.index][u],
            };
        }
    };
}

/// A plane of one repeated block, whose cells all match their neighbors.
const UniformLayer = struct {
    index: usize,
    entry: meshlet.PaletteEntry,

    fn entryAt(self: UniformLayer, _: usize, _: usize) meshlet.PaletteEntry {
        return self.entry;
    }

    fn sameU(_: UniformLayer, _: usize) Row {
        return std.math.maxInt(Row);
    }

    fn sameV(_: UniformLayer, _: usize) Row {
        return std.math.maxInt(Row);
    }
};

fn mergeLayer(allocator: std.mem.Allocator, layer: anytype, noalias rows: *[ChunkSize]Row, noalias faces: *std.ArrayList(FaceRecord)) !void {
    for (rows, 0..) |*row_bits, u| {
        const continues: u64 = row_bits.* & (layer.sameV(u) << 1);
        while (row_bits.* != 0) {
            const v_start: usize = @ctz(row_bits.*);
            const v_end = v_start + 1 + @ctz(~(continues >> @intCast(v_start + 1)));
            const run: Row = @truncate(((@as(u64, 1) << @intCast(v_end - v_start)) - 1) << @intCast(v_start));

            var u_end: usize = u + 1;
            while (u_end < ChunkSize and rows[u_end] & run == run and layer.sameU(u_end - 1) & run == run) u_end += 1;
            for (rows[u..u_end]) |*row| row.* &= ~run;

            try faces.append(allocator, .{ .entry = layer.entryAt(u, v_start), .face = .{
                .u = @intCast(u),
                .v = @intCast(v_start),
                .layer = @intCast(layer.index),
                .u_extent_minus_one = @intCast(u_end - u - 1),
                .v_extent_minus_one = @intCast(v_end - v_start - 1),
                .palette_index = 0,
            } });
        }
    }
}

fn pack(allocator: std.mem.Allocator, groups: *const Groups, mesh_out: *meshlet.Mesh) !void {
    var meshlet_count: usize = 0;
    var face_count: usize = 0;
    for (groups) |*group| {
        meshlet_count += std.math.divCeil(usize, group.items.len, meshlet.max_faces) catch unreachable;
        face_count += group.items.len;
    }
    const words = &mesh_out.words;
    std.debug.assert(words.items.len == 0);
    try words.ensureTotalCapacity(allocator, meshlet_count * (meshlet.header_words + meshlet.paletteWords(meshlet.max_faces)) + face_count);
    words.appendNTimesAssumeCapacity(0, meshlet_count * meshlet.header_words);

    var meshlet_index: usize = 0;
    inline for (group_directions, groups, &mesh_out.group_ends) |direction, *group, *group_end| {
        var start: usize = 0;
        while (start < group.items.len) : (start += meshlet.max_faces) {
            const header = appendMeshlet(direction, group.items[start..@min(start + meshlet.max_faces, group.items.len)], words);
            @memcpy(words.items[meshlet_index * meshlet.header_words ..][0..meshlet.header_words], std.mem.bytesAsSlice(u32, std.mem.asBytes(&header)));
            meshlet_index += 1;
        }
        group_end.* = @intCast(meshlet_index);
    }
}

fn appendMeshlet(comptime direction: Direction, records: []const FaceRecord, words: *std.ArrayList(u32)) meshlet.Header {
    std.debug.assert(records.len > 0 and records.len <= meshlet.max_faces);
    var low: Position = @splat(ChunkSize - 1);
    var high: Position = @splat(0);
    var palette: [meshlet.max_faces]u16 = undefined;
    var palette_count: usize = 0;
    var faces: [meshlet.max_faces]meshlet.Face = undefined;
    for (records, faces[0..records.len]) |record, *face| {
        const entry: u16 = @bitCast(record.entry);
        const index = std.mem.findScalar(u16, palette[0..palette_count], entry) orelse blk: {
            palette[palette_count] = entry;
            palette_count += 1;
            break :blk palette_count - 1;
        };
        face.* = record.face;
        face.palette_index = @intCast(index);
        low = @min(low, cellPosition(direction, face.layer, face.u, face.v));
        high = @max(high, cellPosition(direction, face.layer, @as(usize, face.u) + face.u_extent_minus_one, @as(usize, face.v) + face.v_extent_minus_one));
    }

    const data_word: u32 = @intCast(words.items.len);
    var palette_index: usize = 0;
    while (palette_index < palette_count) : (palette_index += 2) {
        const low_word: u32 = palette[palette_index];
        const high_word: u32 = if (palette_index + 1 < palette_count) palette[palette_index + 1] else 0;
        words.appendAssumeCapacity(low_word | high_word << 16);
    }
    words.appendSliceAssumeCapacity(std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(faces[0..records.len])));

    return .{
        .data_word = data_word,
        .bounds = .{ .min_x = @intCast(low[0]), .min_y = @intCast(low[1]), .min_z = @intCast(low[2]), .max_x = @intCast(high[0]), .max_y = @intCast(high[1]), .max_z = @intCast(high[2]) },
        .info = .{
            .direction = direction,
            .face_count_minus_one = @intCast(records.len - 1),
            .palette_count_minus_one = @intCast(palette_count - 1),
        },
    };
}

fn textureIndex(block: Block) u5 {
    return @intCast(block_indexer.indexOf(block.base()));
}

fn paletteEntry(block: Block, rise: u5) meshlet.PaletteEntry {
    const level = block.fluidLevel() orelse Block.max_fluid_level;
    return .{ .texture = textureIndex(block), .drop = @intCast(Block.max_fluid_level - level), .rise = rise };
}

fn appendFluidFaces(allocator: std.mem.Allocator, blocks: Blocks, candidates: *const Slab, groups: *Groups) !void {
    for (candidates, 0..) |*plane, x| for (plane, 0..) |row, y| {
        var bits = row;
        while (bits != 0) : (bits &= bits - 1) {
            const position: Position = .{ @intCast(x), @intCast(y), @ctz(bits) };
            try appendStepFaces(allocator, blocks, position, groups);
            for (side_directions) |wall| {
                if (hasFilm(blocks, position, wall)) try appendFilmFaces(allocator, blocks, position, wall, groups);
            }
        }
    };
}

fn appendStepFaces(allocator: std.mem.Allocator, blocks: Blocks, position: Position, groups: *Groups) !void {
    const cell = blocks.at(position).?;
    for (side_directions) |direction| {
        const entry = stepEntry(cell, blocks.next(position, direction)) orelse continue;
        try groups[@backingInt(direction)].append(allocator, cellRecord(direction, entry, position));
    }
}

/// The wall of fluid `cell` over a lower level of the same fluid in `neighbor`, spanning the gap, or null.
fn stepEntry(cell: Block, neighbor: Block) ?meshlet.PaletteEntry {
    if (!neighbor.isSameFluid(cell)) return null;
    const lower = neighbor.fluidLevel().?;
    return if (lower < cell.fluidLevel().?) paletteEntry(cell, lower) else null;
}

fn hasFilm(blocks: Blocks, position: Position, wall: Direction) bool {
    const up: Position = .{ 0, 1, 0 };
    const cell = blocks.at(position) orelse return false;
    const level = cell.fluidLevel() orelse return false;
    if (level == Block.max_fluid_level or blocks.at(position + up) != .air) return false;
    const toward = wall.direction();
    const riser = blocks.at(position + toward) orelse return false;
    if (riser == .null or !riser.isSolid()) return false;
    const poured = blocks.at(position + toward + up) orelse return false;
    return poured.isSameFluid(cell);
}

fn appendFilmFaces(allocator: std.mem.Allocator, blocks: Blocks, position: Position, wall: Direction, groups: *Groups) !void {
    const cell = blocks.at(position).?;
    var entry = paletteEntry(cell, cell.fluidLevel().?);
    entry.coat = true;
    entry.drop = 0;
    const front = wall.invert();
    try groups[@backingInt(front)].append(allocator, cellRecord(front, entry, position));
    entry.drop = @as(u5, @backingInt(wall)) + 1;
    for (side_directions) |side| {
        if (meshlet.axes(side).normal == meshlet.axes(wall).normal) continue;
        const beside = position + side.direction();
        const next_block = blocks.at(beside) orelse Block.null;
        if (hasFilm(blocks, beside, wall) or next_block == .null or next_block.isSolid()) continue;
        try groups[@backingInt(side)].append(allocator, cellRecord(side, entry, position));
    }
    entry.rise = 0;
    try groups[@backingInt(Direction.yplus)].append(allocator, cellRecord(.yplus, entry, position));
}

fn facePass(block: Block, neighbor: Block) ?Pass {
    if (block.base() == neighbor.base() or !block.isVisible() or !neighbor.isTransparent()) return null;
    return if (block.isTransparent()) .transparent else .@"opaque";
}

test "openMask agrees with facePass for every pair of blocks" {
    const blocks = std.enums.values(Block);
    for (blocks) |block| for (blocks) |neighbor| {
        const open = openMask(@splat(@backingInt(block)), @splat(@backingInt(neighbor)));
        const actual: ?Pass = if (open == 0 or !block.isVisible()) null else if (block.isTransparent()) .transparent else .@"opaque";
        try std.testing.expectEqual(facePass(block, neighbor), actual);
    };
}

const air_neighbors: [6]Chunk.Encoding.Face = @splat(.{ .uniform = .air });
const air_grid: BlockGrid = @splat(@splat(@splat(.air)));
const test_grass: GrassBlocks = .initOne(.grass);

const MeshFace = struct { group: usize, face: meshlet.Face, entry: u16 };

fn meshFaces(allocator: std.mem.Allocator, mesh_value: *const meshlet.Mesh) ![]MeshFace {
    var faces: std.ArrayList(MeshFace) = .empty;
    errdefer faces.deinit(allocator);
    var group: usize = 0;
    for (0..mesh_value.meshletCount()) |index| {
        while (index >= mesh_value.group_ends[group]) group += 1;
        const header = mesh_value.header(index);
        std.debug.assert(header.info.direction == group_directions[group]);
        const bounds = header.bounds;
        const low: Position = .{ bounds.min_x, bounds.min_y, bounds.min_z };
        const high: Position = .{ bounds.max_x, bounds.max_y, bounds.max_z };
        for (mesh_value.faces(header)) |face| {
            std.debug.assert(face.palette_index <= header.info.palette_count_minus_one);
            std.debug.assert(group != meshlet.grass_group or (face.u_extent_minus_one == 0 and face.v_extent_minus_one == 0));
            const direction = group_directions[group];
            for ([_]Position{
                cellPosition(direction, face.layer, face.u, face.v),
                cellPosition(direction, face.layer, @as(usize, face.u) + face.u_extent_minus_one, @as(usize, face.v) + face.v_extent_minus_one),
            }) |corner| std.debug.assert(@reduce(.And, corner >= low) and @reduce(.And, corner <= high));
            try faces.append(allocator, .{ .group = group, .face = face, .entry = mesh_value.paletteEntry(header, face.palette_index) });
        }
    }
    return faces.toOwnedSlice(allocator);
}

const TestMesh = struct {
    faces: std.enums.EnumArray(Pass, []MeshFace),

    fn deinit(self: *const TestMesh) void {
        for (self.faces.values) |faces| std.testing.allocator.free(faces);
    }
};

fn meshForTest(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) !TestMesh {
    var output: Output = .{};
    defer output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, encoding, neighbor_faces, test_grass, &output);
    var result: TestMesh = .{ .faces = .initFill(&.{}) };
    errdefer result.deinit();
    for (std.enums.values(Pass)) |pass| result.faces.set(pass, try meshFaces(std.testing.allocator, output.get(pass)));

    var uniform_grid: BlockGrid = undefined;
    const grid = switch (encoding) {
        .grid => |chunk_grid| chunk_grid,
        .uniform => |block| blk: {
            uniform_grid = @splat(@splat(@splat(block)));
            break :blk &uniform_grid;
        },
    };
    checkCoverage(.{ .grid = grid, .neighbor_faces = neighbor_faces }, &result);
    return result;
}

fn checkCoverage(blocks: Blocks, test_mesh: *const TestMesh) void {
    for (std.enums.values(Pass)) |pass| {
        var covered: [meshlet.direction_count][ChunkSize][ChunkSize][ChunkSize]bool = @splat(@splat(@splat(@splat(false))));
        for (test_mesh.faces.get(pass)) |mesh_face| {
            if (mesh_face.group == meshlet.grass_group) continue;
            const entry: meshlet.PaletteEntry = @bitCast(mesh_face.entry);
            if (entry.rise != 0 or entry.coat) continue;
            const face = mesh_face.face;
            for (0..@as(usize, face.u_extent_minus_one) + 1) |du| for (0..@as(usize, face.v_extent_minus_one) + 1) |dv| {
                const position = cellPosition(directions[mesh_face.group], face.layer, face.u + du, face.v + dv);
                const cell = &covered[mesh_face.group][@intCast(position[0])][@intCast(position[1])][@intCast(position[2])];
                std.debug.assert(!cell.*);
                cell.* = true;
                std.debug.assert(entry == paletteEntry(blocks.at(position).?, 0));
            };
        }
        for (directions, &covered) |direction, *direction_covered| for (direction_covered, 0..) |*plane, x| for (plane, 0..) |*row, y| for (row, 0..) |is_covered, z| {
            const position: Position = .{ @intCast(x), @intCast(y), @intCast(z) };
            std.debug.assert(is_covered == (facePass(blocks.at(position).?, blocks.next(position, direction)) == pass));
        };
    }
}

fn grassWaterLevel(faces: []const MeshFace, position: Position, direction: Direction) ?u5 {
    for (faces) |mesh_face| {
        if (mesh_face.group != meshlet.grass_group) continue;
        const entry: meshlet.GrassEntry = @bitCast(mesh_face.entry);
        const face = mesh_face.face;
        if (entry.direction == direction and @reduce(.And, cellPosition(.yplus, face.layer, face.u, face.v) == position)) return entry.water_level;
    }
    return null;
}

fn grassCount(faces: []const MeshFace, direction: Direction) usize {
    var count: usize = 0;
    for (faces) |mesh_face| {
        const entry: meshlet.GrassEntry = @bitCast(mesh_face.entry);
        count += @intFromBool(mesh_face.group == meshlet.grass_group and entry.direction == direction);
    }
    return count;
}

test "grass grows from a grass block's top and sides into air or water only" {
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    grid[1][4][1] = .grass;
    grid[3][4][3] = .grass;
    grid[3][5][3] = .stone;
    grid[7][4][7] = .dirt;
    grid[5][4][5] = .grass;
    grid[5][5][5] = .water_16;
    grid[12][4][12] = .grass;
    grid[13][4][12] = .water_4;
    grid[ChunkSize - 1][4][3] = .grass;
    grid[ChunkSize - 1][5][3] = .water_16;
    grid[9][ChunkSize - 1][9] = .grass;
    const result = try meshForTest(.{ .grid = &grid }, &air_neighbors);
    defer result.deinit();
    const faces = result.faces.get(.@"opaque");
    var cell_count: usize = 0;
    for (grass_directions) |direction| cell_count += grassCount(faces, direction);
    try std.testing.expectEqual(5 + 4 + 5 + 5 + 5 + 5, cell_count);
    try std.testing.expectEqual(0, grassWaterLevel(faces, .{ 1, 4, 1 }, .yplus));
    try std.testing.expectEqual(null, grassWaterLevel(faces, .{ 3, 4, 3 }, .yplus));
    try std.testing.expectEqual(0, grassWaterLevel(faces, .{ 3, 4, 3 }, .zminus));
    try std.testing.expectEqual(16, grassWaterLevel(faces, .{ 5, 4, 5 }, .yplus));
    try std.testing.expectEqual(4, grassWaterLevel(faces, .{ 12, 4, 12 }, .xplus));
    try std.testing.expectEqual(0, grassWaterLevel(faces, .{ ChunkSize - 1, 4, 3 }, .xplus));
    try std.testing.expectEqual(16, grassWaterLevel(faces, .{ ChunkSize - 1, 4, 3 }, .yplus));
    try std.testing.expectEqual(0, grassCount(faces, .yminus));
    try std.testing.expectEqual(0, grassCount(result.faces.get(.transparent), .yplus));

    var covered_neighbors = air_neighbors;
    covered_neighbors[@backingInt(Direction.yplus)] = .{ .uniform = .stone };
    const covered = try meshForTest(.{ .uniform = .grass }, &covered_neighbors);
    defer covered.deinit();
    try std.testing.expectEqual(0, grassCount(covered.faces.get(.@"opaque"), .yplus));
    try std.testing.expectEqual(ChunkSize * ChunkSize, grassCount(covered.faces.get(.@"opaque"), .xplus));
}

fn meshCounts(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) ![2]usize {
    const result = try meshForTest(encoding, neighbor_faces);
    defer result.deinit();
    return .{ result.faces.get(.@"opaque").len, result.faces.get(.transparent).len };
}

/// Counts the transparent step faces, which must all face +x in these tests.
fn stepCount(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) !usize {
    const result = try meshForTest(encoding, neighbor_faces);
    defer result.deinit();
    var count: usize = 0;
    for (result.faces.get(.transparent)) |mesh_face| {
        const entry: meshlet.PaletteEntry = @bitCast(mesh_face.entry);
        if (entry.rise == 0 or entry.coat) continue;
        try std.testing.expectEqual(@backingInt(Direction.xplus), mesh_face.group);
        count += 1;
    }
    return count;
}

/// A neighbor face of air with one `spot` block at row 7, column 3.
fn spotFace(spot: Block) [ChunkSize][ChunkSize]Block {
    var face: [ChunkSize][ChunkSize]Block = @splat(@splat(.air));
    face[7][3] = spot;
    return face;
}

test "MeshBehavior - greedy merging" {
    try std.testing.expectEqual([2]usize{ 0, 0 }, try meshCounts(.{ .uniform = .air }, &air_neighbors));
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshCounts(.{ .uniform = .stone }, &air_neighbors));

    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (grid[1..4]) |*plane| for (plane[1..4]) |*row| @memset(row[1..4], .stone);
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshCounts(.{ .grid = &grid }, &air_neighbors));
    grid[2][3][2] = .dirt;
    try std.testing.expect((try meshCounts(.{ .grid = &grid }, &air_neighbors))[0] > 6);
}

// The coverage check inside `meshForTest` compares the mesh with the neighbor face, so a wrong orientation fails it.
test "meshing culls against a neighbor grid in every orientation" {
    for (directions) |direction| {
        var neighbor_faces = air_neighbors;
        neighbor_faces[@backingInt(direction)] = .{ .grid = spotFace(.stone) };
        _ = try meshCounts(.{ .uniform = .stone }, &neighbor_faces);

        var grid align(Chunk.Encoding.GridAlignment) = air_grid;
        const position = cellPosition(direction, boundaryLayer(direction), 7, 3);
        grid[@intCast(position[0])][@intCast(position[1])][@intCast(position[2])] = .stone;
        try std.testing.expectEqual([2]usize{ 5, 0 }, try meshCounts(.{ .grid = &grid }, &neighbor_faces));
    }
}

test "MeshBehavior - transparent routing" {
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    grid[1][1][1] = .stone;
    grid[2][1][1] = .water_16;
    try std.testing.expectEqual([2]usize{ 6, 5 }, try meshCounts(.{ .grid = &grid }, &air_neighbors));

    var neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.xplus)] = .{ .uniform = .water_4 };
    try std.testing.expectEqual(ChunkSize * ChunkSize, try stepCount(.{ .uniform = .water_16 }, &neighbor_faces));
    neighbor_faces[@backingInt(Direction.xplus)] = .{ .grid = spotFace(.water_4) };
    try std.testing.expectEqual(1, try stepCount(.{ .uniform = .water_16 }, &neighbor_faces));

    grid = air_grid;
    grid[4][2][4] = .water_16;
    grid[5][2][4] = .water_4;
    try std.testing.expectEqual(1, try stepCount(.{ .grid = &grid }, &air_neighbors));

    grid = air_grid;
    grid[4][1][4] = .stone;
    grid[4][2][4] = .water_4;
    grid[5][0][4] = .stone;
    grid[5][1][4] = .water_3;
    const stairs = try meshForTest(.{ .grid = &grid }, &air_neighbors);
    defer stairs.deinit();
    var coats: usize = 0;
    for (stairs.faces.get(.transparent)) |mesh_face| {
        const entry: meshlet.PaletteEntry = @bitCast(mesh_face.entry);
        if (!entry.coat) continue;
        coats += 1;
        if (entry.drop != 0) {
            try std.testing.expectEqual(@backingInt(Direction.xminus) + 1, entry.drop);
            continue;
        }
        try std.testing.expectEqual(@backingInt(Direction.xplus), mesh_face.group);
        try std.testing.expectEqual(3, entry.rise);
        try std.testing.expectEqual(5, mesh_face.face.layer);
    }
    try std.testing.expectEqual(4, coats);
}

fn meshAllocationFailure(allocator: std.mem.Allocator) !void {
    var grid: BlockGrid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (&grid, 0..) |*plane, x| for (plane, 0..) |*row, y| {
        row[(x + y) % ChunkSize] = .stone;
    };
    grid[3][3][3] = .water_16;
    grid[3][3][4] = .water_4;
    grid[5][5][9] = .grass;
    var output: Output = .{};
    defer output.deinit(allocator);
    try mesh(allocator, .{ .grid = &grid }, &air_neighbors, test_grass, &output);
}

test "mesh checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, meshAllocationFailure, .{});
}

test "FuzzMesh" {
    try std.testing.fuzz({}, fuzzMeshCase, .{});
}

fn fuzzMeshCase(_: void, smith: *std.testing.Smith) !void {
    var grid: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    const main_grid: Chunk.Encoding = .fuzzerMakeEncoding(&grid, smith);
    const neighbor_faces: [6]Chunk.Encoding.Face = smith.value([6]Chunk.Encoding.Face);
    const result = try meshForTest(main_grid, &neighbor_faces);
    defer result.deinit();
}

fn fillTerrainGrid(grid: *BlockGrid) void {
    for (grid, 0..) |*plane, x| for (plane, 0..) |*row, y| for (row, 0..) |*cell, z| {
        const fx: f32 = @floatFromInt(x);
        const fz: f32 = @floatFromInt(z);
        const height: usize = @intFromFloat(14.0 + 5.0 * @sin(fx * 0.31) + 4.0 * @cos(fz * 0.23 + fx * 0.07) + 2.0 * @sin(fz * 0.9));
        cell.* = if (y + 4 < height) .stone else if (y < height) .dirt else if (y == height) .grass else if (y <= 12) .water_16 else .air;
    };
}

fn benchmarkOne(allocator: std.mem.Allocator, scratch: []u8, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) !usize {
    var scratch_allocator: std.heap.BufferFirstAllocator = .init(scratch, allocator);
    var timed: Output = .{};
    defer timed.deinit(scratch_allocator.allocator());
    try mesh(scratch_allocator.allocator(), encoding, neighbor_faces, test_grass, &timed);
    const word_count = timed.get(.@"opaque").words.items.len;
    std.mem.doNotOptimizeAway(word_count);
    return word_count;
}

fn benchmark(io: std.Io, allocator: std.mem.Allocator, iterations: usize) !void {
    const palette = [_]Block{ .air, .stone, .dirt, .grass, .water_16, .leaves, .sand };
    var noise: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    var terrain: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    for (&noise, 0..) |*plane, x| for (plane, 0..) |*row, y| for (row, 0..) |*cell, z| {
        cell.* = palette[(x * 7 + y * 13 + z * 29) % palette.len];
    };
    fillTerrainGrid(&terrain);
    var grid_neighbors = air_neighbors;
    grid_neighbors[@backingInt(Direction.xminus)] = .{ .grid = patternedFace(.stone) };
    var fluid_grid_neighbors = air_neighbors;
    fluid_grid_neighbors[@backingInt(Direction.xplus)] = .{ .grid = patternedFace(.water_4) };
    const cases = [_]struct {
        name: []const u8,
        encoding: Chunk.Encoding,
        neighbor_faces: *const [6]Chunk.Encoding.Face,
        iteration_multiplier: usize,
    }{
        .{ .name = "uniform", .encoding = .{ .uniform = .stone }, .neighbor_faces = &air_neighbors, .iteration_multiplier = 1024 },
        .{ .name = "uniform-grid", .encoding = .{ .uniform = .stone }, .neighbor_faces = &grid_neighbors, .iteration_multiplier = 32 },
        .{ .name = "uniform-grass", .encoding = .{ .uniform = .grass }, .neighbor_faces = &air_neighbors, .iteration_multiplier = 8 },
        .{ .name = "uniform-fluid", .encoding = .{ .uniform = .water_16 }, .neighbor_faces = &air_neighbors, .iteration_multiplier = 1024 },
        .{ .name = "uniform-fluid-grid", .encoding = .{ .uniform = .water_16 }, .neighbor_faces = &fluid_grid_neighbors, .iteration_multiplier = 32 },
        .{ .name = "noise", .encoding = .{ .grid = &noise }, .neighbor_faces = &air_neighbors, .iteration_multiplier = 1 },
        .{ .name = "terrain", .encoding = .{ .grid = &terrain }, .neighbor_faces = &air_neighbors, .iteration_multiplier = 1 },
    };
    for (&cases) |case| {
        const case_iterations = iterations * case.iteration_multiplier;
        const per_call: f64 = @floatFromInt(case_iterations);
        var scratch: [64 * 1024]u8 = undefined;
        for (0..8) |_| _ = try benchmarkOne(allocator, &scratch, case.encoding, case.neighbor_faces);
        const start: std.Io.Timestamp = .now(io, .awake);
        for (0..case_iterations) |_| {
            _ = try benchmarkOne(allocator, &scratch, case.encoding, case.neighbor_faces);
        }
        const us_per_call = @as(f64, @floatFromInt(start.untilNow(io, .awake).nanoseconds)) / per_call / std.time.ns_per_us;

        var output: Output = .{};
        defer output.deinit(allocator);
        try mesh(allocator, case.encoding, case.neighbor_faces, test_grass, &output);
        var face_count: usize = 0;
        var meshlet_count: usize = 0;
        for (&output.meshes.values) |*mesh_value| {
            meshlet_count += mesh_value.meshletCount();
            for (0..mesh_value.meshletCount()) |index| face_count += mesh_value.faces(mesh_value.header(index)).len;
        }
        std.debug.print("mesh {s:<18} {d:>9.1} us/call {d:>6} faces {d:>4} meshlets\n", .{ case.name, us_per_call, face_count, meshlet_count });
    }
}

/// A neighbor face of air where every third cell along the diagonals holds `block`.
fn patternedFace(block: Block) [ChunkSize][ChunkSize]Block {
    var face: [ChunkSize][ChunkSize]Block = undefined;
    for (&face, 0..) |*row, u| for (row, 0..) |*cell, v| {
        cell.* = if ((u + v) % 3 == 0) block else .air;
    };
    return face;
}

const bench_env_var = "TERRAFINITY_BENCH";

test "benchmark mesh" {
    if (!try std.testing.environ.containsUnempty(std.testing.allocator, bench_env_var)) return error.SkipZigTest;
    try benchmark(std.testing.io, std.testing.allocator, if (@import("builtin").mode == .debug) 4 else 512);
}

test {
    std.testing.refAllDecls(@This());
}
