const std = @import("std");

pub const Block = enum(Tag) {
    pub const Tag = u16;
    stone = normal_start,
    grass = normal_start + 1,
    dirt = normal_start + 2,
    wood = normal_start + 3,
    snow = normal_start + 4,
    leaves = normal_start + 5,
    sand = normal_start + 6,

    water = transparent_end - 1,

    air = invis_end - 1,
    null = invis_end - 2,
    fine_grass = invis_end - 3,
    pub const invis_end = 2 << 10;
    pub const transparent_end = 2 << 11;
    pub const normal_start = transparent_end;

    pub fn isTransparent(self: Block) bool {
        return @backingInt(self) < transparent_end;
    }

    pub inline fn isVisible(self: Block) bool {
        return @backingInt(self) >= invis_end;
    }

    pub inline fn isTransparentVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, bool) {
        return vector < comptime @as(@Vector(len, Tag), @splat(transparent_end));
    }

    pub inline fn isVisibleVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, bool) {
        return vector >= comptime @as(@Vector(len, Tag), @splat(invis_end));
    }

    pub const FluidProperties = struct {
        /// Upward acceleration as a fraction of gravity when fully submerged. A value of 1 floats.
        buoyancy: f64,
        /// Drag relative to water, which is 1.
        resistance: f64,
    };

    /// Fluid behaviour for blocks a body moves through without colliding, or null
    /// for everything else. Water floats and drags. Leaves do not float and drag hard.
    pub inline fn fluidProperties(self: Block) ?FluidProperties {
        return switch (self) {
            .water => .{ .buoyancy = 1.0, .resistance = 1.0 },
            .leaves => .{ .buoyancy = 0.0, .resistance = 4.0 },
            else => null,
        };
    }

    /// Visible blocks a body cannot enter. A body moves through fluids without colliding.
    pub inline fn isSolid(self: Block) bool {
        if (self == .null) unreachable;
        return self.isVisible() and self.fluidProperties() == null;
    }

    pub inline fn plantsCanGrow(self: Block) bool {
        return switch (self) {
            .null => unreachable,
            .grass, .dirt => true,
            else => false,
        };
    }

    pub const visible_count: usize = blk: {
        var count: usize = 0;
        for (std.enums.values(@This())) |block| {
            if (block.isVisible()) count += 1;
        }
        break :blk count;
    };
};

test {
    std.testing.refAllDecls(@This());
    // This dense value is a shader contract: the palette word and material/texture arrays use it.
    try std.testing.expectEqual(3, std.enums.EnumIndexer(Block).indexOf(.water));
}
