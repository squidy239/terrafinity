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
    /// End of the ids that never draw. Ids at or above this value draw.
    pub const invis_end = 2 << 10;
    /// Ids below this value are not opaque.
    pub const transparent_end = 2 << 11;
    /// First opaque block id. The normal blocks count up from here.
    pub const normal_start = transparent_end;

    pub fn isTransparent(self: Block) bool {
        return @backingInt(self) < transparent_end;
    }

    /// True when the id draws a block. Air, null, and the fine grass marker do not draw.
    pub inline fn isVisible(self: Block) bool {
        return @backingInt(self) >= invis_end;
    }

    pub inline fn isTransparentVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, bool) {
        return vector < comptime @as(@Vector(len, Tag), @splat(transparent_end));
    }

    pub inline fn isVisibleVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, bool) {
        return vector >= comptime @as(@Vector(len, Tag), @splat(invis_end));
    }

    /// How a body moves through a fluid block. Each value applies at full submersion and scales with the submerged
    /// fraction.
    pub const FluidProperties = struct {
        /// Upward acceleration as a fraction of gravity. A value of 1 floats.
        buoyancy: f64,
        /// Fraction of the velocity lost per second.
        drag: f64,
        /// Upward acceleration while the body swims up, in blocks per second squared.
        swim_accel: f64,
        /// Vertical speed limit in a buoyant fluid, in blocks per second.
        swim_speed: f64,
        /// Walk speed divides by 1 + walk_slowdown.
        walk_slowdown: f64,
        /// Buoyancy-weighted submersion past which the body cannot jump.
        max_jump_submersion: f64,
    };

    /// Fluid behaviour for blocks a body moves through without colliding, or null for everything else. Water floats
    /// and drags. Leaves do not float and drag hard.
    pub inline fn fluidProperties(self: Block) ?FluidProperties {
        return switch (self) {
            .water => .{ .buoyancy = 1, .drag = 8, .swim_accel = 24, .swim_speed = 4, .walk_slowdown = 1, .max_jump_submersion = 0.3 },
            .leaves => .{ .buoyancy = 0, .drag = 32, .swim_accel = 24, .swim_speed = 4, .walk_slowdown = 4, .max_jump_submersion = 0.3 },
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

    /// Number of block ids that draw. The item list and the material tables take their size from it.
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
