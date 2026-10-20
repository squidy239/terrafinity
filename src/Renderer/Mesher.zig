//! Greedy chunk mesher: builds exposure bit planes, merges equal-material runs, packs meshlets (see meshlet.zig).

const std = @import("std");

const Block = @import("../world/Block.zig").Block;
const Chunk = @import("../world/Chunk.zig");
const ChunkSize = Chunk.ChunkSize;
const meshlet = @import("meshlet.zig");
const old_mesher = @import("old_mesher.zig");
const Direction = meshlet.Direction;

/// One bit per cell along a row of a direction's layer.
const Row = @Int(.unsigned, ChunkSize);
/// One chunk coordinate, 0 to `ChunkSize - 1`.
const Coord = @Int(.unsigned, std.math.log2_int(usize, ChunkSize));
const directions = std.enums.values(Direction);
const block_indexer = std.enums.EnumIndexer(Block);

/// Opaque faces draw in the depth-writing passes. Transparent faces draw in the blended pass.
pub const Pass = enum { @"opaque", transparent };

/// The meshes one chunk produces, one per pass.
pub const Output = struct {
    meshes: std.enums.EnumArray(Pass, meshlet.Mesh) = .initFill(.{}),

    /// Frees every mesh's words.
    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        for (&self.meshes.values) |*mesh_value| mesh_value.deinit(allocator);
    }

    /// The mesh for `pass`.
    pub fn get(self: *const Output, pass: Pass) *const meshlet.Mesh {
        return self.meshes.getPtrConst(pass);
    }
};

/// The chunk's block tags, which the mesher reads.
const Grid = [ChunkSize][ChunkSize][ChunkSize]Block.Tag;
/// A grid of `Block` values, which the tests and benchmarks convert to `Grid` tags.
const BlockGrid = [ChunkSize][ChunkSize][ChunkSize]Block;
/// One bit per cell of the chunk, indexed [x][y] with one bit per z unless noted.
const Slab = [ChunkSize][ChunkSize]Row;
/// One exposed-cell plane per direction and layer: row `r` holds the cells at u = r, one bit per v.
const Planes = [meshlet.direction_count]Slab;
/// The exposed masks of each direction, indexed by `Pass`.
const ExposedMasks = [meshlet.direction_count][2]Row;

/// Exposed-cell planes and counts, one entry per pass.
const Exposure = struct {
    planes: std.enums.EnumArray(Pass, Planes),
    cell_counts: std.enums.EnumArray(Pass, usize),
};

/// Per-cell bit masks of a grid chunk, so exposure and merging run on whole rows of bits.
const CellMasks = struct {
    visible: Slab,
    transparent: Slab,
    /// Bit set where the cell equals the +x (`same_x`) or +y (`same_y`) neighbor. The last x or y row is zero.
    same_x: Slab,
    same_y: Slab,
    /// Bit set where the cell equals its +z neighbor. Lane 31 compares the zplus face.
    same_z: Slab,
    /// Indexed [z][x] with one bit per y. Holds `same_x` (`same_x_by_z`) or `same_y` (`same_y_by_z`) transposed per x slice.
    same_x_by_z: Slab,
    same_y_by_z: Slab,
};

/// A merged quad before packing. The material resolves to a palette index later.
const FaceRecord = struct {
    face: meshlet.Face,
    material: Block.Tag,
};

/// Meshes the chunk into `output`, which must be empty. On error, `output` stays empty.
pub fn mesh(allocator: std.mem.Allocator, encoding: Chunk.Encoding, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias output: *Output) !void {
    errdefer for (&output.meshes.values) |*mesh_value| {
        mesh_value.words.clearRetainingCapacity();
        mesh_value.* = .{ .words = mesh_value.words };
    };

    switch (encoding) {
        .uniform => |block| {
            // An invisible or fully covered uniform chunk has nothing to mesh.
            if (!block.isVisible() or !uniformChunkExposed(block, neighbor_faces)) return;
            try meshUniform(allocator, block, neighbor_faces, output);
        },
        .grid => |grid| try meshGrid(allocator, grid, neighbor_faces, output),
    }
}

/// Builds the exposure planes of a grid chunk, merges each layer, and packs both passes.
fn meshGrid(allocator: std.mem.Allocator, grid: *const BlockGrid, neighbor_faces: *const [6]Chunk.Encoding.Face, output: *Output) !void {
    var records: std.ArrayList(FaceRecord) = .empty;
    defer records.deinit(allocator);
    const cells = std.mem.bytesAsValue(Grid, std.mem.asBytes(grid));
    var masks: CellMasks = undefined;
    computeCellMasks(cells, neighbor_faces, &masks);
    var exposure: Exposure = undefined;
    computeExposure(cells, neighbor_faces, &masks, &exposure);

    for (std.enums.values(Pass)) |pass| {
        records.clearRetainingCapacity();
        // Every merged face covers at least one exposed cell.
        try records.ensureUnusedCapacity(allocator, exposure.cell_counts.get(pass));
        var record_ends: [meshlet.direction_count]usize = undefined;
        inline for (directions, exposure.planes.getPtr(pass), &record_ends) |direction, *layers, *record_end| {
            for (layers, 0..) |*rows, layer| {
                const reader: GridLayer(direction) = .{ .cells = cells, .masks = &masks, .layer = layer };
                mergeLayer(reader, @intCast(layer), rows, &records);
            }
            record_end.* = records.items.len;
        }
        try pack(allocator, records.items, record_ends, output.meshes.getPtr(pass));
    }
}

/// Only the boundary layers of a uniform chunk can show a face. The mesher builds and merges only those layers.
fn meshUniform(allocator: std.mem.Allocator, block: Block, neighbor_faces: *const [6]Chunk.Encoding.Face, output: *Output) !void {
    var records: std.ArrayList(FaceRecord) = .empty;
    defer records.deinit(allocator);
    const material = @backingInt(block);
    var boundaries: [meshlet.direction_count][ChunkSize]Row = undefined;
    var cell_count: usize = 0;
    inline for (directions, &boundaries) |direction, *rows| {
        for (rows, 0..) |*row, u| {
            row.* = openMask(@splat(material), getNeighborVec(direction, neighbor_faces, u, u));
            cell_count += @popCount(row.*);
        }
    }
    try records.ensureUnusedCapacity(allocator, cell_count);
    var record_ends: [meshlet.direction_count]usize = undefined;
    for (directions, &boundaries, &record_ends) |direction, *rows, *record_end| {
        // Plus directions sit at even values.
        const layer: Coord = if (@backingInt(direction) % 2 == 0) ChunkSize - 1 else 0;
        mergeLayer(UniformLayer{ .material = material }, layer, rows, &records);
        record_end.* = records.items.len;
    }
    const pass: Pass = if (block.isTransparent()) .transparent else .@"opaque";
    try pack(allocator, records.items, record_ends, output.meshes.getPtr(pass));
}

fn uniformChunkExposed(main_block: Block, neighbor_faces: *const [6]Chunk.Encoding.Face) bool {
    for (neighbor_faces) |*neighbor_face| switch (neighbor_face.*) {
        .uniform => |block| if (meshOne(main_block, block) != null) return true,
        .grid => |*face_grid| for (face_grid) |*face_row| for (face_row) |cell|
            if (meshOne(main_block, cell) != null) return true,
    };
    return false;
}

/// Returns the neighbor face row that touches the main grid row at (x, y). The z faces ignore `y`.
inline fn getNeighborVec(comptime direction: Direction, neighbor_faces: *const [6]Chunk.Encoding.Face, x: usize, y: usize) @Vector(ChunkSize, Block.Tag) {
    switch (neighbor_faces[@backingInt(direction)]) {
        .uniform => |block| return @splat(@backingInt(block)),
        .grid => |*face_grid| return @bitCast(face_grid[if (direction == .xminus or direction == .xplus) y else x]),
    }
}

/// Bit set where `center` differs from `neighbor` and `neighbor` is transparent, so the face between them may show.
inline fn openMask(center: @Vector(ChunkSize, Block.Tag), neighbor: @Vector(ChunkSize, Block.Tag)) Row {
    const differs: Row = @bitCast(center != neighbor);
    const see_through: Row = @bitCast(Block.isTransparentVector(ChunkSize, neighbor));
    return differs & see_through;
}

/// Lane 0 set when `tag` is transparent.
inline fn transparentBit(tag: Block.Tag) Row {
    return @intFromBool(tag < Block.transparent_end);
}

/// The row of cells at (x, y) as a vector.
inline fn cellRow(cells: *const Grid, x: usize, y: usize) @Vector(ChunkSize, Block.Tag) {
    // Measured faster than coercing the row.
    return @bitCast(cells[x][y]);
}

/// Compares every grid row once against its +x, +y, and +z neighbors. Exposure and merging then need only bit math.
fn computeCellMasks(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias masks: *CellMasks) void {
    for (0..ChunkSize) |x| {
        const zplus_neighbors: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x, undefined);
        for (0..ChunkSize) |y| {
            const center = cellRow(cells, x, y);
            masks.visible[x][y] = @bitCast(Block.isVisibleVector(ChunkSize, center));
            masks.transparent[x][y] = @bitCast(Block.isTransparentVector(ChunkSize, center));
            masks.same_x[x][y] = if (x == ChunkSize - 1) 0 else @bitCast(center == cellRow(cells, x + 1, y));
            masks.same_y[x][y] = if (y == ChunkSize - 1) 0 else @bitCast(center == cellRow(cells, x, y + 1));
            masks.same_z[x][y] = @bitCast(center == std.simd.shiftElementsLeft(center, 1, zplus_neighbors[y]));
        }
        for (transpose(masks.same_x[x]), transpose(masks.same_y[x]), &masks.same_x_by_z, &masks.same_y_by_z) |x_bits, y_bits, *x_rows, *y_rows| {
            x_rows[x] = x_bits;
            y_rows[x] = y_bits;
        }
    }
}

/// The opaque and transparent exposure of the visible row at (x, y), per direction.
inline fn exposedRow(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias masks: *const CellMasks, x: usize, y: usize) ExposedMasks {
    const transparent = masks.transparent[x][y];
    const same_z = masks.same_z[x][y];
    const center = cellRow(cells, x, y);
    const zplus_neighbors: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x, undefined);
    const zminus_neighbors: [ChunkSize]Block.Tag = getNeighborVec(.zminus, neighbor_faces, x, undefined);
    const zplus_neighbor = zplus_neighbors[y];
    const zminus_neighbor = zminus_neighbors[y];
    const open: [meshlet.direction_count]Row = .{
        if (x == ChunkSize - 1) openMask(center, getNeighborVec(.xplus, neighbor_faces, x, y)) else ~masks.same_x[x][y] & masks.transparent[x + 1][y],
        if (x == 0) openMask(center, getNeighborVec(.xminus, neighbor_faces, x, y)) else ~masks.same_x[x - 1][y] & masks.transparent[x - 1][y],
        if (y == ChunkSize - 1) openMask(center, getNeighborVec(.yplus, neighbor_faces, x, y)) else ~masks.same_y[x][y] & masks.transparent[x][y + 1],
        if (y == 0) openMask(center, getNeighborVec(.yminus, neighbor_faces, x, y)) else ~masks.same_y[x][y - 1] & masks.transparent[x][y - 1],
        ~same_z & (transparent >> 1 | transparentBit(zplus_neighbor) << (ChunkSize - 1)),
        ~(same_z << 1 | @intFromBool(center[0] == zminus_neighbor)) & (transparent << 1 | transparentBit(zminus_neighbor)),
    };
    const visible = masks.visible[x][y];
    var exposed: ExposedMasks = undefined;
    comptime std.debug.assert(@backingInt(Pass.@"opaque") == 0);
    for (&exposed, open) |*pass_masks, open_mask| pass_masks.* = .{ open_mask & visible & ~transparent, open_mask & visible & transparent };
    return exposed;
}

/// Fills every pass's exposure planes and cell counts. It transposes each x slice's z masks as it completes.
fn computeExposure(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias masks: *const CellMasks, noalias exposure: *Exposure) void {
    exposure.cell_counts = .initFill(0);
    for (0..ChunkSize) |x| {
        // This x slice's z masks, indexed by y with z bits, transposed into the planes below.
        var z_masks: std.enums.EnumArray(Pass, [2][ChunkSize]Row) = undefined;
        for (0..ChunkSize) |y| {
            const exposed: ExposedMasks = if (masks.visible[x][y] == 0) @splat(.{ 0, 0 }) else exposedRow(cells, neighbor_faces, masks, x, y);
            inline for (exposed, directions) |pass_masks, direction| {
                const direction_index = @backingInt(direction);
                inline for (std.enums.values(Pass), pass_masks) |pass, mask| {
                    exposure.cell_counts.getPtr(pass).* += @popCount(mask);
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
                const layers = &exposure.planes.getPtr(pass)[@backingInt(direction)];
                if (std.mem.allEqual(Row, z_rows, 0)) {
                    for (layers) |*rows| rows[x] = 0;
                } else {
                    for (layers, transpose(z_rows.*)) |*rows, y_bits| rows[x] = y_bits;
                }
            }
        }
    }
}

/// Transposes a square bit matrix: bit c of row r moves to bit r of row c.
fn transpose(matrix: [ChunkSize]Row) [ChunkSize]Row {
    const Vec = @Vector(ChunkSize, i32);
    const lanes = comptime std.simd.iota(i32, ChunkSize);
    var rows: @Vector(ChunkSize, Row) = matrix;
    // Each step swaps the off-diagonal blocks of every 2w x 2w block.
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

/// Chunk position of the cell at (layer, u, v) in `direction`'s face coordinates.
fn cellPosition(direction: Direction, layer: usize, u: usize, v: usize) [3]Coord {
    const face_axes = meshlet.axes(direction);
    var position: [3]Coord = undefined;
    position[face_axes.normal] = @intCast(layer);
    position[face_axes.u] = @intCast(u);
    position[face_axes.v] = @intCast(v);
    return position;
}

/// Reads one layer of a grid chunk in `direction`'s face coordinates.
fn GridLayer(comptime direction: Direction) type {
    return struct {
        cells: *const Grid,
        masks: *const CellMasks,
        layer: usize,

        fn materialAt(self: @This(), u: usize, v: usize) Block.Tag {
            const position = cellPosition(direction, self.layer, u, v);
            return self.cells[position[0]][position[1]][position[2]];
        }

        /// Bit v set where cell (u, v) equals cell (u + 1, v).
        fn sameU(self: @This(), u: usize) Row {
            return switch (direction) {
                .xplus, .xminus => self.masks.same_y[self.layer][u],
                .yplus, .yminus => self.masks.same_x[u][self.layer],
                .zplus, .zminus => self.masks.same_x_by_z[self.layer][u],
            };
        }

        /// Bit v set where cell (u, v) equals cell (u, v + 1).
        fn sameV(self: @This(), u: usize) Row {
            return switch (direction) {
                .xplus, .xminus => self.masks.same_z[self.layer][u],
                .yplus, .yminus => self.masks.same_z[u][self.layer],
                .zplus, .zminus => self.masks.same_y_by_z[self.layer][u],
            };
        }
    };
}

/// Reads a uniform chunk's layer, where every cell holds `material`.
const UniformLayer = struct {
    material: Block.Tag,

    fn materialAt(self: UniformLayer, _: usize, _: usize) Block.Tag {
        return self.material;
    }

    fn sameU(_: UniformLayer, _: usize) Row {
        return std.math.maxInt(Row);
    }

    fn sameV(_: UniformLayer, _: usize) Row {
        return std.math.maxInt(Row);
    }
};

/// Greedily merges one layer's exposed cells into equal-material rectangles. `records` must fit one face per exposed cell.
fn mergeLayer(reader: anytype, layer: Coord, noalias rows: *[ChunkSize]Row, noalias records: *std.ArrayList(FaceRecord)) void {
    for (rows, 0..) |*row_bits, u| {
        if (row_bits.* == 0) continue;
        // Cell v continues a run when the row exposes it and it equals cell v - 1.
        // The u64 keeps the later shift valid at lane 31. The `<< 1` stays in Row width to drop bit 31.
        const continues: u64 = row_bits.* & (reader.sameV(u) << 1);
        while (row_bits.* != 0) {
            const v_start: usize = @ctz(row_bits.*);
            const v_end = v_start + 1 + @ctz(~(continues >> @intCast(v_start + 1)));
            const run: Row = @truncate(((@as(u64, 1) << @intCast(v_end - v_start)) - 1) << @intCast(v_start));

            var u_end: usize = u + 1;
            while (u_end < ChunkSize and rows[u_end] & run == run and reader.sameU(u_end - 1) & run == run) u_end += 1;
            for (rows[u..u_end]) |*row| row.* &= ~run;

            records.appendAssumeCapacity(.{ .material = reader.materialAt(u, v_start), .face = .{
                .u = @intCast(u),
                .v = @intCast(v_start),
                .layer = layer,
                .u_extent_minus_one = @intCast(u_end - u - 1),
                .v_extent_minus_one = @intCast(v_end - v_start - 1),
                .palette_index = 0,
            } });
        }
    }
}

/// Packs direction-sorted faces: every header first, then each meshlet's palette and faces.
fn pack(allocator: std.mem.Allocator, records: []const FaceRecord, record_ends: [meshlet.direction_count]usize, mesh_out: *meshlet.Mesh) !void {
    if (records.len == 0) return;
    var meshlet_count: usize = 0;
    var record_start: usize = 0;
    for (record_ends) |record_end| {
        meshlet_count += std.math.divCeil(usize, record_end - record_start, meshlet.max_faces) catch unreachable;
        record_start = record_end;
    }
    const words = &mesh_out.words;
    std.debug.assert(words.items.len == 0);
    try words.ensureTotalCapacity(allocator, meshlet_count * (meshlet.header_words + meshlet.paletteWords(meshlet.max_faces)) + records.len);
    words.appendNTimesAssumeCapacity(0, meshlet_count * meshlet.header_words);

    var meshlet_index: usize = 0;
    record_start = 0;
    inline for (directions, record_ends, &mesh_out.direction_ends) |direction, record_end, *direction_end| {
        var chunk_start = record_start;
        while (chunk_start < record_end) : (chunk_start += meshlet.max_faces) {
            const chunk = records[chunk_start..@min(chunk_start + meshlet.max_faces, record_end)];
            const header = appendMeshlet(direction, chunk, words);
            @memcpy(words.items[meshlet_index * meshlet.header_words ..][0..meshlet.header_words], std.mem.bytesAsSlice(u32, std.mem.asBytes(&header)));
            meshlet_index += 1;
        }
        direction_end.* = @intCast(meshlet_index);
        record_start = record_end;
    }
}

/// Appends one meshlet's palette and faces and returns its header with the block bounds.
fn appendMeshlet(comptime direction: Direction, chunk: []const FaceRecord, words: *std.ArrayList(u32)) meshlet.Header {
    std.debug.assert(chunk.len > 0 and chunk.len <= meshlet.max_faces);
    const axes = meshlet.axes(direction);
    var low: [3]Coord = @splat(ChunkSize - 1);
    var high: [3]Coord = @splat(0);
    var palette: [meshlet.max_faces]Block.Tag = undefined;
    var palette_count: usize = 0;
    var faces: [meshlet.max_faces]meshlet.Face = undefined;
    for (chunk, faces[0..chunk.len]) |record, *face| {
        const index = std.mem.findScalar(Block.Tag, palette[0..palette_count], record.material) orelse blk: {
            palette[palette_count] = record.material;
            palette_count += 1;
            break :blk palette_count - 1;
        };
        face.* = record.face;
        face.palette_index = @intCast(index);
        low[axes.normal] = @min(low[axes.normal], face.layer);
        high[axes.normal] = @max(high[axes.normal], face.layer);
        low[axes.u] = @min(low[axes.u], face.u);
        high[axes.u] = @max(high[axes.u], @as(Coord, face.u) + face.u_extent_minus_one);
        low[axes.v] = @min(low[axes.v], face.v);
        high[axes.v] = @max(high[axes.v], @as(Coord, face.v) + face.v_extent_minus_one);
    }

    const data_word: u32 = @intCast(words.items.len);
    var palette_index: usize = 0;
    while (palette_index < palette_count) : (palette_index += 2) {
        const low_word: u32 = @intCast(block_indexer.indexOf(@fromBackingInt(palette[palette_index])));
        const high_word: u32 = if (palette_index + 1 < palette_count) @intCast(block_indexer.indexOf(@fromBackingInt(palette[palette_index + 1]))) else 0;
        words.appendAssumeCapacity(low_word | high_word << 16);
    }
    words.appendSliceAssumeCapacity(std.mem.bytesAsSlice(u32, std.mem.sliceAsBytes(faces[0..chunk.len])));

    return .{
        .data_word = data_word,
        .bounds = .{ .min_x = low[0], .min_y = low[1], .min_z = low[2], .max_x = high[0], .max_y = high[1], .max_z = high[2] },
        .info = .{
            .direction = direction,
            .face_count_minus_one = @intCast(chunk.len - 1),
            .palette_count_minus_one = @intCast(palette_count - 1),
        },
    };
}

fn meshOne(one: Block, two: Block) ?Pass {
    if (one == two or !one.isVisible() or !two.isTransparent()) return null;
    return if (one.isTransparent()) .transparent else .@"opaque";
}

test "Compare openMask vs meshOne" {
    const blocks = std.enums.values(Block);
    for (blocks) |one| for (blocks) |two| {
        const open = openMask(@splat(@backingInt(one)), @splat(@backingInt(two)));
        const actual: ?Pass = if (open == 0 or !one.isVisible()) null else if (one.isTransparent()) .transparent else .@"opaque";
        try std.testing.expectEqual(meshOne(one, two), actual);
        try std.testing.expectEqual(transparentBit(@backingInt(two)) != 0, two.isTransparent());
    };
}

const air_neighbors: [6]Chunk.Encoding.Face = @splat(.{ .uniform = .air });
const air_grid: [ChunkSize][ChunkSize][ChunkSize]Block = @splat(@splat(@splat(.air)));

/// The neighbor block across `direction` from `position`, read from the grid or face.
fn neighborBlock(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face, position: [3]usize, direction: Direction) Block {
    const offset: [3]i32 = direction.direction();
    var neighbor: [3]i64 = undefined;
    for (&neighbor, position, offset) |*n, p, o| n.* = @as(i64, @intCast(p)) + o;
    const inside = for (neighbor) |n| {
        if (n < 0 or n >= ChunkSize) break false;
    } else true;
    if (inside) return switch (encoding) {
        .uniform => |block| block,
        .grid => |grid| grid[@intCast(neighbor[0])][@intCast(neighbor[1])][@intCast(neighbor[2])],
    };
    const face_axes = meshlet.axes(direction);
    // The x faces store [y][z], the y faces [x][z], and the z faces [x][y].
    const first = if (face_axes.normal == 0) position[1] else position[0];
    const second = if (face_axes.normal == 2) position[1] else position[2];
    return switch (neighbor_faces[@backingInt(direction)]) {
        .uniform => |block| block,
        .grid => |*face_grid| face_grid[first][second],
    };
}

/// The block at `position`, whichever encoding stores it.
fn cellAt(encoding: Chunk.Encoding, position: anytype) Block {
    return switch (encoding) {
        .uniform => |block| block,
        .grid => |grid| grid[position[0]][position[1]][position[2]],
    };
}

/// Asserts the meshes cover exactly the exposed cells with the right material.
fn checkCoverage(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face, output: *const Output) void {
    for (std.enums.values(Pass)) |pass| {
        const mesh_value = output.get(pass);
        var covered: [meshlet.direction_count][ChunkSize][ChunkSize][ChunkSize]bool = @splat(@splat(@splat(@splat(false))));
        var direction_start: usize = 0;
        for (mesh_value.direction_ends, directions) |direction_end, direction| {
            for (direction_start..direction_end) |index| {
                const header = mesh_value.header(index);
                std.debug.assert(header.info.direction == direction);
                for (mesh_value.faces(header)) |face| {
                    std.debug.assert(face.palette_index <= header.info.palette_count_minus_one);
                    const material = mesh_value.paletteEntry(header, face.palette_index);
                    const bounds = header.bounds;
                    for (0..@as(usize, face.u_extent_minus_one) + 1) |du| for (0..@as(usize, face.v_extent_minus_one) + 1) |dv| {
                        const position = cellPosition(direction, face.layer, @intCast(@as(usize, face.u) + du), @intCast(@as(usize, face.v) + dv));
                        for (position, [3]Coord{ bounds.min_x, bounds.min_y, bounds.min_z }, [3]Coord{ bounds.max_x, bounds.max_y, bounds.max_z }) |p, lo, hi|
                            std.debug.assert(p >= lo and p <= hi);
                        const cell = &covered[@backingInt(direction)][position[0]][position[1]][position[2]];
                        std.debug.assert(!cell.*);
                        cell.* = true;
                        std.debug.assert(material == block_indexer.indexOf(cellAt(encoding, position)));
                    };
                }
            }
            direction_start = direction_end;
        }

        for (directions) |direction| for (0..ChunkSize) |x| for (0..ChunkSize) |y| for (0..ChunkSize) |z| {
            const position: [3]usize = .{ x, y, z };
            const exposed = meshOne(cellAt(encoding, position), neighborBlock(encoding, neighbor_faces, position, direction)) == pass;
            std.debug.assert(exposed == covered[@backingInt(direction)][x][y][z]);
        };
    }
}

/// Meshes the chunk, checks coverage, and returns each pass's face count.
fn meshAndCount(main_grid: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) ![2]usize {
    var output: Output = .{};
    defer output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, main_grid, neighbor_faces, &output);
    checkCoverage(main_grid, neighbor_faces, &output);
    var counts: [2]usize = @splat(0);
    for (std.enums.values(Pass), &counts) |pass, *count| {
        const mesh_value = output.get(pass);
        for (0..mesh_value.meshletCount()) |index| count.* += mesh_value.faces(mesh_value.header(index)).len;
    }
    return counts;
}

test "MeshBehavior - uniform chunks merge each side into one face" {
    try std.testing.expectEqual([2]usize{ 0, 0 }, try meshAndCount(.{ .uniform = .air }, &air_neighbors));
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshAndCount(.{ .uniform = .stone }, &air_neighbors));

    // A stone neighbor below hides the whole bottom side.
    var neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.yminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .uniform = .stone }, &neighbor_faces));
}

test "MeshBehavior - greedy merging and culling" {
    // A 3x3x3 cube merges each side into one face.
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (grid[1..4]) |*plane| for (plane[1..4]) |*row| @memset(row[1..4], .stone);
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // Different materials never merge.
    grid[2][3][2] = .dirt;
    const counts = try meshAndCount(.{ .grid = &grid }, &air_neighbors);
    try std.testing.expect(counts[0] > 6);
}

test "MeshBehavior - chunk boundary culling through neighbor faces" {
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    grid[0][1][1] = .stone;
    var neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.xminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .grid = &grid }, &neighbor_faces));

    grid = air_grid;
    grid[0][5][5] = .stone;
    var neighbor_face_grid: [ChunkSize][ChunkSize]Block = @splat(@splat(.air));
    neighbor_face_grid[5][5] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.xminus)] = .{ .grid = neighbor_face_grid };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .grid = &grid }, &neighbor_faces));

    // The z faces store [x][y]: a stone at (7, 3, 31) is hidden by the zplus face cell [7][3].
    grid = air_grid;
    grid[7][3][ChunkSize - 1] = .stone;
    neighbor_face_grid = @splat(@splat(.air));
    neighbor_face_grid[7][3] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.zplus)] = .{ .grid = neighbor_face_grid };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .grid = &grid }, &neighbor_faces));
}

test "MeshBehavior - transparent routing" {
    // The stone face against the water stays. The mesher culls the water face against the stone.
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    grid[1][1][1] = .stone;
    grid[2][1][1] = .water;
    try std.testing.expectEqual([2]usize{ 6, 5 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // A water pool merges like any other material.
    grid = air_grid;
    for (grid[4..8]) |*plane| @memset(plane[2][4..8], .water);
    try std.testing.expectEqual([2]usize{ 0, 6 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));
}

fn meshAllocationFailure(allocator: std.mem.Allocator) !void {
    var grid: BlockGrid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (&grid, 0..) |*plane, x| for (plane, 0..) |*row, y| {
        row[(x + y) % ChunkSize] = .stone;
    };
    grid[3][3][3] = .water;
    var output: Output = .{};
    defer output.deinit(allocator);
    try mesh(allocator, .{ .grid = &grid }, &air_neighbors, &output);
}

test "mesh checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, meshAllocationFailure, .{});
}

fn meshUniformAllocationFailure(allocator: std.mem.Allocator) !void {
    var output: Output = .{};
    defer output.deinit(allocator);
    try mesh(allocator, .{ .uniform = .stone }, &air_neighbors, &output);
}

test "mesh uniform checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, meshUniformAllocationFailure, .{});
}

test "FuzzMesh" {
    try std.testing.fuzz({}, fuzzMeshCase, .{});
}

fn fuzzMeshCase(_: void, smith: *std.testing.Smith) !void {
    var grid: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    const main_grid: Chunk.Encoding = .fuzzerMakeEncoding(&grid, smith);
    const neighbor_faces: [6]Chunk.Encoding.Face = smith.value([6]Chunk.Encoding.Face);
    _ = try meshAndCount(main_grid, &neighbor_faces);
}

/// Fills `grid` with a wavy terrain profile for the benchmarks.
fn fillTerrainGrid(grid: *BlockGrid) void {
    for (0..ChunkSize) |x| for (0..ChunkSize) |y| for (0..ChunkSize) |z| {
        const fx: f32 = @floatFromInt(x);
        const fz: f32 = @floatFromInt(z);
        const height: usize = @intFromFloat(14.0 + 5.0 * @sin(fx * 0.31) + 4.0 * @cos(fz * 0.23 + fx * 0.07) + 2.0 * @sin(fz * 0.9));
        grid[x][y][z] = if (y + 4 < height) .stone else if (y < height) .dirt else if (y == height) .grass else if (y <= 12) .water else .air;
    };
}

/// Prints microseconds per call for the current mesher and the pre-rewrite one (`old_mesher.zig`). Stdout output makes a `zig test` run report a failed step.
pub fn benchmark(io: std.Io, allocator: std.mem.Allocator, iterations: usize) !void {
    const palette = [_]Block{ .air, .stone, .dirt, .grass, .water, .leaves, .sand };
    var noise: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    var terrain: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    for (0..ChunkSize) |x| for (0..ChunkSize) |y| for (0..ChunkSize) |z| {
        noise[x][y][z] = palette[(x * 7 + y * 13 + z * 29) % palette.len];
    };
    fillTerrainGrid(&terrain);
    const cases = [_]struct { name: []const u8, encoding: Chunk.Encoding }{
        .{ .name = "uniform", .encoding = .{ .uniform = .stone } },
        .{ .name = "noise", .encoding = .{ .grid = &noise } },
        .{ .name = "terrain", .encoding = .{ .grid = &terrain } },
    };
    const per_call: f64 = @floatFromInt(iterations);
    for (&cases) |case| {
        var output: Output = .{};
        var old_faces: [2]std.ArrayList(old_mesher.Face) = @splat(.empty);
        defer output.deinit(allocator);
        defer for (&old_faces) |*faces| faces.deinit(allocator);

        // Allocates like ChunkRenderer.addChunk: a stack buffer first, then `allocator`.
        var scratch: [64 * 1024]u8 = undefined;
        const new_start: std.Io.Timestamp = .now(io, .awake);
        for (0..iterations) |_| {
            var scratch_allocator: std.heap.BufferFirstAllocator = .init(&scratch, allocator);
            var timed: Output = .{};
            defer timed.deinit(scratch_allocator.allocator());
            try mesh(scratch_allocator.allocator(), case.encoding, &air_neighbors, &timed);
            std.mem.doNotOptimizeAway(timed.get(.@"opaque").words.items.len);
        }
        const new_us = @as(f64, @floatFromInt(new_start.untilNow(io, .awake).nanoseconds)) / per_call / std.time.ns_per_us;
        try mesh(allocator, case.encoding, &air_neighbors, &output);
        var face_count: usize = 0;
        var meshlet_count: usize = 0;
        for (&output.meshes.values) |*mesh_value| {
            meshlet_count += mesh_value.meshletCount();
            for (0..mesh_value.meshletCount()) |index| face_count += mesh_value.faces(mesh_value.header(index)).len;
        }

        const old_start: std.Io.Timestamp = .now(io, .awake);
        for (0..iterations) |_| {
            for (&old_faces) |*faces| faces.clearRetainingCapacity();
            try old_mesher.mesh(allocator, case.encoding, &air_neighbors, &old_faces[0], &old_faces[1]);
            std.mem.doNotOptimizeAway(old_faces[0].items.len + old_faces[1].items.len);
        }
        const old_us = @as(f64, @floatFromInt(old_start.untilNow(io, .awake).nanoseconds)) / per_call / std.time.ns_per_us;

        std.debug.print("mesh {s:<8} new {d:>9.1} us/call {d:>6} faces {d:>4} meshlets   old(u64) {d:>9.1} us/call {d:>6} faces\n", .{
            case.name, new_us, face_count, meshlet_count, old_us, old_faces[0].items.len + old_faces[1].items.len,
        });
    }
}

test "benchmark mesh phases" {
    const io = std.testing.io;
    var terrain: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    fillTerrainGrid(&terrain);
    const cells = std.mem.bytesAsValue(Grid, std.mem.asBytes(&terrain));
    var masks: CellMasks = undefined;
    var exposure: Exposure = undefined;
    var records: std.ArrayList(FaceRecord) = .empty;
    defer records.deinit(std.testing.allocator);
    const max_records = 1 << 16;
    // Enough for the terrain case, so the timed loop never reallocates.
    try records.ensureTotalCapacity(std.testing.allocator, max_records);
    const iterations = 256;
    var totals: [5]u64 = @splat(0);
    for (0..iterations) |_| {
        var start: std.Io.Timestamp = .now(io, .awake);
        computeCellMasks(cells, &air_neighbors, &masks);
        totals[0] += @intCast(start.untilNow(io, .awake).nanoseconds);
        start = .now(io, .awake);
        computeExposure(cells, &air_neighbors, &masks, &exposure);
        totals[1] += @intCast(start.untilNow(io, .awake).nanoseconds);
        start = .now(io, .awake);
        records.clearRetainingCapacity();
        inline for (directions, exposure.planes.getPtr(.@"opaque")) |direction, *layers| {
            for (layers, 0..) |*rows, layer| mergeLayer(GridLayer(direction){ .cells = cells, .masks = &masks, .layer = layer }, @intCast(layer), rows, &records);
        }
        totals[2] += @intCast(start.untilNow(io, .awake).nanoseconds);
        std.mem.doNotOptimizeAway(records.items.len);
    }
    for (0..iterations) |_| {
        var start: std.Io.Timestamp = .now(io, .awake);
        std.mem.doNotOptimizeAway(uniformChunkExposed(.stone, &air_neighbors));
        totals[3] += @intCast(start.untilNow(io, .awake).nanoseconds);
        var output: Output = .{};
        defer output.deinit(std.testing.allocator);
        start = .now(io, .awake);
        try meshUniform(std.testing.allocator, .stone, &air_neighbors, &output);
        totals[4] += @intCast(start.untilNow(io, .awake).nanoseconds);
    }
    std.debug.print("phases ns: masks {d} exposure {d} merge {d} uniform exposed {d} uniform mesh {d}\n", .{ totals[0] / iterations, totals[1] / iterations, totals[2] / iterations, totals[3] / iterations, totals[4] / iterations });
}

test "benchmark mesh" {
    try benchmark(std.testing.io, std.testing.allocator, if (@import("builtin").mode == .debug) 4 else 64);
}

test {
    std.testing.refAllDecls(@This());
}
