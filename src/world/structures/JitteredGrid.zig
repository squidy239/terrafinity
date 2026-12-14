const std = @import("std");

/// Tiles space into `box_size` cells with one jittered structure each. Only positions
/// within `2^level` units past the structure see it, so one cell owns it per level.
pub fn JitteredGrid(comptime n: usize, comptime T: type) type {
    if (n == 0) @compileError("JitteredGrid needs at least one dimension");
    if (@typeInfo(T) != .int) @compileError("JitteredGrid coordinate type must be an integer");

    return struct {
        const Self = @This();
        pub const Vector = @Vector(n, T);
        const U = @Int(.unsigned, @bitSizeOf(T));

        /// Grid cell size in world units at level 0.
        box_size: @Int(.unsigned, @bitSizeOf(T) - 1) = 128,
        /// Upper bound of the jitter offset inside a cell.
        inner_box_size: @Int(.unsigned, @bitSizeOf(T) - 1) = 128,

        /// Returns the jittered offset of this cell's structure when `position` sees it, or null.
        /// The offset is relative to the cell origin, not an absolute position.
        pub fn getStructure(self: *const Self, position: Vector, level: std.math.Log2Int(T)) ?Vector {
            // Mis-set placers would divide by zero or overshoot the cell. Degrade instead.
            var grid = self.*;
            grid.box_size = @max(grid.box_size, 1);
            grid.inner_box_size = @min(@max(grid.inner_box_size, 1), grid.box_size);
            const scale: T = @as(T, 1) << @intCast(level);
            std.debug.assert(scale > 0);

            const scale_vec: Vector = @splat(scale);
            const box_size_vec: Vector = @splat(grid.box_size);
            const real_position = scale_vec * position;
            const box_position = @divFloor(real_position, box_size_vec);
            const pos_in_box = @mod(real_position, box_size_vec); // [0, box_size) for positive divisor

            const box_pos_int: @Int(.unsigned, n * @bitSizeOf(T)) = @bitCast(box_position);
            const hashed: @Vector(n, U) = @bitCast(std.hash.int(box_pos_int));
            const inner: U = @intCast(grid.inner_box_size);
            const structure_pos: Vector = @bitCast(hashed % @as(@Vector(n, U), @splat(inner)));
            const in_range = @reduce(.And, structure_pos >= pos_in_box) and
                @reduce(.And, structure_pos < pos_in_box + scale_vec);
            return if (in_range) structure_pos else null;
        }
    };
}

test {
    std.testing.refAllDecls(@This());
}
