//! Benchmark-only reference: the first 2D greedy meshlet mesher, before optimization.
//! Greedy chunk mesher. Builds one exposure bit plane per direction and layer, merges
//! equal-material runs in both in-plane axes, and packs the quads into directional
//! meshlets (see meshlet.zig).

const std = @import("std");

const Block = @import("../world/Block.zig").Block;
const Chunk = @import("../world/Chunk.zig");
const ChunkSize = Chunk.ChunkSize;
const meshlet = @import("../Renderer/meshlet.zig");
const Direction = meshlet.Direction;
const FaceRotation = Chunk.Encoding.FaceRotation;

/// One bit per cell along a row of a direction's layer.
const Row = @Int(.unsigned, ChunkSize);
const Coord = @Int(.unsigned, std.math.log2_int(usize, ChunkSize));
const directions = std.enums.values(Direction);

/// Opaque faces draw in the depth-writing passes; transparent ones in the blended pass.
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

/// Exposed cells per pass, direction, and layer; row `r` of a layer holds the cells at
/// u = r, one bit per v (see `meshlet.axes`).
const Exposure = std.enums.EnumArray(Pass, [meshlet.direction_count][ChunkSize][ChunkSize]Row);

/// A merged quad before packing; the material resolves to a palette index later.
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

    fn tagAt(self: Source, position: [3]usize) Block.Tag {
        return switch (self) {
            .grid => |grid| grid[position[0]][position[1]][position[2]],
            .uniform => |tag| tag,
        };
    }
};

/// Meshes the chunk against its neighbors' touching faces into `output`, which must be
/// empty. On error `output` is left empty, so a failed mesh never uploads partially.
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
        try records.ensureUnusedCapacity(allocator, exposedCellCount(planes));

        var record_ends: [meshlet.direction_count]usize = undefined;
        for (directions, planes, &record_ends) |direction, *layers, *record_end| {
            for (layers, 0..) |*rows, layer| greedyLayer(source, direction, @intCast(layer), rows, &records);
            record_end.* = records.items.len;
        }
        try pack(allocator, records.items, record_ends, output.meshes.getPtr(pass));
    }
}

/// Upper bound on the faces a pass can emit: every merged face covers at least one cell.
fn exposedCellCount(planes: *const [meshlet.direction_count][ChunkSize][ChunkSize]Row) usize {
    var count: usize = 0;
    for (planes) |*layers| {
        for (layers) |*rows| {
            for (rows) |row| count += @popCount(row);
        }
    }
    return count;
}

fn uniformChunkExposed(main_block: Block, neighbor_faces: *const [6]Chunk.Encoding.Face) bool {
    for (neighbor_faces) |*neighbor_face| {
        switch (neighbor_face.*) {
            .uniform => |block| if (meshOne(main_block, block) != .none) return true,
            .grid => |*face_grid| for (face_grid) |*face_row| {
                for (face_row) |cell| {
                    if (meshOne(main_block, cell) != .none) return true;
                }
            },
        }
    }
    return false;
}

/// Returns the neighbor face row that touches the main grid row at (x, y). The z faces ignore `y`.
inline fn getNeighborVec(comptime rotation: FaceRotation, neighbor_faces: *const [6]Chunk.Encoding.Face, x: usize, y: usize) @Vector(ChunkSize, Block.Tag) {
    switch (neighbor_faces[@backingInt(rotation)]) {
        .uniform => |block| return @splat(@backingInt(block)),
        .grid => |*face_grid| return @bitCast(face_grid[if (rotation == .xminus or rotation == .xplus) y else x]),
    }
}

/// Fills every pass's exposure planes. A row of the chunk runs along z, so the x and y
/// directions store the per-row masks directly; the z directions need each x-slice's
/// 32x32 bit matrix transposed to turn z bits into y bits.
fn computeExposure(source: Source, noalias neighbor_faces: *const [6]Chunk.Encoding.Face, noalias exposure: *Exposure) void {
    for (&exposure.values) |*planes| planes.* = @splat(@splat(@splat(0)));
    // z masks indexed [x][y] with z bits, transposed into the exposure planes below.
    var z_masks: std.enums.EnumArray(Pass, [2][ChunkSize][ChunkSize]Row) = .initFill(@splat(@splat(@splat(0))));

    const zplus_mask: @Vector(ChunkSize, i32) = comptime blk: {
        var mask = std.simd.iota(i32, ChunkSize) + @as(@Vector(ChunkSize, i32), @splat(1));
        mask[ChunkSize - 1] = 0;
        break :blk mask;
    };
    const zminus_mask: @Vector(ChunkSize, i32) = comptime blk: {
        var mask = std.simd.iota(i32, ChunkSize) - @as(@Vector(ChunkSize, i32), @splat(1));
        mask[0] = 0;
        break :blk mask;
    };

    for (0..ChunkSize) |x| {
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
                sh: {
                    var shifted_row = @shuffle(Block.Tag, center_row, undefined, zplus_mask);
                    shifted_row[ChunkSize - 1] = zplus_neighbors[y];
                    break :sh shifted_row;
                },
                sh: {
                    var shifted_row = @shuffle(Block.Tag, center_row, undefined, zminus_mask);
                    shifted_row[0] = zminus_neighbors[y];
                    break :sh shifted_row;
                },
            };
            inline for (neighbor_rows, directions) |neighbor_row, direction| {
                const masks = meshMany(ChunkSize, center_row, ones_visible, ones_transparent, neighbor_row);
                inline for (comptime std.enums.values(Pass), masks) |pass, mask| {
                    const planes = exposure.getPtr(pass);
                    const d = @backingInt(direction);
                    switch (direction) {
                        .xplus, .xminus => planes[d][x][y] = mask,
                        .yplus, .yminus => planes[d][y][x] = mask,
                        .zplus, .zminus => z_masks.getPtr(pass)[d - @backingInt(Direction.zplus)][x][y] = mask,
                    }
                }
            }
        }
    }

    for (std.enums.values(Pass)) |pass| {
        for (z_masks.getPtr(pass), [2]Direction{ .zplus, .zminus }) |*slices, direction| {
            const layers = &exposure.getPtr(pass)[@backingInt(direction)];
            for (slices, 0..) |*slice, x| {
                const transposed = transpose(slice.*);
                for (layers, transposed) |*rows, y_bits| rows[x] = y_bits;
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
fn cellPosition(direction: Direction, layer: usize, u: usize, v: usize) [3]usize {
    const face_axes = meshlet.axes(direction);
    var position: [3]usize = undefined;
    position[face_axes.normal] = layer;
    position[face_axes.u] = u;
    position[face_axes.v] = v;
    return position;
}

/// Mask of bits [start, end).
fn runMask(start: usize, end: usize) Row {
    const width: u6 = @intCast(end - start);
    return @truncate(((@as(u64, 1) << width) - 1) << @intCast(start));
}

/// Greedily merges one layer's exposed cells into maximal equal-material rectangles:
/// each run extends along v first, then over the following rows (u) while they hold
/// the same run. `records` must have room for one face per exposed cell.
fn greedyLayer(source: Source, direction: Direction, layer: Coord, noalias rows: *[ChunkSize]Row, noalias records: *std.ArrayList(FaceRecord)) void {
    for (0..ChunkSize) |u| {
        while (rows[u] != 0) {
            const v_start = @ctz(rows[u]);
            const material = source.tagAt(cellPosition(direction, layer, u, v_start));
            var v_end: usize = v_start + 1;
            while (v_end < ChunkSize and rows[u] & (@as(Row, 1) << @intCast(v_end)) != 0 and
                source.tagAt(cellPosition(direction, layer, u, v_end)) == material) v_end += 1;
            const run = runMask(v_start, v_end);

            var u_end: usize = u + 1;
            while (u_end < ChunkSize and rows[u_end] & run == run and
                rowMatches(source, direction, layer, u_end, v_start, v_end, material)) u_end += 1;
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

fn rowMatches(source: Source, direction: Direction, layer: usize, u: usize, v_start: usize, v_end: usize, material: Block.Tag) bool {
    if (source == .uniform) return true;
    for (v_start..v_end) |v| {
        if (source.tagAt(cellPosition(direction, layer, u, v)) != material) return false;
    }
    return true;
}

/// Packs direction-sorted faces into `mesh`: every header first, then each meshlet's
/// palette and faces. A meshlet never spans two directions.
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
    for (record_ends, directions, &mesh_out.direction_ends) |record_end, direction, *direction_end| {
        var chunk_start = record_start;
        while (chunk_start < record_end) : (chunk_start += meshlet.max_faces) {
            const chunk = records[chunk_start..@min(chunk_start + meshlet.max_faces, record_end)];
            const header = appendMeshlet(words, direction, chunk);
            @memcpy(words.items[meshlet_index * meshlet.header_words ..][0..meshlet.header_words], std.mem.bytesAsSlice(u32, std.mem.asBytes(&header)));
            meshlet_index += 1;
        }
        direction_end.* = @intCast(meshlet_index);
        record_start = record_end;
    }
    mesh_out.meshlet_count = @intCast(meshlet_count);
}

/// Appends one meshlet's palette and faces and returns its header. `words` must have
/// room for a full palette plus the faces.
fn appendMeshlet(words: *std.ArrayList(u32), direction: Direction, chunk: []const FaceRecord) meshlet.Header {
    std.debug.assert(chunk.len > 0 and chunk.len <= meshlet.max_faces);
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
    }

    const data_word: u32 = @intCast(words.items.len);
    const indexer = std.enums.EnumIndexer(Block);
    var palette_index: usize = 0;
    while (palette_index < palette_count) : (palette_index += 2) {
        const low: u32 = @intCast(indexer.indexOf(@fromBackingInt(palette[palette_index])));
        const high: u32 = if (palette_index + 1 < palette_count) @intCast(indexer.indexOf(@fromBackingInt(palette[palette_index + 1]))) else 0;
        words.appendAssumeCapacity(low | high << 16);
    }
    words.appendSliceAssumeCapacity(@ptrCast(faces[0..chunk.len]));

    return .{
        .data_word = data_word,
        .bounds = faceBounds(direction, faces[0..chunk.len]),
        .info = .{
            .direction = direction,
            .face_count_minus_one = @intCast(chunk.len - 1),
            .palette_count_minus_one = @intCast(palette_count - 1),
        },
    };
}

/// Inclusive block bounds of the cells the faces cover.
fn faceBounds(direction: Direction, faces: []const meshlet.Face) meshlet.Bounds {
    const face_axes = meshlet.axes(direction);
    var low: [3]Coord = @splat(ChunkSize - 1);
    var high: [3]Coord = @splat(0);
    for (faces) |face| {
        const face_low: [3]Coord = blk: {
            var position: [3]Coord = undefined;
            position[face_axes.normal] = face.layer;
            position[face_axes.u] = face.u;
            position[face_axes.v] = face.v;
            break :blk position;
        };
        var face_high = face_low;
        face_high[face_axes.u] += face.u_extent_minus_one;
        face_high[face_axes.v] += face.v_extent_minus_one;
        for (&low, &high, face_low, face_high) |*lo, *hi, face_lo, face_hi| {
            lo.* = @min(lo.*, face_lo);
            hi.* = @max(hi.*, face_hi);
        }
    }
    return .{ .min_x = low[0], .min_y = low[1], .min_z = low[2], .max_x = high[0], .max_y = high[1], .max_z = high[2] };
}

const MeshResult = enum {
    none,
    transparent,
    @"opaque",
};

fn meshOne(one: Block, two: Block) MeshResult {
    if (one == two or !one.isVisible() or !two.isTransparent()) return .none;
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
    const all_blocks = std.enums.values(Block);
    for (all_blocks) |one| {
        for (all_blocks) |two| {
            const expected = meshOne(one, two);
            const v_one: @Vector(1, Block.Tag) = @splat(@backingInt(one));
            const v_two: @Vector(1, Block.Tag) = @splat(@backingInt(two));
            const ones_visible: @Int(.unsigned, 1) = @bitCast(Block.isVisibleVector(1, v_one));
            const ones_transparent: @Int(.unsigned, 1) = @bitCast(Block.isTransparentVector(1, v_one));
            const opaque_mask, const transparent_mask = meshMany(1, v_one, ones_visible, ones_transparent, v_two);
            const actual: MeshResult = if (opaque_mask == 0 and transparent_mask == 0) .none else if (transparent_mask == 1) .transparent else .@"opaque";
            try std.testing.expectEqual(expected, actual);
        }
    }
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

/// The neighbor block across `direction` from `position`, read from the grid or from the
/// neighbor's touching face (see `getNeighborVec` for the face layouts).
fn neighborBlock(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face, position: [3]usize, direction: Direction) Block {
    const offset = direction.direction();
    var neighbor: [3]i64 = undefined;
    for (&neighbor, position, [3]i32{ offset[0], offset[1], offset[2] }) |*n, p, o| n.* = @as(i64, @intCast(p)) + o;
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

/// Checks that the meshes cover exactly the exposed cells with the right material, and
/// that every meshlet header describes its faces. Asserts so the fuzz callback can use it.
fn checkCoverage(encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face, output: *const Output) void {
    const indexer = std.enums.EnumIndexer(Block);
    for (std.enums.values(Pass)) |pass| {
        const mesh_value = output.get(pass);
        var covered: [meshlet.direction_count][ChunkSize][ChunkSize][ChunkSize]bool = @splat(@splat(@splat(@splat(false))));
        var direction_start: usize = 0;
        for (mesh_value.direction_ends, directions) |direction_end, direction| {
            for (direction_start..direction_end) |index| {
                const header = mesh_value.header(index);
                std.debug.assert(header.info.direction == direction);
                const face_axes = meshlet.axes(direction);
                for (mesh_value.faces(header)) |face| {
                    std.debug.assert(face.palette_index <= header.info.palette_count_minus_one);
                    const material = mesh_value.paletteEntry(header, face.palette_index);
                    for (0..@as(usize, face.u_extent_minus_one) + 1) |du| {
                        for (0..@as(usize, face.v_extent_minus_one) + 1) |dv| {
                            const position = cellPosition(direction, face.layer, @as(usize, face.u) + du, @as(usize, face.v) + dv);
                            const bounds = header.bounds;
                            std.debug.assert(position[0] >= bounds.min_x and position[0] <= bounds.max_x);
                            std.debug.assert(position[1] >= bounds.min_y and position[1] <= bounds.max_y);
                            std.debug.assert(position[2] >= bounds.min_z and position[2] <= bounds.max_z);
                            const cell = &covered[@backingInt(direction)][position[0]][position[1]][position[2]];
                            std.debug.assert(!cell.*);
                            cell.* = true;
                            const block = switch (encoding) {
                                .uniform => |uniform_block| uniform_block,
                                .grid => |grid| grid[position[0]][position[1]][position[2]],
                            };
                            std.debug.assert(material == indexer.indexOf(block));
                        }
                    }
                    _ = face_axes;
                }
            }
            direction_start = direction_end;
        }
        std.debug.assert(direction_start == mesh_value.meshlet_count);

        const wanted: MeshResult = switch (pass) {
            .@"opaque" => .@"opaque",
            .transparent => .transparent,
        };
        for (directions) |direction| {
            for (0..ChunkSize) |x| {
                for (0..ChunkSize) |y| {
                    for (0..ChunkSize) |z| {
                        const block = switch (encoding) {
                            .uniform => |uniform_block| uniform_block,
                            .grid => |grid| grid[x][y][z],
                        };
                        const exposed = meshOne(block, neighborBlock(encoding, neighbor_faces, .{ x, y, z }, direction)) == wanted;
                        std.debug.assert(exposed == covered[@backingInt(direction)][x][y][z]);
                    }
                }
            }
        }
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
    for (grid[1..4]) |*plane| {
        for (plane[1..4]) |*row| @memset(row[1..4], .stone);
    }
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
    // The stone face against the water stays; the water face against the stone is culled.
    var grid align(Chunk.Encoding.GridAlignment) = air_grid;
    grid[1][1][1] = .stone;
    grid[2][1][1] = .water;
    try std.testing.expectEqual([2]usize{ 6, 5 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));

    // A water pool merges like any other material.
    grid = air_grid;
    for (grid[4..8]) |*plane| @memset(plane[2][4..8], .water);
    try std.testing.expectEqual([2]usize{ 0, 6 }, try meshAndCount(.{ .grid = &grid }, &air_neighbors));
}

test "MeshBehavior - random grids match the per-cell reference" {
    var prng: std.Random.DefaultPrng = .init(0x7e55_e11a);
    const random = prng.random();
    const palette = [_]Block{ .air, .air, .air, .stone, .dirt, .grass, .water, .leaves };
    var grid: [ChunkSize][ChunkSize][ChunkSize]Block align(Chunk.Encoding.GridAlignment) = undefined;
    for (0..4) |_| {
        for (&grid) |*plane| {
            for (plane) |*row| {
                for (row) |*cell| cell.* = palette[random.uintLessThan(usize, palette.len)];
            }
        }
        var neighbor_faces: [6]Chunk.Encoding.Face = undefined;
        for (&neighbor_faces) |*face| {
            if (random.boolean()) {
                face.* = .{ .uniform = palette[random.uintLessThan(usize, palette.len)] };
            } else {
                var face_grid: [ChunkSize][ChunkSize]Block = undefined;
                for (&face_grid) |*row| {
                    for (row) |*cell| cell.* = palette[random.uintLessThan(usize, palette.len)];
                }
                face.* = .{ .grid = face_grid };
            }
        }
        _ = try meshAndCount(.{ .grid = &grid }, &neighbor_faces);
    }
}

fn meshAllocationFailure(allocator: std.mem.Allocator) !void {
    var grid: [ChunkSize][ChunkSize][ChunkSize]Block align(Chunk.Encoding.GridAlignment) = air_grid;
    for (&grid, 0..) |*plane, x| {
        for (plane, 0..) |*row, y| row[(x + y) % ChunkSize] = .stone;
    }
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
    var output: Output = .{};
    defer output.deinit(std.testing.allocator);
    try mesh(std.testing.allocator, main_grid, &neighbor_faces, &output);
    checkCoverage(main_grid, &neighbor_faces, &output);
}

test {
    std.testing.refAllDecls(@This());
}
