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

/// Cosine threshold below which the light is a new basis (~25°), so every cascade rebuilds.
const light_change_cos_threshold: f32 = 0.9;
const initial_tile_cost_ms: f32 = 0.05;
const cost_smoothing: f32 = 0.25;
/// Never-drawn tiles outrank stale tiles of the same age.
const invalid_tile_priority: f32 = 4.0;

const max_tiles = Csm.max_tiles_per_side * Csm.max_tiles_per_side;
const TileSet = std.bit_set.StaticBitSet(max_tiles);

/// std140 layout mirrored by shadow.glsl's ShadowCascade. Its size is a multiple of 16, so the
/// std140 array stride adds no padding.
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

/// std140 uniform-block layout mirrored by shadow.glsl's ShadowParamsBuffer. A uniform block reads
/// through the constant cache, which serves the warp-uniform cascade loads in one broadcast.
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
    pixel_size: f32 = 0.0,
    pixel_offset: [4]f32 align(16) = @splat(0),
    pixel_cell: [4]i32 = @splat(0),
};

comptime {
    if (@sizeOf(CascadeParams) != 112) @compileError("CascadeParams size mismatch with shadow.glsl");
    if (@offsetOf(CascadeParams, "valid") != 80) @compileError("CascadeParams.valid offset mismatch with shadow.glsl");
    if (max_tiles > @bitSizeOf(@FieldType(CascadeParams, "valid"))) @compileError("CascadeParams.valid cannot hold every tile of the largest grid");
    if (@offsetOf(ShadowParams, "cascade_count") != 112 * Csm.max_cascades) @compileError("ShadowParams.cascade_count offset mismatch with shadow.glsl");
    if (@offsetOf(ShadowParams, "pixel_offset") != 112 * Csm.max_cascades + 48) @compileError("ShadowParams.pixel_offset offset mismatch with shadow.glsl");
    if (@sizeOf(ShadowParams) != 112 * Csm.max_cascades + 80) @compileError("ShadowParams size mismatch with shadow.glsl");
    // The main view takes bit 0 of the u32 visibility word and cascade c takes bit 1 + c (`scheduledTile`).
    if (Csm.max_cascades + 1 > @bitSizeOf(u32)) @compileError("every cascade needs its own visibility_bit in the u32 visibility word");
}

/// The cached depth of one cascade: a toroidal window over a world-anchored light-space grid, valid for one latched light basis and depth anchor.
const CascadeState = struct {
    /// Layer this cascade's tiles draw into. Slots hold a permutation of the image's layers: a
    /// finished re-latch takes the spare's layer and leaves the spare the old one.
    layer: u32,
    basis: Csm.LightBasis,
    window_min: [2]i64,
    depth_anchor: f64,
    latched_frame: u32,
    /// Layer tiles holding usable depth, indexed y * tiles_per_side + x.
    valid: TileSet = .empty,
    /// Layer tiles to redraw, with the frame number `markDirty` recorded for each.
    dirty: TileSet = .empty,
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

/// Config-derived cascade sizes. `prepareFrame` derives them each frame and resets every cascade when they change.
const Grid = struct {
    tile: Csm.TileGrid,
    count: u32,
    split_radii: [Csm.max_cascades]f32,
    /// Light-axis depth each cascade covers, widened so it contains the split sphere.
    depth_ranges: [Csm.max_cascades]f32,

    fn of(config: Csm.ShadowConfig) Grid {
        const split_radii = Csm.splitRadii(config);
        var depth_ranges: [Csm.max_cascades]f32 = undefined;
        for (&depth_ranges, split_radii) |*range, split| range.* = Csm.cascadeDepthRange(split, config.max_depth_range);
        return .{ .tile = config.tileGrid(), .count = config.cascade_count, .split_radii = split_radii, .depth_ranges = depth_ranges };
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
    /// The state slot this tile draws from: the cascade's own, or the spare slot during a re-latch.
    state_index: u32,
    layer: u32,
    /// Layer tile index, y * tiles_per_side + x.
    layer_tile: u32,
    view: gpu.View,
};

/// Timestamps of the tiles one frame slot recorded. `submitted` is false when a recording stopped early.
const FrameTimings = struct {
    cascades: [gpu.max_shadow_tiles]u32 = undefined,
    /// Each tile's CPU recording time, held until the slot's GPU timestamps resolve.
    record_ms: [gpu.max_shadow_tiles]f32 = undefined,
    count: u32 = 0,
    submitted: bool = false,
    /// When the previous tile finished recording, or the recording began.
    last_record_ns: i96 = 0,
};

/// Owns the cached depth array (one layer per cascade plus a spare for re-latches), the tile
/// scheduler, the params and the comparison sampler. Only dirty tiles redraw, within a budget.
pub const ShadowRenderer = @This();

vk_ctx: *VulkanContext,
dev: DeviceProxy,
memory: *gpu.GpuMemory,
single_time: *core.SingleTime,
pyramid: *DepthPyramid,

image: vk.Image = .null_handle,
image_memory: vk.DeviceMemory = .null_handle,
/// Per-layer views. The first `cascade count + 1` are live.
layer_views: [Csm.max_cascades + 1]vk.ImageView = @splat(.null_handle),
/// 2D-array view of every layer. The fragment shaders sample this as sampler2DArrayShadow.
array_view: vk.ImageView = .null_handle,
format: vk.Format = .undefined,
tile_pyramid: DepthPyramid.Mips = .{},
/// Bumped on depth format or bias change, so the chunk renderer rebuilds its shadow pipeline.
pipeline_version: u32 = 0,
config_applied: Csm.ShadowConfig = .{},
/// The config whose image last failed to allocate. `recreate` skips it until the config
/// changes, so a failed allocation does not stall and retry every frame.
config_failed: ?Csm.ShadowConfig = null,

compare_sampler: vk.Sampler = .null_handle,
/// Per-frame `ShadowParams`. Every lit fragment reads them, so shaders bind the device copy.
params: [VulkanContext.max_frames_in_flight]gpu.HostMirror = @splat(.{}),
/// The descriptor of each device copy. The allocations never move, so `init` resolves this once instead of walking
/// the backing allocator's block map on every push.
param_infos: [VulkanContext.max_frames_in_flight]vk.DescriptorBufferInfo = undefined,
query_pool: vk.QueryPool = .null_handle,
timings: [VulkanContext.max_frames_in_flight]FrameTimings = @splat(.{}),
tile_cost_ms: [Csm.max_cascades]f32 = @splat(initial_tile_cost_ms),

/// The grid the cascades use. The first `grid.count` states are live. Null while shadows are inactive, so the
/// next active frame (a sunrise or a recreate) rebuilds every cascade.
grid: ?Grid = null,
states: [Csm.max_cascades + 1]CascadeState = undefined,
/// The cascade re-latching into the spare state/layer at `grid.count`, if any.
relatch: ?u32 = null,
/// Latched light direction, stepped in `light_step_texels` increments (see `latchLight`).
light_dir: Csm.Vec3f = .{ 0.0, 0.0, -1.0 },
frame_number: u32 = 0,

frame_tiles: [gpu.max_shadow_tiles]ScheduledTile = undefined,
frame_tile_count: u32 = 0,
/// The leading `frame_tiles` the last recording finished, waiting for `commitDrawnTiles`.
drawn_count: u32 = 0,
/// The context's `frame_number` while that recording ran.
drawn_on_frame: u64 = 0,

pub fn init(vk_ctx: *VulkanContext, memory: *gpu.GpuMemory, single_time: *core.SingleTime, pyramid: *DepthPyramid) !ShadowRenderer {
    var self: ShadowRenderer = .{
        .vk_ctx = vk_ctx,
        .dev = vk_ctx.dev,
        .memory = memory,
        .single_time = single_time,
        .pyramid = pyramid,
    };
    errdefer self.deinit();

    // Repeat: the layer is toroidal, so PCF taps past an edge belong to the opposite edge.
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
    for (&self.params, &self.param_infos) |*params, *info| {
        params.* = try .init(memory, @sizeOf(ShadowParams));
        @memcpy(params.host, std.mem.asBytes(&ShadowParams{}));
        info.* = params.deviceInfo(memory);
    }
    return self;
}

pub fn deinit(self: *ShadowRenderer) void {
    for (self.params) |params| params.deinit(self.memory);
    core.destroyIfValid(self.dev, &self.query_pool, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.compare_sampler, &self.vk_ctx.vkalloc);
    self.destroyShadowImage();
}

/// Allocates (or recreates) the shadow depth array and tile pyramid from init or a config change, never mid-frame.
pub fn recreate(self: *ShadowRenderer, io: std.Io, config: Csm.ShadowConfig) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "shadow_recreate" });
    defer zone.end();
    // Commit first, so `markValidTilesDirty` sees the last recording's tiles and a reset cannot get them.
    self.commitDrawnTiles();
    if (self.config_failed) |failed| if (std.meta.eql(failed, config)) return;
    self.config_failed = null;
    const grid = config.tileGrid();
    const applied = self.config_applied;

    const bias_changed = applied.depth_bias_constant != config.depth_bias_constant or
        applied.depth_bias_slope != config.depth_bias_slope or
        applied.depth_bias_clamp != config.depth_bias_clamp;
    const pipeline_same = applied.depth_format == config.depth_format and !bias_changed;
    // `recreate` destroys a partly built image, so a live image always has `applied`'s grid.
    const same_shape = std.meta.eql(applied.tileGrid(), grid) and applied.cascade_count == config.cascade_count and applied.depth_format == config.depth_format;
    const image_same = if (self.image != .null_handle) config.enabled and same_shape else !config.enabled;
    // Bias and caster-size settings change what a redraw rasterizes but keep the image, so
    // cached tiles pick them up only when dirtied here.
    const raster_changed = bias_changed or
        applied.min_chunk_texels != config.min_chunk_texels or
        applied.lowest_shadow_level != config.lowest_shadow_level;
    if (!pipeline_same) self.pipeline_version +%= 1;
    // Waits before taking the config, so a failed wait keeps the image true to it. A version
    // bump also needs the wait: the next recording destroys the shadow pipeline it retires.
    if (!image_same or !pipeline_same) try self.vk_ctx.waitSubmittedFrames();
    self.config_applied = config;
    if (image_same) {
        if (raster_changed) self.markValidTilesDirty();
        return;
    }

    self.destroyShadowImage();
    self.grid = null;
    self.relatch = null;
    self.pipeline_version +%= 1;
    if (!config.enabled) return;

    errdefer {
        self.destroyShadowImage();
        self.config_failed = config;
    }
    try self.createShadowImage(io, grid.mapTexels(), config.cascade_count + 1);
    self.tile_pyramid = try self.pyramid.createMips(io, .{ .width = grid.tile_texels, .height = grid.tile_texels }, .max);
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
}

/// Clears the layers to far depth, leaving them in SHADER_READ_ONLY_OPTIMAL.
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

fn resetCascades(self: *ShadowRenderer, grid: Grid, view_pos: Csm.Vec3d) void {
    self.grid = grid;
    self.relatch = null;
    // Each cascade resets onto its own layer and the spare takes the last. A re-latch swaps the spare's layer with its cascade's.
    for (self.states[0..grid.count], 0..) |*state, slot| state.* = self.freshState(grid, @intCast(slot), view_pos, @intCast(slot));
    self.states[grid.count].layer = grid.count;
}

/// Updates the cached cascades, schedules the dirty tiles the budget allows, and writes the frame's params.
/// `light` points toward the one light the cascades serve this frame, or is null while that light is off, which
/// draws no cascades. It reads `config_applied`, so the frame always matches the live image even when a `recreate`
/// wait failed.
pub fn prepareFrame(self: *ShadowRenderer, frame_idx: u32, eye: gpu.Eye, light: ?Csm.Vec3f, occlusion_culling: bool) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "shadow_prepareFrame" });
    defer zone.end();
    defer self.frame_number +%= 1;
    self.commitDrawnTiles();
    self.frame_tile_count = 0;
    self.readTimings(frame_idx);

    const view_pos = eye.position;
    const config = self.config_applied;
    const active = config.enabled and self.image != .null_handle and light != null;
    defer self.writeParams(frame_idx, view_pos, active);
    if (!active) {
        self.grid = null;
        return;
    }
    // An inactive frame clears the grid, so the cascades reset on the next active one whatever the light did meanwhile.
    const light_changed = self.latchLight(light.?);

    const grid: Grid = .of(config);
    const grid_changed = if (self.grid) |current| !std.meta.eql(current, grid) else true;
    if (light_changed or grid_changed) self.resetCascades(grid, view_pos);
    self.updateCascades(grid, view_pos);
    self.scheduleTiles(grid, eye, occlusion_culling);
}

/// Steps the frozen light basis in `light_step_texels` increments so redrawn tiles land on an
/// identical texel grid. Returns whether the change is large enough to rebuild every cascade.
fn latchLight(self: *ShadowRenderer, light_dir: Csm.Vec3f) bool {
    const new_light_dir = Csm.lightDirFromSunDir(Csm.clampSunElevation(light_dir, self.config_applied.min_sun_elevation_deg));
    const old_light_dir = self.light_dir;
    if (Csm.shouldStepLight(old_light_dir, new_light_dir, self.lightStepCos())) self.light_dir = new_light_dir;
    return Csm.dot3f(old_light_dir, new_light_dir) < light_change_cos_threshold;
}

/// The angle of one near-cascade texel: texel/radius = 2/map_size, independent of radius.
fn lightStepCos(self: *const ShadowRenderer) f32 {
    if (self.image == .null_handle) return light_change_cos_threshold;
    const map_texels = self.config_applied.tileGrid().mapTexels();
    return @cos(self.config_applied.light_step_texels * (2.0 / @as(f32, @floatFromInt(map_texels))));
}

fn freshState(self: *const ShadowRenderer, grid: Grid, cascade: u32, view_pos: Csm.Vec3d, layer: u32) CascadeState {
    const basis = Csm.buildLightBasis(self.light_dir, Csm.world_up);
    var state: CascadeState = .{
        .layer = layer,
        .basis = basis,
        .window_min = Csm.centeredWindow(Csm.cameraTile(basis, view_pos, grid.tileWorld(cascade)), grid.tile.tiles_per_side),
        .depth_anchor = Csm.depthAnchor(basis.project(view_pos)[2], grid.depth_ranges[cascade]),
        .latched_frame = self.frame_number,
    };
    for (0..grid.tileCount()) |index| state.markDirty(index, self.frame_number);
    return state;
}

/// Moves the window with the camera. A wrapping tile holds another world tile's depth, so it becomes invalid.
fn recenter(self: *const ShadowRenderer, state: *CascadeState, grid: Grid, cascade: u32, view_pos: Csm.Vec3d) void {
    const tiles = grid.tile.tiles_per_side;
    const camera_tile = Csm.cameraTile(state.basis, view_pos, grid.tileWorld(cascade));
    const new_min = Csm.recenteredWindow(state.window_min, camera_tile, tiles) orelse return;
    for (0..tiles) |y| for (0..tiles) |x| {
        const world: [2]i64 = .{ new_min[0] + @as(i64, @intCast(x)), new_min[1] + @as(i64, @intCast(y)) };
        const stays = for (world, state.window_min) |coord, old_min| {
            if (coord < old_min or coord >= old_min + tiles) break false;
        } else true;
        if (!stays) state.invalidate(layerTileIndex(world, tiles), self.frame_number);
    };
    state.window_min = new_min;
}

fn layerTileIndex(world_tile: [2]i64, tiles_per_side: u32) usize {
    return @as(usize, Csm.layerTile(world_tile[1], tiles_per_side)) * tiles_per_side + Csm.layerTile(world_tile[0], tiles_per_side);
}

fn updateCascades(self: *ShadowRenderer, grid: Grid, view_pos: Csm.Vec3d) void {
    for (self.states[0..grid.count], 0..) |*state, cascade| self.recenter(state, grid, @intCast(cascade), view_pos);
    if (self.relatch) |cascade| {
        self.recenter(&self.states[grid.count], grid, cascade, view_pos);
        if (self.states[grid.count].dirty.count() == 0) self.finishRelatch(grid);
    }
    if (self.relatch == null) self.startRelatch(grid, view_pos);
}

/// Swaps a finished re-latch in: the spare state becomes the cascade's, and the old state the spare's.
/// `startRelatch` rebuilds the spare around its layer before anything reads it.
fn finishRelatch(self: *ShadowRenderer, grid: Grid) void {
    std.mem.swap(CascadeState, &self.states[self.relatch.?], &self.states[grid.count]);
    self.relatch = null;
}

/// Starts redrawing the most overdue cascade whose basis or depth anchor fell behind, in place if it has little valid depth.
fn startRelatch(self: *ShadowRenderer, grid: Grid, view_pos: Csm.Vec3d) void {
    const step_cos = self.lightStepCos();
    const intervals = Csm.relatchIntervals(self.config_applied);
    var best: ?struct { cascade: u32, lateness: i64 } = null;
    for (self.states[0..grid.count], intervals[0..grid.count], 0..) |*state, interval, cascade| {
        const anchor_stale = Csm.depthAnchorStale(state.depth_anchor, state.basis.project(view_pos)[2], grid.depth_ranges[cascade]);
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
        state.* = self.freshState(grid, chosen.cascade, view_pos, state.layer);
        return;
    }
    const spare = &self.states[grid.count];
    spare.* = self.freshState(grid, chosen.cascade, view_pos, spare.layer);
    self.relatch = chosen.cascade;
}

/// Marks the tiles a changed caster covers dirty in every cascade it can cast into.
pub fn markCasterChanged(self: *ShadowRenderer, box_min: Csm.Vec3d, box_max: Csm.Vec3d, chunk_size: f32) void {
    const grid = self.grid orelse return;
    for (self.states[0..grid.count], 0..) |*state, cascade| self.markBoxDirty(state, grid, @intCast(cascade), box_min, box_max, chunk_size);
    if (self.relatch) |cascade| self.markBoxDirty(&self.states[grid.count], grid, cascade, box_min, box_max, chunk_size);
}

fn markBoxDirty(self: *ShadowRenderer, state: *CascadeState, grid: Grid, cascade: u32, box_min: Csm.Vec3d, box_max: Csm.Vec3d, chunk_size: f32) void {
    if (chunk_size < self.minCasterSize(grid, cascade)) return;
    var light_min: @Vector(2, f64) = @splat(std.math.inf(f64));
    var light_max: @Vector(2, f64) = @splat(-std.math.inf(f64));
    const axis_bits: @Vector(3, u8) = .{ 1, 2, 4 };
    for (0..8) |corner_index| {
        const take_max = (@as(@Vector(3, u8), @splat(@intCast(corner_index))) & axis_bits) != @as(@Vector(3, u8), @splat(0));
        const coords: @Vector(2, f64) = state.basis.project(@select(f64, take_max, box_max, box_min))[0..2].*;
        light_min = @min(light_min, coords);
        light_max = @max(light_max, coords);
    }
    const tiles = grid.tile.tiles_per_side;
    const range = Csm.tileRange(light_min, light_max, grid.tileWorld(cascade), state.window_min, tiles) orelse return;
    var y = range[1][0];
    while (y <= range[1][1]) : (y += 1) {
        var x = range[0][0];
        while (x <= range[0][1]) : (x += 1) state.markDirty(layerTileIndex(.{ x, y }, tiles), self.frame_number);
    }
}

/// Marks every cached tile dirty when a change affects rasterized content but keeps the image.
fn markValidTilesDirty(self: *ShadowRenderer) void {
    const grid = self.grid orelse return;
    for (self.states[0 .. grid.count + @intFromBool(self.relatch != null)]) |*state| {
        var it = state.valid.iterator(.{});
        while (it.next()) |index| state.markDirty(index, self.frame_number);
    }
}

/// Chunks smaller than this cast nothing into the cascade. Below a few texels they only add noise, and the config drops them below `lowest_shadow_level`.
fn minCasterSize(self: *const ShadowRenderer, grid: Grid, cascade: u32) f32 {
    const texel = grid.tileWorld(cascade) / @as(f64, @floatFromInt(grid.tile.tile_texels));
    return @max(self.config_applied.min_chunk_texels * @as(f32, @floatCast(texel)), World.ChunkPos.levelToBlockRatioFloat(self.config_applied.lowest_shadow_level));
}

const TileCandidate = struct {
    priority: f32,
    cascade: u32,
    state_index: u32,
    /// Layer tile index, y * tiles_per_side + x.
    layer_tile: u32,

    fn greater(_: void, a: TileCandidate, b: TileCandidate) bool {
        return a.priority > b.priority;
    }
};

/// Keeps the `gpu.max_shadow_tiles` highest-priority candidates in a min-heap. The scheduler
/// never consumes more tiles than that, so ordering the whole dirty set would be wasted work.
const CandidateHeap = struct {
    items: [gpu.max_shadow_tiles]TileCandidate = undefined,
    len: u32 = 0,

    fn push(self: *CandidateHeap, candidate: TileCandidate) void {
        if (self.len < self.items.len) return self.siftUp(candidate);
        if (candidate.priority > self.items[0].priority) self.siftDown(candidate);
    }

    fn siftUp(self: *CandidateHeap, candidate: TileCandidate) void {
        var index = self.len;
        self.len += 1;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (self.items[parent].priority <= candidate.priority) break;
            self.items[index] = self.items[parent];
            index = parent;
        }
        self.items[index] = candidate;
    }

    /// Replaces the root (the lowest priority kept) and lets it settle.
    fn siftDown(self: *CandidateHeap, candidate: TileCandidate) void {
        var index: u32 = 0;
        while (true) {
            const left = 2 * index + 1;
            if (left >= self.len) break;
            const right = left + 1;
            const child = if (right < self.len and self.items[right].priority < self.items[left].priority) right else left;
            if (self.items[child].priority >= candidate.priority) break;
            self.items[index] = self.items[child];
            index = child;
        }
        self.items[index] = candidate;
    }

    /// The kept candidates, highest priority first.
    fn drainDescending(self: *CandidateHeap) []TileCandidate {
        std.sort.insertion(TileCandidate, self.items[0..self.len], {}, TileCandidate.greater);
        return self.items[0..self.len];
    }
};

/// Picks the dirty tiles to redraw this frame: oldest first, weighted toward near cascades,
/// until the estimated cost reaches the budget. One tile always draws, so a tile costing more
/// than the budget still makes progress.
fn scheduleTiles(self: *ShadowRenderer, grid: Grid, eye: gpu.Eye, occlusion_culling: bool) void {
    var candidates: CandidateHeap = .{};
    for (self.states[0..grid.count], 0..) |*state, cascade| self.collectCandidates(state, @intCast(cascade), @intCast(cascade), &candidates);
    if (self.relatch) |cascade| self.collectCandidates(&self.states[grid.count], grid.count, cascade, &candidates);

    var spent_ms: f32 = 0;
    for (candidates.drainDescending()) |candidate| {
        const tile_cost_ms = self.tile_cost_ms[candidate.cascade];
        if (self.frame_tile_count > 0 and spent_ms + tile_cost_ms > self.config_applied.shadow_budget_ms) break;
        spent_ms += tile_cost_ms;
        self.frame_tiles[self.frame_tile_count] = self.scheduledTile(grid, candidate, eye, occlusion_culling);
        self.frame_tile_count += 1;
    }
}

fn collectCandidates(self: *const ShadowRenderer, state: *const CascadeState, state_index: u32, cascade: u32, candidates: *CandidateHeap) void {
    const cascade_weight: f32 = @floatFromInt(cascade + 1);
    var it = state.dirty.iterator(.{});
    while (it.next()) |index| {
        const age: f32 = @floatFromInt(self.frame_number -% state.dirty_since[index]);
        const weight: f32 = if (state.valid.isSet(index)) 1.0 else invalid_tile_priority;
        candidates.push(.{ .priority = (age + 1.0) * weight / cascade_weight, .cascade = cascade, .state_index = state_index, .layer_tile = @intCast(index) });
    }
}

fn scheduledTile(self: *ShadowRenderer, grid: Grid, candidate: TileCandidate, eye: gpu.Eye, occlusion_culling: bool) ScheduledTile {
    const state = &self.states[candidate.state_index];
    const tiles = grid.tile.tiles_per_side;
    const tile_world = grid.tileWorld(candidate.cascade);
    const depth_half = grid.depth_ranges[candidate.cascade] / 2.0;
    var center: [3]f64 = .{ undefined, undefined, state.depth_anchor };
    for (center[0..2], state.window_min, [2]u32{ candidate.layer_tile % tiles, candidate.layer_tile / tiles }) |*coord, min, layer_coord| {
        coord.* = (@as(f64, @floatFromInt(Csm.windowTile(min, layer_coord, tiles))) + 0.5) * tile_world;
    }
    const box: Csm.OrthoBox = .{
        .center_light = center,
        .radius = @floatCast(tile_world / 2.0),
        .near_plane = -depth_half,
        .far_plane = depth_half,
        .basis = state.basis,
    };
    const lists = gpu.shadowLists(self.frame_tile_count);
    return .{
        .cascade = candidate.cascade,
        .state_index = candidate.state_index,
        .layer = state.layer,
        .layer_tile = candidate.layer_tile,
        .view = .{
            .projview = Csm.viewProjAtOrigin(box, eye.position),
            .planes = Csm.cullPlanes(box, eye.position),
            // Dynamic instance origins count from the eye's whole blocks, so the view carries them itself.
            .eye = .{ eye.block[0], eye.block[1], eye.block[2], self.minCasterSize(grid, candidate.cascade) },
            .eye_fraction = eye.fraction,
            .pyramid_size = self.tile_pyramid.size(),
            .mip_count = self.tile_pyramid.mipCount(),
            // The tile pyramid is a MAX reduce of single-sampled depth, so it is conservative without a resolve.
            .flags = .{ .occlusion = occlusion_culling, .shadow = true },
            .direction_mask = Csm.sunFacingDirections(state.basis.forward),
            .visibility_bit = 1 + candidate.cascade,
            // Shadow tiles draw no transparent phase, so that list stays 0.
            .lists = .{ lists[0], lists[1], 0 },
        },
    };
}

/// The tiles this frame redraws, in order.
pub fn frameTiles(self: *const ShadowRenderer) []const ScheduledTile {
    return self.frame_tiles[0..self.frame_tile_count];
}

/// Writes every cascade's params into the frame's buffer. A cascade without valid depth falls back to a coarser one in the shader.
fn writeParams(self: *ShadowRenderer, frame_idx: u32, view_pos: Csm.Vec3d, active: bool) void {
    const config = self.config_applied;
    var params: ShadowParams = .{};
    if (active) if (self.grid) |grid| {
        const tiles = grid.tile.tiles_per_side;
        params.cascade_count = grid.count;
        params.map_texels = grid.tile.mapTexels();
        params.tile_texels = grid.tile.tile_texels;
        params.tiles_per_side = tiles;
        for (params.cascades[0..grid.count], self.states[0..grid.count], 0..) |*cascade_params, state, cascade| {
            cascade_params.split_radius = grid.split_radii[cascade];
            const tile_world = grid.tileWorld(@intCast(cascade));
            const camera = state.basis.project(view_pos);
            cascade_params.right = Csm.withW(state.basis.right, @floatCast(camera[0] - @as(f64, @floatFromInt(state.window_min[0])) * tile_world));
            cascade_params.up = Csm.withW(state.basis.up, @floatCast(camera[1] - @as(f64, @floatFromInt(state.window_min[1])) * tile_world));
            cascade_params.forward = Csm.withW(state.basis.forward, @floatCast(camera[2] - (state.depth_anchor - grid.depth_ranges[cascade] / 2.0)));
            cascade_params.texel = @floatCast(tile_world / @as(f64, @floatFromInt(grid.tile.tile_texels)));
            cascade_params.inv_depth_range = 1.0 / grid.depth_ranges[cascade];
            cascade_params.layer = state.layer;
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
        writePixelation(&params, config.shadow_pixel_size, view_pos);
    };
    @memcpy(self.params[frame_idx].host[0..@sizeOf(ShadowParams)], std.mem.asBytes(&params));
}

/// Sets the pixelated-shadow grid. The size rounds to a whole number of cells per block so cells
/// never straddle a face edge, and the camera's offset on that grid stays in f64 so far cells do not swim.
fn writePixelation(params: *ShadowParams, requested_size: f32, view_pos: Csm.Vec3d) void {
    if (requested_size <= 0) return;
    const cells_per_block = @max(@round(1.0 / @as(f64, requested_size)), 1);
    const size = 1.0 / cells_per_block;
    params.pixel_size = @floatCast(size);
    // Block faces sit half a block off the integer block centers, so the half-block shift puts cell edges on them.
    const camera: [3]f64 = view_pos + @as(Csm.Vec3d, @splat(0.5));
    for (params.pixel_offset[0..3], params.pixel_cell[0..3], camera) |*offset, *cell, coordinate| {
        const camera_cell = @floor(coordinate / size);
        offset.* = @floatCast(coordinate - camera_cell * size);
        // Only the wrapped cell index reaches the hash, so truncating to 32 bits is fine.
        cell.* = @truncate(@as(i64, @intFromFloat(camera_cell)));
    }
}

/// Folds each recorded tile's cost into its cascade's estimate, skipping an incomplete recording.
/// A tile costs the larger of its GPU time and its CPU recording time, so the budget bounds both.
fn readTimings(self: *ShadowRenderer, frame_idx: u32) void {
    const timings = &self.timings[frame_idx];
    defer timings.count = 0;
    if (timings.count == 0 or !timings.submitted) return;
    var stamps: [2 * gpu.max_shadow_tiles]u64 = undefined;
    const query_count = 2 * timings.count;
    const result = self.dev.getQueryPoolResults(self.query_pool, firstQuery(frame_idx), query_count, query_count * @sizeOf(u64), &stamps, @sizeOf(u64), .{ .@"64" = true }) catch return;
    if (result != .success) return;
    const period_ms: f64 = @as(f64, self.vk_ctx.props.limits.timestamp_period) / std.time.ns_per_ms;
    for (timings.cascades[0..timings.count], timings.record_ms[0..timings.count], 0..) |cascade, record_ms, tile| {
        // A counter with fewer than 64 valid bits wraps, so skip the sample that spans it.
        const ticks = std.math.sub(u64, stamps[2 * tile + 1], stamps[2 * tile]) catch continue;
        const gpu_ms: f32 = @floatCast(@as(f64, @floatFromInt(ticks)) * period_ms);
        self.tile_cost_ms[cascade] = std.math.lerp(self.tile_cost_ms[cascade], @max(gpu_ms, record_ms), cost_smoothing);
    }
}

fn firstQuery(frame_idx: u32) u32 {
    return frame_idx * 2 * gpu.max_shadow_tiles;
}

pub fn recordTilesBegin(self: *ShadowRenderer, io: std.Io, cmd: vk.CommandBuffer, frame_idx: u32) void {
    // `submitted` stays false until every tile records, so the next frame ignores an interrupted recording.
    self.timings[frame_idx] = .{ .last_record_ns = std.Io.Timestamp.now(io, .awake).nanoseconds };
    self.drawn_on_frame = self.vk_ctx.frame_number.load(.acquire);
    // Reset only this frame's slot range. Nothing else writes or reads the rest of the pool this frame.
    self.dev.cmdResetQueryPool(cmd, self.query_pool, firstQuery(frame_idx), 2 * self.frame_tile_count);
}

/// Records a tile's layer barrier and start timestamp.
pub fn recordTileStart(self: *ShadowRenderer, cmd: vk.CommandBuffer, frame_idx: u32, tile_slot: u32) void {
    const tile = self.frame_tiles[tile_slot];
    self.dev.cmdWriteTimestamp2(cmd, .{ .all_commands = true }, self.query_pool, firstQuery(frame_idx) + 2 * tile_slot);
    // This frame's fragment reads and earlier pyramid reads of the layer precede its writes.
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, depthRange(tile.layer, 1), .shader_read_only_optimal, .depth_stencil_attachment_optimal, .{ .fragment_shader = true, .compute_shader = true }, .{ .shader_read = true }, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true }))[0..1]);
}

/// Starts rendering into the tile's rect of its layer. The first pass clears the rect to far
/// depth, and the late pass keeps the early pass's depth.
pub fn recordTileRenderingBegin(self: *ShadowRenderer, cmd: vk.CommandBuffer, tile_slot: u32, clear: bool) void {
    const tile = self.frame_tiles[tile_slot];
    const area = self.tileRect(tile);
    const depth_attachment = core.renderingAttachmentDepth(self.layer_views[tile.layer], .depth_stencil_attachment_optimal, .load, 1.0);
    self.dev.cmdBeginRendering(cmd, &core.renderingInfoArea(area, &.{}, &depth_attachment));
    // Standard depth (not reversed-Z): ortho depth is linear, so clear to far and compare
    // LESS_OR_EQUAL. The light basis is opposite-handed, so cull front faces to keep sun-facing ones.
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
    });
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, range, .shader_read_only_optimal, .depth_stencil_attachment_optimal, .{ .compute_shader = true }, .{ .shader_read = true }, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true }))[0..1]);
}

/// Ends a tile: its layer returns to the sampled layout and the tile waits for its frame's submit.
/// The tile's CPU cost runs from the previous tile's finish, so the first tile also carries the shared early cull.
pub fn recordTileFinish(self: *ShadowRenderer, io: std.Io, cmd: vk.CommandBuffer, frame_idx: u32, tile_slot: u32) void {
    const tile = self.frame_tiles[tile_slot];
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(self.image, depthRange(tile.layer, 1), .depth_stencil_attachment_optimal, .shader_read_only_optimal, .{ .early_fragment_tests = true, .late_fragment_tests = true }, .{ .depth_stencil_attachment_write = true }, .{ .fragment_shader = true, .compute_shader = true }, .{ .shader_read = true }))[0..1]);
    self.dev.cmdWriteTimestamp2(cmd, .{ .all_commands = true }, self.query_pool, firstQuery(frame_idx) + 2 * tile_slot + 1);
    const timings = &self.timings[frame_idx];
    const now_ns = std.Io.Timestamp.now(io, .awake).nanoseconds;
    timings.record_ms[timings.count] = @floatCast(@as(f64, @floatFromInt(now_ns - timings.last_record_ns)) / std.time.ns_per_ms);
    timings.last_record_ns = now_ns;
    timings.cascades[timings.count] = tile.cascade;
    timings.count += 1;
    timings.submitted = timings.count == self.frame_tile_count;

    // The tile turns valid only in `commitDrawnTiles`, once the frame submits.
    // A caster change published before then marks it dirty again.
    self.states[tile.state_index].dirty.unset(tile.layer_tile);
    self.drawn_count = tile_slot + 1;
}

/// Commits the previous recording's finished tiles: valid if its frame submitted, dirty again
/// otherwise. It runs before anything can move a window or reset a state, so no tile changes identity first.
fn commitDrawnTiles(self: *ShadowRenderer) void {
    defer self.drawn_count = 0;
    // `frame_number` advances only on a successful submit.
    const submitted = self.vk_ctx.frame_number.load(.acquire) != self.drawn_on_frame;
    for (self.frame_tiles[0..self.drawn_count]) |tile| {
        const state = &self.states[tile.state_index];
        if (submitted) state.valid.set(tile.layer_tile) else state.markDirty(tile.layer_tile, self.frame_number);
    }
}

fn tileRect(self: *const ShadowRenderer, tile: ScheduledTile) vk.Rect2D {
    const grid = self.config_applied.tileGrid();
    const x = tile.layer_tile % grid.tiles_per_side;
    const y = tile.layer_tile / grid.tiles_per_side;
    return .{
        .offset = .{ .x = @intCast(x * grid.tile_texels), .y = @intCast(y * grid.tile_texels) },
        .extent = .{ .width = grid.tile_texels, .height = grid.tile_texels },
    };
}

/// Descriptor info for binding 1 (the shadow array plus comparison sampler). The sampler is always valid, and the
/// view is null when shadows are off, which robustness2's null descriptor allows.
pub fn shadowImageInfo(self: *const ShadowRenderer) vk.DescriptorImageInfo {
    return .{
        .image_layout = .shader_read_only_optimal,
        .image_view = self.array_view,
        .sampler = self.compare_sampler,
    };
}

/// A valid-sampler/null-view descriptor for bindings the pipeline does not sample (the
/// opaque pipeline's binding 0), satisfying the combined-image-sampler VUID.
pub fn nullImageInfo(self: *const ShadowRenderer) vk.DescriptorImageInfo {
    return .{
        .image_layout = .shader_read_only_optimal,
        .image_view = .null_handle,
        .sampler = self.compare_sampler,
    };
}

/// Records the copy of this frame's params into the device copy the shaders read. The caller
/// orders it after earlier fragment reads and before this frame's.
pub fn recordParamsUpload(self: *const ShadowRenderer, cmd: vk.CommandBuffer, frame_idx: u32) void {
    self.params[frame_idx].recordUpload(self.memory, self.dev, cmd);
}

/// Descriptor info for the frame's shadow params buffer.
pub fn paramsBufferInfo(self: *const ShadowRenderer, frame_idx: u32) vk.DescriptorBufferInfo {
    return self.param_infos[frame_idx];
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
