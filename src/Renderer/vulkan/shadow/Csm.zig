//! Cascaded shadow map CPU math: split radii, light basis, tile windows and matrices.

const std = @import("std");
const testing = std.testing;

/// The main view takes bit 0 of a meshlet's visibility word. Each following bit is one cascade.
pub const max_cascades = 31;
/// Largest tile grid per cascade. The shader's valid mask holds 256 bits.
pub const max_tiles_per_side = 16;
/// A window must be wider than the drift band it moves by (`recenter_tiles` each way).
pub const min_tiles_per_side = 2;
/// Bounds of the shadow map side the settings allow.
pub const min_map_size = 512;
pub const max_map_size = 8192;
pub const min_tile_size = 64;
/// Keeps the redraw budget positive, since the renderer draws one due tile anyway.
pub const min_budget_ms = 0.1;
/// Memory the depth array may take. Over it, the settings trim the cascade count instead of
/// letting the allocation fail. The default 4096 map with 12 cascades needs 832 MiB.
pub const max_image_bytes = 1 << 30;
/// Bytes per texel of the widest depth format `pickDepthFormat` may fall back to.
const max_texel_bytes = 4;

pub const Vec3f = @Vector(3, f32);
pub const Vec3d = @Vector(3, f64);

pub const world_up: Vec3f = .{ 0.0, 1.0, 0.0 };

/// Above this dot the light is parallel to the up reference, degenerating the cross basis.
const parallel_dot_threshold = 0.99;
/// The PSSM log term degenerates below 1.0, so splits never fall below this value.
const clamped_split_near: f32 = 1.0;

const day_dawn: f32 = -0.1;
const day_dusk: f32 = 0.25;

/// Sun elevation length below which the horizontal direction is degenerate.
const degenerate_horizon_eps: f32 = 1e-6;

/// Tiles the camera may drift from the window center before it moves. The value is past half a
/// tile, so an oscillating camera does not redraw a row each frame.
pub const recenter_tiles: f64 = 0.625;

/// Live-editable quality and cost knobs. The defaults mirror Config.zon, and an image change needs `recreate()`.
pub const ShadowConfig = struct {
    enabled: bool = true,
    cascade_count: u32 = 12,
    shadow_map_size: u32 = 4096,
    depth_format: enum { d16, d32 } = .d32,
    // Covers the far low-detail band so distant chunks keep shadows.
    max_shadow_distance: f32 = 128000,
    pssm_lambda: f32 = 1.0,
    /// Radius of the nearest cascade in blocks. PSSM spans from here to `max_shadow_distance`.
    min_split_radius: f32 = 4.0,
    /// Texels per side of one cached tile: a power of two giving 4 to 16 tiles per side.
    shadow_tile_size: u32 = 256,
    /// GPU milliseconds per frame that the redraws may spend. One tile always draws.
    shadow_budget_ms: f32 = 1.0,
    /// Near-cascade frames between re-latches. Outer cascades ramp toward `relatch_max_frames`.
    relatch_min_frames: u32 = 64,
    relatch_max_frames: u32 = 512,
    relatch_lambda: f32 = 1.0,
    /// Near-cascade texels the sun must move before the light re-orients. Smaller follows the sun
    /// more often but redraws more. 0 re-orients on any movement.
    light_step_texels: f32 = 1.0,
    // Clamping a low sun up keeps the very long shadows it casts sane.
    min_sun_elevation_deg: f32 = 0,
    /// Light-axis depth each cascade covers, centered near the camera. Farther casters cast nothing.
    max_depth_range: f32 = 65536,
    min_chunk_texels: f32 = 1,
    /// Chunks below this detail level never cast. Coarser levels still do.
    lowest_shadow_level: i32 = 0,
    // Negative depth bias fattens occluders, closing the lit band a positive bias causes. The normal offset handles acne.
    depth_bias_constant: f32 = 0,
    depth_bias_slope: f32 = 0,
    // Caps slope-scale bias so steep faces cannot saturate their stored depth.
    depth_bias_clamp: f32 = 0,
    normal_bias_scale: f32 = 1.5,
    /// PCF blur radius in world blocks, so every cascade gets the same penumbra.
    blur_radius: f32 = 1.0,
    /// Pixelated-shadow cell size in blocks, rounded to a whole number of cells per block. 0 keeps smooth shadows.
    shadow_pixel_size: f32 = 0,
    /// Outer share of each cascade's radial range over which it dithers into the next. Each fragment
    /// in that band filters one of the two cascades, so a wider band costs only the extra lookup.
    cascade_blend: f32 = 0.25,
    /// Fraction of `max_shadow_distance` at which the outermost cascade fades to lit.
    last_cascade_fade: f32 = 0.85,
    shadow_strength: f32 = 1.0,
    debug_cascade_colors: bool = false,

    /// The sanitized tile grid: a power-of-two count in [`min_tiles_per_side`, `max_tiles_per_side`], map trimmed to whole tiles.
    pub fn tileGrid(self: ShadowConfig) TileGrid {
        const requested = self.shadow_map_size / @max(self.shadow_tile_size, 1);
        const tiles = std.math.clamp(std.math.floorPowerOfTwo(u32, @max(requested, 1)), min_tiles_per_side, max_tiles_per_side);
        const tile_texels = @max(self.shadow_map_size / tiles, 1);
        return .{ .tiles_per_side = tiles, .tile_texels = tile_texels };
    }

    /// The config clamped into the ranges the settings page allows, so the image fits memory and
    /// the cascade and re-latch math never sees a degenerate value. Every config the renderer gets passes through it.
    pub fn sanitized(self: ShadowConfig) ShadowConfig {
        var result = self;
        result.lowest_shadow_level = std.math.clamp(self.lowest_shadow_level, -4, 24);
        result.shadow_tile_size = @max(self.shadow_tile_size, min_tile_size);
        result.shadow_map_size = std.math.clamp(self.shadow_map_size, min_map_size, max_map_size);
        // maxCascadesInBudget counts layers of the trimmed map, so both sizes must be final.
        result.cascade_count = std.math.clamp(self.cascade_count, 1, result.maxCascadesInBudget());
        result.shadow_budget_ms = @max(self.shadow_budget_ms, min_budget_ms);
        result.relatch_min_frames = @max(self.relatch_min_frames, 1);
        result.relatch_max_frames = @max(self.relatch_max_frames, result.relatch_min_frames);
        result.relatch_lambda = std.math.clamp(self.relatch_lambda, 0.0, 1.0);
        result.light_step_texels = @max(self.light_step_texels, 0.0);
        return result;
    }

    /// The most cascades whose layers, plus the re-latch spare, fit `max_image_bytes`, at least one.
    fn maxCascadesInBudget(self: ShadowConfig) u32 {
        const map_texels: u64 = self.tileGrid().mapTexels();
        const layers = max_image_bytes / (map_texels * map_texels * max_texel_bytes);
        return @intCast(std.math.clamp(layers -| 1, 1, max_cascades));
    }
};

/// Tile counts one shadow map splits into, trimmed to whole tiles.
pub const TileGrid = struct {
    tiles_per_side: u32,
    tile_texels: u32,

    /// The map side in texels: whole tiles only.
    pub fn mapTexels(self: TileGrid) u32 {
        return self.tiles_per_side * self.tile_texels;
    }
};

/// The light looks along `forward`. `right` and `up` follow lookAtRH (s = f × up, u = s × f).
pub const LightBasis = struct {
    right: Vec3f,
    up: Vec3f,
    forward: Vec3f,

    /// Light-space coordinates of an absolute world point, in f64 for sub-texel precision.
    pub fn project(self: LightBasis, point: Vec3d) [3]f64 {
        return .{ dot3d(point, @floatCast(self.right)), dot3d(point, @floatCast(self.up)), dot3d(point, @floatCast(self.forward)) };
    }

    /// The absolute world point with the given light-space coordinates.
    pub fn unproject(self: LightBasis, coords: [3]f64) Vec3d {
        var point: Vec3d = @splat(0.0);
        for ([3]Vec3f{ self.right, self.up, self.forward }, coords) |axis, coord| {
            point += @as(Vec3d, @floatCast(axis)) * @as(Vec3d, @splat(coord));
        }
        return point;
    }
};

/// One light-space orthographic box for one tile. Its center stays in light space: rebuilding it as a world point
/// and projecting it back would add the basis axes' f32 orthogonality error times the absolute coordinate, which
/// shifts casters against receivers far from the origin.
pub const OrthoBox = struct {
    center_light: [3]f64,
    radius: f32,
    near_plane: f32,
    far_plane: f32,
    basis: LightBasis,
};

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const interpolation = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return interpolation * interpolation * (3.0 - 2.0 * interpolation);
}

/// Day factor in [0, 1] from the sun's elevation.
pub fn sunDayFromSunDir(sun_dir: Vec3f) f32 {
    return smoothstep(day_dawn, day_dusk, sun_dir[1]);
}

pub fn dot3f(a: Vec3f, b: Vec3f) f32 {
    return @reduce(.Add, a * b);
}

fn dot3d(a: Vec3d, b: Vec3d) f64 {
    return @reduce(.Add, a * b);
}

fn cross3f(a: Vec3f, b: Vec3f) Vec3f {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

pub fn normalize3f(v: Vec3f) Vec3f {
    const length_squared = dot3f(v, v);
    if (length_squared <= degenerate_horizon_eps * degenerate_horizon_eps) return .{ 0, -1, 0 };
    return v / @as(Vec3f, @splat(@sqrt(length_squared)));
}

/// True when the live light direction turns more than `step_cos` away from the latched basis.
pub fn shouldStepLight(current: Vec3f, live: Vec3f, step_cos: f32) bool {
    return dot3f(current, live) < step_cos;
}

/// The shadow view looks along -sun_dir (light travel). Shaders light inward normals with dot(normal, -sun_dir).
pub fn lightDirFromSunDir(sun_dir: Vec3f) Vec3f {
    return normalize3f(-sun_dir);
}

/// Raises a sun near or below the horizon to `min_elevation_deg`, preserving azimuth.
pub fn clampSunElevation(sun_dir: Vec3f, min_elevation_deg: f32) Vec3f {
    const min_rad = std.math.degreesToRadians(min_elevation_deg);
    const elevation = std.math.asin(std.math.clamp(sun_dir[1], -1.0, 1.0));
    const horizontal = sun_dir * Vec3f{ 1.0, 0.0, 1.0 };
    const horiz_len = @sqrt(dot3f(horizontal, horizontal));
    // At/above the minimum elevation, or straight overhead (degenerate azimuth), leave alone.
    if (elevation >= min_rad or horiz_len < degenerate_horizon_eps) return normalize3f(sun_dir);
    return horizontal * @as(Vec3f, @splat(@cos(min_rad) / horiz_len)) + Vec3f{ 0.0, @sin(min_rad), 0.0 };
}

/// Lambda-weighted blend between a uniform and a logarithmic ramp.
fn rampBlend(comptime T: type, count: usize, cascade_index: usize, first: T, last: T, lambda: T) T {
    const t = if (count == 1) 1.0 else @as(T, @floatFromInt(cascade_index)) / @as(T, @floatFromInt(count - 1));
    const uniform_i = first + (last - first) * t;
    const log_i = first * std.math.pow(T, last / first, t);
    return lambda * log_i + (1.0 - lambda) * uniform_i;
}

/// Practical PSSM split radii: the first equals `near` and the last `far`. Live edits can make the radii degenerate, so this function clamps them.
fn pssmSplits(near: f32, far: f32, count: u32, lambda: f32) [max_cascades]f32 {
    const safe_near = @max(near, clamped_split_near);
    const safe_far = @max(far, safe_near + 1.0);
    var splits: [max_cascades]f32 = @splat(0.0);
    for (splits[0..count], 0..) |*destination, cascade_index| {
        destination.* = rampBlend(f32, count, cascade_index, safe_near, safe_far, lambda);
    }
    return splits;
}

/// Effective per-cascade outer split radii, from `min_split_radius` to `max_shadow_distance`.
pub fn splitRadii(cfg: ShadowConfig) [max_cascades]f32 {
    return pssmSplits(cfg.min_split_radius, cfg.max_shadow_distance, cfg.cascade_count, cfg.pssm_lambda);
}

/// Per-cascade frames between re-latches, ramping from `relatch_min_frames` at cascade 0 to `relatch_max_frames`.
pub fn relatchIntervals(cfg: ShadowConfig) [max_cascades]u32 {
    const count = cfg.cascade_count;
    var intervals: [max_cascades]u32 = @splat(cfg.relatch_min_frames);
    if (count == 1) return intervals;
    const min_f: f64 = @floatFromInt(cfg.relatch_min_frames);
    const max_f: f64 = @floatFromInt(cfg.relatch_max_frames);
    // The ramp stays within [min_f, max_f], so the rounded value fits a u32.
    for (intervals[0..count], 0..) |*dest, i| dest.* = @intFromFloat(@round(rampBlend(f64, count, i, min_f, max_f, cfg.relatch_lambda)));
    return intervals;
}

/// Orthonormal basis with the light looking along `light_dir`, following lookAtRH.
pub fn buildLightBasis(light_dir: Vec3f, up_ref: Vec3f) LightBasis {
    const forward = normalize3f(light_dir);
    const up_choice: Vec3f = if (@abs(dot3f(forward, up_ref)) > parallel_dot_threshold)
        .{ 0.0, 0.0, 1.0 }
    else
        up_ref;
    const right = normalize3f(cross3f(forward, up_choice));
    const up = normalize3f(cross3f(right, forward));
    return .{ .right = right, .up = up, .forward = forward };
}

/// World blocks one tile spans. The tile factors cancel, so the formula needs one divide.
pub fn tileWorldSize(split_radius: f32, tiles_per_side: u32) f64 {
    const half_tiles: f64 = @as(f64, @floatFromInt(@max(tiles_per_side, min_tiles_per_side))) / 2.0;
    return @as(f64, split_radius) / (half_tiles - recenter_tiles);
}

/// The camera's position in tile units along the two window axes (depth is not needed).
pub fn cameraTile(basis: LightBasis, view_pos: Vec3d, tile_world: f64) [2]f64 {
    const light = basis.project(view_pos);
    return .{ light[0] / tile_world, light[1] / tile_world };
}

/// The window's first tile that centers it on the camera tile. Subtracting the half count as a float is exact for odd counts.
pub fn centeredWindow(camera_tile: [2]f64, tiles_per_side: u32) [2]i64 {
    const half: f64 = @as(f64, @floatFromInt(tiles_per_side)) / 2.0;
    return .{ @intFromFloat(@round(camera_tile[0] - half)), @intFromFloat(@round(camera_tile[1] - half)) };
}

/// The window to move to, or null while the camera stays within the drift band. Each axis moves on its own.
pub fn recenteredWindow(window_min: [2]i64, camera_tile: [2]f64, tiles_per_side: u32) ?[2]i64 {
    const half: f64 = @as(f64, @floatFromInt(tiles_per_side)) / 2.0;
    var moved = window_min;
    for (&moved, centeredWindow(camera_tile, tiles_per_side), camera_tile) |*min, centered_min, camera| {
        if (@abs(camera - (@as(f64, @floatFromInt(min.*)) + half)) > recenter_tiles) min.* = centered_min;
    }
    return if (std.meta.eql(moved, window_min)) null else moved;
}

/// The layer slot a world tile wraps into.
pub fn layerTile(world_tile: i64, tiles_per_side: u32) u32 {
    return @intCast(@mod(world_tile, @as(i64, tiles_per_side)));
}

/// The window's world tile that wraps into the layer slot, the inverse of `layerTile`.
pub fn windowTile(window_min: i64, layer_slot: u32, tiles_per_side: u32) i64 {
    return window_min + @mod(layer_slot - window_min, @as(i64, tiles_per_side));
}

/// Inclusive world tile range a light-space box covers, clipped to the window. Null when it misses.
pub fn tileRange(light_min: [2]f64, light_max: [2]f64, tile_world: f64, window_min: [2]i64, tiles_per_side: u32) ?[2][2]i64 {
    var range: [2][2]i64 = undefined;
    for (&range, light_min, light_max, window_min) |*axis_range, low, high, min| {
        const first = @max(@as(i64, @intFromFloat(@floor(low / tile_world))), min);
        const last = @min(@as(i64, @intFromFloat(@floor(high / tile_world))), min + @as(i64, tiles_per_side) - 1);
        if (first > last) return null;
        axis_range.* = .{ first, last };
    }
    return range;
}

/// Light-axis depth one cascade covers: four split radii so the sphere fits at any non-stale anchor, and at least `max_depth_range`.
pub fn cascadeDepthRange(split_radius: f32, max_depth_range: f32) f32 {
    return @max(max_depth_range, 4.0 * split_radius);
}

/// The light-axis plane a cascade's depth range centers on, snapped to a quarter range.
pub fn depthAnchor(camera_depth: f64, depth_range: f32) f64 {
    const step: f64 = @as(f64, depth_range) / 4.0;
    return @round(camera_depth / step) * step;
}

/// True once the camera left the middle half of the cascade's depth range.
pub fn depthAnchorStale(anchor: f64, camera_depth: f64, depth_range: f32) bool {
    return @abs(camera_depth - anchor) > @as(f64, depth_range) / 4.0;
}

/// The box's view-projection at the camera origin, GLSL column-major (translation in the 4th
/// column, bottom row (0,0,0,1)) so w stays 1. Vulkan depth [0,1] maps near to 0 and far to 1.
/// `view_pos` is the point the GPU's camera-relative positions count from (`gpu.Eye.position`).
pub fn viewProjAtOrigin(box: OrthoBox, view_pos: Vec3d) [16]f32 {
    const s = box.basis.right;
    const u = box.basis.up;
    const f = box.basis.forward;
    const fnf = box.far_plane - box.near_plane;
    const offset = @as(Vec3d, box.basis.project(view_pos)) - @as(Vec3d, box.center_light);
    var m: [16]f32 = @splat(0.0);
    // Vector element access needs a comptime index, so the loop stays inline.
    inline for (0..3) |c| {
        m[c * 4] = s[c] / box.radius;
        m[c * 4 + 1] = u[c] / box.radius;
        m[c * 4 + 2] = f[c] / fnf;
    }
    m[12] = @floatCast(offset[0] / @as(f64, box.radius));
    m[13] = @floatCast(offset[1] / @as(f64, box.radius));
    m[14] = @floatCast((offset[2] - @as(f64, box.near_plane)) / @as(f64, fnf));
    m[15] = 1.0;
    return m;
}

/// Camera-relative cull planes, in Frustum's inside = normal·p + w >= 0 convention.
pub fn cullPlanes(box: OrthoBox, view_pos: Vec3d) [6][4]f32 {
    const s = box.basis.right;
    const u = box.basis.up;
    const f = box.basis.forward;
    // The box center in light space, relative to the camera.
    const center: Vec3f = @floatCast(@as(Vec3d, box.center_light) - @as(Vec3d, box.basis.project(view_pos)));
    const s_c, const u_c, const f_c = center;
    return .{
        withW(s, box.radius - s_c),      withW(-s, box.radius + s_c),
        withW(u, box.radius - u_c),      withW(-u, box.radius + u_c),
        withW(f, -f_c - box.near_plane), withW(-f, f_c + box.far_plane),
    };
}

/// The vector `xyz` with `w` appended, as the GPU's vec4 layout.
pub fn withW(xyz: Vec3f, w: f32) [4]f32 {
    return .{ xyz[0], xyz[1], xyz[2], w };
}

/// One bit per meshlet direction (+x, -x, +y, -y, +z, -z) facing the sun.
pub fn sunFacingDirections(light_dir: Vec3f) u32 {
    var mask: u32 = 0;
    for (@as([3]f32, light_dir), 0..) |component, axis| {
        if (component < 0.0) mask |= @as(u32, 1) << @intCast(axis * 2);
        if (component > 0.0) mask |= @as(u32, 1) << @intCast(axis * 2 + 1);
    }
    return mask;
}

test "ramp splits and relatch intervals keep their endpoints and order" {
    const splits = pssmSplits(0.01, 256.0, 3, 0.35);
    try testing.expect(splits[0] < splits[1] and splits[1] < splits[2]);
    try testing.expectApproxEqAbs(splits[0], clamped_split_near, 1e-4);
    try testing.expectApproxEqAbs(splits[2], 256.0, 1e-3);

    const uniform = pssmSplits(0.01, 256.0, 3, 0.0);
    const log_heavy = pssmSplits(0.01, 256.0, 3, 1.0);
    try testing.expectApproxEqAbs(uniform[2], 256.0, 1e-3);
    try testing.expectApproxEqAbs(log_heavy[2], 256.0, 1e-3);
    // Log packs the near cascades tighter than uniform.
    try testing.expect(log_heavy[1] < uniform[1]);

    const cfg: ShadowConfig = .{ .cascade_count = 4, .relatch_min_frames = 2, .relatch_max_frames = 16 };
    const intervals = relatchIntervals(cfg);
    try testing.expectEqual(@as(u32, 2), intervals[0]);
    try testing.expectEqual(@as(u32, 16), intervals[3]);
    for (intervals[0..3], intervals[1..4]) |prev, next| try testing.expect(next >= prev);
}

test "buildLightBasis degeneracy and orthonormality" {
    // Vertical light must still produce a finite basis via the {0,0,1} fallback up.
    const vertical = buildLightBasis(.{ 0.0, 1.0, 0.0 }, world_up);
    try testing.expect(std.math.isFinite(vertical.right[0]) and std.math.isFinite(vertical.up[2]));
    try testing.expect(vertical.right[2] == 0.0);

    // Orthonormal + right-handed view (x×y == -forward).
    const oblique = buildLightBasis(normalize3f(.{ 0.5, 0.3, 0.8 }), world_up);
    try testing.expectApproxEqAbs(1.0, @sqrt(dot3f(oblique.right, oblique.right)), 1e-5);
    try testing.expectApproxEqAbs(0.0, dot3f(oblique.right, oblique.up), 1e-5);
    try testing.expectApproxEqAbs(0.0, dot3f(oblique.up, oblique.forward), 1e-5);
    const handedness = dot3f(cross3f(oblique.right, oblique.up), -oblique.forward);
    try testing.expect(handedness > 0.99);
}

test "clampSunElevation engages near the horizon and leaves high sun alone" {
    const low = clampSunElevation(normalize3f(.{ 1.0, 0.03, 0.0 }), 4.0);
    try testing.expect(low[1] >= @sin(std.math.degreesToRadians(4.0)) - 1e-5);
    try testing.expect(low[0] > 0.0); // azimuth preserved

    const high = clampSunElevation(normalize3f(.{ 0.2, 0.9, 0.3 }), 4.0);
    try testing.expectApproxEqAbs(high[1], 0.9 / @sqrt(0.04 + 0.81 + 0.09), 1e-4);
}

/// GLSL reads the [16]f32 data as a column-major mat4 (M[i][j] = flat[j*4+i]).
fn mulVec(m: [16]f32, v: [4]f32) [4]f32 {
    var out: [4]f32 = @splat(0.0);
    for (0..4) |column| {
        for (out[0..], m[column * 4 ..][0..4]) |*element, value| element.* += value * v[column];
    }
    return out;
}

fn relativeVec(point: Vec3d, view_pos: Vec3d) [4]f32 {
    return withW(@floatCast(point - view_pos), 1.0);
}

fn testBox() OrthoBox {
    const basis = buildLightBasis(lightDirFromSunDir(normalize3f(.{ 0.3, 0.8, 0.2 })), world_up);
    return .{ .center_light = .{ 1000.0, -250.0, 40.0 }, .radius = 32.0, .near_plane = -512.0, .far_plane = 512.0, .basis = basis };
}

test "viewProjAtOrigin maps corners, stays origin-independent and holds far out" {
    const box = testBox();
    const view_pos: Vec3d = .{ 1234.5, 987.6, 42.0 };
    const center = box.center_light;
    const matrix = viewProjAtOrigin(box, view_pos);

    const corner = box.basis.unproject(.{ center[0] + 32.0, center[1] - 32.0, center[2] + box.near_plane });
    const corner_clip = mulVec(matrix, relativeVec(corner, view_pos));
    try testing.expectApproxEqAbs(@as(f32, 1.0), corner_clip[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1.0), corner_clip[1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.0), corner_clip[2], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), corner_clip[3], 1e-5);

    const far = box.basis.unproject(.{ center[0], center[1], center[2] + box.far_plane });
    try testing.expectApproxEqAbs(@as(f32, 1.0), mulVec(matrix, relativeVec(far, view_pos))[2], 1e-4);

    // Rebuilding at another eye reproduces the same clip coordinates.
    const origin_a: Vec3d = .{ 1000.0, 0.0, 1000.0 };
    const origin_b: Vec3d = .{ 1012.5, -3.25, 1008.75 };
    const world_point: Vec3d = .{ 1050.0, 150.0, 950.0 };
    const clip_a = mulVec(viewProjAtOrigin(box, origin_a), relativeVec(world_point, origin_a));
    const clip_b = mulVec(viewProjAtOrigin(box, origin_b), relativeVec(world_point, origin_b));
    for (clip_a, clip_b) |a, b| try testing.expectApproxEqAbs(a, b, 1e-3);

    // A real world point far out must land where the receiver's light-space lookup puts it. Rebuilding the tile
    // center as a world point and projecting it back with the f32 basis would miss by tens of blocks here.
    const far_view: Vec3d = .{ 1_000_000_000.3, 64.81, -1_000_000_000.6 };
    const camera = box.basis.project(far_view);
    const far_box: OrthoBox = .{ .center_light = .{ camera[0] + 1000.0, camera[1] - 250.0, camera[2] + 40.0 }, .radius = box.radius, .near_plane = box.near_plane, .far_plane = box.far_plane, .basis = box.basis };
    const point: Vec3d = far_view + Vec3d{ 500.0, 120.0, -300.0 };
    const clip = mulVec(viewProjAtOrigin(far_box, far_view), relativeVec(point, far_view));
    try testing.expectApproxEqAbs(@as(f32, @floatCast(dot3d(point, @floatCast(box.basis.right)) - far_box.center_light[0])), clip[0] * far_box.radius, 1e-2);
    try testing.expectApproxEqAbs(@as(f32, @floatCast(dot3d(point, @floatCast(box.basis.forward)) - far_box.center_light[2] - @as(f64, far_box.near_plane))), clip[2] * (far_box.far_plane - far_box.near_plane), 1e-2);
}

test "cull planes accept the box center and reject points past each face" {
    const box = testBox();
    const view_pos: Vec3d = .{ 900.0, 100.0, 900.0 };
    const planes = cullPlanes(box, view_pos);
    const center = box.center_light;
    const inside = box.basis.unproject(.{ center[0], center[1], center[2] + 10.0 });
    const outside = box.basis.unproject(.{ center[0] + 40.0, center[1], center[2] });
    const inside_rel: Vec3f = @floatCast(inside - view_pos);
    const outside_rel: Vec3f = @floatCast(outside - view_pos);
    for (planes) |plane| try testing.expect(dot3f(.{ plane[0], plane[1], plane[2] }, inside_rel) + plane[3] >= 0.0);
    var rejected = false;
    for (planes) |plane| rejected = rejected or dot3f(.{ plane[0], plane[1], plane[2] }, outside_rel) + plane[3] < 0.0;
    try testing.expect(rejected);
}

test "tile window sizes and centers the split sphere through the drift band" {
    const split: f32 = 100.0;
    const tiles: u32 = 8;
    const tile_world = tileWorldSize(split, tiles);
    // Worst case the camera sits recenter_tiles from the center: the sphere must still fit.
    const half_window = tile_world * (@as(f64, @floatFromInt(tiles)) / 2.0);
    try testing.expect(half_window - recenter_tiles * tile_world >= split - 1e-6);

    const window = centeredWindow(.{ 10.4, -3.6 }, tiles);
    try testing.expectEqual([2]i64{ 6, -8 }, window);
    try testing.expectEqual(@as(?[2]i64, null), recenteredWindow(window, .{ 10.6, -3.4 }, tiles));
    try testing.expectEqual(@as(?[2]i64, .{ 7, -8 }), recenteredWindow(window, .{ 10.7, -3.4 }, tiles));

    // Below the minimum the drift band meets the half extent, collapsing the window.
    try testing.expectEqual(tileWorldSize(100.0, min_tiles_per_side), tileWorldSize(100.0, 0));
    try testing.expect(tileWorldSize(100.0, 0) > 0.0);
    // A truncated half would offset an odd window's center by a full half tile.
    const odd = centeredWindow(.{ 5.7, -3.7 }, 5);
    for (odd, [2]f64{ 5.7, -3.7 }) |min, camera| try testing.expectApproxEqAbs(camera, @as(f64, @floatFromInt(min)) + 2.5, 0.5);
}

test "layerTile and windowTile wrap negative tiles and invert each other" {
    try testing.expectEqual(@as(u32, 7), layerTile(-1, 8));
    try testing.expectEqual(@as(u32, 0), layerTile(-8, 8));
    try testing.expectEqual(@as(u32, 3), layerTile(19, 8));

    const tiles: u32 = 8;
    for ([_]i64{ -13, 0, 21 }) |window_min| {
        for (0..tiles) |layer_slot| {
            const world = windowTile(window_min, @intCast(layer_slot), tiles);
            try testing.expect(world >= window_min and world < window_min + tiles);
            try testing.expectEqual(layer_slot, layerTile(world, tiles));
        }
    }
}

test "tileRange clips to the window" {
    const range = tileRange(.{ -5.0, 3.0 }, .{ 25.0, 4.0 }, 10.0, .{ 0, 0 }, 2).?;
    try testing.expectEqual([2]i64{ 0, 1 }, range[0]);
    try testing.expectEqual([2]i64{ 0, 0 }, range[1]);
    try testing.expectEqual(@as(?[2][2]i64, null), tileRange(.{ 30.0, 0.0 }, .{ 40.0, 1.0 }, 10.0, .{ 0, 0 }, 2));
}

test "cascade depth range covers the split sphere and its anchor snaps" {
    for ([_]f32{ 4.0, 100.0, 4000.0, 128000.0 }) |split| {
        const range = cascadeDepthRange(split, 65536.0);
        try testing.expect(range >= 4.0 * split);
        try testing.expect(range >= 65536.0);
    }
    // A near cascade keeps the configured floor, and an outer one overrides it with 4 * 128000.
    try testing.expectEqual(@as(f32, 65536.0), cascadeDepthRange(4.0, 65536.0));
    try testing.expectEqual(@as(f32, 512000.0), cascadeDepthRange(128000.0, 65536.0));

    try testing.expectEqual(@as(f64, 1024.0), depthAnchor(1100.0, 4096.0));
    try testing.expect(!depthAnchorStale(1024.0, 2000.0, 4096.0));
    try testing.expect(depthAnchorStale(1024.0, 2100.0, 4096.0));
}

test "sunFacingDirections keeps the faces toward the sun" {
    // Light travels down and toward -x: the +y and +x faces face the sun.
    const mask = sunFacingDirections(.{ -0.5, -0.8, 0.0 });
    try testing.expectEqual(@as(u32, 0b000101), mask);
}

test "tileGrid trims the map to whole tiles and the cascade budget fits memory" {
    try testing.expectEqual(TileGrid{ .tiles_per_side = 8, .tile_texels = 256 }, (ShadowConfig{ .shadow_map_size = 2048, .shadow_tile_size = 256 }).tileGrid());
    // 3000 / 256 = 11 tiles rounds down to 8, so the map trims to 8 * 375.
    try testing.expectEqual(TileGrid{ .tiles_per_side = 8, .tile_texels = 375 }, (ShadowConfig{ .shadow_map_size = 3000, .shadow_tile_size = 256 }).tileGrid());
    try testing.expectEqual(@as(u32, max_tiles_per_side), (ShadowConfig{ .shadow_map_size = 8192, .shadow_tile_size = 64 }).tileGrid().tiles_per_side);

    const defaults: ShadowConfig = .{};
    try testing.expect(defaults.maxCascadesInBudget() >= defaults.cascade_count);
    // 8192² texels × 4 bytes is 256 MiB per layer: four layers, one of them the spare.
    try testing.expectEqual(@as(u32, 3), (ShadowConfig{ .shadow_map_size = max_map_size }).maxCascadesInBudget());
}

test "shouldStepLight holds the basis under the step and steps past it" {
    const base: Vec3f = .{ 0.0, 1.0, 0.0 };
    const quantum = 2.0 / 2048.0;
    const step_cos = @cos(quantum);
    try testing.expect(!shouldStepLight(base, rotateX(base, 0.5 * quantum), step_cos));
    try testing.expect(shouldStepLight(base, rotateX(base, 1.5 * quantum), step_cos));
}

fn rotateX(v: Vec3f, angle: f32) Vec3f {
    const c = @cos(angle);
    const s = @sin(angle);
    return .{ v[0], v[1] * c - v[2] * s, v[1] * s + v[2] * c };
}

test {
    std.testing.refAllDecls(@This());
}
