//! Greedy chunk mesher: builds exposure bit planes, merges equal-material runs, packs meshlets (see meshlet.zig).

const std = @import("std");

const Block = @import("../world/Block.zig").Block;
const Chunk = @import("../world/Chunk.zig");
const ChunkSize = Chunk.ChunkSize;
const meshlet = @import("meshlet.zig");
const old_mesher = @import("old_mesher.zig");
const Direction = meshlet.Direction;
const FaceRotation = Chunk.Encoding.FaceRotation;

/// One bit per cell along a row of a direction's layer.
const Row = @Int(.unsigned, ChunkSize);
const Coord = @Int(.unsigned, std.math.log2_int(usize, ChunkSize));
const directions = std.enums.values(Direction);
const block_indexer = std.enums.EnumIndexer(Block);

/// Opaque faces draw in the depth-writing passes. Transparent faces draw in the blended pass.
pub const Pass = enum { @"opaque", transparent };

/// The meshes one chunk produces, one per pass.
pub const Output = struct {
    meshes: std.enums.EnumArray(Pass, meshlet.Mesh) = .initFill(.{}),

    pub fn deinit(self: *Output, allocator: std.mem.Allocator) void {
        for (&self.meshes.values) |*mesh_value| mesh_value.deinit(allocator);
    }

    pub fn get(self: *const Output, pass: Pass) *const meshlet.Mesh {
        return self.meshes.getPtrConst(pass);
    }
};

/// Exposed cells per pass, direction, and layer: row `r` holds the cells at u = r, one bit per v.
const Exposure = std.enums.EnumArray(Pass, [meshlet.direction_count][ChunkSize][ChunkSize]Row);

/// A merged quad before packing. The material resolves to a palette index later.
const FaceRecord = struct {
    face: meshlet.Face,
    material: Block.Tag,
};

/// Read access to the chunk's blocks, whichever encoding stores them.
const Source = union(enum) {
    grid: *const [ChunkSize][ChunkSize][ChunkSize]Block.Tag,
    uniform: Block.Tag,

    fn row(self: Source, x: usize, y: usize) @Vector(ChunkSize, Block.Tag) {
        return switch (self) {
            // Measured faster than coercing the row.
            .grid => |grid| @bitCast(grid[x][y]),
            .uniform => |tag| @splat(tag),
        };
    }
};

/// Meshes the chunk into `output`, which must be empty; on error `output` is left empty.
pub fn mesh(allocator: std.mem.Allocator, encoding: Chunk.Encoding, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias output: *Output) !void {
    const source: Source = switch (encoding) {
        .uniform => |block| blk: {
            // An invisible or fully covered uniform chunk has nothing to mesh.
            if (!block.isVisible() or !uniformChunkExposed(block, neighbor_faces)) return;
            break :blk .{ .uniform = @backingInt(block) };
        },
        .grid => |grid| .{ .grid = @ptrCast(grid) },
    };

    errdefer for (&output.meshes.values) |*mesh_value| {
        mesh_value.words.clearRetainingCapacity();
        mesh_value.* = .{ .words = mesh_value.words };
    };

    var exposure: Exposure = undefined;
    computeExposure(source, neighbor_faces, &exposure);

    var records: std.ArrayList(FaceRecord) = .empty;
    defer records.deinit(allocator);
    for (std.enums.values(Pass)) |pass| {
        records.clearRetainingCapacity();
        const planes = exposure.getPtr(pass);
        // Every merged face covers at least one exposed cell.
        var cell_count: usize = 0;
        for (std.mem.bytesAsSlice(Row, std.mem.asBytes(planes))) |row| cell_count += @popCount(row);
        try records.ensureUnusedCapacity(allocator, cell_count);

        var record_ends: [meshlet.direction_count]usize = undefined;
        for (directions, planes, &record_ends) |direction, *layers, *record_end| {
            for (layers, 0..) |*rows, layer| greedyLayer(source, direction, @intCast(layer), rows, &records);
            record_end.* = records.items.len;
        }
        try pack(allocator, records.items, record_ends, output.meshes.getPtr(pass));
    }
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
inline fn getNeighborVec(comptime rotation: FaceRotation, neighbor_faces: *const [6]Chunk.Encoding.Face, x: usize, y: usize) @Vector(ChunkSize, Block.Tag) {
    switch (neighbor_faces[@backingInt(rotation)]) {
        .uniform => |block| return @splat(@backingInt(block)),
        .grid => |*face_grid| return @bitCast(face_grid[if (rotation == .xminus or rotation == .xplus) y else x]),
    }
}

/// `row` shifted one lane toward +z (plus) or -z, with `edge` in the vacated lane.
inline fn shiftRow(comptime plus: bool, row: @Vector(ChunkSize, Block.Tag), edge: Block.Tag) @Vector(ChunkSize, Block.Tag) {
    return if (plus)
        std.simd.shiftElementsLeft(row, 1, edge)
    else
        std.simd.shiftElementsRight(row, 1, edge);
}

/// Fills every pass's exposure planes; each x-slice's z masks are transposed as it completes.
fn computeExposure(source: Source, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias exposure: *Exposure) void {
    for (&exposure.values) |*planes| planes.* = @splat(@splat(@splat(0)));

    for (0..ChunkSize) |x| {
        // This x-slice's z masks, indexed by y with z bits, transposed into the planes below.
        var z_column: std.enums.EnumArray(Pass, [2][ChunkSize]Row) = .initFill(@splat(@splat(0)));
        const zminus_neighbors: [ChunkSize]Block.Tag = getNeighborVec(.zminus, neighbor_faces, x, undefined);
        const zplus_neighbors: [ChunkSize]Block.Tag = getNeighborVec(.zplus, neighbor_faces, x, undefined);
        for (0..ChunkSize) |y| {
            const center_row = source.row(x, y);
            const ones_visible: Row = @bitCast(Block.isVisibleVector(ChunkSize, center_row));
            if (ones_visible == 0) continue;
            const ones_transparent: Row = @bitCast(Block.isTransparentVector(ChunkSize, center_row));
            const neighbor_rows: [meshlet.direction_count]@Vector(ChunkSize, Block.Tag) = .{
                if (x == ChunkSize - 1) getNeighborVec(.xplus, neighbor_faces, x, y) else source.row(x + 1, y),
                if (x == 0) getNeighborVec(.xminus, neighbor_faces, x, y) else source.row(x - 1, y),
                if (y == ChunkSize - 1) getNeighborVec(.yplus, neighbor_faces, x, y) else source.row(x, y + 1),
                if (y == 0) getNeighborVec(.yminus, neighbor_faces, x, y) else source.row(x, y - 1),
                shiftRow(true, center_row, zplus_neighbors[y]),
                shiftRow(false, center_row, zminus_neighbors[y]),
            };
            inline for (neighbor_rows, directions) |neighbor_row, direction| {
                const masks = meshMany(ChunkSize, center_row, ones_visible, ones_transparent, neighbor_row);
                inline for (std.enums.values(Pass), masks) |pass, mask| {
                    const planes = exposure.getPtr(pass);
                    const d = @backingInt(direction);
                    switch (direction) {
                        .xplus, .xminus => planes[d][x][y] = mask,
                        .yplus, .yminus => planes[d][y][x] = mask,
                        .zplus, .zminus => z_column.getPtr(pass)[d - @backingInt(Direction.zplus)][y] = mask,
                    }
                }
            }
        }
        for (std.enums.values(Pass)) |pass| {
            for (z_column.getPtr(pass), [2]Direction{ .zplus, .zminus }) |*slice, direction| {
                const layers = &exposure.getPtr(pass)[@backingInt(direction)];
                for (layers, transpose(slice.*)) |*rows, y_bits| rows[x] = y_bits;
            }
        }
    }
}

/// Transposes a square bit matrix: bit c of row r moves to bit r of row c.
fn transpose(matrix: [ChunkSize]Row) [ChunkSize]Row {
    var result: [ChunkSize]Row = @splat(0);
    for (matrix, 0..) |row, r| {
        var bits = row;
        while (bits != 0) : (bits &= bits - 1) {
            result[@ctz(bits)] |= @as(Row, 1) << @intCast(r);
        }
    }
    return result;
}

/// Chunk position of the cell at (layer, u, v) in `direction`'s face coordinates.
fn cellPosition(direction: Direction, layer: Coord, u: Coord, v: Coord) [3]Coord {
    const face_axes = meshlet.axes(direction);
    var position: [3]Coord = undefined;
    position[face_axes.normal] = layer;
    position[face_axes.u] = u;
    position[face_axes.v] = v;
    return position;
}

/// The 32-lane row of `cells` at `offset`, which must address v = 0 of the row.
inline fn rowVector(cells: [*]const Block.Tag, offset: usize) @Vector(ChunkSize, Block.Tag) {
    return @bitCast(cells[offset..][0..ChunkSize].*);
}

/// Reads one layer in `direction`'s face coordinates, comparing whole v rows at once.
fn Layer(comptime direction: Direction, comptime uniform: bool) type {
    return struct {
        const axes = meshlet.axes(direction);
        const strides = [3]usize{ ChunkSize * ChunkSize, ChunkSize, 1 };
        const layer_stride = strides[axes.normal];
        const u_stride = strides[axes.u];
        const v_stride = strides[axes.v];
        material: Block.Tag,
        cells: [*]const Block.Tag,

        inline fn at(self: @This(), layer: usize, u: usize, v: usize) Block.Tag {
            return if (uniform) self.material else self.cells[layer * layer_stride + u * u_stride + v * v_stride];
        }

        inline fn materialMask(self: @This(), layer: usize, u: usize, material: Block.Tag) Row {
            return @bitCast(rowVector(self.cells, layer * layer_stride + u * u_stride) ==
                @as(@Vector(ChunkSize, Block.Tag), @splat(material)));
        }

        /// Exclusive end of the material run that starts at the exposed cell `v_start`.
        inline fn runEnd(self: @This(), layer: usize, u: usize, v_start: usize, exposed: Row, material: Block.Tag) usize {
            if (comptime !uniform and v_stride == 1) {
                return v_start + @as(usize, @ctz(~((self.materialMask(layer, u, material) & exposed) >> @intCast(v_start))));
            }
            var v = v_start;
            while (v < ChunkSize and exposed & (@as(Row, 1) << @intCast(v)) != 0 and self.at(layer, u, v) == material) v += 1;
            return v;
        }

        /// Whether `u`'s exposed run (masked by `run`) is all `material`.
        inline fn matches(self: @This(), layer: usize, u: usize, v_start: usize, v_end: usize, run: Row, material: Block.Tag) bool {
            if (comptime uniform) return true;
            if (comptime v_stride != 1) {
                for (v_start..v_end) |v| if (self.at(layer, u, v) != material) return false;
                return true;
            }
            return self.materialMask(layer, u, material) & run == run;
        }
    };
}

/// Greedily merges one direction layer's exposed cells into equal-material rectangles; `records` must fit one face per exposed cell.
fn greedyLayer(source: Source, direction: Direction, layer: Coord, noalias rows: *[ChunkSize]Row, noalias records: *std.ArrayList(FaceRecord)) void {
    switch (source) {
        .uniform => |material| switch (direction) {
            inline else => |d| mergeLayer(Layer(d, true){ .material = material, .cells = undefined }, layer, rows, records),
        },
        .grid => |grid| switch (direction) {
            inline else => |d| mergeLayer(Layer(d, false){ .material = undefined, .cells = @ptrCast(grid) }, layer, rows, records),
        },
    }
}

fn mergeLayer(reader: anytype, layer: Coord, noalias rows: *[ChunkSize]Row, noalias records: *std.ArrayList(FaceRecord)) void {
    for (0..ChunkSize) |u| {
        while (rows[u] != 0) {
            const v_start = @ctz(rows[u]);
            const material = reader.at(layer, u, v_start);
            const v_end = reader.runEnd(layer, u, v_start, rows[u], material);
            const run: Row = @truncate(((@as(u64, 1) << @as(u6, @intCast(v_end - v_start))) - 1) << @intCast(v_start));

            var u_end: usize = u + 1;
            while (u_end < ChunkSize and rows[u_end] & run == run and
                reader.matches(layer, u_end, v_start, v_end, run, material)) u_end += 1;
            for (rows[u..u_end]) |*row| row.* &= ~run;

            records.appendAssumeCapacity(.{ .material = material, .face = .{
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
    inline for (directions, 0..) |direction, direction_index| {
        const record_end = record_ends[direction_index];
        var chunk_start = record_start;
        while (chunk_start < record_end) : (chunk_start += meshlet.max_faces) {
            const chunk = records[chunk_start..@min(chunk_start + meshlet.max_faces, record_end)];
            const header = appendMeshlet(direction, chunk, words);
            @memcpy(words.items[meshlet_index * meshlet.header_words ..][0..meshlet.header_words], std.mem.bytesAsSlice(u32, std.mem.asBytes(&header)));
            meshlet_index += 1;
        }
        mesh_out.direction_ends[direction_index] = @intCast(meshlet_index);
        record_start = record_end;
    }
    mesh_out.meshlet_count = @intCast(meshlet_count);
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
    words.appendSliceAssumeCapacity(@ptrCast(faces[0..chunk.len]));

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

/// Exposed lanes of `one` against `two`, as masks for the opaque and transparent passes.
fn meshMany(comptime len: usize, one: @Vector(len, Block.Tag), ones_visible: @Int(.unsigned, len), ones_transparent: @Int(.unsigned, len), two: @Vector(len, Block.Tag)) [2]@Int(.unsigned, len) {
    const LenInt = @Int(.unsigned, len);
    const not_same: LenInt = @bitCast(one != two);
    if (not_same == 0) return .{ 0, 0 };
    const twos_transparent: LenInt = @bitCast(Block.isTransparentVector(len, two));
    const valid_face = not_same & ones_visible & twos_transparent;
    comptime std.debug.assert(@backingInt(Pass.@"opaque") == 0);
    return .{ valid_face & ~ones_transparent, valid_face & ones_transparent };
}

test "Compare meshMany vs meshOne" {
    for (std.enums.values(Block)) |one| for (std.enums.values(Block)) |two| {
        const v_one: @Vector(1, Block.Tag) = @splat(@backingInt(one));
        const v_two: @Vector(1, Block.Tag) = @splat(@backingInt(two));
        const ones_visible: @Int(.unsigned, 1) = @bitCast(Block.isVisibleVector(1, v_one));
        const ones_transparent: @Int(.unsigned, 1) = @bitCast(Block.isTransparentVector(1, v_one));
        const opaque_mask, const transparent_mask = meshMany(1, v_one, ones_visible, ones_transparent, v_two);
        const actual: ?Pass = if (opaque_mask == 0 and transparent_mask == 0) null else if (transparent_mask == 1) .transparent else .@"opaque";
        try std.testing.expectEqual(meshOne(one, two), actual);
    };
}

test "transpose moves every bit across the diagonal" {
    var matrix: [ChunkSize]Row = @splat(0);
    matrix[3] = 0b1010;
    matrix[31] = 1 << 31 | 1;
    const result = transpose(matrix);
    try std.testing.expectEqual(@as(Row, 1 << 3), result[1]);
    try std.testing.expectEqual(@as(Row, 1 << 3), result[3]);
    try std.testing.expectEqual(@as(Row, 1 << 31), result[0]);
    try std.testing.expectEqual(@as(Row, 1 << 31), result[31]);
    try std.testing.expectEqual(matrix, transpose(result));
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

/// Asserts the meshes cover exactly the exposed cells with the right material (for fuzz).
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
                    for (0..@as(usize, face.u_extent_minus_one) + 1) |du| for (0..@as(usize, face.v_extent_minus_one) + 1) |dv| {
                        const position = cellPosition(direction, face.layer, @intCast(@as(usize, face.u) + du), @intCast(@as(usize, face.v) + dv));
                        const bounds = header.bounds;
                        for (position, [3]u5{ bounds.min_x, bounds.min_y, bounds.min_z }, [3]u5{ bounds.max_x, bounds.max_y, bounds.max_z }) |p, lo, hi|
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
        std.debug.assert(direction_start == mesh_value.meshlet_count);

        const wanted: ?Pass = pass;
        for (directions) |direction| for (0..ChunkSize) |x| for (0..ChunkSize) |y| for (0..ChunkSize) |z| {
            const exposed = meshOne(cellAt(encoding, .{ x, y, z }), neighborBlock(encoding, neighbor_faces, .{ x, y, z }, direction)) == wanted;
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
    var counts: [2]usize = .{ 0, 0 };
    for (std.enums.values(Pass), &counts) |pass, *count| {
        const mesh_value = output.get(pass);
        for (0..mesh_value.meshlet_count) |index| count.* += mesh_value.faces(mesh_value.header(index)).len;
    }
    return counts;
}

test "MeshBehavior - uniform chunks merge each side into one face" {
    try std.testing.expectEqual([2]usize{ 0, 0 }, try meshAndCount(.{ .uniform = .air }, &air_neighbors));
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshAndCount(.{ .uniform = .stone }, &air_neighbors));

    // A stone neighbor below hides the whole bottom side.
    var neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(FaceRotation.yminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .uniform = .stone }, &neighbor_faces));
}

test "MeshBehavior - greedy merging and culling" {
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    grid[1][1][1] = .stone;
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // Two adjacent blocks hide their shared faces and merge the four long sides.
    grid[2][1][1] = .stone;
    try std.testing.expectEqual([2]usize{ 6, 0 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // A 3x3x3 cube merges each side into one face.
    grid = air_grid;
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
    neighbor_faces[@backingInt(FaceRotation.xminus)] = .{ .uniform = .stone };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .grid = &grid }, &neighbor_faces));

    grid = air_grid;
    grid[0][5][5] = .stone;
    var neighbor_face_grid: [ChunkSize][ChunkSize]Block = @splat(@splat(.air));
    neighbor_face_grid[5][5] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(FaceRotation.xminus)] = .{ .grid = neighbor_face_grid };
    try std.testing.expectEqual([2]usize{ 5, 0 }, try meshAndCount(.{ .grid = &grid }, &neighbor_faces));

    // The z faces store [x][y]: a stone at (7, 3, 31) is hidden by the zplus face cell [7][3].
    grid = air_grid;
    grid[7][3][ChunkSize - 1] = .stone;
    neighbor_face_grid = @splat(@splat(.air));
    neighbor_face_grid[7][3] = .stone;
    neighbor_faces = air_neighbors;
    neighbor_faces[@backingInt(FaceRotation.zplus)] = .{ .grid = neighbor_face_grid };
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
    var grid: [ChunkSize][ChunkSize][ChunkSize]Block align(Chunk.Encoding.GridAlignment) = air_grid;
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

test "FuzzMesh" {
    try std.testing.fuzz({}, testOne, .{});
}

fn testOne(_: void, smith: *std.testing.Smith) !void {
    var grid: [ChunkSize][ChunkSize][ChunkSize]Block align(Chunk.Encoding.GridAlignment) = undefined;
    const main_grid: Chunk.Encoding = .fuzzerMakeEncoding(&grid, smith);
    const neighbor_faces: [6]Chunk.Encoding.Face = smith.value([6]Chunk.Encoding.Face);
    _ = try meshAndCount(main_grid, &neighbor_faces);
}

/// Prints microseconds per call for the current mesher and the pre-rewrite one (`old_mesher.zig`); stdout output makes a `zig test` run report a failed step.
pub fn benchmark(io: std.Io, allocator: std.mem.Allocator, iterations: usize) !void {
    const Grid = [ChunkSize][ChunkSize][ChunkSize]Block;
    const neighbors: [6]Chunk.Encoding.Face = @splat(.{ .uniform = .air });
    const palette = [_]Block{ .air, .stone, .dirt, .grass, .water, .leaves, .sand };
    var noise: Grid align(Chunk.Encoding.GridAlignment) = undefined;
    var terrain: Grid align(Chunk.Encoding.GridAlignment) = undefined;
    for (0..ChunkSize) |x| for (0..ChunkSize) |y| for (0..ChunkSize) |z| {
        noise[x][y][z] = palette[(x * 7 + y * 13 + z * 29) % palette.len];
        const fx: f32 = @floatFromInt(x);
        const fz: f32 = @floatFromInt(z);
        const h: usize = @intFromFloat(14.0 + 5.0 * @sin(fx * 0.31) + 4.0 * @cos(fz * 0.23 + fx * 0.07) + 2.0 * @sin(fz * 0.9));
        terrain[x][y][z] = if (y + 4 < h) .stone else if (y < h) .dirt else if (y == h) .grass else if (y <= 12) .water else .air;
    };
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

        const new_start: std.Io.Timestamp = .now(io, .awake);
        for (0..iterations) |_| {
            output.deinit(allocator);
            output = .{};
            try mesh(allocator, case.encoding, &neighbors, &output);
            std.mem.doNotOptimizeAway(output.get(.@"opaque").words.items.len);
        }
        const new_us = @as(f64, @floatFromInt(new_start.untilNow(io, .awake).nanoseconds)) / per_call / std.time.ns_per_us;

        const old_start: std.Io.Timestamp = .now(io, .awake);
        for (0..iterations) |_| {
            for (&old_faces) |*faces| faces.clearRetainingCapacity();
            try old_mesher.mesh(allocator, case.encoding, &neighbors, &old_faces[0], &old_faces[1]);
            std.mem.doNotOptimizeAway(old_faces[0].items.len + old_faces[1].items.len);
        }
        const old_us = @as(f64, @floatFromInt(old_start.untilNow(io, .awake).nanoseconds)) / per_call / std.time.ns_per_us;

        std.debug.print("mesh {s:<8} new {d:>9.1} us/call   old(u64) {d:>9.1} us/call\n", .{ case.name, new_us, old_us });
    }
}

test "benchmark mesh" {
    try benchmark(std.testing.io, std.testing.allocator, if (@import("builtin").mode == .debug) 4 else 64);
}

test {
    std.testing.refAllDecls(@This());
}
