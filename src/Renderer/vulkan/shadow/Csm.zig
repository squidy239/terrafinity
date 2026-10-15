//! Cascaded shadow map CPU math: split radii, light basis, the world-anchored tile
//! windows each cascade caches, camera-relative ortho matrices and cull planes, and
//! the re-latch cadence. Pure math, fully unit-tested.

const std = @import("std");
const testing = std.testing;

/// Maximum cascade count: bit 0 of a meshlet's visibility word is the main view, the
/// other 31 bits one cascade each.
pub const max_cascades = 31;
/// Largest tile grid per cascade; the shader's valid mask holds 256 bits.
pub const max_tiles_per_side = 16;
/// A window must be wider than the drift band it moves by (`recenter_tiles` each way).
pub const min_tiles_per_side = 2;

pub const Vec3f = @Vector(3, f32);
pub const Vec3d = @Vector(3, f64);

pub const world_up: Vec3f = .{ 0.0, 1.0, 0.0 };

/// Dot-product threshold above which the light is considered parallel to the up
/// reference, making the cross-product basis degenerate.
const parallel_dot_threshold = 0.99;
/// PSSM log term degenerates below 1.0, so splits are clamped to at least this value.
pub const clamped_split_near: f32 = 1.0;

/// Elevation band over which `sunDayFromSunDir` ramps from night (0) to day (1).
const day_dawn: f32 = -0.1;
const day_dusk: f32 = 0.25;

/// Sun elevation length below which the horizontal direction is degenerate.
const degenerate_horizon_eps: f32 = 1e-6;

/// How far, in tiles, the camera may drift from a window's center before the window
/// moves one tile. Past half a tile so the camera oscillating on a tile edge does not
/// redraw a row every frame; the window grows by the same amount so the split sphere
/// stays covered.
pub const recenter_tiles: f64 = 0.625;

/// Shadow quality and cost knobs. Live-editable: resource-affecting changes need
/// `recreate()`, the rest apply on the next frame.
/// Defaults mirror the shipped Config.zon.
pub const ShadowConfig = struct {
    enabled: bool = true,
    cascade_count: u32 = 12,
    shadow_map_size: u32 = 4096,
    depth_format: enum { d16, d32 } = .d32,
    // Covers the coarse LOD band beyond the near terrain so far-away low-detail chunks
    // keep shadows; the far fade hides the map's edge.
    max_shadow_distance: f32 = 128000,
    pssm_lambda: f32 = 1.0,
    /// Radius of the smallest (nearest) cascade in blocks. The PSSM split distribution
    /// spans exactly from this radius to `max_shadow_distance`, so cascade 0 covers
    /// `min_split_radius` and the last cascade reaches the far distance.
    min_split_radius: f32 = 4.0,
    /// Texels per side of one cached tile. A power of two dividing the map size, giving
    /// 4 to 16 tiles per side; smaller tiles redraw less per change but cost more passes.
    shadow_tile_size: u32 = 256,
    /// GPU milliseconds per frame the tile redraws may spend. At least one tile draws
    /// whenever any is due, so a tile costing more than this still makes progress.
    shadow_budget_ms: f32 = 1.0,
    /// Frames between light re-latches of the near cascade when the sun moves. Farther
    /// cascades ramp toward `relatch_max_frames` (see `relatchIntervals`).
    relatch_min_frames: u32 = 64,
    relatch_max_frames: u32 = 512,
    /// Blends the re-latch interval ramp between uniform (0) and logarithmic (1).
    relatch_lambda: f32 = 1.0,
    // A depression's far wall casts a very long shadow at a near-horizontal sun (length
    // ~ depth / tan(elevation)); clamping the elevation up keeps those shadows sane.
    min_sun_elevation_deg: f32 = 0,
    /// Light-axis depth each cascade covers, centered on a world-anchored plane near
    /// the camera. Casters farther along the light axis cast nothing.
    max_depth_range: f32 = 65536,
    min_chunk_texels: f32 = 1,
    /// Chunks with a detail level below this never cast shadows. Chunks get
    /// smaller as the level drops, so this keeps fine detail out of the shadow
    /// map while coarser levels still cast.
    lowest_shadow_level: i32 = 0,
    // Negative depth bias fattens occluders in depth (stored depth moves toward the
    // light), closing the light band at shadow bases that a positive bias causes
    // (peter panning). The sample-side normal offset handles acne.
    depth_bias_constant: f32 = 0,
    depth_bias_slope: f32 = 0,
    // Caps the slope-scale bias so steep faces (cavity walls, cliffs) cannot saturate
    // their stored depth and punch holes/peter-pan the shadow at geometry edges.
    depth_bias_clamp: f32 = 0,
    normal_bias_scale: f32 = 1.5,
    /// PCF blur radius in world blocks. The shader converts it to a UV offset per
    /// cascade, so the same world radius gives the same penumbra in every cascade.
    blur_radius: f32 = 1.0,
    /// Fraction of each cascade's split radius over which it cross-fades into the next
    /// cascade, so the texel-resolution change does not show a seam. The band runs from
    /// split*(1 - cascade_blend) up to the split itself.
    cascade_blend: f32 = 1,
    /// Fraction of `max_shadow_distance` at which the outermost cascade begins fading to
    /// fully lit (reaching lit at `max_shadow_distance`), hiding the shadow map's edge.
    last_cascade_fade: f32 = 0.85,
    shadow_strength: f32 = 1.0,
    debug_cascade_colors: bool = false,

    /// The tile grid the config asks for, sanitized: a power-of-two tile count per side
    /// from `min_tiles_per_side` to `max_tiles_per_side`, with the map trimmed to a
    /// whole number of tiles so the wrap-around addressing lines up with the image edge.
    pub fn tileGrid(self: ShadowConfig) TileGrid {
        const requested = self.shadow_map_size / @max(self.shadow_tile_size, 1);
        const tiles = std.math.clamp(std.math.floorPowerOfTwo(u32, @max(requested, 1)), min_tiles_per_side, max_tiles_per_side);
        const tile_texels = @max(self.shadow_map_size / tiles, 1);
        return .{ .tiles_per_side = tiles, .tile_texels = tile_texels, .map_texels = tiles * tile_texels };
    }

    pub fn cascadeCount(self: ShadowConfig) u32 {
        return @min(self.cascade_count, max_cascades);
    }
};

pub const TileGrid = struct {
    tiles_per_side: u32,
    tile_texels: u32,
    map_texels: u32,
};

/// The light looks along `forward` (the direction light travels). `right`/`up` follow
/// the lookAtRH construction (s = f × up, u = s × f).
pub const LightBasis = struct {
    right: Vec3f,
    up: Vec3f,
    forward: Vec3f,

    /// Light-space coordinates of an absolute world point, in f64 so far-from-origin
    /// worlds keep sub-texel precision.
    pub fn project(self: LightBasis, point: Vec3d) [3]f64 {
        return .{ dot3d(point, @floatCast(self.right)), dot3d(point, @floatCast(self.up)), dot3d(point, @floatCast(self.forward)) };
    }

    /// The absolute world point with the given light-space coordinates.
    pub fn unproject(self: LightBasis, coords: [3]f64) Vec3d {
        const right: Vec3d = @floatCast(self.right);
        const up: Vec3d = @floatCast(self.up);
        const forward: Vec3d = @floatCast(self.forward);
        return right * @as(Vec3d, @splat(coords[0])) + up * @as(Vec3d, @splat(coords[1])) + forward * @as(Vec3d, @splat(coords[2]));
    }
};

/// An orthographic light box: a square of half extent `radius` around `center_abs` in
/// the light's right/up plane, spanning [near, far] along the light from it.
pub const OrthoBox = struct {
    center_abs: Vec3d,
    radius: f32,
    near_plane: f32,
    far_plane: f32,
    basis: LightBasis,
};

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const interpolation = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return interpolation * interpolation * (3.0 - 2.0 * interpolation);
}

/// Day factor in [0,1] from the sun direction: 0 at night, 1 at day, ramping across
/// dawn/dusk. Callers gate all shadow work on it being positive.
pub fn sunDayFromSunDir(sun_dir: Vec3f) f32 {
    return smoothstep(day_dawn, day_dusk, sun_dir[1]);
}

pub fn dot3f(a: Vec3f, b: Vec3f) f32 {
    return @reduce(.Add, a * b);
}

pub fn dot3d(a: Vec3d, b: Vec3d) f64 {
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

/// Returns true when the live light direction has rotated past `step_cos` from the
/// latched `current` basis. Holding the basis frozen below the step keeps every cascade
/// on an identical texel grid as the sun drifts (no shadow swimming).
pub fn shouldStepLight(current: Vec3f, live: Vec3f, step_cos: f32) bool {
    return dot3f(current, live) < step_cos;
}

/// Sun direction points from the scene toward the sun (matching the sky shader, which
/// draws the disc along it). The shaders' face_normals are inward, so the lighting uses
/// dot(normal, -sun_dir); the shadow view looks along -sun_dir (the direction light
/// travels), which is what `lightDirFromSunDir` returns.
pub fn lightDirFromSunDir(sun_dir: Vec3f) Vec3f {
    return normalize3f(-sun_dir);
}

/// Raises a sun near or below the horizon to `min_elevation_deg`, preserving azimuth.
/// The caller gates all shadow work on `sun_day > 0`; this only stabilizes the basis
/// once the sun is (nominally) up.
pub fn clampSunElevation(sun_dir: Vec3f, min_elevation_deg: f32) Vec3f {
    const min_rad = std.math.degreesToRadians(min_elevation_deg);
    const elevation = std.math.asin(std.math.clamp(sun_dir[1], -1.0, 1.0));
    const horiz_len = @sqrt(sun_dir[0] * sun_dir[0] + sun_dir[2] * sun_dir[2]);
    // At/above the minimum elevation, or straight overhead (degenerate azimuth), leave alone.
    if (elevation >= min_rad or horiz_len < degenerate_horizon_eps) return normalize3f(sun_dir);
    return @as(Vec3f, @splat(@cos(min_rad))) * Vec3f{ sun_dir[0] / horiz_len, 0.0, sun_dir[2] / horiz_len } + Vec3f{ 0.0, @sin(min_rad), 0.0 };
}

/// Lambda-weighted blend between a uniform and a logarithmic ramp, shared by the PSSM
/// split distribution and the per-cascade re-latch intervals.
fn rampBlend(comptime T: type, count: usize, cascade_index: usize, first: T, last: T, lambda: T) T {
    const t = if (count == 1) 1.0 else @as(T, @floatFromInt(cascade_index)) / @as(T, @floatFromInt(count - 1));
    const uniform_i = first + (last - first) * t;
    const log_i = first * std.math.pow(T, last / first, t);
    return lambda * log_i + (1.0 - lambda) * uniform_i;
}

/// Practical split radii from the PSSM formula: the first split equals `near` and the
/// last equals `far`; entries past `count` are zero and must not be read. Live-edited
/// configs are sanitized rather than asserted, so an absurdly small distance or zero
/// count degrades to a minimal usable set instead of panicking.
fn pssmSplits(near: f32, far: f32, count: u32, lambda: f32) [max_cascades]f32 {
    const safe_count = @max(@min(count, max_cascades), 1);
    const n = @max(near, clamped_split_near);
    const safe_far = @max(far, n + 1.0);
    var splits: [max_cascades]f32 = @splat(0.0);
    for (splits[0..safe_count], 0..) |*destination, cascade_index| {
        destination.* = rampBlend(f32, safe_count, cascade_index, n, safe_far, lambda);
    }
    return splits;
}

/// Effective per-cascade outer split radii from PSSM: the nearest sits exactly on
/// `min_split_radius`, the outer on `max_shadow_distance`.
pub fn splitRadii(cfg: ShadowConfig) [max_cascades]f32 {
    return pssmSplits(cfg.min_split_radius, cfg.max_shadow_distance, cfg.cascade_count, cfg.pssm_lambda);
}

/// Per-cascade frames between light re-latches: a lambda-weighted ramp pinned to
/// `relatch_min_frames` at cascade 0 and `relatch_max_frames` at the outer cascade, so
/// near shadows follow the sun closely while far ones redraw rarely.
pub fn relatchIntervals(cfg: ShadowConfig) [max_cascades]u32 {
    const count = @max(cfg.cascadeCount(), 1);
    const min_frames = @max(cfg.relatch_min_frames, 1);
    var intervals: [max_cascades]u32 = @splat(min_frames);
    if (count == 1) return intervals;
    const min_f: f64 = @floatFromInt(min_frames);
    const max_f: f64 = @floatFromInt(@max(cfg.relatch_max_frames, min_frames));
    const lambda = std.math.clamp(cfg.relatch_lambda, 0.0, 1.0);
    // The ramp stays within [min_f, max_f], so the rounded value fits a u32.
    for (intervals[0..count], 0..) |*dest, i| dest.* = @intFromFloat(@round(rampBlend(f64, count, i, min_f, max_f, lambda)));
    return intervals;
}

/// Orthonormal basis with the light looking along `light_dir`, following the lookAtRH
/// construction (s = f × up, u = s × f). Degenerate when light_dir is parallel to world_up.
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

/// Half extent of a cascade's window: the split sphere plus the drift the window
/// tolerates before it moves.
pub fn windowRadius(split_radius: f32, tiles_per_side: u32) f64 {
    const half_tiles: f64 = @as(f64, @floatFromInt(tiles_per_side)) / 2.0;
    return @as(f64, split_radius) * half_tiles / (half_tiles - recenter_tiles);
}

/// World blocks one tile of the cascade spans.
pub fn tileWorldSize(split_radius: f32, tiles_per_side: u32) f64 {
    return 2.0 * windowRadius(split_radius, tiles_per_side) / @as(f64, @floatFromInt(tiles_per_side));
}

/// The camera's light-space position in tile units.
pub fn cameraTile(basis: LightBasis, view_pos: Vec3d, tile_world: f64) [2]f64 {
    const coords = basis.project(view_pos);
    return .{ coords[0] / tile_world, coords[1] / tile_world };
}

/// The window's first tile that centers it on the camera tile.
pub fn centeredWindow(camera_tile: [2]f64, tiles_per_side: u32) [2]i64 {
    const half: i64 = @intCast(tiles_per_side / 2);
    return .{ @as(i64, @intFromFloat(@round(camera_tile[0]))) - half, @as(i64, @intFromFloat(@round(camera_tile[1]))) - half };
}

/// The window to move to, or null while the camera stays within the drift band. Each
/// axis moves on its own, so drift along one axis does not redraw rows of the other.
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

/// Inclusive world tile range a light-space box covers, clipped to the window; null
/// when it misses the window.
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

/// The light-axis plane a cascade's depth range centers on: the camera's light depth,
/// snapped to a quarter of the range so small vertical moves keep the same anchor.
pub fn depthAnchor(camera_depth: f64, depth_range: f32) f64 {
    const step: f64 = @as(f64, depth_range) / 4.0;
    return @round(camera_depth / step) * step;
}

/// True once the camera left the middle half of the cascade's depth range.
pub fn depthAnchorStale(anchor: f64, camera_depth: f64, depth_range: f32) bool {
    return @abs(camera_depth - anchor) > @as(f64, depth_range) / 4.0;
}

/// The box's view-projection rebuilt at the camera origin, directly in GLSL
/// column-major layout (translation in the 4th column, bottom row (0,0,0,1)) so w
/// stays 1. The eye sits at `center - view_pos` (f64 subtract), so camera-relative
/// positions map to the same light-space coordinates at any origin. Vulkan NDC depth
/// [0, 1] maps the near plane to 0 and the far to 1, matching the shadow pass's
/// LESS_OR_EQUAL compare.
pub fn viewProjAtOrigin(box: OrthoBox, view_pos: Vec3d) [16]f32 {
    const s = box.basis.right;
    const u = box.basis.up;
    const f = box.basis.forward;
    const fnf = box.far_plane - box.near_plane;
    const t: Vec3f = @floatCast(view_pos - box.center_abs);
    var m: [16]f32 = @splat(0.0);
    // Vector element access needs a comptime index, so the loop stays inline.
    inline for (0..3) |c| {
        m[c * 4] = s[c] / box.radius;
        m[c * 4 + 1] = u[c] / box.radius;
        m[c * 4 + 2] = f[c] / fnf;
    }
    m[12] = dot3f(s, t) / box.radius;
    m[13] = dot3f(u, t) / box.radius;
    m[14] = (dot3f(f, t) - box.near_plane) / fnf;
    m[15] = 1.0;
    return m;
}

/// Camera-relative cull planes of the box, in Frustum's inside = normal·p + w >= 0
/// convention. They match the projection exactly, so the cull and the raster agree on
/// what lies inside.
pub fn cullPlanes(box: OrthoBox, view_pos: Vec3d) [6][4]f32 {
    const c: Vec3f = @floatCast(box.center_abs - view_pos);
    const f = box.basis.forward;
    const f_c = dot3f(f, c);
    var planes: [6][4]f32 = undefined;
    const axes: [2]Vec3f = .{ box.basis.right, box.basis.up };
    for (axes, 0..) |axis, i| {
        const a_c = dot3f(axis, c);
        planes[i * 2] = .{ axis[0], axis[1], axis[2], -a_c + box.radius };
        planes[i * 2 + 1] = .{ -axis[0], -axis[1], -axis[2], a_c + box.radius };
    }
    planes[4] = .{ f[0], f[1], f[2], -f_c - box.near_plane };
    planes[5] = .{ -f[0], -f[1], -f[2], f_c + box.far_plane };
    return planes;
}

/// Faces facing the sun, as a bit per meshlet direction (+x, -x, +y, -y, +z, -z).
/// Only they reach the shadow map: the sun-facing surface is the nearest to the light.
pub fn sunFacingDirections(light_dir: Vec3f) u32 {
    var mask: u32 = 0;
    const components: [3]f32 = light_dir;
    for (components, 0..) |component, axis| {
        if (component < 0.0) mask |= @as(u32, 1) << @intCast(axis * 2);
        if (component > 0.0) mask |= @as(u32, 1) << @intCast(axis * 2 + 1);
    }
    return mask;
}

test "pssmSplits monotonic, endpoints, lambda extremes" {
    // split[0] lands exactly on the clamped near; the last split equals far.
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
}

test "buildLightBasis degeneracy and orthonormality" {
    // Vertical light (parallel to world_up) must still produce a finite basis via the
    // {0,0,1} fallback up.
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

/// The [16]f32 view-projection data is emitted for GLSL, which stores mat4
/// column-major (M[i][j] = flat[j*4+i]) and multiplies column vectors: out = M * v.
fn mulVec(m: [16]f32, v: [4]f32) [4]f32 {
    var out: [4]f32 = @splat(0.0);
    for (0..4) |i| {
        for (0..4) |j| out[i] += m[j * 4 + i] * v[j];
    }
    return out;
}

fn relativeVec(point: Vec3d, view_pos: Vec3d) [4]f32 {
    const relative: Vec3f = @floatCast(point - view_pos);
    return .{ relative[0], relative[1], relative[2], 1.0 };
}

fn testBox() OrthoBox {
    const basis = buildLightBasis(lightDirFromSunDir(normalize3f(.{ 0.3, 0.8, 0.2 })), world_up);
    return .{ .center_abs = basis.unproject(.{ 1000.0, -250.0, 40.0 }), .radius = 32.0, .near_plane = -512.0, .far_plane = 512.0, .basis = basis };
}

test "box corners and depth planes map to the NDC cube" {
    const box = testBox();
    const view_pos: Vec3d = .{ 1234.5, 987.6, 42.0 };
    const center = box.basis.project(box.center_abs);
    const matrix = viewProjAtOrigin(box, view_pos);

    const corner = box.basis.unproject(.{ center[0] + 32.0, center[1] - 32.0, center[2] + box.near_plane });
    const corner_clip = mulVec(matrix, relativeVec(corner, view_pos));
    try testing.expectApproxEqAbs(@as(f32, 1.0), corner_clip[0], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, -1.0), corner_clip[1], 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 0.0), corner_clip[2], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 1.0), corner_clip[3], 1e-5);

    const far = box.basis.unproject(.{ center[0], center[1], center[2] + box.far_plane });
    try testing.expectApproxEqAbs(@as(f32, 1.0), mulVec(matrix, relativeVec(far, view_pos))[2], 1e-4);
}

test "rebuilt matrix at a new origin reproduces the old one" {
    const box = testBox();
    const origin_a: Vec3d = .{ 1000.0, 0.0, 1000.0 };
    const origin_b: Vec3d = .{ 1012.5, -3.25, 1008.75 };
    const world_point: Vec3d = .{ 1050.0, 150.0, 950.0 };
    const clip_a = mulVec(viewProjAtOrigin(box, origin_a), relativeVec(world_point, origin_a));
    const clip_b = mulVec(viewProjAtOrigin(box, origin_b), relativeVec(world_point, origin_b));
    for (clip_a, clip_b) |a, b| try testing.expectApproxEqAbs(a, b, 1e-3);
}

test "cull planes accept the box center and reject points past each face" {
    const box = testBox();
    const view_pos: Vec3d = .{ 900.0, 100.0, 900.0 };
    const planes = cullPlanes(box, view_pos);
    const center = box.basis.project(box.center_abs);
    const inside = box.basis.unproject(.{ center[0], center[1], center[2] + 10.0 });
    const outside = box.basis.unproject(.{ center[0] + 40.0, center[1], center[2] });
    const inside_rel: Vec3f = @floatCast(inside - view_pos);
    const outside_rel: Vec3f = @floatCast(outside - view_pos);
    for (planes) |plane| try testing.expect(dot3f(.{ plane[0], plane[1], plane[2] }, inside_rel) + plane[3] >= 0.0);
    var rejected = false;
    for (planes) |plane| rejected = rejected or dot3f(.{ plane[0], plane[1], plane[2] }, outside_rel) + plane[3] < 0.0;
    try testing.expect(rejected);
}

test "window covers the split sphere through the drift band" {
    const split: f32 = 100.0;
    const tiles: u32 = 8;
    const tile_world = tileWorldSize(split, tiles);
    // Worst case the camera sits recenter_tiles from the center: the split sphere must
    // still fit inside the window.
    const half_window = windowRadius(split, tiles);
    try testing.expect(half_window - recenter_tiles * tile_world >= split - 1e-6);

    const window = centeredWindow(.{ 10.4, -3.6 }, tiles);
    try testing.expectEqual([2]i64{ 6, -8 }, window);
    try testing.expectEqual(@as(?[2]i64, null), recenteredWindow(window, .{ 10.6, -3.4 }, tiles));
    try testing.expectEqual(@as(?[2]i64, .{ 7, -8 }), recenteredWindow(window, .{ 10.7, -3.4 }, tiles));
}

test "layerTile wraps negative tiles" {
    try testing.expectEqual(@as(u32, 7), layerTile(-1, 8));
    try testing.expectEqual(@as(u32, 0), layerTile(-8, 8));
    try testing.expectEqual(@as(u32, 3), layerTile(19, 8));
}

test "windowTile inverts layerTile inside the window" {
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

test "depth anchor snaps and goes stale past a quarter range" {
    try testing.expectEqual(@as(f64, 1024.0), depthAnchor(1100.0, 4096.0));
    try testing.expect(!depthAnchorStale(1024.0, 2000.0, 4096.0));
    try testing.expect(depthAnchorStale(1024.0, 2100.0, 4096.0));
}

test "relatchIntervals pinned endpoints and monotonic" {
    const cfg: ShadowConfig = .{ .cascade_count = 4, .relatch_min_frames = 2, .relatch_max_frames = 16 };
    const intervals = relatchIntervals(cfg);
    try testing.expectEqual(@as(u32, 2), intervals[0]);
    try testing.expectEqual(@as(u32, 16), intervals[3]);
    for (intervals[0..3], intervals[1..4]) |prev, next| try testing.expect(next >= prev);
}

test "sunFacingDirections keeps the faces toward the sun" {
    // Light travels down and toward -x: the +y and +x faces face the sun.
    const mask = sunFacingDirections(.{ -0.5, -0.8, 0.0 });
    try testing.expectEqual(@as(u32, 0b000101), mask);
}

test "tileGrid sanitizes to whole power-of-two tiles" {
    try testing.expectEqual(TileGrid{ .tiles_per_side = 8, .tile_texels = 256, .map_texels = 2048 }, (ShadowConfig{ .shadow_map_size = 2048, .shadow_tile_size = 256 }).tileGrid());
    // 3000 / 256 = 11 tiles rounds down to 8; the map trims to 8 * 375.
    try testing.expectEqual(TileGrid{ .tiles_per_side = 8, .tile_texels = 375, .map_texels = 3000 }, (ShadowConfig{ .shadow_map_size = 3000, .shadow_tile_size = 256 }).tileGrid());
    try testing.expectEqual(@as(u32, max_tiles_per_side), (ShadowConfig{ .shadow_map_size = 8192, .shadow_tile_size = 64 }).tileGrid().tiles_per_side);
}

test "sunDayFromSunDir mirrors the shader gate" {
    try testing.expect(sunDayFromSunDir(.{ 0.0, 1.0, 0.0 }) == 1.0);
    try testing.expect(sunDayFromSunDir(.{ 0.0, -1.0, 0.0 }) == 0.0);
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
