const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const World = @import("../../../world/World.zig");
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");
const DepthPyramid = @import("../occlusion/DepthPyramid.zig").DepthPyramid;
const Csm = @import("Csm.zig");

/// Cosine threshold below which the light direction is treated as a new basis (~25°):
/// every cascade then rebuilds instead of following the sun one re-latch at a time.
const light_change_cos_threshold: f32 = 0.9;
/// Near-cascade texels the light axis advances per re-orientation; 1 texel is the smallest step the map can make.
const light_step_texels: f32 = 1.0;
/// Starting guess for one tile's GPU cost, before any timestamp comes back.
const initial_tile_cost_ms: f32 = 0.05;
/// Lerp factor of the per-cascade tile cost estimate.
const cost_smoothing: f32 = 0.25;
/// Tiles that were never drawn make fragments fall back to a coarser cascade, so they
/// outrank stale tiles of the same age.
const invalid_tile_priority: f32 = 4.0;

const max_tiles = Csm.max_tiles_per_side * Csm.max_tiles_per_side;
const TileSet = std.bit_set.StaticBitSet(max_tiles);

/// std430 layout mirrored by shadow.glsl's ShadowCascade.
const CascadeParams = extern struct {
    right: [4]f32 align(16) = @splat(0),
    up: [4]f32 = @splat(0),
    forward: [4]f32 = @splat(0),
    texel: f32 = 0,
    inv_depth_range: f32 = 0,
    split_radius: f32 = 0,
    layer: u32 = 0,
    wrap_x: u32 = 0,
    wrap_y: u32 = 0,
    _pad: [2]u32 = @splat(0),
    valid: [8]u32 = @splat(0),
};

/// std430 storage-block layout mirrored by shadow.glsl's ShadowParamsBuffer.
pub const ShadowParams = extern struct {
    cascades: [Csm.max_cascades]CascadeParams = @splat(.{}),
    cascade_count: u32 = 0,
    map_texels: u32 = 0,
    tile_texels: u32 = 0,
    tiles_per_side: u32 = 0,
    normal_bias_scale: f32 = 0.0,
    blur_radius: f32 = 0.0,
    blend_fraction: f32 = 0.0,
    fade_start: f32 = 0.0,
    fade_end: f32 = 0.0,
    shadow_strength: f32 = 0.0,
    debug_colors: u32 = 0,
    _pad: u32 = 0,
};

comptime {
    if (@sizeOf(CascadeParams) != 112) @compileError("CascadeParams size mismatch with shadow.glsl");
    if (@offsetOf(CascadeParams, "valid") != 80) @compileError("CascadeParams.valid offset mismatch with shadow.glsl");
    if (@offsetOf(ShadowParams, "cascade_count") != 112 * Csm.max_cascades) @compileError("ShadowParams.cascade_count offset mismatch with shadow.glsl");
    if (@sizeOf(ShadowParams) != 112 * Csm.max_cascades + 48) @compileError("ShadowParams size mismatch with shadow.glsl");
}

/// The cached depth of one cascade: a toroidal window of tiles over a world-anchored
/// light-space grid, valid for one latched light basis and depth anchor.
const CascadeState = struct {
    basis: Csm.LightBasis,
    /// World tile of the window's first column and row.
    window_min: [2]i64,
    depth_anchor: f64,
    latched_frame: u32,
    /// Layer tiles holding usable depth, indexed y * tiles_per_side + x.
    valid: TileSet = .empty,
    /// Layer tiles to redraw: casters changed since they were drawn, or never drawn.
    dirty: TileSet = .empty,
    /// Frame each dirty tile became dirty, the scheduler's age.
    dirty_since: [max_tiles]u32 = undefined,

    fn markDirty(self: *CascadeState, index: usize, frame: u32) void {
        if (self.dirty.isSet(index)) return;
        self.dirty.set(index);
        self.dirty_since[index] = frame;
    }

    fn invalidate(self: *CascadeState, index: usize, frame: u32) void {
        self.valid.unset(index);
        self.markDirty(index, frame);
    }
};

/// A cascade redrawing onto a new light basis or depth anchor in the spare layer. The
/// live state keeps being sampled until every tile of the new one is drawn.
const Relatch = struct {
    cascade: u32,
    state: CascadeState,
};

/// Config-derived sizes, recomputed each frame; a change resets every cascade.
const Grid = struct {
    tile: Csm.TileGrid,
    count: u32,
    split_radii: [Csm.max_cascades]f32,
    depth_range: f32,

    fn of(config: Csm.ShadowConfig) Grid {
        return .{ .tile = config.tileGrid(), .count = config.cascadeCount(), .split_radii = Csm.splitRadii(config), .depth_range = @max(config.max_depth_range, 1.0) };
    }

    fn tileWorld(self: Grid, cascade: u32) f64 {
        return Csm.tileWorldSize(self.split_radii[cascade], self.tile.tiles_per_side);
    }

    fn tileCount(self: Grid) usize {
        return @as(usize, self.tile.tiles_per_side) * self.tile.tiles_per_side;
    }
};

/// A tile the frame redraws, with the view that renders it.
pub const ScheduledTile = struct {
    cascade: u32,
    relatch: bool,
    layer: u32,
    /// Layer tile index, y * tiles_per_side + x.
    layer_tile: u32,
    view: gpu.View,
};

/// Timestamps of the tiles one frame slot recorded, read back when the slot comes round.
const FrameTimings = struct {
    cascades: [gpu.max_shadow_tiles]u32 = undefined,
    count: u32 = 0,
};

/// Owns the cached shadow depth array (one layer per cascade plus a spare for
/// re-latches), the tile scheduler, the per-frame ShadowParams, and the comparison
/// sampler. Each frame, dirty tiles are redrawn at the end of the frame within a GPU
/// time budget and sampled from the next frame on. A still sun and a static world cost
/// almost nothing: only tiles that scroll into a window or whose casters change redraw.
pub const ShadowRenderer = @This();

vk_ctx: *VulkanContext,
dev: DeviceProxy,
memory: *gpu.GpuMemory,
single_time: *core.SingleTime,
pyramid: *DepthPyramid,

image: vk.Image = .null_handle,
image_memory: vk.DeviceMemory = .null_handle,
/// Per-layer views; the first `cascade count + 1` are live.
layer_views: [Csm.max_cascades + 1]vk.ImageView = @splat(.null_handle),
/// 2D-array view of every layer; the fragment shaders sample this as sampler2DArrayShadow.
array_view: vk.ImageView = .null_handle,
format: vk.Format = .undefined,
/// Occlusion pyramid of the tile being drawn.
tile_pyramid: DepthPyramid.Mips = .{},
/// The grid the image was built for. Non-null only when `config_applied` built the
/// image, so its cascade count and depth format also describe the image.
image_grid: ?Csm.TileGrid = null,
/// Bumped when the depth format or bias changes; the chunk renderer rebuilds its
/// shadow pipeline on a change.
pipeline_version: u32 = 0,
config_applied: Csm.ShadowConfig = .{},

compare_sampler: vk.Sampler = .null_handle,
param_buffers: [VulkanContext.max_frames_in_flight][]align(16) u8 = @splat(&.{}),
query_pool: vk.QueryPool = .null_handle,
timings: [VulkanContext.max_frames_in_flight]FrameTimings = @splat(.{}),
tile_cost_ms: [Csm.max_cascades]f32 = @splat(initial_tile_cost_ms),

/// The grid the cascades were built for; the first `grid.count` states are live.
grid: ?Grid = null,
states: [Csm.max_cascades]CascadeState = undefined,
relatch: ?Relatch = null,
/// Layer of each cascade. The entry after the last cascade is the spare layer that
/// re-latches draw into.
cascade_layers: [Csm.max_cascades + 1]u32 = undefined,
/// Latched light direction, stepped in `light_step_texels` increments (see `latchLight`).
light_dir: Csm.Vec3f = .{ 0.0, 0.0, -1.0 },
/// Whether shadows were active last frame; a false->true transition means the sun just
/// rose and the cached depth belongs to the pre-night light direction.
was_active: bool = false,
frame_number: u32 = 0,

frame_tiles: [gpu.max_shadow_tiles]ScheduledTile = undefined,
frame_tile_count: u32 = 0,

pub fn init(vk_ctx: *VulkanContext, memory: *gpu.GpuMemory, single_time: *core.SingleTime, pyramid: *DepthPyramid) !ShadowRenderer {
    var self: ShadowRenderer = .{
        .vk_ctx = vk_ctx,
        .dev = vk_ctx.dev,
        .memory = memory,
        .single_time = single_time,
        .pyramid = pyramid,
    };
    errdefer self.deinit();

    // Repeat: the layer is a toroidal window, so PCF taps past an edge belong to the
    // opposite edge of the layer.
    self.compare_sampler = try core.createSampler(vk_ctx, .{
        .mipmap_mode = .nearest,
        .address_mode = .repeat,
        .compare_enable = true,
        .compare_op = .less_or_equal,
    });
    self.query_pool = try self.dev.createQueryPool(&.{
        .query_type = .timestamp,
        .query_count = 2 * gpu.max_shadow_tiles * VulkanContext.max_frames_in_flight,
    }, &vk_ctx.vkalloc);
    for (&self.param_buffers) |*buf| {
        buf.* = try memory.cpuToGpu().alignedAlloc(u8, .fromByteUnits(16), @sizeOf(ShadowParams));
        @memcpy(buf.*, std.mem.asBytes(&ShadowParams{}));
    }
    return self;
}

pub fn deinit(self: *ShadowRenderer) void {
    for (self.param_buffers) |buf| {
        if (buf.len > 0) self.memory.cpuToGpu().free(buf);
    }
    core.destroyIfValid(self.dev, &self.query_pool, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.compare_sampler, &self.vk_ctx.vkalloc);
    self.destroyShadowImage();
}

/// Allocates (or recreates) the shadow depth array and tile pyramid. Called from init
/// and on config change, never mid-frame (it waits for submitted frames). Only image
/// shape and pipeline state force a rebuild; everything else applies next frame.
pub fn recreate(self: *ShadowRenderer, io: std.Io, config: Csm.ShadowConfig) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "shadow_recreate" });
    defer zone.end();
    const want_image = config.enabled and config.cascadeCount() > 0 and config.shadow_map_size > 0;
    const grid = config.tileGrid();
    const applied = self.config_applied;

    const pipeline_same = applied.depth_format == config.depth_format and
        applied.depth_bias_constant == config.depth_bias_constant and
        applied.depth_bias_slope == config.depth_bias_slope and
        applied.depth_bias_clamp == config.depth_bias_clamp;
    const image_same = if (self.image_grid) |image_grid| want_image and std.meta.eql(image_grid, grid) and applied.cascadeCount() == config.cascadeCount() and applied.depth_format == config.depth_format else !want_image;
    if (!pipeline_same) self.pipeline_version +%= 1;
    // Waits before taking the config, so a failed wait keeps `image_grid` true to it.
    if (!image_same) try self.vk_ctx.waitSubmittedFrames();
    self.config_applied = config;
    if (image_same) return;

    self.destroyShadowImage();
    self.grid = null;
    self.relatch = null;
    self.pipeline_version +%= 1;
    if (!want_image) return;

    errdefer self.destroyShadowImage();
    try self.createShadowImage(io, grid.map_texels, config.cascadeCount() + 1);
    self.tile_pyramid = try self.pyramid.createMips(io, .{ .width = grid.tile_texels, .height = grid.tile_texels });
    self.image_grid = grid;
}

fn createShadowImage(self: *ShadowRenderer, io: std.Io, size: u32, layer_count: u32) !void {
    self.format = try self.pickDepthFormat();
    const image_info: vk.ImageCreateInfo = .{
        .image_type = .@"2d",
        .extent = .{ .width = size, .height = size, .depth = 1 },
        .mip_levels = 1,
        .array_layers = layer_count,
        .format = self.format,
        .tiling = .optimal,
        .initial_layout = .undefined,
        .usage = .{ .depth_stencil_attachment = true, .sampled = true, .transfer_dst = true },
        .sharing_mode = .exclusive,
        .samples = .{ .@"1" = true },
    };
    self.image, self.image_memory = try core.allocateImageWithMemory(self.vk_ctx, &image_info);
    for (self.layer_views[0..layer_count], 0..) |*view, layer| view.* = try self.createImageView(.@"2d", @intCast(layer), 1);
    self.array_view = try self.createImageView(.@"2d_array", 0, layer_count);
    try self.clearDepthArray(io, depthRange(0, layer_count));
}

/// Picks a supported depth format among the config's candidates.
fn pickDepthFormat(self: *ShadowRenderer) !vk.Format {
    const candidates: []const vk.Format = switch (self.config_applied.depth_format) {
        .d16 => &.{ .d16_unorm, .d32_sfloat },
        .d32 => &.{ .d32_sfloat, .d16_unorm },
    };
    for (candidates) |fmt| {
        const features = self.vk_ctx.instance.getPhysicalDeviceFormatProperties(self.vk_ctx.pdev, fmt).optimal_tiling_features;
        if (features.depth_stencil_attachment and features.sampled_image) return fmt;
    }
    return error.ShadowDepthFormatNotSupported;
}

fn createImageView(self: *ShadowRenderer, view_type: vk.ImageViewType, base_layer: u32, layer_count: u32) !vk.ImageView {
    var info = core.imageViewCreateInfo(self.image, self.format, .{ .depth = true });
    info.view_type = view_type;
    info.subresource_range = depthRange(base_layer, layer_count);
    return self.dev.createImageView(&info, &self.vk_ctx.vkalloc);
}

fn destroyShadowImage(self: *ShadowRenderer) void {
    for (&self.layer_views) |*view| core.destroyIfValid(self.dev, view, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.array_view, &self.vk_ctx.vkalloc);
    core.destroyImageWithMemory(self.vk_ctx, &self.image, &self.image_memory);
    self.pyramid.destroyMips(&self.tile_pyramid);
    self.image_grid = null;
}

/// Clears the layers to far depth and leaves them in SHADER_READ_ONLY_OPTIMAL, the
/// layout every frame starts from.
fn clearDepthArray(self: *ShadowRenderer, io: std.Io, full_range: vk.ImageSubresourceRange) !void {
    const cmd = try self.single_time.begin();
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, full_range, .undefined, .transfer_dst_optimal, .{ .top_of_pipe = true }, .{}, .{ .all_transfer = true }, .{ .transfer_write = true }))[0..1]);
    self.dev.cmdClearDepthStencilImage(cmd, self.image, .transfer_dst_optimal, &.{ .depth = 1.0, .stencil = 0 }, (&full_range)[0..1]);
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, full_range, .transfer_dst_optimal, .shader_read_only_optimal, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .fragment_shader = true }, .{ .shader_read = true }))[0..1]);
    try self.single_time.end(io, cmd);
}

fn depthRange(base_layer: u32, layer_count: u32) vk.ImageSubresourceRange {
    return .{
        .aspect_mask = .{ .depth = true },
        .base_mip_level = 0,
        .level_count = 1,
        .base_array_layer = base_layer,
        .layer_count = layer_count,
    };
}

/// Drops every cached cascade; each rebuilds in its own layer, starting this frame.
fn resetCascades(self: *ShadowRenderer, grid: Grid, view_pos: Csm.Vec3d) void {
    self.grid = grid;
    self.relatch = null;
    for (&self.cascade_layers, 0..) |*layer, slot| layer.* = @intCast(slot);
    for (self.states[0..grid.count], 0..) |*state, cascade| state.* = self.freshState(grid, @intCast(cascade), view_pos);
}

/// Updates the cached cascades for this frame (light latch, window moves, re-latches),
/// schedules the dirty tiles the budget allows, and writes the params the frame's
/// fragments sample with. Called every frame before recording, after `recreate`.
pub fn prepareFrame(self: *ShadowRenderer, frame_idx: u32, config: Csm.ShadowConfig, view_pos: Csm.Vec3d, sun_dir: Csm.Vec3f) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "shadow_prepareFrame" });
    defer zone.end();
    defer self.frame_number +%= 1;
    self.frame_tile_count = 0;
    self.readTimings(frame_idx);

    const light_changed = self.latchLight(config, sun_dir);
    const active = config.enabled and self.image_grid != null and Csm.sunDayFromSunDir(sun_dir) > 0.0 and config.cascadeCount() > 0;
    defer self.was_active = active;
    defer self.writeParams(frame_idx, config, view_pos, active);
    if (!active) return;

    const grid = Grid.of(config);
    const grid_changed = if (self.grid) |current| !std.meta.eql(current, grid) else true;
    if (light_changed or !self.was_active or grid_changed) self.resetCascades(grid, view_pos);
    self.updateCascades(config, grid, view_pos);
    self.scheduleTiles(config, grid, view_pos);
}

/// Re-latches the light direction from the live sun: the basis is held frozen and stepped
/// in `light_step_texels` near-texel increments so redrawn tiles land on an identical
/// texel grid. Returns whether the change is large enough (sunrise, azimuth flip) to
/// rebuild every cascade at once.
fn latchLight(self: *ShadowRenderer, config: Csm.ShadowConfig, sun_dir: Csm.Vec3f) bool {
    const new_light_dir = Csm.lightDirFromSunDir(Csm.clampSunElevation(sun_dir, config.min_sun_elevation_deg));
    const old_light_dir = self.light_dir;
    if (Csm.shouldStepLight(old_light_dir, new_light_dir, self.lightStepCos())) self.light_dir = new_light_dir;
    return Csm.dot3f(old_light_dir, new_light_dir) < light_change_cos_threshold;
}

/// The angle of one near-cascade texel: texel = 2*radius/map_size, so texel/radius =
/// 2/map_size, which is resolution-independent of the cascade radius.
fn lightStepCos(self: *const ShadowRenderer) f32 {
    const map_texels = if (self.image_grid) |image_grid| image_grid.map_texels else return light_change_cos_threshold;
    return @cos(light_step_texels * (2.0 / @as(f32, @floatFromInt(map_texels))));
}

fn freshState(self: *const ShadowRenderer, grid: Grid, cascade: u32, view_pos: Csm.Vec3d) CascadeState {
    const basis = Csm.buildLightBasis(self.light_dir, Csm.world_up);
    var state: CascadeState = .{
        .basis = basis,
        .window_min = Csm.centeredWindow(Csm.cameraTile(basis, view_pos, grid.tileWorld(cascade)), grid.tile.tiles_per_side),
        .depth_anchor = Csm.depthAnchor(basis.project(view_pos)[2], grid.depth_range),
        .latched_frame = self.frame_number,
    };
    for (0..grid.tileCount()) |index| state.markDirty(index, self.frame_number);
    return state;
}

/// Moves the window with the camera; tiles that wrap around hold another world tile's
/// depth, so they become invalid.
fn recenter(self: *const ShadowRenderer, state: *CascadeState, grid: Grid, cascade: u32, view_pos: Csm.Vec3d) void {
    const tiles = grid.tile.tiles_per_side;
    const camera_tile = Csm.cameraTile(state.basis, view_pos, grid.tileWorld(cascade));
    const new_min = Csm.recenteredWindow(state.window_min, camera_tile, tiles) orelse return;
    for (0..tiles) |y| {
        for (0..tiles) |x| {
            const world: [2]i64 = .{ new_min[0] + @as(i64, @intCast(x)), new_min[1] + @as(i64, @intCast(y)) };
            const stays = for (world, state.window_min) |coord, old_min| {
                if (coord < old_min or coord >= old_min + tiles) break false;
            } else true;
            if (!stays) state.invalidate(layerTileIndex(world, tiles), self.frame_number);
        }
    }
    state.window_min = new_min;
}

fn layerTileIndex(world_tile: [2]i64, tiles_per_side: u32) usize {
    return @as(usize, Csm.layerTile(world_tile[1], tiles_per_side)) * tiles_per_side + Csm.layerTile(world_tile[0], tiles_per_side);
}

fn updateCascades(self: *ShadowRenderer, config: Csm.ShadowConfig, grid: Grid, view_pos: Csm.Vec3d) void {
    for (self.states[0..grid.count], 0..) |*state, cascade| self.recenter(state, grid, @intCast(cascade), view_pos);
    if (self.relatch) |*relatch| {
        self.recenter(&relatch.state, grid, relatch.cascade, view_pos);
        if (relatch.state.dirty.count() == 0) self.finishRelatch(grid);
    }
    if (self.relatch == null) self.startRelatch(config, grid, view_pos);
}

/// Swaps a finished re-latch in: its layer becomes the cascade's, the old one the spare.
fn finishRelatch(self: *ShadowRenderer, grid: Grid) void {
    const relatch = self.relatch.?;
    self.states[relatch.cascade] = relatch.state;
    std.mem.swap(u32, &self.cascade_layers[relatch.cascade], &self.cascade_layers[grid.count]);
    self.relatch = null;
}

/// Starts redrawing the most overdue cascade whose light basis or depth anchor fell
/// behind. A cascade with little valid depth rebuilds in place instead: the spare layer
/// would only delay it.
fn startRelatch(self: *ShadowRenderer, config: Csm.ShadowConfig, grid: Grid, view_pos: Csm.Vec3d) void {
    const intervals = Csm.relatchIntervals(config);
    const step_cos = self.lightStepCos();
    var best: ?struct { cascade: u32, lateness: i64 } = null;
    for (self.states[0..grid.count], intervals[0..grid.count], 0..) |*state, interval, cascade| {
        const anchor_stale = Csm.depthAnchorStale(state.depth_anchor, state.basis.project(view_pos)[2], grid.depth_range);
        const light_stale = Csm.shouldStepLight(state.basis.forward, self.light_dir, step_cos);
        if (!anchor_stale and !light_stale) continue;
        const age: i64 = @as(i64, self.frame_number -% state.latched_frame);
        // A stale anchor means casters near the camera fall outside the depth range.
        const lateness = if (anchor_stale) std.math.maxInt(i64) else age - interval;
        if (lateness < 0) continue;
        if (best == null or lateness > best.?.lateness) best = .{ .cascade = @intCast(cascade), .lateness = lateness };
    }
    const chosen = best orelse return;
    const state = &self.states[chosen.cascade];
    if (state.valid.count() < grid.tileCount() / 2) {
        state.* = self.freshState(grid, chosen.cascade, view_pos);
        return;
    }
    self.relatch = .{ .cascade = chosen.cascade, .state = self.freshState(grid, chosen.cascade, view_pos) };
}

/// Marks the tiles a changed caster covers dirty in every cascade it can cast into.
/// `box_min`/`box_max` bound its mesh in absolute blocks; `chunk_size` is its edge.
pub fn markCasterChanged(self: *ShadowRenderer, box_min: Csm.Vec3d, box_max: Csm.Vec3d, chunk_size: f32) void {
    const grid = self.grid orelse return;
    for (self.states[0..grid.count], 0..) |*state, cascade| self.markBoxDirty(state, grid, @intCast(cascade), box_min, box_max, chunk_size);
    if (self.relatch) |*relatch| self.markBoxDirty(&relatch.state, grid, relatch.cascade, box_min, box_max, chunk_size);
}

fn markBoxDirty(self: *ShadowRenderer, state: *CascadeState, grid: Grid, cascade: u32, box_min: Csm.Vec3d, box_max: Csm.Vec3d, chunk_size: f32) void {
    if (chunk_size < self.minCasterSize(grid, cascade)) return;
    var light_min: [2]f64 = @splat(std.math.inf(f64));
    var light_max: [2]f64 = @splat(-std.math.inf(f64));
    for (0..8) |corner_index| {
        const corner: Csm.Vec3d = .{
            if (corner_index & 1 != 0) box_max[0] else box_min[0],
            if (corner_index & 2 != 0) box_max[1] else box_min[1],
            if (corner_index & 4 != 0) box_max[2] else box_min[2],
        };
        const coords = state.basis.project(corner);
        for (&light_min, &light_max, coords[0..2]) |*low, *high, coord| {
            low.* = @min(low.*, coord);
            high.* = @max(high.*, coord);
        }
    }
    const tiles = grid.tile.tiles_per_side;
    const range = Csm.tileRange(light_min, light_max, grid.tileWorld(cascade), state.window_min, tiles) orelse return;
    var y = range[1][0];
    while (y <= range[1][1]) : (y += 1) {
        var x = range[0][0];
        while (x <= range[0][1]) : (x += 1) state.markDirty(layerTileIndex(.{ x, y }, tiles), self.frame_number);
    }
}

/// Chunks smaller than this cast nothing into the cascade: below a few texels they only
/// add noise, and below `lowest_shadow_level` they are excluded by config.
fn minCasterSize(self: *const ShadowRenderer, grid: Grid, cascade: u32) f32 {
    const texel = grid.tileWorld(cascade) / @as(f64, @floatFromInt(grid.tile.tile_texels));
    return @max(self.config_applied.min_chunk_texels * @as(f32, @floatCast(texel)), World.ChunkPos.levelToBlockRatioFloat(self.config_applied.lowest_shadow_level));
}

const TileCandidate = struct {
    priority: f32,
    cascade: u32,
    relatch: bool,
    index: u32,

    fn greater(_: void, a: TileCandidate, b: TileCandidate) bool {
        return a.priority > b.priority;
    }
};

/// Picks the dirty tiles to redraw this frame: oldest first, weighted toward near
/// cascades, until the estimated GPU cost reaches the budget. At least one tile is
/// always drawn so a tile costing more than the budget still makes progress.
fn scheduleTiles(self: *ShadowRenderer, config: Csm.ShadowConfig, grid: Grid, view_pos: Csm.Vec3d) void {
    var buffer: [(Csm.max_cascades + 1) * max_tiles]TileCandidate = undefined;
    var candidates: std.ArrayList(TileCandidate) = .initBuffer(&buffer);
    for (self.states[0..grid.count], 0..) |*state, cascade| self.collectCandidates(state, @intCast(cascade), false, &candidates);
    if (self.relatch) |*relatch| self.collectCandidates(&relatch.state, relatch.cascade, true, &candidates);
    std.sort.pdq(TileCandidate, candidates.items, {}, TileCandidate.greater);

    var spent_ms: f32 = 0;
    for (candidates.items) |candidate| {
        if (self.frame_tile_count == gpu.max_shadow_tiles) break;
        if (self.frame_tile_count > 0 and spent_ms + self.tile_cost_ms[candidate.cascade] > config.shadow_budget_ms) break;
        spent_ms += self.tile_cost_ms[candidate.cascade];
        self.frame_tiles[self.frame_tile_count] = self.scheduledTile(grid, candidate, view_pos);
        self.frame_tile_count += 1;
    }
}

fn collectCandidates(self: *const ShadowRenderer, state: *const CascadeState, cascade: u32, relatch: bool, candidates: *std.ArrayList(TileCandidate)) void {
    var it = state.dirty.iterator(.{});
    while (it.next()) |index| {
        const age: f32 = @floatFromInt(self.frame_number -% state.dirty_since[index]);
        const weight: f32 = if (state.valid.isSet(index)) 1.0 else invalid_tile_priority;
        candidates.appendAssumeCapacity(.{ .priority = (age + 1.0) * weight / @as(f32, @floatFromInt(cascade + 1)), .cascade = cascade, .relatch = relatch, .index = @intCast(index) });
    }
}

fn scheduledTile(self: *ShadowRenderer, grid: Grid, candidate: TileCandidate, view_pos: Csm.Vec3d) ScheduledTile {
    const state = self.stateOf(candidate.cascade, candidate.relatch);
    const tiles = grid.tile.tiles_per_side;
    const tile_world = grid.tileWorld(candidate.cascade);
    var center: [3]f64 = .{ undefined, undefined, state.depth_anchor };
    for (center[0..2], state.window_min, [2]u32{ candidate.index % tiles, candidate.index / tiles }) |*coord, min, layer_coord| {
        coord.* = (@as(f64, @floatFromInt(Csm.windowTile(min, layer_coord, tiles))) + 0.5) * tile_world;
    }
    const box: Csm.OrthoBox = .{
        .center_abs = state.basis.unproject(center),
        .radius = @floatCast(tile_world / 2.0),
        .near_plane = -grid.depth_range / 2.0,
        .far_plane = grid.depth_range / 2.0,
        .basis = state.basis,
    };
    const eye: @Vector(3, f32) = @floatCast(view_pos);
    return .{
        .cascade = candidate.cascade,
        .relatch = candidate.relatch,
        .layer = self.cascade_layers[if (candidate.relatch) grid.count else candidate.cascade],
        .layer_tile = candidate.index,
        .view = .{
            .projview = Csm.viewProjAtOrigin(box, view_pos),
            .planes = Csm.cullPlanes(box, view_pos),
            .eye = .{ eye[0], eye[1], eye[2], self.minCasterSize(grid, candidate.cascade) },
            .pyramid_size = self.tile_pyramid.size(),
            .mip_count = @intCast(self.tile_pyramid.mip_views.len),
            .flags = .{ .occlusion = false, .shadow = true },
            .direction_mask = Csm.sunFacingDirections(state.basis.forward),
            .visibility_bit = 1 + candidate.cascade,
            .early_list = 0,
            .late_list = 0,
            .transparent_list = 0,
        },
    };
}

fn stateOf(self: *ShadowRenderer, cascade: u32, relatch: bool) *CascadeState {
    if (relatch) return &self.relatch.?.state;
    return &self.states[cascade];
}

/// The tiles this frame redraws, in order.
pub fn frameTiles(self: *const ShadowRenderer) []const ScheduledTile {
    return self.frame_tiles[0..self.frame_tile_count];
}

/// Writes params for every cascade. Cascades or tiles without valid depth fall back to
/// coarser cascades in the shader, so the count only drops to 0 when shadows are off.
fn writeParams(self: *ShadowRenderer, frame_idx: u32, config: Csm.ShadowConfig, view_pos: Csm.Vec3d, active: bool) void {
    var params: ShadowParams = .{};
    if (self.grid) |grid| if (active) {
        const tiles = grid.tile.tiles_per_side;
        params.cascade_count = grid.count;
        params.map_texels = grid.tile.map_texels;
        params.tile_texels = grid.tile.tile_texels;
        params.tiles_per_side = tiles;
        for (params.cascades[0..grid.count], self.states[0..grid.count], self.cascade_layers[0..grid.count], 0..) |*cascade_params, state, layer, cascade| {
            cascade_params.split_radius = grid.split_radii[cascade];
            const tile_world = grid.tileWorld(@intCast(cascade));
            const camera = state.basis.project(view_pos);
            const window_offset: [2]f64 = .{ camera[0] - @as(f64, @floatFromInt(state.window_min[0])) * tile_world, camera[1] - @as(f64, @floatFromInt(state.window_min[1])) * tile_world };
            cascade_params.right = .{ state.basis.right[0], state.basis.right[1], state.basis.right[2], @floatCast(window_offset[0]) };
            cascade_params.up = .{ state.basis.up[0], state.basis.up[1], state.basis.up[2], @floatCast(window_offset[1]) };
            cascade_params.forward = .{ state.basis.forward[0], state.basis.forward[1], state.basis.forward[2], @floatCast(camera[2] - (state.depth_anchor - grid.depth_range / 2.0)) };
            cascade_params.texel = @floatCast(tile_world / @as(f64, @floatFromInt(grid.tile.tile_texels)));
            cascade_params.inv_depth_range = 1.0 / grid.depth_range;
            cascade_params.layer = layer;
            cascade_params.wrap_x = Csm.layerTile(state.window_min[0], tiles);
            cascade_params.wrap_y = Csm.layerTile(state.window_min[1], tiles);
            cascade_params.valid = std.mem.bytesAsValue([8]u32, std.mem.asBytes(&state.valid.masks)).*;
        }
        params.normal_bias_scale = config.normal_bias_scale;
        params.blur_radius = config.blur_radius;
        params.blend_fraction = config.cascade_blend;
        const fade_end = grid.split_radii[grid.count - 1];
        params.fade_start = fade_end * config.last_cascade_fade;
        params.fade_end = fade_end;
        params.shadow_strength = config.shadow_strength;
        params.debug_colors = @intFromBool(config.debug_cascade_colors);
    };
    @memcpy(self.param_buffers[frame_idx][0..@sizeOf(ShadowParams)], std.mem.asBytes(&params));
}

/// Folds the GPU time of the tiles this frame slot drew last time into the per-cascade
/// cost estimates. The slot's previous submission has completed, so results are ready
/// unless the device dropped them.
fn readTimings(self: *ShadowRenderer, frame_idx: u32) void {
    const timings = &self.timings[frame_idx];
    defer timings.count = 0;
    if (timings.count == 0) return;
    var stamps: [2 * gpu.max_shadow_tiles]u64 = undefined;
    const query_count = 2 * timings.count;
    const result = self.dev.getQueryPoolResults(self.query_pool, firstQuery(frame_idx), query_count, query_count * @sizeOf(u64), &stamps, @sizeOf(u64), .{ .@"64" = true }) catch return;
    if (result != .success) return;
    const period_ms: f64 = @as(f64, self.vk_ctx.props.limits.timestamp_period) / std.time.ns_per_ms;
    for (timings.cascades[0..timings.count], 0..) |cascade, tile| {
        // A counter with fewer than 64 valid bits wraps; skip the sample that spans it.
        const ticks = std.math.sub(u64, stamps[2 * tile + 1], stamps[2 * tile]) catch continue;
        const measured: f32 = @floatCast(@as(f64, @floatFromInt(ticks)) * period_ms);
        self.tile_cost_ms[cascade] = std.math.lerp(self.tile_cost_ms[cascade], measured, cost_smoothing);
    }
}

fn firstQuery(frame_idx: u32) u32 {
    return frame_idx * 2 * gpu.max_shadow_tiles;
}

/// Resets this frame slot's timestamp queries. Recorded before the first tile.
pub fn recordTilesBegin(self: *ShadowRenderer, cmd: vk.CommandBuffer, frame_idx: u32) void {
    self.dev.cmdResetQueryPool(cmd, self.query_pool, firstQuery(frame_idx), 2 * gpu.max_shadow_tiles);
}

/// Starts a tile: its layer becomes a depth attachment and its timer starts.
pub fn recordTileStart(self: *ShadowRenderer, cmd: vk.CommandBuffer, frame_idx: u32, tile_slot: u32) void {
    const tile = self.frame_tiles[tile_slot];
    self.dev.cmdWriteTimestamp2(cmd, .{ .all_commands = true }, self.query_pool, firstQuery(frame_idx) + 2 * tile_slot);
    // This frame's fragment reads and earlier tile pyramid reads of the layer precede its writes.
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, depthRange(tile.layer, 1), .shader_read_only_optimal, .depth_stencil_attachment_optimal, .{ .fragment_shader = true, .compute_shader = true }, .{ .shader_read = true }, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true }))[0..1]);
}

/// Begins rendering into the tile's rect of its layer; the first pass clears the rect
/// to far depth, the late pass keeps the early pass's depth.
pub fn recordTileRenderingBegin(self: *ShadowRenderer, cmd: vk.CommandBuffer, tile_slot: u32, clear: bool) void {
    const tile = self.frame_tiles[tile_slot];
    const area = self.tileRect(tile);
    const depth_attachment = core.renderingAttachmentDepth(self.layer_views[tile.layer], .depth_stencil_attachment_optimal, .load, 1.0);
    self.dev.cmdBeginRendering(cmd, &core.renderingInfoArea(area, &.{}, &depth_attachment));
    // Standard depth (not reversed-Z): ortho depth is linear, so clear to far (1.0) and
    // compare LESS_OR_EQUAL. The light basis has the opposite handedness to the camera,
    // so the sun-facing faces are the back faces here: cull front faces.
    core.setDynamicStateArea(self.dev, cmd, area, .{ .front = true }, .{ .compare_op = .less_or_equal, .write = true });
    if (!clear) return;
    const clear_attachment: vk.ClearAttachment = .{ .aspect_mask = .{ .depth = true }, .color_attachment = 0, .clear_value = .{ .depth_stencil = .{ .depth = 1.0, .stencil = 0 } } };
    const clear_rect: vk.ClearRect = .{ .rect = area, .base_array_layer = 0, .layer_count = 1 };
    self.dev.cmdClearAttachments(cmd, (&clear_attachment)[0..1], (&clear_rect)[0..1]);
}

/// Builds the tile's occlusion pyramid from the depth the early pass drew.
pub fn recordTilePyramid(self: *ShadowRenderer, cmd: vk.CommandBuffer, tile_slot: u32) void {
    const tile = self.frame_tiles[tile_slot];
    const range = depthRange(tile.layer, 1);
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, range, .depth_stencil_attachment_optimal, .shader_read_only_optimal, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_write = true }, .{ .compute_shader = true }, .{ .shader_read = true }))[0..1]);
    const area = self.tileRect(tile);
    self.pyramid.recordBuild(cmd, self.tile_pyramid, .{
        .view = self.layer_views[tile.layer],
        .layout = .shader_read_only_optimal,
        .offset = .{ @intCast(area.offset.x), @intCast(area.offset.y) },
        .extent = area.extent,
        .reduce = .max,
    });
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, range, .shader_read_only_optimal, .depth_stencil_attachment_optimal, .{ .compute_shader = true }, .{ .shader_read = true }, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true }))[0..1]);
}

/// Ends a tile: its layer returns to the sampled layout, its timer stops, and the tile
/// counts as drawn from the next frame on.
pub fn recordTileFinish(self: *ShadowRenderer, cmd: vk.CommandBuffer, frame_idx: u32, tile_slot: u32) void {
    const tile = self.frame_tiles[tile_slot];
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, depthRange(tile.layer, 1), .depth_stencil_attachment_optimal, .shader_read_only_optimal, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_write = true }, .{ .fragment_shader = true, .compute_shader = true }, .{ .shader_read = true }))[0..1]);
    self.dev.cmdWriteTimestamp2(cmd, .{ .all_commands = true }, self.query_pool, firstQuery(frame_idx) + 2 * tile_slot + 1);
    const timings = &self.timings[frame_idx];
    timings.cascades[timings.count] = tile.cascade;
    timings.count += 1;

    const state = self.stateOf(tile.cascade, tile.relatch);
    state.valid.set(tile.layer_tile);
    state.dirty.unset(tile.layer_tile);
}

fn tileRect(self: *const ShadowRenderer, tile: ScheduledTile) vk.Rect2D {
    const grid = self.image_grid.?;
    const x = tile.layer_tile % grid.tiles_per_side;
    const y = tile.layer_tile / grid.tiles_per_side;
    return .{
        .offset = .{ .x = @intCast(x * grid.tile_texels), .y = @intCast(y * grid.tile_texels) },
        .extent = .{ .width = grid.tile_texels, .height = grid.tile_texels },
    };
}

/// Descriptor info for binding 1 (the shadow array + comparison sampler). The sampler is
/// always valid so the push never trips VUID-VkWriteDescriptorSet-descriptorType-00325;
/// the image view is null when shadows are disabled (robustness2 null descriptor) and
/// the shader's cascade_count == 0 early-out means it is never sampled.
pub fn shadowImageInfo(self: *const ShadowRenderer) vk.DescriptorImageInfo {
    return .{
        .image_layout = .shader_read_only_optimal,
        .image_view = self.array_view,
        .sampler = self.compare_sampler,
    };
}

/// A valid-sampler/null-view descriptor for bindings the pipeline does not sample
/// (the opaque pipeline's binding 0), satisfying the combined-image-sampler VUID.
pub fn nullImageInfo(self: *const ShadowRenderer) vk.DescriptorImageInfo {
    return .{
        .image_layout = .shader_read_only_optimal,
        .image_view = .null_handle,
        .sampler = self.compare_sampler,
    };
}

pub fn paramsBufferInfo(self: *const ShadowRenderer, frame_idx: u32) vk.DescriptorBufferInfo {
    const info = self.memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, self.param_buffers[frame_idx].ptr);
    return .{ .buffer = info.buffer, .offset = info.offset, .range = @sizeOf(ShadowParams) };
}

/// Valid tiles summed over the live cascades, for the debug overlay.
pub fn validTileCount(self: *const ShadowRenderer) u32 {
    const grid = self.grid orelse return 0;
    var count: usize = 0;
    for (self.states[0..grid.count]) |*state| count += state.valid.count();
    return @intCast(count);
}

test {
    std.testing.refAllDecls(@This());
}
