//! Turns the cloud options into each frame's `gpu.CloudParams`. The clouds are cubes of the render-only `cloud` block
//! in one altitude band, on levels of detail around the camera that split the distance like the grass levels
//! (clouds.glsl). They draw and shade like water: closed volumes of their material in the transparent pass, and the
//! camera's medium inside one. Each cloud is a column from the band's base up to a height given by 3D gradient noise
//! over world x and z and time, which clouds.comp evaluates at the current time on a coarse 2D lattice that the shaders
//! interpolate.
//!
//! A curl-noise flow in clouds.comp carries the clouds while the noise's time axis morphs them. Every world position
//! and the time are computed here in f64 and handed to the shaders as whole numbers plus small offsets, so the clouds
//! stay exact at any time and distance.

const std = @import("std");

const Renderer = @import("../../../Renderer.zig");
const gpu = @import("../gpu.zig");
const BlockMaterial = @import("BlockMaterials.zig").BlockMaterial;

/// What a frame's clouds depend on besides the options.
pub const Frame = struct {
    time_s: f64,
    /// The camera's whole world block (`gpu.Eye.wholePosition`).
    eye_block: [3]f64,
    /// `BlockMaterials.materialIndex(.cloud)` and its loaded material.
    material_index: u32,
    material: BlockMaterial,
};

/// The smallest share of the light a cloud absorbs per unit of density, as `mediumAbsorption` in water.glsl.
const absorption_floor: f32 = 0.01;
/// The shortest noise time step, in seconds.
const min_morph_seconds: f32 = 0.1;

/// The nearest level's smallest radius, in blocks, as for grass.
const min_lod_near_radius: f64 = 0.5;

/// The levels of detail: the nearest level's subdivisions, the farthest's, and the distance split.
const Lod = struct {
    shift: i32,
    end_shift: i32,
    near_radius: f64,
    lambda: f64,
    radius: f64,

    fn count(lod: Lod) usize {
        return @intCast(lod.shift - lod.end_shift + 1);
    }

    /// Level `level`'s cube width in blocks.
    fn scale(lod: Lod, level: usize) f64 {
        return std.math.ldexp(@as(f64, 1), @as(i32, @intCast(level)) - lod.shift);
    }

    /// The far end of level `level` in blocks from the camera, split like the grass levels (meshlet.glsl
    /// `grassLodEnd`): from `near_radius` out to `radius`, blending log (lambda 1) and even (lambda 0) splits.
    fn end(lod: Lod, level: usize) f64 {
        const last = lod.count() - 1;
        if (level >= last) return lod.radius;
        const t = @as(f64, @floatFromInt(level)) / @as(f64, @floatFromInt(last));
        const even = std.math.lerp(lod.near_radius, lod.radius, t);
        return std.math.lerp(even, lod.near_radius * std.math.pow(f64, lod.radius / lod.near_radius, t), lod.lambda);
    }
};

/// The frame's cloud inputs, with every value in the range the shaders expect. Disabled clouds give `level_count` 0.
pub fn params(options: Renderer.CloudOptions, frame: Frame) gpu.CloudParams {
    const Options = Renderer.CloudOptions;
    // @max turns a NaN from a hand-edited config into 0.
    const radius: f64 = @max(options.radius, 0);
    if (!options.enabled or radius == 0 or std.math.isInf(radius)) return .{};
    const base: i64 = options.base_altitude;
    const top: i64 = @max(@as(i64, options.top_altitude), base + 1);

    var result: gpu.CloudParams = .{
        // Whole blocks minus whole blocks, so exact in f32 near the band.
        .base = @floatCast(@as(f64, @floatFromInt(base)) - frame.eye_block[1]),
        .height = @floatFromInt(top - base),
        .bottom_extension = @max(options.bottom_extension, 0),
        .bottom_darkness = @max(options.bottom_darkness, 0),
        .light_transmission = std.math.clamp(options.light_transmission, 0, 1),
        .coverage = std.math.clamp(options.coverage, 0, 1),
        .radius = @floatCast(radius),
        .material = frame.material_index,
    };
    const shift = std.math.clamp(options.subdivisions, Options.min_subdivisions, Options.max_subdivisions);
    var lod: Lod = .{
        .shift = shift,
        // The farthest level is never finer than the nearest, and the levels fit gpu.cloud_max_levels.
        .end_shift = std.math.clamp(options.end_subdivisions, shift - (Options.max_levels - 1), shift),
        // The log split divides by it, and the nearest level must end inside the last.
        .near_radius = std.math.clamp(options.lod_near_radius, min_lod_near_radius, @max(radius, min_lod_near_radius)),
        .lambda = std.math.clamp(options.lod_lambda, 0, 1),
        .radius = radius,
    };
    // One draw can launch only `cloud_max_tiles` tiles: columns finer than that lose a subdivision on every level until
    // they fit.
    while (!placeLevels(&result, frame.eye_block, lod)) {
        lod.shift -= 1;
        lod.end_shift -= 1;
    }
    placeLattices(&result, options, frame.time_s, frame.eye_block);
    // Every cloud face lies within the radius plus a coarsest column's walls and the band's height from the camera.
    const coarsest = lod.scale(lod.count() - 1);
    const horizontal_reach = radius + 2 * coarsest;
    const lowest = @as(f64, @floatFromInt(base)) - frame.eye_block[1] - @as(f64, @floatFromInt(top - base)) * result.bottom_extension;
    const vertical_reach = @max(@abs(@as(f64, @floatFromInt(top)) - frame.eye_block[1]), @abs(lowest));
    result.reach = @floatCast(std.math.hypot(horizontal_reach, vertical_reach + coarsest));
    if (options.shadows) result.shadow_extinction = shadowExtinction(options.shadow_strength, frame.material);
    return result;
}

/// Tiles per side of a level with `columns` columns per side: they reach one column past the last, whose empty
/// cubes own the walls on the level's high edges. Must equal clouds.glsl `cloudTilesAcross`.
fn tilesAcross(columns: f64) f64 {
    return @floor(columns / gpu.cloud_tile_columns) + 1;
}

/// Places every level's square of columns around the camera, or returns false when their tiles do not fit one draw.
/// Every level's cubes start at the band's base, so the levels share one vertical grid and a border column meets the
/// coarser level's columns beside it at the same base.
fn placeLevels(result: *gpu.CloudParams, eye: [3]f64, lod: Lod) bool {
    var half: f64 = 0;
    var first_tile: f64 = 0;
    for (result.levels[0..lod.count()], 0..) |*level, index| {
        const scale = lod.scale(index);
        // Every square's edge lies on two of its own cubes, which are one cube of the next level, so a coarser column
        // lies wholly inside the finer square or wholly outside it. The camera lies at least `half - snap` from every
        // edge, and every square holds the last one with a coarser cube to spare.
        const snap = 2 * scale;
        half = @ceil(@max(lod.end(index) + snap, half + scale) / snap) * snap;
        const low: [2]f64 = .{ @floor(eye[0] / snap) * snap - half, @floor(eye[2] / snap) * snap - half };
        const columns = 2 * half / scale;
        const tiles = std.math.pow(f64, tilesAcross(columns), 2);
        if (first_tile + tiles > gpu.cloud_max_tiles) return false;
        // Corners lie on whole cubes and the squares stay small, so the offsets from the camera are exact in f32.
        level.* = .{
            .low = .{ @floatCast(low[0] - eye[0]), result.base, @floatCast(low[1] - eye[2]) },
            .scale = @floatCast(scale),
            .columns = @intFromFloat(columns),
            .first_tile = @intFromFloat(first_tile),
        };
        first_tile += tiles;
    }
    result.level_count = @intCast(lod.count());
    result.tile_count = @intFromFloat(first_tile);
    return true;
}

/// Places each level's slice of the noise lattice over its square, one column past it on every side, and sets
/// the noise's time. A level's points lie `lattice_spacing` of its own cubes apart, so
/// coarser levels sample the noise more coarsely. Every level's noise cell spans the same world size, so all levels
/// sample one noise; a level whose spacing would leave fewer than two points per cell keeps two.
fn placeLattices(result: *gpu.CloudParams, options: Renderer.CloudOptions, time_s: f64, eye: [3]f64) void {
    // The buffer grows to the lattice, but the shaders index it in u32: lattices past `cloud_max_lattice_points`
    // spread their points to fit.
    var cubes_apart: f64 = @max(options.lattice_spacing, 1e-3);
    while (!placeLatticePoints(result, options, cubes_apart, eye)) cubes_apart *= 2;

    // The flow cell spans `flow_size` of each level's own voxels (a lattice point is `cubes_apart` of them), so
    // coarser levels get coarser eddies. Its finest octave keeps at least two lattice points per cell.
    const flow_cell = @max(@as(f64, @floatCast(options.flow_size)) / cubes_apart, 2);
    const flow_points = std.math.floorPowerOfTwo(u32, @intFromFloat(std.math.clamp(flow_cell, 2, 1 << 30)));
    result.flow_shift = std.math.log2_int(u32, flow_points);
    result.flow_octaves = std.math.clamp(options.flow_octaves, 1, @min(Renderer.CloudOptions.max_octaves, result.flow_shift));

    _, result.time_step, result.time_fraction = timeSteps(time_s, options.morph_seconds);
    const flow_seconds, result.flow_time_step, result.flow_time_fraction = timeSteps(time_s, options.flow_seconds);
    result.flow_seconds = @floatCast(flow_seconds);
    const flow_cycle: f64 = @max(options.flow_cycle_seconds, min_morph_seconds);
    result.flow_cycle = @floatCast(flow_cycle);
    result.flow_phase = @floatCast(@mod(time_s / flow_cycle, 1));
    result.flow_speed = @max(options.flow_speed, 0);
}

/// The seconds per step of `step_seconds`, kept above the shortest, and the whole step at `time_s` with how far past
/// it. The step wraps after 2^30 steps, where the clouds jump once.
fn timeSteps(time_s: f64, step_seconds: f32) struct { f64, i32, f32 } {
    const seconds: f64 = @max(step_seconds, min_morph_seconds);
    const steps = time_s / seconds;
    return .{ seconds, @intFromFloat(@mod(@floor(steps), 1 << 30)), @floatCast(steps - @floor(steps)) };
}

/// Places every level's lattice `cubes_apart` of its own cubes apart, or returns false when they do not fit the
/// shaders' u32 point indices.
fn placeLatticePoints(result: *gpu.CloudParams, options: Renderer.CloudOptions, cubes_apart: f64, eye: [3]f64) bool {
    // A point on each side for the interpolation and one for rounding.
    const lattice_margin = 3;
    const max_points: f64 = gpu.cloud_max_lattice_points;
    const levels = result.levels[0..result.level_count];
    const nearest_spacing = cubes_apart * levels[0].scale;
    // Whole lattice points per base noise cell at the nearest level, a power of two, so each octave and each coarser
    // level halves it exactly.
    const feature_size: f64 = @max(options.feature_size, 1);
    const nearest_cells = std.math.floorPowerOfTwo(u32, @intFromFloat(std.math.clamp(@round(feature_size / nearest_spacing), 2, 1 << 16)));
    const noise_cell = @as(f64, @floatFromInt(nearest_cells)) * nearest_spacing;
    var first_point: f64 = 0;
    for (levels, 0..) |*level, index| {
        // The finest octave keeps at least two points per cell, since gradient noise is zero at every lattice point.
        const cells = @max(nearest_cells >> @intCast(@min(index, 31)), 2);
        const spacing = noise_cell / @as(f64, @floatFromInt(cells));
        // The square, one column past it on every side, as each axis's first point and point count.
        const scale: f64 = level.scale;
        const width = (@as(f64, @floatFromInt(level.columns)) + 2) * scale;
        const across = @ceil(width / spacing) + lattice_margin;
        if (first_point + across * across > max_points) return false;
        level.lattice_size = @splat(@intFromFloat(across));
        for (&level.lattice_origin, &level.lattice_shift, 0..) |*origin, *shift, side| {
            const center = eye[2 * side];
            const first = @floor((center + level.low[2 * side] - scale) / spacing) - 1;
            origin.* = @intFromFloat(first);
            shift.* = @floatCast(center / spacing - first);
        }
        level.lattice_spacing = @floatCast(spacing);
        level.noise_cells = cells;
        level.octaves = std.math.clamp(options.octaves, 1, @min(Renderer.CloudOptions.max_octaves, std.math.log2_int(u32, cells)));
        level.first_point = @intFromFloat(first_point);
        first_point += across * across;
    }
    result.octaves = levels[0].octaves;
    result.lattice_points = @intFromFloat(first_point);
    return true;
}

/// The extinction per block of cloud along the sun ray: the material's mean absorption times its density, scaled by
/// `strength`, which has no upper limit. @max turns a NaN into 0.
fn shadowExtinction(strength: f32, material: BlockMaterial) f32 {
    var absorption: f32 = 0;
    for (material.volume_color) |channel| absorption += @max(1 - channel, absorption_floor);
    return @max(strength, 0) * @max(material.density, 0) * absorption / @as(f32, @floatFromInt(material.volume_color.len));
}

fn testFrame(eye: [3]f64) Frame {
    return .{ .time_s = 12345.6, .eye_block = eye, .material_index = 7, .material = .{ .density = 0.5 } };
}

/// A level's width in blocks along x and z.
fn levelWidth(level: gpu.CloudLevel) f32 {
    return @as(f32, @floatFromInt(level.columns)) * level.scale;
}

test "each cloud level nests inside the next on its cubes and reaches its split" {
    const eyes: [3][3]f64 = .{ .{ 0, 70, 0 }, .{ -100_003, 250, 99_999 }, .{ 37, -4000, -1 } };
    const options: Renderer.CloudOptions = .{ .subdivisions = 1, .end_subdivisions = -4, .lod_near_radius = 24 };
    for (eyes) |eye| {
        const result = params(options, testFrame(eye));
        try std.testing.expectEqual(6, result.level_count);
        try std.testing.expect(result.tile_count <= gpu.cloud_max_tiles);
        for (result.levels[1..result.level_count], result.levels[0 .. result.level_count - 1]) |outer, inner| {
            try std.testing.expectEqual(2 * inner.scale, outer.scale);
            const inner_tiles: u32 = @intFromFloat(std.math.pow(f64, tilesAcross(@floatFromInt(inner.columns)), 2));
            try std.testing.expectEqual(inner.first_tile + inner_tiles, outer.first_tile);
            for ([_]usize{ 0, 2 }) |axis| {
                try std.testing.expectEqual(0, @mod(inner.low[axis] - outer.low[axis], outer.scale));
                try std.testing.expect(inner.low[axis] >= outer.low[axis]);
                try std.testing.expect(inner.low[axis] + levelWidth(inner) <= outer.low[axis] + levelWidth(outer));
            }
        }
        // Every level's cubes start at the base, so a border column meets the coarser level's at the same height.
        for (result.levels[0..result.level_count]) |level| try std.testing.expectEqual(result.base, level.low[1]);
        const last = result.levels[result.level_count - 1];
        for ([_]usize{ 0, 2 }) |axis| try std.testing.expect(-last.low[axis] >= result.radius and last.low[axis] + levelWidth(last) >= result.radius);
    }
}

test "columns one draw cannot launch lose subdivisions" {
    const result = params(.{ .subdivisions = 10, .end_subdivisions = 3, .radius = 100_000 }, testFrame(.{ 5, 100, 5 }));
    try std.testing.expectEqual(8, result.level_count);
    try std.testing.expect(result.tile_count <= gpu.cloud_max_tiles and result.levels[0].scale > std.math.ldexp(@as(f32, 1), -10));
}

test "every level's lattice covers its square in its own cubes and samples one noise" {
    for ([_]f32{ 2048, 200_000 }) |radius| {
        const result = params(.{ .radius = radius, .lattice_spacing = 4, .octaves = 6, .feature_size = 512 }, testFrame(.{ 12, 200, -7 }));
        try std.testing.expect(result.lattice_points <= gpu.cloud_max_lattice_points);
        var points: u32 = 0;
        const noise_cell = @as(f32, @floatFromInt(result.levels[0].noise_cells)) * result.levels[0].lattice_spacing;
        for (result.levels[0..result.level_count]) |level| {
            try std.testing.expectEqual(points, level.first_point);
            points += level.lattice_size[0] * level.lattice_size[1];
            // The spacing is four of the level's cubes until it would leave fewer than two points per noise cell.
            try std.testing.expect(level.noise_cells == 2 or radius > 10_000 or level.lattice_spacing == 4 * level.scale);
            try std.testing.expectApproxEqRel(noise_cell, @as(f32, @floatFromInt(level.noise_cells)) * level.lattice_spacing, 1e-6);
            try std.testing.expect(level.octaves >= 1 and level.noise_cells >> @intCast(level.octaves - 1) >= 2);
            // Every read in the square interpolates inside the lattice (cloudThickness clamps to size - 1.001).
            for ([_]usize{ 0, 2 }, level.lattice_shift, level.lattice_size) |axis, shift, size| {
                const low = shift + level.low[axis] / level.lattice_spacing;
                const high = low + levelWidth(level) / level.lattice_spacing;
                try std.testing.expect(low >= 0 and high <= @as(f32, @floatFromInt(size)) - 1.001);
            }
        }
        try std.testing.expectEqual(points, result.lattice_points);
        // The sky reference reaches past the farthest cloud.
        try std.testing.expect(result.reach > result.radius);
    }
}

test "disabled clouds draw nothing" {
    try std.testing.expectEqual(0, params(.{ .enabled = false }, testFrame(@splat(0))).level_count);
    try std.testing.expectEqual(0, params(.{ .radius = std.math.nan(f32) }, testFrame(@splat(0))).level_count);
}

test {
    std.testing.refAllDecls(@This());
}

// A CPU copy of the cloud face rules (clouds.glsl `cloudColumnHeight`, clouds.task, clouds.mesh), checked for a closed
// surface: every ray from the camera must cross as many entry faces as exit faces.
const ClosureModel = struct {
    params: gpu.CloudParams,
    band: f32,

    const not_drawn: f32 = -1;
    const Face = struct { axis: usize, plane: f32, low: [3]f32, high: [3]f32, positive: bool };

    fn inLevel(model: ClosureModel, level: u32, column: [2]i32) bool {
        const columns: i32 = @intCast(model.params.levels[level].columns);
        return column[0] >= 0 and column[1] >= 0 and column[0] < columns and column[1] < columns;
    }

    fn center(level: gpu.CloudLevel, column: [2]i32) [2]f32 {
        return .{ level.low[0] + (@as(f32, @floatFromInt(column[0])) + 0.5) * level.scale, level.low[2] + (@as(f32, @floatFromInt(column[1])) + 0.5) * level.scale };
    }

    fn ownHeight(model: ClosureModel, level: u32, column: [2]i32) f32 {
        const l = model.params.levels[level];
        const c = center(l, column);
        if (@sqrt(c[0] * c[0] + c[1] * c[1]) > model.params.radius) return 0;
        // A world-space thickness, so every level samples one field: low coverage leaves most columns empty.
        const cell: [2]i64 = .{ @intFromFloat(@floor(c[0] / 24)), @intFromFloat(@floor(c[1] / 24)) };
        const hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&cell));
        const unit = @as(f32, @floatFromInt(hash % 1000)) / 1000;
        const thickness = @max(unit - 0.7, 0) / 0.3 * model.band;
        return @ceil(thickness / l.scale) * l.scale;
    }

    fn columnHeight(model: ClosureModel, level: u32, column: [2]i32) f32 {
        const l = model.params.levels[level];
        if (!model.inLevel(level, column)) {
            if (level + 1 >= model.params.level_count) return 0;
            const coarser = model.params.levels[level + 1];
            const c = center(l, column);
            const outer: [2]i32 = .{ @intFromFloat(@floor((c[0] - coarser.low[0]) / coarser.scale)), @intFromFloat(@floor((c[1] - coarser.low[2]) / coarser.scale)) };
            return if (model.inLevel(level + 1, outer)) model.ownHeight(level + 1, outer) else 0;
        }
        if (level > 0) {
            const finer = model.params.levels[level - 1];
            const low: [2]f32 = .{ l.low[0] + @as(f32, @floatFromInt(column[0])) * l.scale, l.low[2] + @as(f32, @floatFromInt(column[1])) * l.scale };
            const width = @as(f32, @floatFromInt(finer.columns)) * finer.scale;
            if (low[0] >= finer.low[0] and low[1] >= finer.low[2] and low[0] < finer.low[0] + width and low[1] < finer.low[2] + width) return not_drawn;
        }
        return model.ownHeight(level, column);
    }

    fn appendFaces(model: ClosureModel, faces: *std.ArrayList(Face), alloc: std.mem.Allocator) !void {
        for (model.params.levels[0..model.params.level_count], 0..) |l, level_index| {
            const level: u32 = @intCast(level_index);
            const across: i32 = @intCast((l.columns / gpu.cloud_tile_columns + 1) * gpu.cloud_tile_columns);
            for (0..@intCast(across)) |zu| for (0..@intCast(across)) |xu| {
                const column: [2]i32 = .{ @intCast(xu), @intCast(zu) };
                // clouds.task skips a tile whose columns and apron lie wholly past the radius.
                const tile_first: [2]i32 = .{ @divFloor(column[0], 8) * 8, @divFloor(column[1], 8) * 8 };
                var nearest: [2]f32 = undefined;
                for (&nearest, tile_first, [2]usize{ 0, 2 }) |*n, first, axis| {
                    const apron_low = l.low[axis] + @as(f32, @floatFromInt(first - 1)) * l.scale;
                    n.* = std.math.clamp(0, apron_low, apron_low + 9 * l.scale);
                }
                // A fine apron column reads the coarser column past the edge, so non-last levels allow one coarser cube of slack.
                const reach = if (level + 1 < model.params.level_count) model.params.levels[level + 1].scale else 0;
                if (@sqrt(nearest[0] * nearest[0] + nearest[1] * nearest[1]) > model.params.radius + reach) continue;
                const in_level = model.inLevel(level, column);
                const height = model.columnHeight(level, column);
                const low: [3]f32 = .{ l.low[0] + @as(f32, @floatFromInt(column[0])) * l.scale, l.low[1], l.low[2] + @as(f32, @floatFromInt(column[1])) * l.scale };
                if (in_level and height > 0) {
                    try faces.append(alloc, .{ .axis = 1, .plane = low[1] + height, .low = low, .high = .{ low[0] + l.scale, 0, low[2] + l.scale }, .positive = true });
                    var bottom = low;
                    bottom[1] -= height * model.params.bottom_extension;
                    try faces.append(alloc, .{ .axis = 1, .plane = bottom[1], .low = bottom, .high = .{ low[0] + l.scale, 0, low[2] + l.scale }, .positive = false });
                }
                for ([_]usize{ 0, 2 }) |axis| {
                    var before_column = column;
                    before_column[axis / 2] -= 1;
                    const before = model.columnHeight(level, before_column);
                    const owned = in_level or model.inLevel(level, before_column);
                    if (!owned or height == not_drawn or before == not_drawn or before == height) continue;
                    var high = low;
                    high[2 - axis] += l.scale;
                    // One wall between the tops and, with an extension, one between the bottoms, as clouds.mesh.
                    for ([_]f32{ 1, -model.params.bottom_extension }) |stretch| {
                        if (stretch == 0) continue;
                        var wall_low = low;
                        wall_low[1] += @min(height * stretch, before * stretch);
                        high[1] = low[1] + @max(height * stretch, before * stretch);
                        try faces.append(alloc, .{ .axis = axis, .plane = low[axis], .low = wall_low, .high = high, .positive = height < before });
                    }
                }
            };
        }
    }

    fn faceBefore(_: void, a: Face, b: Face) bool {
        if (a.axis != b.axis) return a.axis < b.axis;
        return a.plane < b.plane;
    }

    /// Entries minus exits along the ray from `origin` toward `direction`.
    fn crossings(faces: []const Face, origin: [3]f32, direction: [3]f32) i32 {
        var net: i32 = 0;
        for (faces) |face| {
            const t = (face.plane - origin[face.axis]) / direction[face.axis];
            if (!(t > 0)) continue;
            var inside = true;
            for (0..3) |axis| {
                if (axis == face.axis) continue;
                const p = origin[axis] + t * direction[axis];
                inside = inside and p > face.low[axis] and p < face.high[axis];
            }
            if (!inside) continue;
            const entering = (direction[face.axis] > 0) != face.positive;
            net += if (entering) 1 else -1;
        }
        return net;
    }
};

test "the cloud faces of every level close one surface" {
    // A small radius keeps several levels and their seams while the face count stays small: every ray tests every
    // face, so the default radius took minutes.
    const options: Renderer.CloudOptions = .{ .radius = 2048, .lod_near_radius = 128 };
    const result = params(options, testFrame(.{ 1003, 70, -2005 }));
    const model: ClosureModel = .{ .params = result, .band = result.height };
    var faces: std.ArrayList(ClosureModel.Face) = .empty;
    defer faces.deinit(std.testing.allocator);
    try model.appendFaces(&faces, std.testing.allocator);
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var open: u32 = 0;
    for (0..400) |_| {
        const direction: [3]f32 = .{ random.float(f32) * 2 - 1, random.float(f32) * 0.6 + 0.02, random.float(f32) * 2 - 1 };
        const origin: [3]f32 = .{ random.float(f32), random.float(f32), random.float(f32) };
        const net = ClosureModel.crossings(faces.items, origin, direction);
        if (net != 0) {
            open += 1;
            if (open <= 5) std.debug.print("open ray dir {any} net {d}\n", .{ direction, net });
        }
    }
    try std.testing.expectEqual(0, open);

    // No two faces may overlap on one plane: the integral would count both. Sorting keeps the comparisons within
    // each plane, so adding the lower wall segments does not make this quadratic over every face in the volume.
    std.mem.sort(ClosureModel.Face, faces.items, {}, ClosureModel.faceBefore);
    var overlaps: u32 = 0;
    for (faces.items, 0..) |a, index| {
        var next = index + 1;
        while (next < faces.items.len and faces.items[next].axis == a.axis and faces.items[next].plane == a.plane) : (next += 1) {
            const b = faces.items[next];
            var area = true;
            for (0..3) |axis| {
                if (axis == a.axis) continue;
                area = area and @min(a.high[axis], b.high[axis]) > @max(a.low[axis], b.low[axis]);
            }
            if (!area) continue;
            overlaps += 1;
            if (overlaps <= 5) std.debug.print("overlap {any}\n   with {any}\n", .{ a, b });
        }
    }
    try std.testing.expectEqual(0, overlaps);
}
