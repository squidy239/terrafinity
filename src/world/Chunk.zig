const std = @import("std");

const tracy = @import("tracy");

const Block = @import("Block.zig").Block;

pub const ChunkSize = 32;
pub const Int = @Int(.unsigned, std.math.log2_int_ceil(usize, ChunkSize));

encoding: Encoding,
encoding_lock: std.Io.RwLock = .init,
ref_count: std.atomic.Value(u32) = .init(1),

structures_generated: std.atomic.Value(bool) = .init(false),

/// True if the chunk changed since load.
modified: std.atomic.Value(bool) = .init(false),

pub const Encoding = union(enum(u1)) {
    pub const GridAlignment = 64;
    grid: *align(GridAlignment) [ChunkSize][ChunkSize][ChunkSize]Block,
    uniform: Block,

    pub fn fromBlocks(blocks: *align(GridAlignment) [ChunkSize][ChunkSize][ChunkSize]Block) Encoding {
        return if (getUniform(blocks)) |one_block| .{ .uniform = one_block } else .{ .grid = blocks };
    }

    pub fn merge(blocks: *Encoding, merge_blocks: Encoding, grid_buffer: *align(GridAlignment) [ChunkSize][ChunkSize][ChunkSize]Block) void {
        const m = tracy.Zone.begin(.{ .src = @src() });
        defer m.end();
        switch (merge_blocks) {
            .uniform => |uniform| mergeUniform(blocks, uniform),
            .grid => |grid| mergeGrid(blocks, grid, grid_buffer),
        }
    }

    pub fn mergeUniform(blocks: *Encoding, uniform: Block) void {
        if (uniform == .null) return;
        blocks.* = .{ .uniform = uniform };
    }

    pub fn mergeGrid(blocks: *Encoding, merge_grid: *const [ChunkSize][ChunkSize][ChunkSize]Block, grid_buffer: *align(GridAlignment) [ChunkSize][ChunkSize][ChunkSize]Block) void {
        _ = mergeGridChanges(blocks, merge_grid, grid_buffer);
    }

    /// Merges like `mergeGrid` and returns the faces holding a changed cell, or null if no cell changed.
    pub fn mergeGridChanges(blocks: *Encoding, merge_grid: *const [ChunkSize][ChunkSize][ChunkSize]Block, grid_buffer: *align(GridAlignment) [ChunkSize][ChunkSize][ChunkSize]Block) ?std.EnumSet(FaceRotation) {
        toGrid(blocks, grid_buffer);
        const changes = selectBlocks(@ptrCast(blocks.grid), @ptrCast(merge_grid));
        if (getUniform(blocks.grid)) |block| blocks.* = .{ .uniform = block };
        return changes;
    }

    // Selects one row at a time: one @select over the whole grid hangs LLVM (https://codeberg.org/ziglang/zig/issues/35254).
    fn selectBlocks(grid: *[ChunkSize][ChunkSize][ChunkSize]Block.Tag, merge_grid: *const [ChunkSize][ChunkSize][ChunkSize]Block.Tag) ?std.EnumSet(FaceRotation) {
        const Row = @Vector(ChunkSize, Block.Tag);
        const null_row: Row = @splat(@backingInt(Block.null));
        var faces: std.EnumSet(FaceRotation) = .empty;
        var any_changed = false;
        for (grid, merge_grid, 0..) |*plane, *merge_plane, x| {
            for (plane, merge_plane, 0..) |*row, merge_row, y| {
                const old: Row = row.*;
                const new: Row = merge_row;
                row.* = @select(Block.Tag, new == null_row, old, new);
                const changed = (new != null_row) & (new != old);
                if (!@reduce(.Or, changed)) continue;
                any_changed = true;
                faces.setUnion(.init(.{ .xminus = x == 0, .xplus = x == ChunkSize - 1, .yminus = y == 0, .yplus = y == ChunkSize - 1, .zminus = changed[0], .zplus = changed[ChunkSize - 1] }));
            }
        }
        return if (any_changed) faces else null;
    }

    pub fn toGrid(blocks: *Encoding, grid_buffer: *align(GridAlignment) [ChunkSize][ChunkSize][ChunkSize]Block) void {
        switch (blocks.*) {
            .grid => return,
            .uniform => |block| {
                grid_buffer.* = @splat(@splat(@splat(block)));
                blocks.* = .{ .grid = grid_buffer };
            },
        }
    }

    pub const FaceRotation = enum(u3) {
        xplus,
        xminus,
        yplus,
        yminus,
        zplus,
        zminus,

        pub fn direction(self: FaceRotation) @Vector(3, i32) {
            return switch (self) {
                .xplus => .{ 1, 0, 0 },
                .xminus => .{ -1, 0, 0 },
                .yplus => .{ 0, 1, 0 },
                .yminus => .{ 0, -1, 0 },
                .zplus => .{ 0, 0, 1 },
                .zminus => .{ 0, 0, -1 },
            };
        }

        /// Returns the opposite face.
        pub fn invert(self: FaceRotation) FaceRotation {
            // Each plus face sits at an even value, directly before its minus face.
            return @fromBackingInt(@backingInt(self) ^ 1);
        }
    };

    pub fn extractFace(self: Encoding, comptime rotation: FaceRotation) Face {
        switch (self) {
            .grid => |grid| {
                var result: [ChunkSize][ChunkSize]Block align(GridAlignment) = undefined;
                switch (comptime rotation) {
                    .xplus => result = grid[ChunkSize - 1],
                    .xminus => result = grid[0],
                    .yplus => for (&result, grid) |*row, *plane| {
                        row.* = plane[ChunkSize - 1];
                    },
                    .yminus => for (&result, grid) |*row, *plane| {
                        row.* = plane[0];
                    },
                    .zplus => for (&result, grid) |*row, *plane| {
                        for (row, plane) |*item, *line| item.* = line[ChunkSize - 1];
                    },
                    .zminus => for (&result, grid) |*row, *plane| {
                        for (row, plane) |*item, *line| item.* = line[0];
                    },
                }
                return if (getFaceUniform(&result)) |block| .{ .uniform = block } else .{ .grid = result };
            },
            .uniform => |block| return .{ .uniform = block },
        }
    }

    pub const Face = union(enum) {
        grid: [ChunkSize][ChunkSize]Block align(GridAlignment),
        uniform: Block,
    };

    /// Whether any cell holds a fluid.
    pub fn containsFluid(self: Encoding) bool {
        return switch (self) {
            .uniform => |block| block.isFluid(),
            .grid => |grid| anyFluid(std.mem.bytesAsSlice([ChunkSize]Block, std.mem.asBytes(grid))),
        };
    }

    /// Whether any block of `rows` is a fluid, testing a whole row at once.
    pub fn anyFluid(rows: []const [ChunkSize]Block) bool {
        const Row = @Vector(ChunkSize, Block.Tag);
        const fluid: Row = @splat(@backingInt(Block.water_16));
        return for (rows) |row| {
            if (@reduce(.Or, Block.baseVector(ChunkSize, @bitCast(row)) == fluid)) break true;
        } else false;
    }

    fn getFaceUniform(self: *align(GridAlignment) const [ChunkSize][ChunkSize]Block) ?Block {
        const flat_blocks: *const [ChunkSize * ChunkSize]Block.Tag = @ptrCast(self);
        const block_vector: @Vector(ChunkSize * ChunkSize, Block.Tag) = flat_blocks.*;
        const count = std.simd.countElementsWithValue(block_vector, block_vector[0]);
        return if (count == ChunkSize * ChunkSize) self[0][0] else null;
    }

    pub fn fuzzerMakeEncoding(grid: *align(GridAlignment) [ChunkSize][ChunkSize][ChunkSize]Block, smith: *std.testing.Smith) Encoding {
        return switch (smith.value(@typeInfo(Encoding).@"union".tag_type.?)) {
            .grid => blk: {
                grid.* = smith.value([ChunkSize][ChunkSize][ChunkSize]Block);
                break :blk .fromBlocks(grid);
            },
            .uniform => .{ .uniform = smith.value(Block) },
        };
    }

    const scale_factor = 2;
    const simplified_size = ChunkSize / scale_factor;

    const area_factor = scale_factor * scale_factor;
    // The u8 score packs exposed-first order, so its maximum must fit in u8.
    comptime {
        if ((area_factor + 1) * area_factor + area_factor > std.math.maxInt(u8)) @compileError("findBestBlock u8 score overflows; widen score or lower scale_factor");
    }

    const TransparencyRow = @Vector(ChunkSize, bool);

    const TransparencyCache = [ChunkSize][ChunkSize]?TransparencyRow;

    /// Transparency of one grid row. The cache classifies each row once per `simplifyBlocks`
    /// call. Each cell reads five rows, so a recompute would classify them about five times.
    fn rowTransparent(grid: *const [ChunkSize][ChunkSize][ChunkSize]Block.Tag, x: usize, y: usize, cache: *TransparencyCache) TransparencyRow {
        if (cache[x][y]) |row| return row;
        const row = Block.isTransparentVector(ChunkSize, grid[x][y]);
        cache[x][y] = row;
        return row;
    }

    fn getExposureMask(x: usize, y: usize, grid: *const [ChunkSize][ChunkSize][ChunkSize]Block.Tag, cache: *TransparencyCache) @Vector(ChunkSize, bool) {
        const center_trans = rowTransparent(grid, x, y, cache);
        var exposure_mask = std.simd.shiftElementsRight(center_trans, 1, true) | std.simd.shiftElementsLeft(center_trans, 1, true);
        exposure_mask |= if (x == 0) center_trans else rowTransparent(grid, x - 1, y, cache);
        exposure_mask |= if (x == ChunkSize - 1) center_trans else rowTransparent(grid, x + 1, y, cache);
        exposure_mask |= if (y == 0) center_trans else rowTransparent(grid, x, y - 1, cache);
        exposure_mask |= if (y == ChunkSize - 1) center_trans else rowTransparent(grid, x, y + 1, cache);
        return exposure_mask;
    }

    fn findBestBlock(
        comptime len: usize,
        rows: [area_factor]@Vector(len, Block.Tag),
        exposures: [area_factor]@Vector(len, bool),
    ) @Vector(len / scale_factor, Block.Tag) {
        const ds_len = len / scale_factor;
        const stride_mask = comptime blk: {
            var m: @Vector(ds_len, i32) = undefined;
            for (0..ds_len) |i| m[i] = @intCast(i * scale_factor);
            break :blk m;
        };

        // Odd lanes fall out in the stride, so vote in half-width vectors.
        var r: [area_factor]@Vector(ds_len, Block.Tag) = undefined;
        var e: [area_factor]@Vector(ds_len, bool) = undefined;
        inline for (0..area_factor) |i| {
            r[i] = @shuffle(Block.Tag, rows[i], undefined, stride_mask);
            e[i] = @shuffle(bool, exposures[i], undefined, stride_mask);
        }

        // One u8 orders exposed count first, then total count. Minimum score 1 beats the zero start.
        const weight: @Vector(ds_len, u8) = @splat(area_factor + 1);
        var best_v = r[0];
        var best_score: @Vector(ds_len, u8) = @splat(0);
        inline for (0..area_factor) |i| {
            var tot: @Vector(ds_len, u8) = @splat(1);
            var exp: @Vector(ds_len, u8) = @intFromBool(e[i]);
            inline for (0..area_factor) |j| {
                if (i != j) {
                    const match = r[i] == r[j];
                    tot += @intFromBool(match);
                    exp += @intFromBool(match & e[j]);
                }
            }
            const score = exp * weight + tot;
            const wins = score > best_score;
            best_v = @select(Block.Tag, wins, r[i], best_v);
            best_score = @select(u8, wins, score, best_score);
        }
        return best_v;
    }

    pub fn simplifyBlocks(grid: *align(GridAlignment) const [ChunkSize][ChunkSize][ChunkSize]Block) [simplified_size][simplified_size][simplified_size]Block {
        var simplified_grid: [simplified_size][simplified_size][simplified_size]Block align(GridAlignment) = undefined;
        var trans_cache: TransparencyCache = @splat(@splat(null));
        for (0..simplified_size) |nx| {
            const x = nx * scale_factor;

            for (0..simplified_size) |ny| {
                const y = ny * scale_factor;

                var rows: [area_factor]@Vector(ChunkSize, Block.Tag) = undefined;
                var rows_all_eql = true;
                inline for (0..scale_factor) |dx| {
                    inline for (0..scale_factor) |dy| {
                        const idx = dx * scale_factor + dy;
                        rows[idx] = @bitCast(grid[x + dx][y + dy]);
                        rows_all_eql &= @reduce(.And, @as(@Vector(ChunkSize, Block.Tag), @splat(rows[0][0])) == rows[idx]);
                    }
                }
                if (rows_all_eql) {
                    simplified_grid[nx][ny] = @splat(@fromBackingInt(rows[0][0]));
                    continue;
                }
                var exposures: [area_factor]@Vector(ChunkSize, bool) = undefined;

                inline for (0..scale_factor) |dx| {
                    inline for (0..scale_factor) |dy| {
                        const idx = dx * scale_factor + dy;
                        exposures[idx] = getExposureMask(x + dx, y + dy, @ptrCast(grid), &trans_cache);
                    }
                }

                simplified_grid[nx][ny] = @bitCast(findBestBlock(ChunkSize, rows, exposures));
                for (&simplified_grid[nx][ny], 0..) |*cell, nz| {
                    if (cell.isFluid()) cell.* = simplifiedFluid(grid, .{ x, y, nz * scale_factor });
                }
            }
        }
        return simplified_grid;
    }

    /// The fluid a coarse cell holds for the fluid volume of its `scale_factor`-cubed children from `low`: their average
    /// level, so a coarse surface sits at the fine one's average height.
    fn simplifiedFluid(grid: *const [ChunkSize][ChunkSize][ChunkSize]Block, low: [3]usize) Block {
        var sum: u32 = 0;
        var fluid: Block = .water_16;
        for (0..scale_factor) |dx| for (0..scale_factor) |dy| for (0..scale_factor) |dz| {
            const child = grid[low[0] + dx][low[1] + dy][low[2] + dz];
            const level = child.fluidLevel() orelse continue;
            fluid = child;
            sum += level;
        };
        const children = scale_factor * scale_factor * scale_factor;
        return Block.fluidAt(fluid, @intCast(@max(1, (sum + children / 2) / children)));
    }
};

/// The shared block if every cell matches, else null.
pub fn getUniform(block_array: *const [ChunkSize][ChunkSize][ChunkSize]Block) ?Block {
    const first_block_vec: @Vector(ChunkSize, Block.Tag) = @splat(@backingInt(block_array[0][0][0]));
    var uniform: @Vector(ChunkSize, bool) = comptime @splat(true);
    const linear_block_array: *const [ChunkSize * ChunkSize][ChunkSize]Block.Tag = @ptrCast(block_array);
    // Check 8 rows per test. This amortizes the reduce and still exits early on mismatch.
    for (linear_block_array, 0..) |blocks, idx| {
        uniform &= (blocks == first_block_vec);
        if ((idx & 7) == 7 and !@reduce(.And, uniform)) return null;
    }
    return if (@reduce(.And, uniform)) block_array[0][0][0] else null;
}

/// Reads one face, then releases the caller's reference.
pub fn extractFace(self: *@This(), io: std.Io, comptime rotation: Encoding.FaceRotation) !Encoding.Face {
    defer self.release();
    try self.lockShared(io);
    defer self.unlockShared(io);
    return self.encoding.extractFace(rotation);
}

pub fn addRef(self: *@This()) void {
    _ = self.ref_count.fetchAdd(1, .seq_cst);
}

pub fn release(self: *@This()) void {
    _ = self.ref_count.fetchSub(1, .seq_cst);
}

pub fn lockShared(self: *@This(), io: std.Io) !void {
    try self.encoding_lock.lockShared(io);
}

pub fn unlockShared(self: *@This(), io: std.Io) void {
    self.encoding_lock.unlockShared(io);
}

pub fn addAndLockShared(self: *@This(), io: std.Io) !void {
    self.addRef();
    errdefer self.release();
    try self.lockShared(io);
}

pub fn releaseAndUnlockShared(self: *@This(), io: std.Io) void {
    self.unlockShared(io);
    self.release();
}

test "getUniform" {
    const testing = std.testing;

    var all_stone: [ChunkSize][ChunkSize][ChunkSize]Block = @splat(@splat(@splat(.stone)));
    try testing.expectEqual(Block.stone, getUniform(&all_stone));

    var diff_first: [ChunkSize][ChunkSize][ChunkSize]Block = @splat(@splat(@splat(.air)));
    diff_first[0][0][0] = .stone;
    try testing.expectEqual(@as(?Block, null), getUniform(&diff_first));

    var diff_last: [ChunkSize][ChunkSize][ChunkSize]Block = @splat(@splat(@splat(.air)));
    diff_last[ChunkSize - 1][ChunkSize - 1][ChunkSize - 1] = .stone;
    try testing.expectEqual(@as(?Block, null), getUniform(&diff_last));

    var diff_interior: [ChunkSize][ChunkSize][ChunkSize]Block = @splat(@splat(@splat(.stone)));
    diff_interior[ChunkSize / 2][ChunkSize / 2][ChunkSize / 2] = .air;
    try testing.expectEqual(@as(?Block, null), getUniform(&diff_interior));
}

test "simplifyBlocks keeps fluid volume" {
    var grid: [ChunkSize][ChunkSize][ChunkSize]Block align(Encoding.GridAlignment) = @splat(@splat(@splat(.air)));
    // The lower half of one coarse cell holds full water; a second cell is full water throughout.
    for (0..2) |x| for (0..2) |z| {
        grid[x][0][z] = .water_16;
    };
    for (4..6) |x| for (0..2) |y| for (0..2) |z| {
        grid[x][y][z] = .water_16;
    };
    const simplified = Encoding.simplifyBlocks(&grid);
    try std.testing.expectEqual(Block.water_8, simplified[0][0][0]);
    try std.testing.expectEqual(Block.water_16, simplified[2][0][0]);
}

test "mergeGridChanges reports only the faces of changed cells" {
    var grid_buffer: [ChunkSize][ChunkSize][ChunkSize]Block align(Encoding.GridAlignment) = undefined;
    var blocks: Encoding = .{ .uniform = .stone };
    var edit: [ChunkSize][ChunkSize][ChunkSize]Block = @splat(@splat(@splat(.null)));
    edit[0][5][ChunkSize - 1] = .stone;
    try std.testing.expectEqual(null, blocks.mergeGridChanges(&edit, &grid_buffer));
    edit[0][5][ChunkSize - 1] = .air;
    try std.testing.expectEqual(std.EnumSet(Encoding.FaceRotation).init(.{ .xminus = true, .zplus = true }), blocks.mergeGridChanges(&edit, &grid_buffer).?);
}

test {
    std.testing.refAllDecls(@This());
}
