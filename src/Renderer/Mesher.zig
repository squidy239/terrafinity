//! Greedy chunk mesher: builds exposure bit planes, merges equal-material runs, packs meshlets (see meshlet.zig).

const std = @import("std");

const Block = @import("../world/Block.zig").Block;
const Chunk = @import("../world/Chunk.zig");
const ChunkSize = Chunk.ChunkSize;
const meshlet = @import("meshlet.zig");
const Direction = meshlet.Direction;

/// One bit per cell along a row of a direction's layer.
const Row = @Int(.unsigned, ChunkSize);
/// One chunk coordinate, 0 to `ChunkSize - 1`.
const Coord = @Int(.unsigned, std.math.log2_int(usize, ChunkSize));
const directions = std.enums.values(Direction);
/// The face direction of each header group: the six directions, then grass cells, which sit on +y faces.
const group_directions = directions[0..meshlet.direction_count].* ++ [_]Direction{.yplus};
const block_indexer = std.enums.EnumIndexer(Block);

/// The blocks whose material grows grass (`BlockMaterial.grass_height` above zero).
pub const GrassBlocks = std.EnumSet(Block);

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
/// The exposed masks of each direction, one entry per `Pass`.
const ExposedMasks = [meshlet.direction_count]std.enums.EnumArray(Pass, Row);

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

/// A merged quad before packing. The entry resolves to a palette index later.
const FaceRecord = struct {
    face: meshlet.Face,
    entry: meshlet.PaletteEntry,
};

/// Meshes the chunk into `output`, which must be empty. Every exposed opaque top or side face of a block in `grass`
/// that opens onto an invisible block or a fluid also gets a grass cell. On error, `output` stays empty.
pub fn mesh(allocator: std.mem.Allocator, encoding: Chunk.Encoding, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, grass: GrassBlocks, noalias output: *Output) !void {
    errdefer for (&output.meshes.values) |*mesh_value| {
        mesh_value.words.clearRetainingCapacity();
        mesh_value.* = .{ .words = mesh_value.words };
    };

    switch (encoding) {
        .uniform => |block| {
            // An invisible uniform chunk has nothing to mesh. A fully covered one finds no exposed cell and packs nothing.
            if (!block.isVisible()) return;
            try meshUniform(allocator, block, neighbor_faces, grass, output);
        },
        .grid => |grid| try meshGrid(allocator, grid, neighbor_faces, grass, output),
    }
}

/// Builds the exposure planes of a grid chunk, merges each layer, and packs both passes.
fn meshGrid(allocator: std.mem.Allocator, grid: *align(Chunk.Encoding.GridAlignment) BlockGrid, neighbor_faces: *const [6]Chunk.Encoding.Face, grass: GrassBlocks, output: *Output) !void {
    var records: std.ArrayList(FaceRecord) = .empty;
    defer records.deinit(allocator);
    var grass_records: std.ArrayList(FaceRecord) = .empty;
    defer grass_records.deinit(allocator);
    const cells = std.mem.bytesAsValue(Grid, std.mem.asBytes(grid));
    const has_fluid = Chunk.Encoding.containsFluid(.{ .grid = grid });
    var masks: CellMasks = undefined;
    computeCellMasks(cells, neighbor_faces, &masks);
    var exposure: Exposure = undefined;
    computeExposure(cells, neighbor_faces, &masks, &exposure);
    // Merging consumes the planes, so the grass cells come first. Grass grows only on opaque blocks.
    if (grass.count() > 0) {
        inline for (grass_directions) |direction| {
            for (&exposure.planes.getPtr(.@"opaque")[@backingInt(direction)], 0..) |*rows, layer| {
                try appendGrassCells(allocator, direction, .{ .grid = grid }, neighbor_faces, grass, layer, rows, &grass_records);
            }
        }
    }

    for (std.enums.values(Pass)) |pass| {
        records.clearRetainingCapacity();
        // Every merged face covers at least one exposed cell.
        try records.ensureUnusedCapacity(allocator, exposure.cell_counts.get(pass));
        var record_ends: [meshlet.group_count]usize = undefined;
        inline for (directions, exposure.planes.getPtr(pass), record_ends[0..meshlet.direction_count]) |direction, *layers, *record_end| {
            for (layers, 0..) |*rows, layer| {
                mergeLayer(GridLayer(direction){ .cells = cells, .masks = &masks, .layer = layer }, @intCast(layer), rows, &records);
            }
            if (pass == .transparent and has_fluid) {
                try appendStepFaces(allocator, direction, .{ .grid = grid }, neighbor_faces, &records, exposure.cell_counts.get(pass));
                try appendCoatingFaces(allocator, direction, grid, neighbor_faces, &records, exposure.cell_counts.get(pass));
            }
            record_end.* = records.items.len;
        }
        if (pass == .@"opaque") try records.appendSlice(allocator, grass_records.items);
        record_ends[meshlet.grass_group] = records.items.len;
        try pack(allocator, records.items, record_ends, output.meshes.getPtr(pass));
    }
}

/// The faces grass grows out of: the top and the four sides, never the bottom. Top cells come first, so only one
/// meshlet can mix tops and sides, and grass.task skips a meshlet whose first cell is a side while side grass is off.
const grass_directions = [_]Direction{ .yplus, .xplus, .xminus, .zplus, .zminus };

/// Whether grass grows from a face opening onto `outside`: air, or a fluid it shows through.
fn growsInto(outside: Block) bool {
    return !outside.isVisible() or outside.isFluid();
}

/// Appends a grass cell for every exposed face in `rows` (`direction`'s layer `layer`) whose block grows grass and
/// opens onto an invisible block or a fluid, so grass grows into air and water but never against a visible block.
fn appendGrassCells(allocator: std.mem.Allocator, comptime direction: Direction, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face, grass: GrassBlocks, layer: usize, rows: *const [ChunkSize]Row, records: *std.ArrayList(FaceRecord)) !void {
    for (rows, 0..) |row, u| {
        var bits = row;
        while (bits != 0) : (bits &= bits - 1) {
            const cell = cellPosition(direction, layer, u, @ctz(bits));
            const position: [3]usize = .{ cell[0], cell[1], cell[2] };
            const block = cellAt(encoding, position);
            const outside = neighborBlock(encoding, neighbor_faces, position, direction);
            if (!grass.contains(block) or !growsInto(outside)) continue;
            const entry: meshlet.GrassEntry = .{
                .texture = @intCast(block_indexer.indexOf(block.base())),
                .direction = direction,
                .water_level = outside.fluidLevel() orelse 0,
            };
            // Every cell sits at its block as a 1x1 +y face (meshlet.grass_group).
            try records.append(allocator, .{ .entry = @bitCast(entry), .face = .{
                .u = cell[0],
                .v = cell[2],
                .layer = cell[1],
                .u_extent_minus_one = 0,
                .v_extent_minus_one = 0,
                .palette_index = 0,
            } });
        }
    }
}

/// Only the boundary layers of a uniform chunk can show a face. The mesher builds and merges only those layers.
fn meshUniform(allocator: std.mem.Allocator, block: Block, neighbor_faces: *const [6]Chunk.Encoding.Face, grass: GrassBlocks, output: *Output) !void {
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
    // Merging consumes the boundary rows, so the grass cells come first.
    var grass_records: std.ArrayList(FaceRecord) = .empty;
    defer grass_records.deinit(allocator);
    if (!block.isTransparent() and grass.contains(block)) {
        inline for (grass_directions) |direction| {
            const layer: usize = if (@backingInt(direction) % 2 == 0) ChunkSize - 1 else 0;
            try appendGrassCells(allocator, direction, .{ .uniform = block }, neighbor_faces, grass, layer, &boundaries[@backingInt(direction)], &grass_records);
        }
    }
    try records.ensureUnusedCapacity(allocator, cell_count);
    var record_ends: [meshlet.group_count]usize = undefined;
    inline for (directions, &boundaries, record_ends[0..meshlet.direction_count]) |direction, *rows, *record_end| {
        // Plus directions sit at even values.
        const layer: Coord = if (@backingInt(direction) % 2 == 0) ChunkSize - 1 else 0;
        mergeLayer(UniformLayer{ .material = material }, layer, rows, &records);
        if (block.isFluid()) try appendStepFaces(allocator, direction, .{ .uniform = block }, neighbor_faces, &records, cell_count);
        record_end.* = records.items.len;
    }
    try records.appendSlice(allocator, grass_records.items);
    record_ends[meshlet.grass_group] = records.items.len;
    const pass: Pass = if (block.isTransparent()) .transparent else .@"opaque";
    try pack(allocator, records.items, record_ends, output.meshes.getPtr(pass));
}

/// Returns the neighbor face row that touches the main grid row at (x, y). The z faces ignore `y`.
inline fn getNeighborVec(comptime direction: Direction, neighbor_faces: *const [6]Chunk.Encoding.Face, x: usize, y: usize) @Vector(ChunkSize, Block.Tag) {
    switch (neighbor_faces[@backingInt(direction)]) {
        .uniform => |block| return @splat(@backingInt(block)),
        .grid => |*face_grid| return @bitCast(face_grid[if (direction == .xminus or direction == .xplus) y else x]),
    }
}

/// Bit set where `center` differs from `neighbor` and `neighbor` is transparent, so the face between them may show.
/// Levels of one fluid count as one block, so no face shows between them; `appendStepFaces` fills their steps.
inline fn openMask(center: @Vector(ChunkSize, Block.Tag), neighbor: @Vector(ChunkSize, Block.Tag)) Row {
    const differs: Row = @bitCast(Block.baseVector(ChunkSize, center) != Block.baseVector(ChunkSize, neighbor));
    const see_through: Row = @bitCast(Block.isTransparentVector(ChunkSize, neighbor));
    return differs & see_through;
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
    const center = cellRow(cells, x, y);
    const zplus_neighbors: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x, undefined);
    const zminus_neighbors: [ChunkSize]Block.Tag = getNeighborVec(.zminus, neighbor_faces, x, undefined);
    const open: [meshlet.direction_count]Row = .{
        openMask(center, if (x == ChunkSize - 1) getNeighborVec(.xplus, neighbor_faces, x, y) else cellRow(cells, x + 1, y)),
        openMask(center, if (x == 0) getNeighborVec(.xminus, neighbor_faces, x, y) else cellRow(cells, x - 1, y)),
        openMask(center, if (y == ChunkSize - 1) getNeighborVec(.yplus, neighbor_faces, x, y) else cellRow(cells, x, y + 1)),
        openMask(center, if (y == 0) getNeighborVec(.yminus, neighbor_faces, x, y) else cellRow(cells, x, y - 1)),
        openMask(center, std.simd.shiftElementsLeft(center, 1, zplus_neighbors[y])),
        openMask(center, std.simd.shiftElementsRight(center, 1, zminus_neighbors[y])),
    };
    const visible = masks.visible[x][y];
    var exposed: ExposedMasks = undefined;
    for (&exposed, open) |*pass_masks, open_mask| pass_masks.* = .init(.{
        .@"opaque" = open_mask & visible & ~transparent,
        .transparent = open_mask & visible & transparent,
    });
    return exposed;
}

/// Fills every pass's exposure planes and cell counts. It transposes each x slice's z masks as it completes.
fn computeExposure(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias masks: *const CellMasks, noalias exposure: *Exposure) void {
    exposure.cell_counts = .initFill(0);
    for (0..ChunkSize) |x| {
        // This x slice's z masks, indexed by y with z bits, transposed into the planes below.
        var z_masks: std.enums.EnumArray(Pass, [2][ChunkSize]Row) = undefined;
        for (0..ChunkSize) |y| {
            const exposed: ExposedMasks = if (masks.visible[x][y] == 0) @splat(.initFill(0)) else exposedRow(cells, neighbor_faces, masks, x, y);
            inline for (exposed, directions) |pass_masks, direction| {
                const direction_index = @backingInt(direction);
                inline for (std.enums.values(Pass)) |pass| {
                    const mask = pass_masks.get(pass);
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

            records.appendAssumeCapacity(.{ .entry = paletteEntry(@fromBackingInt(reader.materialAt(u, v_start)), 0), .face = .{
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

/// Packs group-sorted faces: every header first, then each meshlet's palette and faces.
fn pack(allocator: std.mem.Allocator, records: []const FaceRecord, record_ends: [meshlet.group_count]usize, mesh_out: *meshlet.Mesh) !void {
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
    inline for (group_directions, record_ends, &mesh_out.group_ends) |direction, record_end, *group_end| {
        var chunk_start = record_start;
        while (chunk_start < record_end) : (chunk_start += meshlet.max_faces) {
            const chunk = records[chunk_start..@min(chunk_start + meshlet.max_faces, record_end)];
            const header = appendMeshlet(direction, chunk, words);
            @memcpy(words.items[meshlet_index * meshlet.header_words ..][0..meshlet.header_words], std.mem.bytesAsSlice(u32, std.mem.asBytes(&header)));
            meshlet_index += 1;
        }
        group_end.* = @intCast(meshlet_index);
        record_start = record_end;
    }
}

/// Appends one meshlet's palette and faces and returns its header with the block bounds.
fn appendMeshlet(comptime direction: Direction, chunk: []const FaceRecord, words: *std.ArrayList(u32)) meshlet.Header {
    std.debug.assert(chunk.len > 0 and chunk.len <= meshlet.max_faces);
    var low: @Vector(3, Coord) = @splat(ChunkSize - 1);
    var high: @Vector(3, Coord) = @splat(0);
    var palette: [meshlet.max_faces]u16 = undefined;
    var palette_count: usize = 0;
    var faces: [meshlet.max_faces]meshlet.Face = undefined;
    for (chunk, faces[0..chunk.len]) |record, *face| {
        const entry: u16 = @bitCast(record.entry);
        const index = std.mem.findScalar(u16, palette[0..palette_count], entry) orelse blk: {
            palette[palette_count] = entry;
            palette_count += 1;
            break :blk palette_count - 1;
        };
        face.* = record.face;
        face.palette_index = @intCast(index);
        low = @min(low, @as(@Vector(3, Coord), cellPosition(direction, face.layer, face.u, face.v)));
        high = @max(high, @as(@Vector(3, Coord), cellPosition(direction, face.layer, @as(usize, face.u) + face.u_extent_minus_one, @as(usize, face.v) + face.v_extent_minus_one)));
    }

    const data_word: u32 = @intCast(words.items.len);
    var palette_index: usize = 0;
    while (palette_index < palette_count) : (palette_index += 2) {
        const low_word: u32 = palette[palette_index];
        const high_word: u32 = if (palette_index + 1 < palette_count) palette[palette_index + 1] else 0;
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

/// `block`'s palette entry: its texture and material, which every fluid level shares with its source, how far a fluid
/// level's surface sits below the block top, and `rise`, where a step wall's bottom edge starts.
fn paletteEntry(block: Block, rise: u5) meshlet.PaletteEntry {
    const level = block.fluidLevel() orelse Block.max_fluid_level;
    return .{ .texture = @intCast(block_indexer.indexOf(block.base())), .drop = @intCast(Block.max_fluid_level - level), .rise = rise };
}

/// The block at chunk-local `position`, which may lie one block outside the chunk on at most one axis, where its
/// neighbor face holds it; null past an edge or corner, where no face reaches.
fn blockNear(grid: *const BlockGrid, neighbor_faces: *const [6]Chunk.Encoding.Face, position: @Vector(3, i32)) ?Block {
    const outside = (position < @as(@Vector(3, i32), @splat(0))) != (position >= @as(@Vector(3, i32), @splat(ChunkSize)));
    const out_count = std.simd.countTrues(outside);
    if (out_count == 0) return grid[@intCast(position[0])][@intCast(position[1])][@intCast(position[2])];
    if (out_count > 1) return null;
    const axis = std.simd.firstTrue(outside).?;
    const coords: [3]i32 = position;
    const direction: Direction = @fromBackingInt(@as(u3, axis) * 2 + @intFromBool(coords[axis] < 0));
    var inside: [3]usize = undefined;
    for (&inside, coords) |*coord, value| coord.* = @intCast(std.math.clamp(value, 0, ChunkSize - 1));
    return neighborBlock(.{ .grid = @alignCast(@constCast(grid)) }, neighbor_faces, inside, direction);
}

const side_walls = [4]Direction{ .xplus, .xminus, .zplus, .zminus };

/// Whether the fluid cell at `position` carries the film of water pouring down the riser toward `wall`: the cell is a
/// partial level with air above it, the riser is solid, and the same fluid lies on top of the riser, which is exactly
/// where `FluidSim` pours over an edge into the lower block. A full cell's water already covers its riser. Cells whose
/// neighbors no face reaches read as having no film.
fn hasFilm(grid: *const BlockGrid, neighbor_faces: *const [6]Chunk.Encoding.Face, position: @Vector(3, i32), wall: Direction) bool {
    const up: @Vector(3, i32) = .{ 0, 1, 0 };
    const cell = blockNear(grid, neighbor_faces, position) orelse return false;
    const level = cell.fluidLevel() orelse return false;
    if (level == Block.max_fluid_level or blockNear(grid, neighbor_faces, position + up) != .air) return false;
    const toward: @Vector(3, i32) = wall.direction();
    const riser = blockNear(grid, neighbor_faces, position + toward) orelse return false;
    if (riser == .null or !riser.isSolid()) return false;
    const poured = blockNear(grid, neighbor_faces, position + toward + up) orelse return false;
    return poured.isSameFluid(cell);
}

/// Appends the faces of every riser film (`hasFilm`) that face `direction`, as a thin closed sheet of water from the
/// cell's own surface up to its top, where the water above begins (`meshlet.PaletteEntry.coat`): its front, facing
/// away from the riser; its top; and its ends, where the next cell along the riser has no film of its own.
/// `records` keeps `reserve` free slots afterwards, which the later directions' `mergeLayer` calls fill.
fn appendCoatingFaces(allocator: std.mem.Allocator, comptime direction: Direction, grid: *const BlockGrid, neighbor_faces: *const [6]Chunk.Encoding.Face, records: *std.ArrayList(FaceRecord), reserve: usize) !void {
    if (direction == .yminus) return;
    const axes = comptime meshlet.axes(direction);
    const facing: @Vector(3, i32) = direction.direction();
    for (grid, 0..) |*plane, x| for (plane, 0..) |*row, y| for (row, 0..) |cell, z| {
        const level = cell.fluidLevel() orelse continue;
        if (level == Block.max_fluid_level) continue;
        const position: @Vector(3, i32) = @intCast(@Vector(3, usize){ x, y, z });
        inline for (side_walls) |wall| {
            // Opposite directions differ in their lowest bit.
            const front = comptime @backingInt(wall) == @backingInt(direction) ^ 1;
            const across = comptime meshlet.axes(wall).normal == axes.normal;
            // A top or an end is squeezed against its wall; the front shows unless the riser hides it.
            const shows = if (front) true else if (across) false else direction == .yplus or
                !hasFilm(grid, neighbor_faces, position + facing, wall) and !(blockNear(grid, neighbor_faces, position + facing) orelse Block.stone).isSolid();
            if (shows and hasFilm(grid, neighbor_faces, position, wall)) {
                var entry = paletteEntry(cell, if (direction == .yplus) 0 else @intCast(level));
                entry.coat = true;
                // The film reaches its block's top, where the water above begins, so `drop` instead says what this
                // face is: 0 the front, else 1 plus the wall the top or end lies against.
                entry.drop = if (front) 0 else @as(u5, @backingInt(wall)) + 1;
                const coords: [3]usize = .{ x, y, z };
                try records.ensureUnusedCapacity(allocator, reserve + 1);
                records.appendAssumeCapacity(.{ .entry = entry, .face = .{
                    .u = @intCast(coords[axes.u]),
                    .v = @intCast(coords[axes.v]),
                    .layer = @intCast(coords[axes.normal]),
                    .u_extent_minus_one = 0,
                    .v_extent_minus_one = 0,
                    .palette_index = 0,
                } });
            }
        }
    };
}

/// Appends a one-cell wall at every fluid cell of `encoding` whose `direction` neighbor is a lower level of the same
/// fluid, from that level up to its own. Faces between levels of one fluid never show, so only this wall fills the step,
/// and only the higher cell's chunk emits it, even across a border.
/// `records` keeps `reserve` free slots afterwards, which the later directions' `mergeLayer` calls fill.
fn appendStepFaces(allocator: std.mem.Allocator, comptime direction: Direction, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face, records: *std.ArrayList(FaceRecord), reserve: usize) !void {
    if (direction == .yplus or direction == .yminus) return;
    // Inside a uniform chunk every neighbor is the same block, so only a face that differs can hold a step.
    if (encoding == .uniform and neighbor_faces[@backingInt(direction)] == .uniform and neighbor_faces[@backingInt(direction)].uniform == encoding.uniform) return;
    const axes = meshlet.axes(direction);
    for (0..ChunkSize) |x| for (0..ChunkSize) |y| for (0..ChunkSize) |z| {
        const position: [3]usize = .{ x, y, z };
        const level = cellAt(encoding, position).fluidLevel() orelse continue;
        const neighbor = neighborBlock(encoding, neighbor_faces, position, direction);
        if (!neighbor.isSameFluid(cellAt(encoding, position))) continue;
        const lower = neighbor.fluidLevel().?;
        if (lower >= level) continue;
        try records.ensureUnusedCapacity(allocator, reserve + 1);
        records.appendAssumeCapacity(.{ .entry = paletteEntry(cellAt(encoding, position), @intCast(lower)), .face = .{
            .u = @intCast(position[axes.u]),
            .v = @intCast(position[axes.v]),
            .layer = @intCast(position[axes.normal]),
            .u_extent_minus_one = 0,
            .v_extent_minus_one = 0,
            .palette_index = 0,
        } });
    };
}

fn meshOne(one: Block, two: Block) ?Pass {
    if (one.base() == two.base() or !one.isVisible() or !two.isTransparent()) return null;
    return if (one.isTransparent()) .transparent else .@"opaque";
}

test "Compare openMask vs meshOne" {
    const blocks = std.enums.values(Block);
    for (blocks) |one| for (blocks) |two| {
        const open = openMask(@splat(@backingInt(one)), @splat(@backingInt(two)));
        const actual: ?Pass = if (open == 0 or !one.isVisible()) null else if (one.isTransparent()) .transparent else .@"opaque";
        try std.testing.expectEqual(meshOne(one, two), actual);
    };
}

const air_neighbors: [6]Chunk.Encoding.Face = @splat(.{ .uniform = .air });
const air_grid: [ChunkSize][ChunkSize][ChunkSize]Block = @splat(@splat(@splat(.air)));
const test_grass: GrassBlocks = .initOne(.grass);

const GrassCell = struct { position: [3]Coord, entry: meshlet.GrassEntry };

/// A mesh's grass cells. Fails unless every cell is a 1x1 face, which the meshlet bounds rely on.
fn grassCells(allocator: std.mem.Allocator, mesh_value: *const meshlet.Mesh) ![]GrassCell {
    var cells: std.ArrayList(GrassCell) = .empty;
    errdefer cells.deinit(allocator);
    for (mesh_value.group_ends[meshlet.grass_group - 1]..mesh_value.group_ends[meshlet.grass_group]) |index| {
        const header = mesh_value.header(index);
        for (mesh_value.faces(header)) |face| {
            try std.testing.expectEqual(0, face.u_extent_minus_one);
            try std.testing.expectEqual(0, face.v_extent_minus_one);
            try cells.append(allocator, .{
                .position = cellPosition(.yplus, face.layer, face.u, face.v),
                .entry = @bitCast(mesh_value.paletteEntry(header, face.palette_index)),
            });
        }
    }
    return cells.toOwnedSlice(allocator);
}

/// The water level of the grass cell growing from `direction` of the block at `position`, or null when none grows.
fn grassWaterLevel(cells: []const GrassCell, position: [3]Coord, direction: Direction) ?u5 {
    for (cells) |cell| {
        if (std.mem.eql(Coord, &cell.position, &position) and cell.entry.direction == direction) return cell.entry.water_level;
    }
    return null;
}

/// How many of `cells` grow from `direction`.
fn grassCount(cells: []const GrassCell, direction: Direction) usize {
    var count: usize = 0;
    for (cells) |cell| count += @intFromBool(cell.entry.direction == direction);
    return count;
}

test "grass grows from a grass block's top and sides into air or water only" {
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    // In open air: the top and all four sides.
    grid[1][4][1] = .grass;
    // Under stone: only the sides. Dirt grows none.
    grid[3][4][3] = .grass;
    grid[3][5][3] = .stone;
    grid[7][4][7] = .dirt;
    // Under water: the top records the level above it.
    grid[5][4][5] = .grass;
    grid[5][5][5] = .water_16;
    // A side into shallow water records that water's level.
    grid[12][4][12] = .grass;
    grid[13][4][12] = .water_4;
    // On the chunk's last x row, a side reads the neighbor face and the cell stays inside the meshlet bounds.
    grid[ChunkSize - 1][4][3] = .grass;
    grid[ChunkSize - 1][5][3] = .water_16;
    grid[9][ChunkSize - 1][9] = .grass;
    var output: Output = .{};
    defer output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, .{ .grid = &grid }, &air_neighbors, test_grass, &output);
    const cells = try grassCells(std.testing.allocator, output.get(.@"opaque"));
    defer std.testing.allocator.free(cells);
    try std.testing.expectEqual(5 + 4 + 5 + 5 + 5 + 5, cells.len);
    try std.testing.expectEqual(0, grassWaterLevel(cells, .{ 1, 4, 1 }, .yplus));
    try std.testing.expectEqual(null, grassWaterLevel(cells, .{ 3, 4, 3 }, .yplus));
    try std.testing.expectEqual(0, grassWaterLevel(cells, .{ 3, 4, 3 }, .zminus));
    try std.testing.expectEqual(16, grassWaterLevel(cells, .{ 5, 4, 5 }, .yplus));
    try std.testing.expectEqual(4, grassWaterLevel(cells, .{ 12, 4, 12 }, .xplus));
    try std.testing.expectEqual(0, grassWaterLevel(cells, .{ ChunkSize - 1, 4, 3 }, .xplus));
    try std.testing.expectEqual(16, grassWaterLevel(cells, .{ ChunkSize - 1, 4, 3 }, .yplus));
    try std.testing.expectEqual(0, grassCount(cells, .yminus));
    try std.testing.expectEqual(output.get(.transparent).group_ends[meshlet.grass_group - 1], output.get(.transparent).group_ends[meshlet.grass_group]);

    var uniform_output: Output = .{};
    defer uniform_output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, .{ .uniform = .grass }, &air_neighbors, test_grass, &uniform_output);
    const uniform_cells = try grassCells(std.testing.allocator, uniform_output.get(.@"opaque"));
    defer std.testing.allocator.free(uniform_cells);
    try std.testing.expectEqual(5 * ChunkSize * ChunkSize, uniform_cells.len);

    var covered_neighbors = air_neighbors;
    covered_neighbors[@backingInt(Direction.yplus)] = .{ .uniform = .stone };
    var covered_output: Output = .{};
    defer covered_output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, .{ .uniform = .grass }, &covered_neighbors, test_grass, &covered_output);
    const covered_cells = try grassCells(std.testing.allocator, covered_output.get(.@"opaque"));
    defer std.testing.allocator.free(covered_cells);
    try std.testing.expectEqual(0, grassCount(covered_cells, .yplus));
    try std.testing.expectEqual(4 * ChunkSize * ChunkSize, covered_cells.len);
}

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
    // The x faces store [y][z], the y faces [x][z], and the z faces [x][y], which are the face's u and v axes.
    return switch (neighbor_faces[@backingInt(direction)]) {
        .uniform => |block| block,
        .grid => |*face_grid| face_grid[position[face_axes.u]][position[face_axes.v]],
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
        for (mesh_value.group_ends[0..meshlet.direction_count], directions) |direction_end, direction| {
            for (direction_start..direction_end) |index| {
                const header = mesh_value.header(index);
                std.debug.assert(header.info.direction == direction);
                for (mesh_value.faces(header)) |face| {
                    std.debug.assert(face.palette_index <= header.info.palette_count_minus_one);
                    const entry: meshlet.PaletteEntry = @bitCast(mesh_value.paletteEntry(header, face.palette_index));
                    // A step wall fills the gap above a lower level beside it, and a riser film covers a riser, not an
                    // exposed cell.
                    if (entry.rise != 0 or entry.coat) continue;
                    const bounds = header.bounds;
                    for (0..@as(usize, face.u_extent_minus_one) + 1) |du| for (0..@as(usize, face.v_extent_minus_one) + 1) |dv| {
                        const position = cellPosition(direction, face.layer, @intCast(@as(usize, face.u) + du), @intCast(@as(usize, face.v) + dv));
                        for (position, [3]Coord{ bounds.min_x, bounds.min_y, bounds.min_z }, [3]Coord{ bounds.max_x, bounds.max_y, bounds.max_z }) |p, lo, hi|
                            std.debug.assert(p >= lo and p <= hi);
                        const cell = &covered[@backingInt(direction)][position[0]][position[1]][position[2]];
                        std.debug.assert(!cell.*);
                        cell.* = true;
                        std.debug.assert(entry == paletteEntry(cellAt(encoding, position), 0));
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
fn meshAndCount(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) ![2]usize {
    var output: Output = .{};
    defer output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, encoding, neighbor_faces, test_grass, &output);
    checkCoverage(encoding, neighbor_faces, &output);
    var counts: [2]usize = @splat(0);
    for (std.enums.values(Pass), &counts) |pass, *count| {
        const mesh_value = output.get(pass);
        for (0..mesh_value.meshletCount()) |index| count.* += mesh_value.faces(mesh_value.header(index)).len;
    }
    return counts;
}

test "MeshBehavior - greedy merging and neighbor culling" {
    // A uniform chunk merges each exposed side into one face, and a stone neighbor hides its side.
    try std.testing.expectEqual([2]usize{ 0, 0 }, try meshAndCount(.{ .uniform = .air }, &air_neighbors));
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshAndCount(.{ .uniform = .stone }, &air_neighbors));
    var neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.yminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .uniform = .stone }, &neighbor_faces));
    try std.testing.expectEqual([2]usize{ 0, 0 }, try meshAndCount(.{ .uniform = .stone }, &@splat(.{ .uniform = .stone })));

    // A 3x3x3 cube merges each side into one face. Different materials never merge.
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (grid[1..4]) |*plane| for (plane[1..4]) |*row| @memset(row[1..4], .stone);
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));
    grid[2][3][2] = .dirt;
    const counts = try meshAndCount(.{ .grid = &grid }, &air_neighbors);
    try std.testing.expect(counts[0] > 6);

    // A neighbor face hides a cell on the boundary. The x faces store [y][z], the y faces [x][z], the z faces [x][y].
    grid = air_grid;
    grid[0][1][1] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.xminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .grid = &grid }, &neighbor_faces));

    grid = air_grid;
    grid[0][5][5] = .stone;
    var neighbor_face_grid: [ChunkSize][ChunkSize]Block = @splat(@splat(.air));
    neighbor_face_grid[5][5] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.xminus)] = .{ .grid = neighbor_face_grid };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .grid = &grid }, &neighbor_faces));

    // A stone at (7, 3, 31) is hidden by the zplus face cell [7][3].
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
    grid[2][1][1] = .water_16;
    try std.testing.expectEqual([2]usize{ 6, 5 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // A water pool merges like any other material.
    grid = air_grid;
    for (grid[4..8]) |*plane| @memset(plane[2][4..8], .water_16);
    try std.testing.expectEqual([2]usize{ 0, 6 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // A sea's lowered top block on full water shows no face between them, only each level's own four sides.
    grid = air_grid;
    grid[1][1][1] = .water_16;
    grid[1][2][1] = Block.fluidAt(.water_16, Block.sea_surface_level);
    try std.testing.expectEqual([2]usize{ 0, 10 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // Two levels side by side show no face between them, only the higher one's wall down to the lower surface.
    grid = air_grid;
    grid[4][2][4] = .water_16;
    grid[5][2][4] = .water_4;
    try std.testing.expectEqual([2]usize{ 0, 11 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // Water pouring off a step coats the riser below it: one film in front of the riser, from the lower water's
    // surface up, facing away from it.
    var stairs align(Chunk.Encoding.GridAlignment) = air_grid;
    stairs[4][1][4] = .stone;
    stairs[4][2][4] = .water_4;
    stairs[5][0][4] = .stone;
    stairs[5][1][4] = .water_3;
    _ = try meshAndCount(.{ .grid = &stairs }, &air_neighbors);
    var stair_output: Output = .{};
    defer stair_output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, .{ .grid = &stairs }, &air_neighbors, test_grass, &stair_output);
    const stair_water = stair_output.get(.transparent);
    var coats: usize = 0;
    for (0..stair_water.meshletCount()) |index| {
        const header = stair_water.header(index);
        for (stair_water.faces(header)) |face| {
            const entry: meshlet.PaletteEntry = @bitCast(stair_water.paletteEntry(header, face.palette_index));
            if (!entry.coat) continue;
            coats += 1;
            // Every face but the front lies against the riser, on -x.
            if (entry.drop != 0) {
                try std.testing.expectEqual(@backingInt(Direction.xminus) + 1, entry.drop);
                continue;
            }
            try std.testing.expectEqual(Direction.xplus, header.info.direction);
            // The front rises from the water's surface to the block's top.
            try std.testing.expectEqual(3, entry.rise);
            try std.testing.expectEqual(5, face.layer);
        }
    }
    // A lone film is closed: its front, its top, and both ends.
    try std.testing.expectEqual(4, coats);

    // A whole layer of alternating levels has more step walls than the face reserve covers on its own.
    var steps_grid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (&steps_grid, 0..) |*plane, x| for (&plane[2], 0..) |*cell, z| {
        cell.* = if ((x + z) % 2 == 0) .water_16 else .water_4;
    };
    _ = try meshAndCount(.{ .grid = &steps_grid }, &air_neighbors);
    var output: Output = .{};
    defer output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, .{ .grid = &grid }, &air_neighbors, test_grass, &output);
    const water = output.get(.transparent);
    const steps = for (water.group_ends, 0..) |end, direction| {
        if (direction == @backingInt(Direction.xplus)) break water.header(end - 1);
    } else unreachable;
    try std.testing.expectEqual(meshlet.PaletteEntry{ .texture = @intCast(block_indexer.indexOf(Block.water_16)), .rise = 4 }, @as(meshlet.PaletteEntry, @bitCast(water.paletteEntry(steps, water.faces(steps)[water.faces(steps).len - 1].palette_index))));
}

fn meshAllocationFailure(allocator: std.mem.Allocator) !void {
    var grid: BlockGrid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (&grid, 0..) |*plane, x| for (plane, 0..) |*row, y| {
        row[(x + y) % ChunkSize] = .stone;
    };
    grid[3][3][3] = .water_16;
    grid[5][5][9] = .grass;
    var output: Output = .{};
    defer output.deinit(allocator);
    try mesh(allocator, .{ .grid = &grid }, &air_neighbors, test_grass, &output);
}

test "mesh checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, meshAllocationFailure, .{});
}

fn meshUniformAllocationFailure(allocator: std.mem.Allocator) !void {
    var output: Output = .{};
    defer output.deinit(allocator);
    try mesh(allocator, .{ .uniform = .stone }, &air_neighbors, test_grass, &output);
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
        grid[x][y][z] = if (y + 4 < height) .stone else if (y < height) .dirt else if (y == height) .grass else if (y <= 12) .water_16 else .air;
    };
}

/// Prints microseconds per call for each benchmark case. Stdout output makes a `zig test` run report a failed step.
pub fn benchmark(io: std.Io, allocator: std.mem.Allocator, iterations: usize) !void {
    const palette = [_]Block{ .air, .stone, .dirt, .grass, .water_16, .leaves, .sand };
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
        defer output.deinit(allocator);

        // Allocates like ChunkRenderer.addChunk: a stack buffer first, then `allocator`.
        var scratch: [64 * 1024]u8 = undefined;
        const new_start: std.Io.Timestamp = .now(io, .awake);
        for (0..iterations) |_| {
            var scratch_allocator: std.heap.BufferFirstAllocator = .init(&scratch, allocator);
            var timed: Output = .{};
            defer timed.deinit(scratch_allocator.allocator());
            try mesh(scratch_allocator.allocator(), case.encoding, &air_neighbors, test_grass, &timed);
            std.mem.doNotOptimizeAway(timed.get(.@"opaque").words.items.len);
        }
        const new_us = @as(f64, @floatFromInt(new_start.untilNow(io, .awake).nanoseconds)) / per_call / std.time.ns_per_us;
        try mesh(allocator, case.encoding, &air_neighbors, test_grass, &output);
        var face_count: usize = 0;
        var meshlet_count: usize = 0;
        for (&output.meshes.values) |*mesh_value| {
            meshlet_count += mesh_value.meshletCount();
            for (0..mesh_value.meshletCount()) |index| face_count += mesh_value.faces(mesh_value.header(index)).len;
        }

        std.debug.print("mesh {s:<8} {d:>9.1} us/call {d:>6} faces {d:>4} meshlets\n", .{ case.name, new_us, face_count, meshlet_count });
    }
}

/// The `bench` build step sets this variable. The default test step skips the benchmarks.
const bench_env_var = "TERRAFINITY_BENCH";

fn skipUnlessBenchmarking() !void {
    if (!try std.testing.environ.containsUnempty(std.testing.allocator, bench_env_var)) return error.SkipZigTest;
}

test "benchmark mesh phases" {
    try skipUnlessBenchmarking();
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
    var totals: [4]u64 = @splat(0);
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
        var output: Output = .{};
        defer output.deinit(std.testing.allocator);
        const start: std.Io.Timestamp = .now(io, .awake);
        try meshUniform(std.testing.allocator, .stone, &air_neighbors, test_grass, &output);
        totals[3] += @intCast(start.untilNow(io, .awake).nanoseconds);
    }
    std.debug.print("phases ns: masks {d} exposure {d} merge {d} uniform mesh {d}\n", .{ totals[0] / iterations, totals[1] / iterations, totals[2] / iterations, totals[3] / iterations });
}

test "benchmark mesh" {
    try skipUnlessBenchmarking();
    try benchmark(std.testing.io, std.testing.allocator, if (@import("builtin").mode == .debug) 4 else 64);
}

test {
    std.testing.refAllDecls(@This());
}
