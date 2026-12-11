//! Turns the wind into each frame's `gpu.WaterParams`. Surfaces stay flat block faces; transparent_frag.frag tilts
//! the top faces of every material with `waves` (materials.zon) by the normal of `max_wave_layers` layers of gradient
//! noise, each scrolling its own way through a slow warp, like scrolling normal maps. So the waves never open gaps at
//! block edges or cut through the ground, and they never repeat the way a sum of fixed sines does.
//!
//! Each `WindOptions` field changes one thing: `wave_size` the layers' lengths, `speed` their steepness and which of
//! them the wind has raised, `choppiness` the octave gain, `wave_speed` how fast they move, and `turbulence` the warp.
//! The layers run every way, so the wind has no direction. Each layer's lattice position is computed here in f64 and
//! split into a whole cell and a fraction, so the pattern stays exact at any time and distance.

const std = @import("std");

const Renderer = @import("../../../Renderer.zig");
const Block = @import("../../../world/Block.zig").Block;
const gpu = @import("../gpu.zig");
const BlockMaterials = @import("BlockMaterials.zig");
const BlockMaterial = BlockMaterials.BlockMaterial;
const materialIndex = BlockMaterials.materialIndex;

/// The clock the warp pattern drifts through wraps after this many seconds, so f32 keeps it precise. It jumps once
/// per wrap.
const time_period_s: f64 = 3600;
/// Blocks per second squared: one block is a meter.
const gravity: f32 = 9.81;
/// Below this wind speed, in blocks per second, the water lies still.
const calm_wind_speed: f32 = 0.5;
/// The longest waves a wind raises are this many blocks long per squared meter per second of wind: about a tenth of a
/// fully raised sea's peak, since the swell is longer than a block surface shows. A layer longer than that is raised
/// only in part.
const raised_length_per_wind_squared: f32 = 0.08;
/// The shortest `WindOptions.wave_size` the layers accept, in blocks.
const min_wave_size: f32 = 0.5;
/// Each layer's waves are this share of the previous layer's length.
const layer_length_step: f32 = 0.38;
/// The steepest a layer tilts at a calm breeze and at `steep_wind_speed` and above.
const calm_strength: f32 = 0.12;
const steep_strength: f32 = 0.4;
const steep_wind_speed: f32 = 15;
/// At `WindOptions.wave_speed` 1, the patterns scroll at this share of the speed of a deep-water wave as long as each
/// layer's, and the warp drifts through this many patterns per second.
const scroll_share: f32 = 0.5;
const warp_drift: f64 = 0.05;
/// The golden angle in radians: stepping by it turns the layers apart for any count.
const golden_angle: f32 = 2.39996;

/// What the frame's water depends on besides the wind.
pub const Frame = struct {
    /// Seconds on any steady clock.
    time_s: f64,
    eye: gpu.Eye,
    medium: gpu.EyeMedium = .{},
};

/// The medium in the `column` of a camera at world height `eye_y`, with the `materials`
/// (`BlockMaterials.hostMaterials`): a transparent block with density, such as water. Surfaces follow the mesher: a top
/// face borders a different transparent block, and only such a face sits at its block's fluid level instead of its
/// block's top. The camera never moves off a surface; the composite stands in for a surface the near plane clips.
pub fn eyeMedium(column: *const Renderer.CameraColumn, eye_y: f64, materials: []const BlockMaterial) gpu.EyeMedium {
    // column[1] holds the camera; a medium only in column[0] can still have its surface just below the camera.
    const start: usize = if (isMedium(column[1], materials)) 1 else if (isMedium(column[0], materials)) 0 else return .{};
    const run = runTop(column, start);
    const material = materialIndex(column[start]);
    // Block centers sit on whole coordinates, matching the column's rounding.
    const height = run.top - @as(f32, @floatCast(eye_y - @round(eye_y)));
    return .{
        // Above its top, the camera is in the air over the medium or in its block's air above the lowered surface.
        .material = if (height > 0) material else gpu.EyeMedium.none,
        .surface_material = if (run.open) material else gpu.EyeMedium.none,
        .height = height,
    };
}

fn isMedium(block: Block, materials: []const BlockMaterial) bool {
    return block.isVisible() and block.isTransparent() and materials[materialIndex(block)].density > 0;
}

/// Where the run of `column[start]`'s block ends overhead, relative to the center of `column[1]`, and whether it
/// ends in an open surface.
fn runTop(column: *const Renderer.CameraColumn, start: usize) struct { top: f32, open: bool } {
    const block = column[start];
    var end = start;
    // Every level of one fluid continues its run (`Block.isSameFluid`), as the mesher joins them.
    while (end + 1 < column.len and column[end + 1].base() == block.base()) end += 1;
    const top = @as(f32, @floatFromInt(end)) - 0.5;
    // A run past the column's top is deep water whose surface lies out of reach, not a ceiling that hides the sun.
    if (end + 1 == column.len) return .{ .top = top, .open = true };
    if (!column[end + 1].isTransparent()) return .{ .top = top, .open = false };
    // The mesher's surface: the block's fluid level, in sixteenths of its height.
    const level: f32 = @floatFromInt(column[end].fluidLevel() orelse Block.max_fluid_level);
    return .{ .top = top - 1 + level / Block.max_fluid_level, .open = true };
}

/// The frame's wave inputs for `ChunkRenderer.PassContext.water`.
pub fn params(wind: Renderer.WindOptions, frame: Frame) gpu.WaterParams {
    const wind_speed = @abs(wind.speed);
    const wave_speed = @abs(wind.wave_speed);
    const whole = frame.eye.wholePosition();
    var result: gpu.WaterParams = .{
        .eye_block = .{ @intFromFloat(whole[0]), @intFromFloat(whole[2]) },
        .time = @floatCast(@rem(frame.time_s, time_period_s)),
        .octave_gain = @abs(wind.choppiness),
        .warp_reach = @abs(wind.turbulence),
        .warp_phase = @floatCast(@rem(frame.time_s * warp_drift * wave_speed, time_period_s)),
        .eye = frame.medium,
    };
    if (wind_speed < calm_wind_speed) return result;
    const strength = std.math.lerp(calm_strength, steep_strength, @min(wind_speed / steep_wind_speed, 1));
    const raised_length = raised_length_per_wind_squared * wind_speed * wind_speed;
    var length = @max(wind.wave_size, min_wave_size);
    for (&result.layers, 0..) |*layer, index| {
        defer length *= layer_length_step;
        const angle = @as(f32, @floatFromInt(index)) * golden_angle;
        const speed = wave_speed * scroll_share * @sqrt(gravity * length / std.math.tau);
        const drift: [2]f64 = .{ @cos(angle) * speed * frame.time_s, @sin(angle) * speed * frame.time_s };
        const frequency = 1 / length;
        // The lattice position of the camera's whole block, in f64 so it stays exact at any time and distance.
        var cell: [2]i32 = undefined;
        var offset: [2]f32 = undefined;
        for (&cell, &offset, [2]f64{ whole[0], whole[2] }, drift) |*whole_cell, *fraction, position, moved| {
            const lattice = (position - moved) * frequency;
            const floor = @floor(lattice);
            whole_cell.* = @intFromFloat(floor);
            fraction.* = @floatCast(lattice - floor);
        }
        const raised = @min(raised_length / length, 1);
        layer.* = .{ .cell = cell, .offset = offset, .frequency = frequency, .strength = strength * raised };
    }
    result.layer_count = gpu.max_wave_layers;
    return result;
}

test "each wind setting changes its own part of the waves" {
    const frame: Frame = .{ .time_s = 1e6, .eye = .init(@splat(0), .{ 1e6 + 0.25, 64.5, -30.75 }) };
    try std.testing.expectEqual(0, params(.{ .speed = 0 }, frame).layer_count);
    const breeze = params(.{}, frame);
    // Each layer is shorter than the last, and its lattice fraction stays in one cell far from the origin.
    for (breeze.layers[1..], breeze.layers[0 .. breeze.layers.len - 1]) |layer, longer| {
        try std.testing.expect(layer.frequency > longer.frequency);
        for (layer.offset) |fraction| try std.testing.expect(fraction >= 0 and fraction < 1);
    }
    // A stronger wind steepens the waves without resizing them; a light one raises the short layers more than the
    // long one.
    const gale = params(.{ .speed = 20 }, frame);
    try std.testing.expectEqual(breeze.layers[0].frequency, gale.layers[0].frequency);
    try std.testing.expect(gale.layers[0].strength > breeze.layers[0].strength);
    const light = params(.{ .speed = 3 }, frame);
    try std.testing.expect(light.layers[0].strength < light.layers[2].strength);
    // The wave size resizes the layers, and the other settings reach the shader unchanged in size.
    const large = params(.{ .wave_size = 12 }, frame);
    try std.testing.expect(large.layers[0].frequency < breeze.layers[0].frequency);
    const defaults: Renderer.WindOptions = .{};
    const choppy = params(.{ .choppiness = defaults.choppiness + 0.05, .turbulence = defaults.turbulence + 1 }, frame);
    try std.testing.expectEqual(breeze.layers[0].frequency, choppy.layers[0].frequency);
    try std.testing.expect(choppy.octave_gain > breeze.octave_gain and choppy.warp_reach > breeze.warp_reach);
    // At wave speed 0 the pattern stands still.
    const still_frame: Frame = .{ .time_s = 0, .eye = frame.eye };
    const still = params(.{ .wave_speed = 0 }, frame);
    try std.testing.expectEqual(params(.{}, still_frame).layers[0].offset, still.layers[0].offset);
    try std.testing.expectEqual(0, still.warp_phase);
}

test "eyeMedium follows the lowered surface" {
    var materials: [std.enums.EnumIndexer(Block).count]BlockMaterial = @splat(.{});
    materials[materialIndex(.water_16)] = .{ .density = 0.25 };
    var column: Renderer.CameraColumn = @splat(.air);
    column[0] = .water_16;
    column[1] = .water_12;
    const water = materialIndex(.water_16);
    // The camera block's top face is open at level 12, so its surface sits 0.25 above the block center.
    try std.testing.expectEqual(gpu.EyeMedium{ .material = water, .surface_material = water, .height = 0.25 }, eyeMedium(&column, 0, &materials));
    // Above the lowered surface the camera is in air, with the surface below it.
    const above = eyeMedium(&column, 0.4, &materials);
    try std.testing.expectEqual(gpu.EyeMedium{ .surface_material = water, .height = above.height }, above);
    try std.testing.expectApproxEqAbs(-0.15, above.height, 1e-6);
    // The camera's block is air over water whose surface lies 0.75 below the camera's block center.
    column[0] = .water_12;
    column[1] = .air;
    const over = eyeMedium(&column, -0.3, &materials);
    try std.testing.expectEqual(gpu.EyeMedium{ .surface_material = water, .height = over.height }, over);
    try std.testing.expectApproxEqAbs(-0.45, over.height, 1e-6);
    // A flooded space has no surface, so no face of its top is lowered.
    column[1] = .water_16;
    column[2] = .water_16;
    column[3] = .stone;
    try std.testing.expectEqual(gpu.EyeMedium{ .material = water, .height = 1.5 }, eyeMedium(&column, 0, &materials));
}

test {
    std.testing.refAllDecls(@This());
}
