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

    /// Water, 1 to 16 sixteenths of a block deep. The fluid simulation moves it and conserves its volume. `water_16`
    /// keeps the tag a single full water block once had, so saved worlds and generators still read as full water.
    water_1 = water_level_start,
    water_2 = water_level_start + 1,
    water_3 = water_level_start + 2,
    water_4 = water_level_start + 3,
    water_5 = water_level_start + 4,
    water_6 = water_level_start + 5,
    water_7 = water_level_start + 6,
    water_8 = water_level_start + 7,
    water_9 = water_level_start + 8,
    water_10 = water_level_start + 9,
    water_11 = water_level_start + 10,
    water_12 = water_level_start + 11,
    water_13 = water_level_start + 12,
    water_14 = water_level_start + 13,
    water_15 = water_level_start + 14,
    water_16 = water_level_start + 15,
    /// Full water that never drains: the fluid simulation takes as much from it as flows away and gives it none back.
    /// It draws and moves bodies like `water_16`.
    water_source = water_level_start - 1,
    /// A volume with no surface that only the renderer's clouds draw. No generator writes it and it has no item, so it
    /// never exists in the world.
    cloud = invis_end,

    air = invis_end - 1,
    null = invis_end - 2,
    /// End of the ids that never draw. Ids at or above this value draw.
    pub const invis_end = 2 << 10;
    /// Ids below this value are not opaque.
    pub const transparent_end = 2 << 11;
    /// First opaque block id. The normal blocks count up from here.
    pub const normal_start = transparent_end;
    /// The water levels end at the last transparent id, where full water has always been.
    const water_level_start = transparent_end - max_fluid_level;
    /// A full block of fluid, in sixteenths.
    pub const max_fluid_level = 16;

    /// The block whose texture, material, and meshing identity `self` shares: a fluid level's full block, itself
    /// otherwise.
    pub inline fn base(self: Block) Block {
        return if (self.isFluid()) .water_16 else self;
    }

    /// Whether `self` is any fluid id. The source sits directly below `water_1`, so one wrapping range test covers them.
    pub inline fn isFluid(self: Block) bool {
        return @backingInt(self) -% (water_level_start - 1) <= max_fluid_level;
    }

    /// The fluid's depth in sixteenths of a block, or null for a non-fluid block. A source is always full.
    pub inline fn fluidLevel(self: Block) ?u5 {
        const offset: Tag = @backingInt(self) -% (water_level_start - 1);
        if (offset > max_fluid_level) return null;
        return if (offset == 0) max_fluid_level else @intCast(offset);
    }

    /// The fluid of `fluid`'s kind at `level` sixteenths, or air for level 0.
    pub fn fluidAt(fluid: Block, level: u5) Block {
        std.debug.assert(fluid.base() == .water_16 and level <= max_fluid_level);
        if (level == 0) return .air;
        return @fromBackingInt(water_level_start + @as(Tag, level) - 1);
    }

    /// The level of a sea's top block: its surface sits three quarters of the way up the block.
    pub const sea_surface_level = 12;

    /// What a generator puts at block height `height` with no ground there, for a sea whose top block is at
    /// `sea_level`: full water below it, `sea_surface_level` water in it, and air above.
    pub fn sea(height: i64, sea_level: i64) Block {
        if (height > sea_level) return .air;
        return fluidAt(.water_16, if (height == sea_level) sea_surface_level else max_fluid_level);
    }

    /// Whether `self` is a fluid block that never drains.
    pub inline fn isFluidSource(self: Block) bool {
        return self == .water_source;
    }

    /// Whether `self` and `other` are the same fluid, at any level.
    pub inline fn isSameFluid(self: Block, other: Block) bool {
        return self.isFluid() and self.base() == other.base();
    }

    /// Visible blocks with their own texture and material: every visible block but the fluid levels and sources.
    pub inline fn isTextured(self: Block) bool {
        return self.isVisible() and self.base() == self;
    }

    /// Whether only the renderer draws `self`, so it never exists in the world.
    pub inline fn isRenderOnly(self: Block) bool {
        return self == .cloud;
    }

    pub fn isTransparent(self: Block) bool {
        return @backingInt(self) < transparent_end;
    }

    /// True when the id draws a block. Air and null do not draw.
    pub inline fn isVisible(self: Block) bool {
        return @backingInt(self) >= invis_end;
    }

    pub inline fn isTransparentVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, bool) {
        return vector < comptime @as(@Vector(len, Tag), @splat(transparent_end));
    }

    /// `base` of every lane.
    pub inline fn baseVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, Tag) {
        return @select(Tag, isFluidVector(len, vector), @as(@Vector(len, Tag), @splat(@backingInt(Block.water_16))), vector);
    }

    /// `isFluid` of every lane.
    pub inline fn isFluidVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, bool) {
        return vector -% @as(@Vector(len, Tag), @splat(water_level_start - 1)) <= @as(@Vector(len, Tag), @splat(max_fluid_level));
    }

    /// Whether each lane is a fluid less than one full block deep: `water_1` up to the level below `water_16`.
    pub inline fn isPartialFluidVector(comptime len: usize, vector: @Vector(len, Tag)) @Vector(len, bool) {
        return vector -% @as(@Vector(len, Tag), @splat(water_level_start)) < @as(@Vector(len, Tag), @splat(max_fluid_level - 1));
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
        return switch (self.base()) {
            .water_16 => .{ .buoyancy = 1, .drag = 8, .swim_accel = 24, .swim_speed = 4, .walk_slowdown = 1, .max_jump_submersion = 0.3 },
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

    /// Number of textured blocks (`isTextured`). Pack textures and materials.zon have one entry per textured block.
    pub const textured_count: usize = blk: {
        var count: usize = 0;
        for (std.enums.values(@This())) |block| {
            if (block.isTextured()) count += 1;
        }
        break :blk count;
    };
};

test {
    std.testing.refAllDecls(@This());
    try std.testing.expectEqual(16, Block.water_16.fluidLevel());
    try std.testing.expectEqual(1, Block.water_1.fluidLevel());
    for (std.enums.values(Block)) |block| {
        const tag = @backingInt(block);
        const was_fluid = block == .water_source or tag >= Block.water_level_start and tag < Block.transparent_end;
        try std.testing.expect(was_fluid == block.isFluid() and was_fluid == (block.fluidLevel() != null));
    }
    try std.testing.expectEqual(16, Block.water_source.fluidLevel());
    try std.testing.expectEqual(null, Block.air.fluidLevel());
    try std.testing.expectEqual(Block.water_5, Block.fluidAt(.water_16, 5));
    try std.testing.expect(Block.water_3.isSameFluid(.water_16) and !Block.water_3.isTextured() and Block.water_16.isTextured());
    // Full water keeps the tag saved worlds and generators wrote for water.
    try std.testing.expectEqual(Block.transparent_end - 1, @backingInt(Block.water_16));
}
