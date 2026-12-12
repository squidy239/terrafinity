const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");

const Renderer = @import("../../Renderer.zig");
const FrameDrawContext = Renderer.FrameDrawContext;
const VulkanContext = @import("../../VulkanContext.zig").VulkanContext;
const Chunk = @import("../../world/Chunk.zig");
const World = @import("../../world/World.zig");
const ChunkPos = World.ChunkPos;
const meshlet = @import("../meshlet.zig");
const ChunkRenderer = @import("chunk_renderer/ChunkRenderer.zig").ChunkRenderer;
const core = @import("core.zig");
const gpu = @import("gpu.zig");
const DepthPyramid = @import("occlusion/DepthPyramid.zig").DepthPyramid;
const OitCompositor = @import("OitCompositor.zig").OitCompositor;
const ShadowRenderer = @import("shadow/ShadowRenderer.zig").ShadowRenderer;
const SkyRenderer = @import("sky/SkyRenderer.zig").SkyRenderer;
const water = @import("chunk_renderer/water.zig");
const clouds = @import("chunk_renderer/clouds.zig");
const BlockMaterials = @import("chunk_renderer/BlockMaterials.zig");
const BlockMaterial = BlockMaterials.BlockMaterial;

/// Starting sizes of the scene's instance slots and batch lists. Both grow on demand.
const initial_scene_instances: u32 = 32768;
const initial_batch_capacity: u32 = 65536;
const initial_face_buffer_bytes = 256 * 1024 * 1024;
/// Worst-case meshes the staging ring holds at once.
const max_staged_meshes = 64;

const vtable: Renderer.VTable = .{
    .addChunk = vtableAddChunk,
    .removeChunk = vtableRemoveChunk,
    .hasMesh = vtableHasMesh,
    .draw = vtableDraw,
    .recreateSwapchain = vtableRecreateSwapchain,
};

const FrameDebugStats = struct {
    opaque_meshlets: u32 = 0,
    opaque_late_meshlets: u32 = 0,
    transparent_meshlets: u32 = 0,
    occluded_instances: u32 = 0,
    occluded_meshlets: u32 = 0,
    frustum_culled: u32 = 0,
    opaque_faces: u32 = 0,
    transparent_faces: u32 = 0,
    shadow_faces: u32 = 0,
    shadow_tiles: u32 = 0,
    shadow_valid_tiles: u32 = 0,
    batch_overflow: u32 = 0,

    pub fn log(self: *const FrameDebugStats, frame_number: u64, view_pos: @Vector(3, f64), view_front: @Vector(3, f32), elapsed_ns: u64, total_meshes: u32) void {
        std.log.info("Frame {d}: pos=({d:.1}, {d:.1}, {d:.1}) front=({d:.3}, {d:.3}, {d:.3}) time={d:.2}ms", .{
            frame_number,
            view_pos[0],
            view_pos[1],
            view_pos[2],
            view_front[0],
            view_front[1],
            view_front[2],
            @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_ms,
        });
        std.log.info("Meshes: {d} total, meshlets drawn: {d} opaque ({d} late), {d} transparent; occluded: {d} instances, {d} meshlets; frustum culled: {d}", .{ total_meshes, self.opaque_meshlets, self.opaque_late_meshlets, self.transparent_meshlets, self.occluded_instances, self.occluded_meshlets, self.frustum_culled });
        std.log.info("Faces drawn - opaque: {d}  transparent: {d}  shadow: {d}", .{ self.opaque_faces, self.transparent_faces, self.shadow_faces });
        std.log.info("Shadow tiles: {d} drawn, {d} valid", .{ self.shadow_tiles, self.shadow_valid_tiles });
        if (self.batch_overflow > 0) std.log.warn("Batch lists overflowed {d} times; some meshlets were not drawn", .{self.batch_overflow});
    }
};

pub const VulkanRenderer = @This();

vk_ctx: *VulkanContext,

targets: core.SceneTargets = .{},

memory: gpu.GpuMemory = undefined,
single_time: core.SingleTime = undefined,
uploader: gpu.MeshUploader = undefined,
scene: gpu.MeshletScene = undefined,
oit: OitCompositor = undefined,
chunk: ChunkRenderer = undefined,
sky: SkyRenderer = undefined,
shadow: ShadowRenderer = undefined,
pyramid: DepthPyramid = undefined,

render_options: *const Renderer.RenderOptions,
render_options_lock: *std.Io.RwLock,
interface: Renderer,

last_stat_log_ns: u64 = 0,
frame_stats: FrameDebugStats = .{},

pub fn init(self: *VulkanRenderer, io: std.Io, allocator: std.mem.Allocator, vk_ctx: *VulkanContext, render_options: *const Renderer.RenderOptions, render_options_lock: *std.Io.RwLock) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "init" });
    defer zone.end();
    std.log.info("VulkanRenderer.init: Starting renderer-specific Vulkan initialization...", .{});

    self.* = .{
        .vk_ctx = vk_ctx,
        .render_options = render_options,
        .render_options_lock = render_options_lock,
        .interface = undefined,
    };

    try self.memory.init(io, allocator, vk_ctx);
    errdefer self.memory.deinit();

    self.single_time = try .init(vk_ctx, io);
    errdefer self.single_time.deinit();

    self.uploader = try .init(allocator, vk_ctx, &self.memory, &self.single_time, initial_face_buffer_bytes, meshlet.max_mesh_words * @sizeOf(u32) * max_staged_meshes);
    errdefer self.uploader.deinit();

    try self.scene.init(allocator, vk_ctx, &self.memory, initial_scene_instances, initial_batch_capacity);
    errdefer self.scene.deinit();

    self.pyramid = try .init(vk_ctx, &self.single_time);
    errdefer self.pyramid.deinit();

    self.shadow = try .init(vk_ctx, &self.memory, &self.single_time, &self.pyramid);
    errdefer self.shadow.deinit();

    const options = self.snapshotOptions(io);
    try self.shadow.recreate(options.shadow);

    self.oit = .init(vk_ctx);
    errdefer self.oit.deinit();

    self.sky = try .init(vk_ctx, &self.memory, .{ .io = io, .allocator = allocator, .single_time = &self.single_time, .selected_pack = options.selected_pack });
    errdefer self.sky.deinit();

    try self.chunk.init(io, allocator, vk_ctx, &self.memory, &self.single_time, &self.uploader, &self.scene, &self.oit, &self.shadow, &self.pyramid, options.selected_pack);
    errdefer self.chunk.deinit(io);

    try self.recreateSwapchainResourcesLocked(io);

    self.interface = .{ .userdata = @ptrCast(self), .vtable = &vtable };
}

pub fn deinit(self: *VulkanRenderer, io: std.Io) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "deinit" });
    defer zone.end();
    std.log.info("VulkanRenderer.deinit: Flushing pending uploads and waiting for device idle...", .{});

    // The drain submits on the transfer queue, so it must stop before the idle wait.
    self.chunk.stopDrain(io);
    self.chunk.flushPendingUploads(io) catch {
        @panic("VulkanRenderer.deinit: failed to flush submission batch - GPU state may be inconsistent");
    };
    {
        // deviceWaitIdle must exclude both submit paths. Lock order is transfer, then graphics.
        self.vk_ctx.transfer_queue_mutex.lockUncancelable(io);
        defer self.vk_ctx.transfer_queue_mutex.unlock(io);
        self.vk_ctx.queue_mutex.lockUncancelable(io);
        defer self.vk_ctx.queue_mutex.unlock(io);
        self.vk_ctx.dev.deviceWaitIdle() catch {
            @panic("VulkanRenderer.deinit: deviceWaitIdle failed - cannot safely release GPU resources");
        };

        self.vk_ctx.dev.resetCommandPool(self.vk_ctx.upload_command_pool, .{}) catch |err| std.log.err("upload command pool reset failed during deinit: {}", .{err});
        self.vk_ctx.dev.resetCommandPool(self.vk_ctx.command_pool, .{ .release_resources = true }) catch |err| std.log.err("command pool reset failed during deinit: {}", .{err});
        // The UI command pool stays as it is: main owns it and may be mid-recording when deinit
        // runs from a failed openGame in the UI record path. A reset faults the next drawClippedTriangles.
        self.single_time.deinit();
    }

    self.chunk.deinit(io);
    self.sky.deinit();
    self.shadow.deinit();
    self.pyramid.deinit();
    self.scene.deinit();
    self.uploader.deinit();
    self.targets.destroy(self.vk_ctx);
    self.oit.deinit();
    self.memory.deinit();
}

/// A copy of the shared options, taken under their lock.
fn snapshotOptions(self: *const VulkanRenderer, io: std.Io) Renderer.RenderOptions {
    self.render_options_lock.lockSharedUncancelable(io);
    defer self.render_options_lock.unlockShared(io);
    return self.render_options.*;
}

fn recreateSwapchainResourcesLocked(self: *VulkanRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recreateSwapchainResourcesLocked" });
    defer zone.end();
    const options = self.snapshotOptions(io);

    try self.vk_ctx.waitSubmittedFrames();
    try self.vk_ctx.dev.resetCommandPool(self.vk_ctx.command_pool, .{});

    const old_swapchain = self.vk_ctx.swapchain;
    try self.vk_ctx.createSwapchainLocked(io, options.present_mode);

    if (self.vk_ctx.swapchain == old_swapchain and self.targets.color.image != .null_handle) return;
    // createSwapchainLocked cleared the request, so a failure below must restore it, or the
    // next frame draws into destroyed targets instead of retrying.
    errdefer self.vk_ctx.swapchain_needs_recreate = true;

    self.targets.destroy(self.vk_ctx);

    const msaa_samples = try self.createRenderTargets(options.anti_aliasing);
    try self.chunk.createPipelines(self.targets.depth_format, msaa_samples);
    try self.sky.createPipelines(msaa_samples);
}

/// Creates the scene targets and returns the sample count the scene pipelines draw with.
fn createRenderTargets(self: *VulkanRenderer, anti_aliasing: Renderer.AntiAliasing) !vk.SampleCountFlags {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "createRenderTargets" });
    defer zone.end();
    const targets = &self.targets;
    const extent = self.vk_ctx.swapchain_extent;
    errdefer targets.destroy(self.vk_ctx);

    // Nothing uses stencil, so a depth-only format comes first: less bandwidth, and float depth suits reversed-Z.
    const depth_formats: [3]vk.Format = .{ .d32_sfloat, .d32_sfloat_s8_uint, .d24_unorm_s8_uint };
    targets.depth_format = for (depth_formats) |format| {
        // The transparent pass samples the depth, so the format needs both features.
        const features = self.vk_ctx.instance.getPhysicalDeviceFormatProperties(self.vk_ctx.pdev, format).optimal_tiling_features;
        if (features.depth_stencil_attachment and features.sampled_image) break format;
    } else return error.DepthFormatNotSupported;

    // Halve the desired count until the device supports it, so overshooting the device max
    // lands on it. Sample count 2^N is flag bit 2^N, so the supported test is a plain bitmask.
    const counts = try self.msaaSampleCounts();
    var sample_count: u32 = switch (anti_aliasing) {
        .none => 1,
        .msaa2x => 2,
        .msaa4x => 4,
        .msaa8x => 8,
    };
    while (sample_count > 1 and (counts & sample_count) == 0) sample_count /= 2;
    const msaa_samples = core.sampleCountToFlags(sample_count);

    targets.color = try core.createImageWithMemory(self.vk_ctx, extent, self.vk_ctx.swapchain_format, .{ .color_attachment = true, .sampled = true }, .{ .color = true }, .{ .@"1" = true });
    targets.depth = try core.createImageWithMemory(self.vk_ctx, extent, targets.depth_format, .{ .depth_stencil_attachment = true, .sampled = true }, targets.depthAspectMask(), .{ .@"1" = true });
    targets.depth_sampled_view = try self.vk_ctx.dev.createImageView(&core.imageViewCreateInfo(targets.depth.image, targets.depth_format, .{ .depth = true }), &self.vk_ctx.vkalloc);

    if (sample_count > 1) {
        // Set before the depth target so the errdefer destroys the color target if it fails.
        targets.msaa = .{
            .color = try core.createImageWithMemory(self.vk_ctx, extent, self.vk_ctx.swapchain_format, .{ .color_attachment = true }, .{ .color = true }, msaa_samples),
            .depth = .{},
            .depth_resolve_mode = self.getDepthResolveMode(),
        };
        targets.msaa.?.depth = try core.createImageWithMemory(self.vk_ctx, extent, targets.depth_format, .{ .depth_stencil_attachment = true }, targets.depthAspectMask(), msaa_samples);
        std.log.info("VulkanRenderer: MSAA enabled {d}x (samples={any}) depth_resolve={any}", .{ sample_count, msaa_samples, targets.msaa.?.depth_resolve_mode });
    } else {
        std.log.info("VulkanRenderer: MSAA disabled", .{});
    }

    try self.pyramid.recreate(extent);

    try self.oit.recreate();

    std.log.info("VulkanRenderer.createRenderTargets: SUCCESS - Created render targets: color {any}, depth {any}, msaa {any}, accum {any}, reveal {any}\n", .{ targets.color.image, targets.depth.image, targets.msaa, self.oit.accum.image, self.oit.reveal.image });
    return msaa_samples;
}

/// The sample counts the framebuffer limits and both MSAA image formats support, as a bitmask:
/// the formats can each be lower than the color limit alone.
fn msaaSampleCounts(self: *const VulkanRenderer) !u32 {
    const instance = self.vk_ctx.instance;
    const pdev = self.vk_ctx.pdev;
    const limits = self.vk_ctx.props.limits;
    var counts = limits.framebuffer_color_sample_counts.toInt() & limits.framebuffer_depth_sample_counts.toInt();
    if (self.targets.depthAspectMask().stencil) counts &= limits.framebuffer_stencil_sample_counts.toInt();
    const color = try instance.getPhysicalDeviceImageFormatProperties(pdev, self.vk_ctx.swapchain_format, .@"2d", .optimal, .{ .color_attachment = true }, .{});
    const depth = try instance.getPhysicalDeviceImageFormatProperties(pdev, self.targets.depth_format, .@"2d", .optimal, .{ .depth_stencil_attachment = true }, .{});
    return counts & color.sample_counts.toInt() & depth.sample_counts.toInt();
}

fn getDepthResolveMode(self: *const VulkanRenderer) vk.ResolveModeFlags {
    // The driver fills this output struct. Set only the header fields before the query.
    var depth_resolve_props: vk.PhysicalDeviceDepthStencilResolveProperties = undefined;
    depth_resolve_props.s_type = .physical_device_depth_stencil_resolve_properties;
    depth_resolve_props.p_next = null;
    var props2: vk.PhysicalDeviceProperties2 = .{ .properties = undefined, .p_next = @ptrCast(&depth_resolve_props) };
    self.vk_ctx.instance.getPhysicalDeviceProperties2(self.vk_ctx.pdev, &props2);
    const modes = depth_resolve_props.supported_depth_resolve_modes;
    // Prefer a min resolve: the other modes can sit nearer than the closest sample.
    return if (modes.min) .{ .min = true } else if (modes.average) .{ .average = true } else .{ .sample_zero = true };
}

fn draw(self: *VulkanRenderer, io: std.Io, frame_ctx: FrameDrawContext, scene: Renderer.DrawScene, view_pos: @Vector(3, f64), view_front: @Vector(3, f32)) !void {
    const zone = tracy.Zone.begin(.{ .src = @src() });
    defer zone.end();

    const current_frame = frame_ctx.frame_index;
    const dev = self.vk_ctx.dev;

    // The drain runs on a background task: publish before starting the next pass, or a pass
    // first holds `retire_mutex` while the publish waits for it.
    self.chunk.publishPending(io);
    try self.chunk.restartDrain(io);
    const medium = water.eyeMedium(&scene.camera_column, view_pos[1], self.chunk.block_materials.hostMaterials());
    // This frame's camera-relative positions start at `eye.position`, which the GPU reproduces exactly.
    const eye = self.chunk.rebase(io, view_pos);

    const extent = self.vk_ctx.swapchain_extent;

    const options = self.snapshotOptions(io);
    const aspect = @as(f32, @floatFromInt(extent.width)) / @as(f32, @floatFromInt(extent.height));
    const fov = std.math.degreesToRadians(options.fov);
    const projview = core.computeViewProjection(view_front, aspect, fov);

    // No-op when unchanged. Must run before any command buffer records.
    var shadow_config = options.shadow;
    shadow_config.lowest_shadow_level = @min(shadow_config.lowest_shadow_level, scene.standard_level);
    try self.shadow.recreate(shadow_config);

    // Off-screen objects take no voxelize work, pool space, or scene slots: `prepareVoxelObjects`
    // culls first. `beginFrame` waited on this slot, so its voxel demand readback is complete.
    try self.chunk.prepareVoxelObjects(scene.voxel_objects, projview, eye.position, current_frame);
    // `prepareVoxelObjects` and `publishPending` add to the batch total checked here.
    try self.scene.ensureBatchCapacity();

    try dev.resetCommandBuffer(frame_ctx.cmd_buffer, .{});
    try dev.beginCommandBuffer(frame_ctx.cmd_buffer, &.{ .flags = .{ .one_time_submit = true }, .p_inheritance_info = null });
    errdefer dev.endCommandBuffer(frame_ctx.cmd_buffer) catch |err| std.log.err("VulkanRenderer: endCommandBuffer during unwind failed: {any}", .{err});
    self.vk_ctx.gpu_profiler.resetFrame(frame_ctx.cmd_buffer, current_frame);

    const frame_start_ns: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);

    const sun_dir = SkyRenderer.computeSunDirection(io, options.day_length_sec);
    const sky_params = SkyRenderer.assembleParams(options.sky, sun_dir, view_front, aspect, fov);

    self.shadow.prepareFrame(current_frame, eye, sky_params.shadowLight(), options.occlusion_culling);

    self.readCullStats(current_frame);

    const time_s = @as(f64, @floatFromInt(std.Io.Timestamp.now(io, .awake).nanoseconds)) / std.time.ns_per_s;
    // The Clouds page owns the cloud material's density; the frame reset sends it to the shaders.
    self.chunk.block_materials.setDensity(.cloud, @max(options.clouds.density, 0));
    const cloud_material = BlockMaterials.materialIndex(.cloud);
    var cloud_params = clouds.params(options.clouds, .{
        .time_s = time_s,
        .eye_block = eye.wholePosition(),
        .material_index = cloud_material,
        .material = self.chunk.block_materials.hostMaterials()[cloud_material],
    });
    try self.chunk.ensureCloudCapacity(&cloud_params);
    const pass_ctx: ChunkRenderer.PassContext = .{
        .io = io,
        .cmd_buffer = frame_ctx.cmd_buffer,
        .frame_idx = current_frame,
        .extent = extent,
        .eye = eye,
        .projview = projview,
        // `computeSunDirection` returns a unit vector, so xyz needs no normalization and w carries the day factor.
        .sun = .{ sun_dir[0], sun_dir[1], sun_dir[2], Renderer.Csm.sunDayFromSunDir(sun_dir) },
        .inside_transparent = options.inside_transparent,
        .occlusion_culling = options.occlusion_culling,
        .debug_overlay = scene.debug_overlay,
        .sky_params = self.sky.paramsAddress(current_frame),
        .water = water.params(options.wind, .{
            .time_s = time_s,
            .eye = eye,
            .medium = medium,
        }),
        .grass = grassParams(options.grass, self.chunk.block_materials.hostMaterials()),
        .clouds = cloud_params,
        .output_image = frame_ctx.output_image,
        .output_view = frame_ctx.output_view,
        .targets = &self.targets,
        .face = self.uploader.faceBinding(),
    };
    self.sky.record(frame_ctx.cmd_buffer, current_frame, extent, &self.targets, sky_params);

    self.chunk.recordPasses(&pass_ctx);
    frame_ctx.swapchain_image_layout.* = .present_src_khr;

    self.publishFrameStats(io, view_pos, view_front, frame_start_ns);

    try dev.endCommandBuffer(frame_ctx.cmd_buffer);
}

/// The grass shaders' inputs from the saved options and the loaded block `materials`, with every value in the range the
/// shaders expect.
fn grassParams(options: Renderer.GrassOptions, materials: []const BlockMaterial) gpu.GrassParams {
    if (!options.enabled) return .{};
    // @max turns a NaN from a hand-edited config into 0; height and sway have no upper limit.
    const height = @max(options.height, 0);
    var tallest: f32 = 0;
    for (materials) |material| tallest = @max(tallest, material.grass_height);
    const radius = @max(options.radius, 0);
    const sway_radius = @max(options.sway_radius, 0);
    const wind = windGrid(sway_radius);
    const Options = Renderer.GrassOptions;
    const shift = std.math.clamp(options.subdivisions, Options.min_subdivisions, Options.max_subdivisions);
    return .{
        .shift = shift,
        // The farthest level is never finer than the nearest, and the levels fit grass.task's 4-bit level.
        .end_shift = std.math.clamp(options.end_subdivisions, shift - (Options.max_levels - 1), shift),
        .height = height,
        .max_height = tallest * height,
        .radius = radius,
        .sway = @max(@abs(options.sway), 0),
        .sway_radius = sway_radius,
        .wind_size = wind.size,
        .wind_shift = wind.shift,
        .block_sway_radius = @max(options.block_sway_radius, 0),
        .density = @max(options.density, 0),
        .turn_frequency = 1 / @max(@abs(options.direction_size), min_wind_size),
        .turn_speed = @max(@abs(options.direction_speed), 0),
        .gust_frequency = 1 / @max(@abs(options.gust_size), min_wind_size),
        .gust_speed = @max(@abs(options.gust_speed), 0),
        .gust_strength = std.math.clamp(options.gust_strength, 0, 1),
        .octaves = std.math.clamp(options.wind_octaves, 1, Options.max_octaves),
        // The log split divides by it, and the nearest level must end inside the last.
        .lod_near_radius = std.math.clamp(options.lod_near_radius, min_lod_near_radius, @max(radius, min_lod_near_radius)),
        .lod_lambda = std.math.clamp(options.lod_lambda, 0, 1),
        .underwater_wind = std.math.clamp(options.underwater_wind, 0, 1),
        .side_grass = @intFromBool(options.side_grass),
        .side_droop = std.math.clamp(options.side_droop, 0, 1),
    };
}

/// The smallest wind feature, in blocks: below a block, every block leans independently.
const min_wind_size: f32 = 1;

/// The finest grass wind grid that covers `sway_radius` blocks on every side of the camera within
/// `gpu.grass_wind_max_cells` cells per side. Past a 253-block radius the cells stay a block wide, and blades past the
/// grid read its edge.
fn windGrid(sway_radius: f32) struct { size: u32, shift: u32 } {
    const wind_grid_margin: f32 = 2;
    var shift: u32 = gpu.grass_wind_max_shift;
    while (true) : (shift -= 1) {
        // Both sides of the camera, plus wind_grid_margin, since the grid centers on the camera's whole block and a
        // blade's root lies up to half a block from its block's center, and one cell at each edge for the bilinear read.
        const cells = 2 * @ceil(std.math.ldexp(sway_radius + wind_grid_margin, @intCast(shift))) + 2;
        if (cells <= gpu.grass_wind_max_cells or shift == 0)
            return .{ .size = @intFromFloat(@min(cells, gpu.grass_wind_max_cells)), .shift = shift };
    }
}
/// The nearest grass level's smallest radius, in blocks.
const min_lod_near_radius: f32 = 0.5;

/// Copies the last completed frame's GPU counters into the debug stats. Call it after this
/// frame's `shadow.prepareFrame` so the shadow-tile counts are this frame's schedule.
fn readCullStats(self: *VulkanRenderer, current_frame: u32) void {
    // `beginFrame` waited on this slot's previous submission, so its readback is complete.
    // The other slot's frame may still be in flight, so reading it here would race its copy.
    const cull = self.scene.readStats(current_frame);
    const early = @backingInt(gpu.Phase.early);
    const late = @backingInt(gpu.Phase.late);
    const transparent = @backingInt(gpu.Phase.transparent);
    self.frame_stats = .{
        .opaque_meshlets = cull.main_meshlets[early] + cull.main_meshlets[late],
        .opaque_late_meshlets = cull.main_meshlets[late],
        .transparent_meshlets = cull.main_meshlets[transparent],
        .occluded_instances = cull.occluded_instances,
        .occluded_meshlets = cull.occluded_meshlets,
        .frustum_culled = cull.frustum_culled,
        .opaque_faces = cull.main_faces[early] + cull.main_faces[late],
        .transparent_faces = cull.main_faces[transparent],
        .shadow_faces = cull.shadow_faces,
        .batch_overflow = cull.batch_overflow,
        .shadow_tiles = @intCast(self.shadow.frameTiles().len),
        .shadow_valid_tiles = self.shadow.validTileCount(),
    };
}

fn publishFrameStats(self: *VulkanRenderer, io: std.Io, view_pos: @Vector(3, f64), view_front: @Vector(3, f32), frame_start_ns: u64) void {
    const frame_end_ns: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);

    if (frame_end_ns -| self.last_stat_log_ns < std.time.ns_per_s) return;
    self.last_stat_log_ns = frame_end_ns;
    // The log takes the frame context as a snapshot, so gather it at the log cadence.
    // Only the log reads the mesh count, so take the map shard locks once a second.
    self.frame_stats.log(
        self.vk_ctx.frame_number.load(.acquire) + 1,
        view_pos,
        view_front,
        frame_end_ns -| frame_start_ns,
        @intCast(self.chunk.meshes.count(io)),
    );
}

fn vtableAddChunk(user_data: *Renderer.Implementation, io: std.Io, chunk_pos: ChunkPos, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) (std.Io.Cancelable || error{AddChunkFailed})!void {
    const self = rendererFrom(user_data);
    self.chunk.addChunk(io, chunk_pos, encoding, neighbor_faces) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.AddChunkFailed,
    };
}

fn vtableRemoveChunk(user_data: *Renderer.Implementation, io: std.Io, chunk_pos: ChunkPos) (std.Io.Cancelable || error{RemoveChunkFailed})!void {
    const self = rendererFrom(user_data);
    self.chunk.removeChunk(io, chunk_pos) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.RemoveChunkFailed,
    };
}

fn vtableHasMesh(user_data: *Renderer.Implementation, io: std.Io, chunk_pos: ChunkPos) bool {
    return rendererFrom(user_data).chunk.hasMesh(io, chunk_pos);
}

fn vtableDraw(user_data: *Renderer.Implementation, io: std.Io, frame_ctx: FrameDrawContext, scene: Renderer.DrawScene, view_pos: @Vector(3, f64), view_front: @Vector(3, f32)) (std.Io.Cancelable || error{DrawFailed})!void {
    const self = rendererFrom(user_data);
    self.draw(io, frame_ctx, scene, view_pos, view_front) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.DrawFailed,
    };
}

fn vtableRecreateSwapchain(user_data: *Renderer.Implementation, io: std.Io) !void {
    try rendererFrom(user_data).recreateSwapchainResourcesLocked(io);
}

test {
    std.testing.refAllDecls(@This());
}

/// Recovers the renderer from the interface's opaque user data.
fn rendererFrom(user_data: *Renderer.Implementation) *VulkanRenderer {
    return @ptrCast(@alignCast(user_data));
}
