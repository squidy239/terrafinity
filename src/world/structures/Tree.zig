const std = @import("std");

const tracy = @import("tracy");

const Block = @import("../Block.zig").Block;
const WorldEditor = @import("../World.zig").Editor;
const Cone = @import("Cone.zig").Cone;
const utils = @import("utils.zig");

/// Procedural tree stamped into the world through an editor.
pub const Tree = struct {
    pos: @Vector(3, i64),
    config: Config,
    scale: f32 = 1.0,

    /// Per-axis freedom of a branch's direction relative to its parent's. Zero on an axis keeps branches on the
    /// parent's line along it, and 1 lets them point anywhere along it.
    pub const Spread = struct {
        x: f32 = 0.2,
        y: f32 = 0.2,
        z: f32 = 0.2,

        fn vector(self: Spread) @Vector(3, f32) {
            return .{ self.x, self.y, self.z };
        }
    };

    pub const StepConfig = struct {
        length_percent: f32 = 0.7,
        length_percent_randomness: f32 = 0.0,
        base_radius_percent: f32 = 1.0,
        radius_percent: f32 = 0.65,
        radius_percent_randomness: f32 = 0.0,
        branch_count_min: usize = 2,
        branch_count_max: usize = 4,
        branch_randomness: f32 = 0.0,
        branch_range: Spread = .{},
        block_type: Block = Block.wood,
        end_block: Block = Block.leaves,
    };
    pub const Config = struct {
        pub const small: Config = @import("Trees/small.zon");
        pub const huge: Config = @import("Trees/huge.zon");

        base_radius: f32,
        base_radius_variation: f32,
        trunk_height: f32,
        trunk_height_variation: f32,

        max_recursion_depth: usize = 8,

        leaf_size: f32 = 2.0,
        leaf_density: f32 = 0.75,
        /// Step `n` shapes the branches at recursion level `n`. Levels past the last step do not grow.
        steps: []const StepConfig,
        min_radius: f32 = 0.5,
        min_length: f32 = 2.0,
    };
    const StepGenData = struct {
        pos: @Vector(3, f64),
        direction: @Vector(3, f64),
        last_length: f32,
        last_radius: f32,
        recursion_depth: usize,
    };

    /// Stamps the tree at its position.
    pub fn place(self: *const @This(), seed: u64, editor: *WorldEditor, level: i32) !void {
        @setFloatMode(.optimized);
        // A step must exist for every recursion level, so fewer steps shorten the tree instead of failing.
        if (self.config.steps.len == 0) return;
        const max_depth = @min(self.config.max_recursion_depth, self.config.steps.len - 1);

        var prng = std.Random.Sfc64.init(seed);
        const rand = prng.random();
        // A cursor derived from the seed keeps the table draws per-tree deterministic.
        var cursor: usize = @intCast(seed % rand_table.len);

        var stack: std.ArrayList(StepGenData) = .empty;
        defer stack.deinit(editor.temp_allocator);
        const trunk_vec: @Vector(3, f64) = @Vector(3, f64){ 0, 1, 0 } + rand3Vec(&cursor, 0.05);

        try stack.append(editor.temp_allocator, .{
            .pos = @floatFromInt(self.pos),
            .direction = trunk_vec,
            .last_length = self.config.trunk_height * self.scale + rand.float(f32) * self.config.trunk_height_variation,
            .last_radius = self.config.base_radius * self.scale + rand.float(f32) * self.config.base_radius_variation,
            .recursion_depth = 0,
        });

        const half_leaf = self.config.leaf_size * self.scale * 0.5;
        const full_leaves = self.config.leaf_density >= 1;

        while (stack.pop()) |data| {
            const step_zone = tracy.Zone.begin(.{ .src = @src(), .name = "placeStep" });
            defer step_zone.end();
            const step = self.config.steps[data.recursion_depth];
            const branch_count = rand.intRangeAtMost(usize, step.branch_count_min, @max(step.branch_count_min, step.branch_count_max));

            for (0..branch_count) |i| {
                const length = data.last_length * step.length_percent + getRand(&cursor) * step.length_percent_randomness;
                if (length < self.config.min_length * self.scale or data.recursion_depth >= max_depth) {
                    const leaf_zone = tracy.Zone.begin(.{ .src = @src(), .name = "leaves" });
                    defer leaf_zone.end();
                    var y = -half_leaf;
                    while (y < half_leaf) : (y += 1) {
                        var x = -half_leaf;
                        while (x < half_leaf) : (x += 1) {
                            var z = -half_leaf;
                            while (z < half_leaf) : (z += 1) {
                                // A full cluster needs no draw. A null block keeps the block already at the position.
                                const block: Block = if (full_leaves or getRand(&cursor) < self.config.leaf_density) step.end_block else .null;
                                try editor.placeBlock(block, @round(data.pos + @Vector(3, f32){ x, y, z }), level);
                            }
                        }
                    }
                } else {
                    const branch_zone = tracy.Zone.begin(.{ .src = @src(), .name = "branch" });
                    defer branch_zone.end();
                    const branch_vec = branchDirection(i, data.direction, step.branch_range.vector(), branch_count) + rand3Vec(&cursor, step.branch_randomness);
                    const radius = data.last_radius * step.radius_percent + getRand(&cursor) * step.radius_percent_randomness;
                    const branch = Cone(f64).init(data.pos, branch_vec, @floatCast(length), @floatCast(@max(self.config.min_radius, data.last_radius * step.base_radius_percent)), @floatCast(@max(self.config.min_radius, radius)));
                    try editor.placeSamplerShape(step.block_type, branch, level);
                    const new_pos = data.pos + (utils.vecNormalize(branch_vec) * @as(@Vector(3, f64), @splat(length - radius)));
                    try stack.append(editor.temp_allocator, .{
                        .pos = new_pos,
                        .direction = branch_vec,
                        .last_length = length,
                        .last_radius = radius,
                        .recursion_depth = data.recursion_depth + 1,
                    });
                }
            }
        }
    }

    /// Returns a vector with each component drawn uniformly from [-spread, spread].
    fn rand3Vec(cursor: *usize, spread: f32) @Vector(3, f32) {
        const unit: @Vector(3, f32) = .{ getRand(cursor), getRand(cursor), getRand(cursor) };
        const high: @Vector(3, f32) = @splat(spread);
        return std.math.lerp(-high, high, unit);
    }

    fn branchDirection(iteration: usize, base: @Vector(3, f64), range: @Vector(3, f64), branch_count: usize) @Vector(3, f64) {
        @setFloatMode(.optimized);
        const i: f64 = @floatFromInt(iteration);
        const offset = 2.0 / @as(f64, @floatFromInt(branch_count));
        const y = (i * offset) - 1.0 + (offset * 0.5);
        const r = @sqrt(@max(0.0, 1.0 - y * y));
        const azimuth = i * (std.math.pi * (3.0 - @sqrt(5.0)));
        const sample: @Vector(3, f64) = .{ @cos(azimuth) * r, y, @sin(azimuth) * r };
        return utils.vecNormalize(ellipsoidToSphere(sample, range) * range + base);
    }

    fn ellipsoidToSphere(p: @Vector(3, f64), range: @Vector(3, f64)) @Vector(3, f64) {
        const zero: @Vector(3, f64) = @splat(0);
        return utils.vecNormalize(@select(f64, range != zero, p / range, zero));
    }
};

fn getRand(cursor: *usize) f32 {
    const v = rand_table[cursor.*];
    cursor.* = (cursor.* + 1) % rand_table.len;
    return v;
}

const rand_table = makeTable(1000);

fn makeTable(len: usize) [len]f32 {
    @setEvalBranchQuota(1000000000);
    var random = std.Random.DefaultPrng.init(0);
    const rand = random.random();
    var table: [len]f32 = undefined;
    for (&table) |*value| value.* = rand.float(f32);
    return table;
}

test {
    std.testing.refAllDecls(@This());
}
