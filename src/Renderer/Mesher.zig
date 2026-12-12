//! Greedy chunk mesher: builds exposure bit planes, merges equal-material runs, packs meshlets (see meshlet.zig).

const std = @import("std");

const Block = @import("../world/Block.zig").Block;
const Chunk = @import("../world/Chunk.zig");
const ChunkSize = Chunk.ChunkSize;
const meshlet = @import("meshlet.zig");
const Direction = meshlet.Direction;

/// One bit per cell along a row of a direction's layer.
const Row = @Int(.unsigned, ChunkSize);
/// The block tags of one row of cells along z.
const TagRow = @Vector(ChunkSize, Block.Tag);
/// A chunk-local block position. It can lie one block outside the chunk, where a neighbor face holds the block.
const Position = @Vector(3, i32);
const directions = std.enums.values(Direction);
/// The side walls, where fluid steps and riser films stand.
const side_directions = [_]Direction{ .xplus, .xminus, .zplus, .zminus };
/// The face direction of each header group: the six directions, then grass cells, which sit on +y faces.
const group_directions = directions[0..meshlet.direction_count].* ++ [_]Direction{.yplus};
const block_indexer = std.enums.EnumIndexer(Block);

/// The blocks whose material grows grass (`BlockMaterial.grass_height` above zero).
const GrassBlocks = std.EnumSet(Block);

/// Opaque faces draw in the depth-writing passes. Transparent faces draw in the blended pass.
const Pass = enum { @"opaque", transparent };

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

/// The chunk's block tags, which the exposure and merge steps read as rows.
const Grid = [ChunkSize][ChunkSize][ChunkSize]Block.Tag;
const BlockGrid = [ChunkSize][ChunkSize][ChunkSize]Block;
/// One bit per cell of the chunk, indexed [x][y] with one bit per z unless noted.
const Slab = [ChunkSize][ChunkSize]Row;
/// One exposed-cell plane per direction and layer: row `r` holds the cells at u = r, one bit per v.
const Planes = [meshlet.direction_count]Slab;

/// The cells that show a face, found before any face is made.
const Exposure = struct {
    planes: std.enums.EnumArray(Pass, Planes),
    /// The fluid cells that can show a step wall or a riser film (`appendFluidFaces`).
    fluid_candidates: Slab,
};

/// Per-cell equality masks of the chunk, so merging runs on whole rows of bits.
const CellMasks = struct {
    /// Bit set where the cell equals the +x (`same_x`) or +y (`same_y`) neighbor. The last x or y row is zero.
    same_x: Slab,
    same_y: Slab,
    /// Bit set where the cell equals its +z neighbor. Lane 31 compares the zplus face.
    same_z: Slab,
    /// Indexed [z][x] with one bit per y. Holds `same_x` (`same_x_by_z`) or `same_y` (`same_y_by_z`) transposed per x slice.
    same_x_by_z: Slab,
    same_y_by_z: Slab,
};

/// A face before packing. The entry becomes a palette index in `pack`.
const FaceRecord = struct {
    face: meshlet.Face,
    entry: meshlet.PaletteEntry,
};

/// The faces of one pass, one list per header group.
const Groups = [meshlet.group_count]std.ArrayList(FaceRecord);

/// The chunk's blocks and the neighbor faces around it.
const Blocks = struct {
    grid: *const BlockGrid,
    neighbor_faces: *const [6]Chunk.Encoding.Face,

    /// The block at `position`, which can lie one block outside the chunk on at most one axis, where its neighbor face
    /// holds it. Null past an edge or a corner, where no face reaches.
    fn at(self: Blocks, position: Position) ?Block {
        // A coordinate cannot be both below zero and past the chunk, so `!=` acts as an or.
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
        // The x faces store [y][z], the y faces [x][z], and the z faces [x][y], which are the face's u and v axes.
        return switch (self.neighbor_faces[@backingInt(direction)]) {
            .uniform => |block| block,
            .grid => |*face_grid| face_grid[@intCast(coords[face_axes.u])][@intCast(coords[face_axes.v])],
        };
    }

    /// The block one step toward `direction` from the in-chunk `position`. A grid cell or a face always holds it.
    fn next(self: Blocks, position: Position, direction: Direction) Block {
        return self.at(position + direction.direction()).?;
    }
};

/// Meshes the chunk into `output`, which must be empty. Every exposed opaque top or side face of a block in `grass`
/// that opens onto an invisible block or a fluid also gets a grass cell. On error, `output` stays empty.
pub fn mesh(allocator: std.mem.Allocator, encoding: Chunk.Encoding, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, grass: GrassBlocks, noalias output: *Output) !void {
    errdefer for (&output.meshes.values) |*mesh_value| {
        mesh_value.words.clearRetainingCapacity();
        mesh_value.* = .{ .words = mesh_value.words };
    };

    switch (encoding) {
        .grid => |grid| try meshGrid(allocator, .{ .grid = grid, .neighbor_faces = neighbor_faces }, grass, output),
        .uniform => |block| {
            // An invisible uniform chunk has nothing to mesh. A visible one meshes as a grid of its block.
            if (!block.isVisible()) return;
            const grid: BlockGrid = @splat(@splat(@splat(block)));
            try meshGrid(allocator, .{ .grid = &grid, .neighbor_faces = neighbor_faces }, grass, output);
        },
    }
}

/// Finds the exposed cells, turns them into grass cells, merged faces, and fluid faces, and packs both passes.
fn meshGrid(allocator: std.mem.Allocator, blocks: Blocks, grass: GrassBlocks, output: *Output) !void {
    const cells = std.mem.bytesAsValue(Grid, std.mem.asBytes(blocks.grid));
    var masks: CellMasks = undefined;
    computeCellMasks(cells, blocks.neighbor_faces, &masks);
    var exposure: Exposure = undefined;
    computeExposure(cells, blocks.neighbor_faces, &exposure);

    var groups: std.enums.EnumArray(Pass, Groups) = .initFill(@splat(.empty));
    defer for (&groups.values) |*pass_groups| for (pass_groups) |*group| group.deinit(allocator);
    // Merging consumes the planes, so the grass cells come first. Grass grows only on opaque blocks.
    for (grass_directions) |direction| {
        try appendGrassCells(allocator, blocks, grass, direction, &exposure.planes.getPtr(.@"opaque")[@backingInt(direction)], &groups.getPtr(.@"opaque")[meshlet.grass_group]);
    }
    for (std.enums.values(Pass)) |pass| {
        inline for (directions, exposure.planes.getPtr(pass), groups.getPtr(pass)[0..meshlet.direction_count]) |direction, *layers, *group| {
            for (layers, 0..) |*rows, layer| {
                try mergeLayer(allocator, direction, .{ .blocks = blocks, .masks = &masks, .index = layer }, rows, group);
            }
        }
    }
    // Fluids are transparent.
    try appendFluidFaces(allocator, blocks, &exposure.fluid_candidates, groups.getPtr(.transparent));
    for (std.enums.values(Pass)) |pass| try pack(allocator, groups.getPtr(pass), output.meshes.getPtr(pass));
}

/// The faces grass grows out of: the top and the four sides, never the bottom. Top cells come first, so only one
/// meshlet can mix tops and sides, and grass.task skips a meshlet whose first cell is a side while side grass is off.
const grass_directions = [_]Direction{ .yplus, .xplus, .xminus, .zplus, .zminus };

/// Whether grass grows from a face opening onto `outside`: air, or a fluid it shows through.
fn growsInto(outside: Block) bool {
    return !outside.isVisible() or outside.isFluid();
}

/// Appends a grass cell for every exposed face in `layers` (`direction`'s planes) whose block grows grass and opens
/// onto an invisible block or a fluid, so grass grows into air and water but never against a visible block.
fn appendGrassCells(allocator: std.mem.Allocator, blocks: Blocks, grass: GrassBlocks, direction: Direction, layers: *const Slab, cells: *std.ArrayList(FaceRecord)) !void {
    for (layers, 0..) |*rows, layer| for (rows, 0..) |row, u| {
        var bits = row;
        while (bits != 0) : (bits &= bits - 1) {
            const position = cellPosition(direction, layer, u, @ctz(bits));
            const block = blocks.at(position).?;
            const outside = blocks.next(position, direction);
            if (!grass.contains(block) or !growsInto(outside)) continue;
            const entry: meshlet.GrassEntry = .{
                .texture = @intCast(block_indexer.indexOf(block.base())),
                .direction = direction,
                .water_level = outside.fluidLevel() orelse 0,
            };
            // Every cell sits at its block as a 1x1 +y face (meshlet.grass_group).
            try cells.append(allocator, cellRecord(.yplus, @bitCast(entry), position));
        }
    };
}

/// Returns the neighbor face row that touches the main grid row at (x, y). The z faces ignore `y`.
inline fn getNeighborVec(comptime direction: Direction, neighbor_faces: *const [6]Chunk.Encoding.Face, x: usize, y: usize) TagRow {
    switch (neighbor_faces[@backingInt(direction)]) {
        .uniform => |block| return @splat(@backingInt(block)),
        .grid => |*face_grid| return @bitCast(face_grid[if (direction == .xminus or direction == .xplus) y else x]),
    }
}

/// Bit set where `center` differs from `neighbor` and `neighbor` is transparent, so the face between them can show.
/// Levels of one fluid count as one block, so no face shows between them; `appendStepFaces` fills their steps.
inline fn openMask(center: TagRow, neighbor: TagRow) Row {
    const differs: Row = @bitCast(Block.baseVector(ChunkSize, center) != Block.baseVector(ChunkSize, neighbor));
    const see_through: Row = @bitCast(Block.isTransparentVector(ChunkSize, neighbor));
    return differs & see_through;
}

/// The row of cells at (x, y) as a vector.
inline fn cellRow(cells: *const Grid, x: usize, y: usize) TagRow {
    // Measured faster than coercing the row.
    return @bitCast(cells[x][y]);
}

/// The rows beside the row at (x, y), one per direction. Past the chunk's edge, the neighbor faces hold them.
inline fn neighborRows(cells: *const Grid, neighbor_faces: *const [6]Chunk.Encoding.Face, x: usize, y: usize) [meshlet.direction_count]TagRow {
    const center = cellRow(cells, x, y);
    const zplus_face: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x, undefined);
    const zminus_face: [ChunkSize]Block.Tag = getNeighborVec(.zminus, neighbor_faces, x, undefined);
    return .{
        if (x == ChunkSize - 1) getNeighborVec(.xplus, neighbor_faces, x, y) else cellRow(cells, x + 1, y),
        if (x == 0) getNeighborVec(.xminus, neighbor_faces, x, y) else cellRow(cells, x - 1, y),
        if (y == ChunkSize - 1) getNeighborVec(.yplus, neighbor_faces, x, y) else cellRow(cells, x, y + 1),
        if (y == 0) getNeighborVec(.yminus, neighbor_faces, x, y) else cellRow(cells, x, y - 1),
        std.simd.shiftElementsLeft(center, 1, zplus_face[y]),
        std.simd.shiftElementsRight(center, 1, zminus_face[y]),
    };
}

/// Bit set where a fluid cell can show a step wall, which needs a partial level beside it, or a riser film, which
/// needs a partial level in the cell itself. `appendFluidFaces` checks the exact rules.
inline fn fluidCandidates(center: TagRow, beside: [meshlet.direction_count]TagRow) Row {
    var partial_beside: Row = 0;
    inline for (side_directions) |direction| partial_beside |= @bitCast(Block.isPartialFluidVector(ChunkSize, beside[@backingInt(direction)]));
    const fluid: Row = @bitCast(Block.isFluidVector(ChunkSize, center));
    const partial: Row = @bitCast(Block.isPartialFluidVector(ChunkSize, center));
    return partial | (fluid & partial_beside);
}

/// Compares every grid row once against its +x, +y, and +z neighbors. Merging then needs only bit math.
fn computeCellMasks(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias masks: *CellMasks) void {
    for (0..ChunkSize) |x| {
        const zplus_face: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x, undefined);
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

/// Fills every pass's exposure planes and the fluid candidates. It transposes each x slice's z masks as it completes.
fn computeExposure(cells: *const Grid, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias exposure: *Exposure) void {
    for (0..ChunkSize) |x| {
        // This x slice's z masks, indexed by y with z bits, transposed into the planes below.
        var z_masks: std.enums.EnumArray(Pass, [2][ChunkSize]Row) = undefined;
        for (0..ChunkSize) |y| {
            const center = cellRow(cells, x, y);
            const beside = neighborRows(cells, neighbor_faces, x, y);
            const visible: Row = @bitCast(Block.isVisibleVector(ChunkSize, center));
            const transparent: Row = @bitCast(Block.isTransparentVector(ChunkSize, center));
            inline for (directions, beside) |direction, neighbor| {
                const open = openMask(center, neighbor) & visible;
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
            exposure.fluid_candidates[x][y] = fluidCandidates(center, beside);
        }
        for (std.enums.values(Pass)) |pass| {
            for (z_masks.getPtr(pass), [2]Direction{ .zplus, .zminus }) |*z_rows, direction| {
                for (&exposure.planes.getPtr(pass)[@backingInt(direction)], transpose(z_rows.*)) |*rows, y_bits| rows[x] = y_bits;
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
fn cellPosition(direction: Direction, layer: usize, u: usize, v: usize) Position {
    const face_axes = meshlet.axes(direction);
    var position: [3]i32 = undefined;
    position[face_axes.normal] = @intCast(layer);
    position[face_axes.u] = @intCast(u);
    position[face_axes.v] = @intCast(v);
    return position;
}

/// A one-cell face at `position`, in `direction`'s face coordinates.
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

/// One layer of the chunk in `direction`'s face coordinates.
fn Layer(comptime direction: Direction) type {
    return struct {
        blocks: Blocks,
        masks: *const CellMasks,
        index: usize,

        fn blockAt(self: @This(), u: usize, v: usize) Block {
            return self.blocks.at(cellPosition(direction, self.index, u, v)).?;
        }

        /// Bit v set where cell (u, v) equals cell (u + 1, v).
        fn sameU(self: @This(), u: usize) Row {
            return switch (direction) {
                .xplus, .xminus => self.masks.same_y[self.index][u],
                .yplus, .yminus => self.masks.same_x[u][self.index],
                .zplus, .zminus => self.masks.same_x_by_z[self.index][u],
            };
        }

        /// Bit v set where cell (u, v) equals cell (u, v + 1).
        fn sameV(self: @This(), u: usize) Row {
            return switch (direction) {
                .xplus, .xminus => self.masks.same_z[self.index][u],
                .yplus, .yminus => self.masks.same_z[u][self.index],
                .zplus, .zminus => self.masks.same_y_by_z[self.index][u],
            };
        }
    };
}

/// Greedily merges one layer's exposed cells into equal-block rectangles and clears the cells it covers from `rows`.
fn mergeLayer(allocator: std.mem.Allocator, comptime direction: Direction, layer: Layer(direction), noalias rows: *[ChunkSize]Row, noalias faces: *std.ArrayList(FaceRecord)) !void {
    for (rows, 0..) |*row_bits, u| {
        // Cell v continues a run when the row exposes it and it equals cell v - 1.
        // The u64 keeps the later shift valid at lane 31. The `<< 1` stays in Row width to drop bit 31.
        const continues: u64 = row_bits.* & (layer.sameV(u) << 1);
        while (row_bits.* != 0) {
            const v_start: usize = @ctz(row_bits.*);
            const v_end = v_start + 1 + @ctz(~(continues >> @intCast(v_start + 1)));
            const run: Row = @truncate(((@as(u64, 1) << @intCast(v_end - v_start)) - 1) << @intCast(v_start));

            var u_end: usize = u + 1;
            while (u_end < ChunkSize and rows[u_end] & run == run and layer.sameU(u_end - 1) & run == run) u_end += 1;
            for (rows[u..u_end]) |*row| row.* &= ~run;

            try faces.append(allocator, .{ .entry = paletteEntry(layer.blockAt(u, v_start), 0), .face = .{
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

/// Packs the groups' faces: every header first, then each meshlet's palette and faces.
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
    for (group_directions, groups, &mesh_out.group_ends) |direction, *group, *group_end| {
        var start: usize = 0;
        while (start < group.items.len) : (start += meshlet.max_faces) {
            const header = appendMeshlet(direction, group.items[start..@min(start + meshlet.max_faces, group.items.len)], words);
            @memcpy(words.items[meshlet_index * meshlet.header_words ..][0..meshlet.header_words], std.mem.bytesAsSlice(u32, std.mem.asBytes(&header)));
            meshlet_index += 1;
        }
        group_end.* = @intCast(meshlet_index);
    }
}

/// Appends one meshlet's palette and faces and returns its header with the block bounds.
fn appendMeshlet(direction: Direction, records: []const FaceRecord, words: *std.ArrayList(u32)) meshlet.Header {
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

/// `block`'s palette entry: its texture and material, which every fluid level shares with its source, how far a fluid
/// level's surface sits below the block top, and `rise`, where a step wall's bottom edge starts.
fn paletteEntry(block: Block, rise: u5) meshlet.PaletteEntry {
    const level = block.fluidLevel() orelse Block.max_fluid_level;
    return .{ .texture = @intCast(block_indexer.indexOf(block.base())), .drop = @intCast(Block.max_fluid_level - level), .rise = rise };
}

/// Appends the step walls and riser films of every cell in `candidates` to the direction groups. Both are unmerged
/// one-cell faces.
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

/// Appends a wall toward each side neighbor of the fluid cell at `position` that is a lower level of the same fluid,
/// from that level up to the cell's own. Faces between levels of one fluid never show, so only this wall fills the step,
/// and only the higher cell's chunk makes it, also across a border.
fn appendStepFaces(allocator: std.mem.Allocator, blocks: Blocks, position: Position, groups: *Groups) !void {
    const cell = blocks.at(position).?;
    for (side_directions) |direction| {
        const neighbor = blocks.next(position, direction);
        if (!neighbor.isSameFluid(cell)) continue;
        const lower = neighbor.fluidLevel().?;
        if (lower >= cell.fluidLevel().?) continue;
        try groups[@backingInt(direction)].append(allocator, cellRecord(direction, paletteEntry(cell, lower), position));
    }
}

/// Whether the fluid cell at `position` carries the film of water pouring down the riser toward `wall`: the cell is a
/// partial level with air above it, the riser is solid, and the same fluid lies on top of the riser, which is exactly
/// where `FluidSim` pours over an edge into the lower block. A full cell's water already covers its riser. Cells whose
/// neighbors no face reaches have no film.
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

/// Appends the faces of the film at `position` against `wall` (`hasFilm`): a thin closed sheet of water from the cell's
/// surface up to its top, where the water above begins (`meshlet.PaletteEntry.coat`). The faces are its front, which
/// faces away from the riser, its top, and each end where the next cell along the riser has no film and is not solid.
fn appendFilmFaces(allocator: std.mem.Allocator, blocks: Blocks, position: Position, wall: Direction, groups: *Groups) !void {
    const cell = blocks.at(position).?;
    var entry = paletteEntry(cell, cell.fluidLevel().?);
    entry.coat = true;
    // The film reaches its block's top, so `drop` says which face it is: 0 the front, else 1 plus the wall that the
    // top or the end lies against.
    entry.drop = 0;
    const front = wall.invert();
    try groups[@backingInt(front)].append(allocator, cellRecord(front, entry, position));
    entry.drop = @as(u5, @backingInt(wall)) + 1;
    for (side_directions) |side| {
        if (meshlet.axes(side).normal == meshlet.axes(wall).normal) continue;
        const beside = position + side.direction();
        // A cell that no face reaches, or that is not loaded, counts as solid.
        const next_block = blocks.at(beside) orelse Block.null;
        if (hasFilm(blocks, beside, wall) or next_block == .null or next_block.isSolid()) continue;
        try groups[@backingInt(side)].append(allocator, cellRecord(side, entry, position));
    }
    entry.rise = 0;
    try groups[@backingInt(Direction.yplus)].append(allocator, cellRecord(.yplus, entry, position));
}

/// The pass that draws the face of `block` toward `neighbor`, or null when the face does not show. The tests use it as
/// the reference for `openMask`.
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

/// One face of a packed mesh, with its header group and palette entry.
const MeshFace = struct { group: usize, face: meshlet.Face, entry: u16 };

/// Every face of `mesh_value`, in header order. Asserts what the shaders rely on: each face indexes its palette and lies
/// inside its meshlet's bounds, and every grass cell is a 1x1 face.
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

/// A chunk's faces per pass, as the tests read them.
const TestMesh = struct {
    faces: std.enums.EnumArray(Pass, []MeshFace),

    fn deinit(self: *const TestMesh) void {
        for (self.faces.values) |faces| std.testing.allocator.free(faces);
    }

    /// The face count of each pass, grass cells included.
    fn counts(self: *const TestMesh) [2]usize {
        return .{ self.faces.get(.@"opaque").len, self.faces.get(.transparent).len };
    }
};

/// Meshes the chunk and asserts that the faces cover exactly the exposed cells with the right material.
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

/// Asserts that the merged faces of each pass cover every exposed cell once, with the cell's palette entry.
fn checkCoverage(blocks: Blocks, test_mesh: *const TestMesh) void {
    for (std.enums.values(Pass)) |pass| {
        var covered: [meshlet.direction_count][ChunkSize][ChunkSize][ChunkSize]bool = @splat(@splat(@splat(@splat(false))));
        for (test_mesh.faces.get(pass)) |mesh_face| {
            if (mesh_face.group == meshlet.grass_group) continue;
            const entry: meshlet.PaletteEntry = @bitCast(mesh_face.entry);
            // A step wall fills the gap above a lower level beside it, and a riser film covers a riser, not an exposed
            // cell.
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

/// The water level of the grass cell growing from `direction` of the block at `position`, or null when none grows.
fn grassWaterLevel(faces: []const MeshFace, position: Position, direction: Direction) ?u5 {
    for (faces) |mesh_face| {
        if (mesh_face.group != meshlet.grass_group) continue;
        const entry: meshlet.GrassEntry = @bitCast(mesh_face.entry);
        const face = mesh_face.face;
        if (entry.direction == direction and @reduce(.And, cellPosition(.yplus, face.layer, face.u, face.v) == position)) return entry.water_level;
    }
    return null;
}

/// How many grass cells of `faces` grow from `direction`.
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

    // A neighbor face covers the top of a uniform grass chunk, so only its sides grow grass.
    var covered_neighbors = air_neighbors;
    covered_neighbors[@backingInt(Direction.yplus)] = .{ .uniform = .stone };
    const covered = try meshForTest(.{ .uniform = .grass }, &covered_neighbors);
    defer covered.deinit();
    try std.testing.expectEqual(0, grassCount(covered.faces.get(.@"opaque"), .yplus));
    try std.testing.expectEqual(ChunkSize * ChunkSize, grassCount(covered.faces.get(.@"opaque"), .xplus));
}

/// The face count of each pass for the chunk.
fn meshCounts(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) ![2]usize {
    const result = try meshForTest(encoding, neighbor_faces);
    defer result.deinit();
    return result.counts();
}

test "MeshBehavior - greedy merging and neighbor culling" {
    // A uniform chunk merges each exposed side into one face, and a stone neighbor hides its side.
    try std.testing.expectEqual([2]usize{ 0, 0 }, try meshCounts(.{ .uniform = .air }, &air_neighbors));
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshCounts(.{ .uniform = .stone }, &air_neighbors));
    var neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.yminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshCounts(.{ .uniform = .stone }, &neighbor_faces));
    try std.testing.expectEqual([2]usize{ 0, 0 }, try meshCounts(.{ .uniform = .stone }, &@splat(.{ .uniform = .stone })));

    // A 3x3x3 cube merges each side into one face. Different materials never merge.
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    for (grid[1..4]) |*plane| for (plane[1..4]) |*row| @memset(row[1..4], .stone);
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshCounts(.{ .grid = &grid }, &air_neighbors));
    grid[2][3][2] = .dirt;
    try std.testing.expect((try meshCounts(.{ .grid = &grid }, &air_neighbors))[0] > 6);

    // A neighbor face hides a cell on the boundary. The x faces store [y][z], the y faces [x][z], the z faces [x][y].
    grid = air_grid;
    grid[0][1][1] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.xminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshCounts(.{ .grid = &grid }, &neighbor_faces));

    grid = air_grid;
    grid[0][5][5] = .stone;
    var neighbor_face_grid: [ChunkSize][ChunkSize]Block = @splat(@splat(.air));
    neighbor_face_grid[5][5] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.xminus)] = .{ .grid = neighbor_face_grid };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshCounts(.{ .grid = &grid }, &neighbor_faces));

    // A stone at (7, 3, 31) is hidden by the zplus face cell [7][3].
    grid = air_grid;
    grid[7][3][ChunkSize - 1] = .stone;
    neighbor_face_grid = @splat(@splat(.air));
    neighbor_face_grid[7][3] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(Direction.zplus)] = .{ .grid = neighbor_face_grid };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshCounts(.{ .grid = &grid }, &neighbor_faces));
}

test "MeshBehavior - transparent routing" {
    // The stone face against the water stays. The mesher culls the water face against the stone.
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    grid[1][1][1] = .stone;
    grid[2][1][1] = .water_16;
    try std.testing.expectEqual([2]usize{ 6, 5 }, try meshCounts(.{ .grid = &grid }, &air_neighbors));

    // A water pool merges like any other material.
    grid = air_grid;
    for (grid[4..8]) |*plane| @memset(plane[2][4..8], .water_16);
    try std.testing.expectEqual([2]usize{ 0, 6 }, try meshCounts(.{ .grid = &grid }, &air_neighbors));

    // A sea's lowered top block on full water shows no face between them, only each level's own four sides.
    grid = air_grid;
    grid[1][1][1] = .water_16;
    grid[1][2][1] = Block.fluidAt(.water_16, Block.sea_surface_level);
    try std.testing.expectEqual([2]usize{ 0, 10 }, try meshCounts(.{ .grid = &grid }, &air_neighbors));

    // Two levels side by side show no face between them, only the higher one's wall down to the lower surface.
    grid = air_grid;
    grid[4][2][4] = .water_16;
    grid[5][2][4] = .water_4;
    const steps = try meshForTest(.{ .grid = &grid }, &air_neighbors);
    defer steps.deinit();
    try std.testing.expectEqual([2]usize{ 0, 11 }, steps.counts());
    const step_entry: meshlet.PaletteEntry = .{ .texture = @intCast(block_indexer.indexOf(Block.water_16)), .rise = 4 };
    var step_count: usize = 0;
    for (steps.faces.get(.transparent)) |mesh_face| {
        if (@as(meshlet.PaletteEntry, @bitCast(mesh_face.entry)) != step_entry) continue;
        try std.testing.expectEqual(@backingInt(Direction.xplus), mesh_face.group);
        step_count += 1;
    }
    try std.testing.expectEqual(1, step_count);

    // Water pouring off a step coats the riser below it: one film in front of the riser, from the lower water's
    // surface up, facing away from it.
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
        // Every face but the front lies against the riser, on -x.
        if (entry.drop != 0) {
            try std.testing.expectEqual(@backingInt(Direction.xminus) + 1, entry.drop);
            continue;
        }
        try std.testing.expectEqual(@backingInt(Direction.xplus), mesh_face.group);
        // The front rises from the water's surface to the block's top.
        try std.testing.expectEqual(3, entry.rise);
        try std.testing.expectEqual(5, mesh_face.face.layer);
    }
    // A lone film is closed: its front, its top, and both ends.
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

/// Fills `grid` with a wavy terrain profile for the benchmarks.
fn fillTerrainGrid(grid: *BlockGrid) void {
    for (grid, 0..) |*plane, x| for (plane, 0..) |*row, y| for (row, 0..) |*cell, z| {
        const fx: f32 = @floatFromInt(x);
        const fz: f32 = @floatFromInt(z);
        const height: usize = @intFromFloat(14.0 + 5.0 * @sin(fx * 0.31) + 4.0 * @cos(fz * 0.23 + fx * 0.07) + 2.0 * @sin(fz * 0.9));
        cell.* = if (y + 4 < height) .stone else if (y < height) .dirt else if (y == height) .grass else if (y <= 12) .water_16 else .air;
    };
}

/// Prints microseconds per call for each benchmark case. Stdout output makes a `zig test` run report a failed step.
fn benchmark(io: std.Io, allocator: std.mem.Allocator, iterations: usize) !void {
    const palette = [_]Block{ .air, .stone, .dirt, .grass, .water_16, .leaves, .sand };
    var noise: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    var terrain: BlockGrid align(Chunk.Encoding.GridAlignment) = undefined;
    for (&noise, 0..) |*plane, x| for (plane, 0..) |*row, y| for (row, 0..) |*cell, z| {
        cell.* = palette[(x * 7 + y * 13 + z * 29) % palette.len];
    };
    fillTerrainGrid(&terrain);
    const cases = [_]struct { name: []const u8, encoding: Chunk.Encoding }{
        .{ .name = "uniform", .encoding = .{ .uniform = .stone } },
        .{ .name = "noise", .encoding = .{ .grid = &noise } },
        .{ .name = "terrain", .encoding = .{ .grid = &terrain } },
    };
    const per_call: f64 = @floatFromInt(iterations);
    for (&cases) |case| {
        // Allocates like ChunkRenderer.addChunk: a stack buffer first, then `allocator`.
        var scratch: [64 * 1024]u8 = undefined;
        const start: std.Io.Timestamp = .now(io, .awake);
        for (0..iterations) |_| {
            var scratch_allocator: std.heap.BufferFirstAllocator = .init(&scratch, allocator);
            var timed: Output = .{};
            defer timed.deinit(scratch_allocator.allocator());
            try mesh(scratch_allocator.allocator(), case.encoding, &air_neighbors, test_grass, &timed);
            std.mem.doNotOptimizeAway(timed.get(.@"opaque").words.items.len);
        }
        const us_per_call = @as(f64, @floatFromInt(start.untilNow(io, .awake).nanoseconds)) / per_call / std.time.ns_per_us;

        var output: Output = .{};
        defer output.deinit(allocator);
        try mesh(allocator, case.encoding, &air_neighbors, test_grass, &output);
        var face_count: usize = 0;
        var meshlet_count: usize = 0;
        for (&output.meshes.values) |*mesh_value| {
            meshlet_count += mesh_value.meshletCount();
            for (0..mesh_value.meshletCount()) |index| face_count += mesh_value.faces(mesh_value.header(index)).len;
        }
        std.debug.print("mesh {s:<8} {d:>9.1} us/call {d:>6} faces {d:>4} meshlets\n", .{ case.name, us_per_call, face_count, meshlet_count });
    }
}

/// The `bench` build step sets this variable. The default test step skips the benchmarks.
const bench_env_var = "TERRAFINITY_BENCH";

test "benchmark mesh" {
    if (!try std.testing.environ.containsUnempty(std.testing.allocator, bench_env_var)) return error.SkipZigTest;
    try benchmark(std.testing.io, std.testing.allocator, if (@import("builtin").mode == .debug) 4 else 64);
    std.debug.print("--- old\n", .{}); // TEMP
    try @import("MesherOld.zig").benchmark(std.testing.io, std.testing.allocator, if (@import("builtin").mode == .debug) 4 else 64); // TEMP
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("mesher_diff_test.zig");
}
