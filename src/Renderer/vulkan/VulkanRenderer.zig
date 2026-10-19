const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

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
    frame_number: u64 = 0,
    total_meshes: u32 = 0,
    /// Meshlets drawn by the early and late opaque passes.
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
    player_pos: @Vector(3, f64) = .{ 0, 0, 0 },
    camera_front: @Vector(3, f32) = .{ 0, 0, 1 },
    elapsed_ns: u64 = 0,

    pub fn log(self: *const FrameDebugStats) void {
        std.log.info("Frame {d}: pos=({d:.1}, {d:.1}, {d:.1}) front=({d:.3}, {d:.3}, {d:.3}) time={d:.2}ms", .{
            self.frame_number,
            self.player_pos[0],
            self.player_pos[1],
            self.player_pos[2],
            self.camera_front[0],
            self.camera_front[1],
            self.camera_front[2],
            @as(f64, @floatFromInt(self.elapsed_ns)) / 1_000_000.0,
        });
        std.log.info("Meshes: {d} total, meshlets drawn: {d} opaque ({d} late), {d} transparent; occluded: {d} instances, {d} meshlets; frustum culled: {d}", .{ self.total_meshes, self.opaque_meshlets, self.opaque_late_meshlets, self.transparent_meshlets, self.occluded_instances, self.occluded_meshlets, self.frustum_culled });
        std.log.info("Faces drawn - opaque: {d}  transparent: {d}  shadow: {d}", .{ self.opaque_faces, self.transparent_faces, self.shadow_faces });
        std.log.info("Shadow tiles: {d} drawn, {d} valid", .{ self.shadow_tiles, self.shadow_valid_tiles });
        if (self.batch_overflow > 0) std.log.warn("Batch lists overflowed {d} times; some meshlets were not drawn", .{self.batch_overflow});
    }
};

pub const VulkanRenderer = @This();

vk_ctx: *VulkanContext,
dev: DeviceProxy,

render_color: core.RenderTarget = .{},
render_depth: core.RenderTarget = .{},
render_depth_sampled_view: vk.ImageView = .null_handle,
msaa_color: core.RenderTarget = .{},
msaa_depth: core.RenderTarget = .{},
msaa_sample_count: u32 = 1,
depth_resolve_mode: vk.ResolveModeFlags = .{},
depth_format: vk.Format = .undefined,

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

/// Detects the first frame after init or swapchain recreation, whose render targets still
/// hold their initial layout. A reset elsewhere would use the wrong old layout.
frame_sequence: u64 = 0,

pub fn init(self: *VulkanRenderer, io: std.Io, allocator: std.mem.Allocator, vk_ctx: *VulkanContext, render_options: *const Renderer.RenderOptions, render_options_lock: *std.Io.RwLock) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "init" });
    defer zone.end();
    std.log.info("VulkanRenderer.init: Starting renderer-specific Vulkan initialization...", .{});

    self.* = .{
        .vk_ctx = vk_ctx,
        .dev = vk_ctx.dev,
        .render_options = render_options,
        .render_options_lock = render_options_lock,
        .interface = undefined,
    };

    try self.memory.init(io, allocator, vk_ctx);
    errdefer self.memory.deinit();

    self.single_time = try .init(vk_ctx, io);
    errdefer self.single_time.deinit();

    self.uploader = try gpu.MeshUploader.init(allocator, vk_ctx, &self.memory, &self.single_time, initial_face_buffer_bytes, meshlet.max_mesh_words * @sizeOf(u32) * max_staged_meshes);
    errdefer self.uploader.deinit();

    try self.scene.init(allocator, vk_ctx, &self.memory, initial_scene_instances, initial_batch_capacity);
    errdefer self.scene.deinit();

    self.pyramid = try DepthPyramid.init(allocator, vk_ctx, &self.single_time);
    errdefer self.pyramid.deinit();

    self.shadow = try ShadowRenderer.init(vk_ctx, &self.memory, &self.single_time, &self.pyramid);
    errdefer self.shadow.deinit();

    self.render_options_lock.lockSharedUncancelable(io);
    const initial_shadow_config = self.render_options.shadow;
    self.render_options_lock.unlockShared(io);
    try self.shadow.recreate(io, initial_shadow_config);

    self.oit = try OitCompositor.init(vk_ctx);
    errdefer self.oit.deinit();

    self.sky = try SkyRenderer.init(allocator, vk_ctx, &self.memory);
    errdefer self.sky.deinit();

    try self.chunk.init(io, allocator, vk_ctx, &self.memory, &self.single_time, &self.uploader, &self.scene, &self.oit, &self.shadow, &self.pyramid, render_options, render_options_lock);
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
        // deviceWaitIdle must exclude both submit paths; lock order is transfer then graphics.
        self.vk_ctx.transfer_queue_mutex.lockUncancelable(io);
        defer self.vk_ctx.transfer_queue_mutex.unlock(io);
        self.vk_ctx.queue_mutex.lockUncancelable(io);
        defer self.vk_ctx.queue_mutex.unlock(io);
        self.dev.deviceWaitIdle() catch {
            @panic("VulkanRenderer.deinit: deviceWaitIdle failed - cannot safely release GPU resources");
        };

        self.dev.resetCommandPool(self.vk_ctx.upload_command_pool, .{}) catch |err| std.log.err("upload command pool reset failed during deinit: {}", .{err});
        self.dev.resetCommandPool(self.vk_ctx.command_pool, .{ .release_resources = true }) catch |err| std.log.err("command pool reset failed during deinit: {}", .{err});
        // Main owns the UI command pool and may be mid-recording when deinit runs from a
        // failed openGame in the UI record path. Resetting it faults the next drawClippedTriangles.
        self.single_time.deinit();
    }

    self.chunk.deinit(io);
    self.sky.deinit();
    self.shadow.deinit();
    self.pyramid.deinit();
    self.scene.deinit();
    self.uploader.deinit();
    self.destroyRendererSwapchainResources();
    self.oit.deinit();
    self.memory.deinit();
}

fn recreateSwapchainResourcesLocked(self: *VulkanRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recreateSwapchainResourcesLocked" });
    defer zone.end();
    self.render_options_lock.lockSharedUncancelable(io);
    const present_mode = self.render_options.present_mode;
    const anti_aliasing = self.render_options.anti_aliasing;
    self.render_options_lock.unlockShared(io);

    try self.vk_ctx.waitSubmittedFrames();
    try self.dev.resetCommandPool(self.vk_ctx.command_pool, .{});

    const old_swapchain = self.vk_ctx.swapchain;
    try self.vk_ctx.createSwapchainLocked(io, present_mode);

    if (self.vk_ctx.swapchain == old_swapchain and self.render_color.image != .null_handle) return;
    // createSwapchainLocked cleared the request, so a failure below must restore it, or the
    // next frame draws into destroyed targets instead of retrying.
    errdefer self.vk_ctx.swapchain_needs_recreate = true;

    self.destroyRendererSwapchainResources();

    try self.createRenderTargets(io, self.vk_ctx.swapchain_extent, anti_aliasing);

    const msaa_samples = core.sampleCountToFlags(self.msaa_sample_count);
    try self.chunk.createPipelines(self.depth_format, msaa_samples);
    try self.sky.createPipelines(self.depth_format, msaa_samples);
}

fn destroyRendererSwapchainResources(self: *VulkanRenderer) void {
    core.destroyRenderTarget(self.vk_ctx, &self.render_color);
    core.destroyRenderTarget(self.vk_ctx, &self.render_depth);
    core.destroyIfValid(self.dev, &self.render_depth_sampled_view, &self.vk_ctx.vkalloc);
    core.destroyRenderTarget(self.vk_ctx, &self.msaa_color);
    core.destroyRenderTarget(self.vk_ctx, &self.msaa_depth);
}

fn createRenderTargets(self: *VulkanRenderer, io: std.Io, extent: vk.Extent2D, anti_aliasing: Renderer.AntiAliasing) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "createRenderTargets" });
    defer zone.end();
    errdefer self.destroyRendererSwapchainResources();

    const depth_formats: [3]vk.Format = .{ .d32_sfloat_s8_uint, .d24_unorm_s8_uint, .d32_sfloat };
    self.depth_format = for (depth_formats) |format| {
        // The transparent pass samples the depth, so the format needs both features.
        const features = self.vk_ctx.instance.getPhysicalDeviceFormatProperties(self.vk_ctx.pdev, format).optimal_tiling_features;
        if (features.depth_stencil_attachment and features.sampled_image) break format;
    } else return error.DepthFormatNotSupported;

    // Halve the desired count until the device supports it, so overshooting the device max
    // lands on it. Sample count 2^N is flag bit 2^N, so the supported test is a plain bitmask.
    const counts = try self.msaaSampleCounts();
    self.msaa_sample_count = switch (anti_aliasing) {
        .none => 1,
        .msaa2x => 2,
        .msaa4x => 4,
        .msaa8x => 8,
    };
    while (self.msaa_sample_count > 1 and (counts & self.msaa_sample_count) == 0) self.msaa_sample_count /= 2;

    self.render_color = try core.createImageWithMemory(self.vk_ctx, extent, self.vk_ctx.swapchain_format, .{ .color_attachment = true, .sampled = true }, .{ .color = true }, .{ .@"1" = true });

    self.render_depth = try core.createImageWithMemory(self.vk_ctx, extent, self.depth_format, .{ .depth_stencil_attachment = true, .sampled = true }, self.depthAspectMask(), .{ .@"1" = true });
    self.render_depth_sampled_view = try self.dev.createImageView(&core.imageViewCreateInfo(self.render_depth.image, self.depth_format, .{ .depth = true }), &self.vk_ctx.vkalloc);

    if (self.msaa_sample_count > 1) {
        const msaa_samples = core.sampleCountToFlags(self.msaa_sample_count);
        self.msaa_color = try core.createImageWithMemory(self.vk_ctx, extent, self.vk_ctx.swapchain_format, .{ .color_attachment = true }, .{ .color = true }, msaa_samples);
        self.msaa_depth = try core.createImageWithMemory(self.vk_ctx, extent, self.depth_format, .{ .depth_stencil_attachment = true }, self.depthAspectMask(), msaa_samples);
        self.depth_resolve_mode = self.getDepthResolveMode();
        std.log.info("VulkanRenderer: MSAA enabled {d}x (samples={any}) depth_resolve={any}", .{ self.msaa_sample_count, msaa_samples, self.depth_resolve_mode });
    } else {
        self.msaa_color = .{};
        self.msaa_depth = .{};
        self.depth_resolve_mode = .{};
        std.log.info("VulkanRenderer: MSAA disabled", .{});
    }

    try self.pyramid.recreate(io, extent);

    try self.oit.recreate(extent, self.render_color.view);

    std.log.info("VulkanRenderer.createRenderTargets: SUCCESS - Created render targets: color {any}, depth {any}, msaa {any}, accum {any}, reveal {any}\n", .{ self.render_color.image, self.render_depth.image, self.msaa_color.image, self.oit.accum.image, self.oit.reveal.image });
    self.frame_sequence = 0;
}

/// The sample counts both MSAA targets support, as a bitmask: the framebuffer limits and
/// the image formats can each be lower than the color limit alone.
fn msaaSampleCounts(self: *const VulkanRenderer) !u32 {
    const instance = self.vk_ctx.instance;
    const pdev = self.vk_ctx.pdev;
    const limits = instance.getPhysicalDeviceProperties(pdev).limits;
    var counts = limits.framebuffer_color_sample_counts.toInt() & limits.framebuffer_depth_sample_counts.toInt();
    if (self.depthAspectMask().stencil) counts &= limits.framebuffer_stencil_sample_counts.toInt();
    const color = try instance.getPhysicalDeviceImageFormatProperties(pdev, self.vk_ctx.swapchain_format, .@"2d", .optimal, .{ .color_attachment = true }, .{});
    const depth = try instance.getPhysicalDeviceImageFormatProperties(pdev, self.depth_format, .@"2d", .optimal, .{ .depth_stencil_attachment = true }, .{});
    return counts & color.sample_counts.toInt() & depth.sample_counts.toInt();
}

fn depthAspectMask(self: *const VulkanRenderer) vk.ImageAspectFlags {
    return if (self.depth_format == .d32_sfloat_s8_uint or self.depth_format == .d24_unorm_s8_uint)
        .{ .depth = true, .stencil = true }
    else
        .{ .depth = true };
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

fn draw(self: *VulkanRenderer, io: std.Io, target: Renderer.DrawTarget, frame_ctx: FrameDrawContext, view_pos: @Vector(3, f64), view_front: @Vector(3, f32)) !void {
    const zone = tracy.Zone.begin(.{ .src = @src() });
    defer zone.end();

    const current_frame = frame_ctx.frame_index;

    // The drain runs on a background task. The frame publishes the recorded scene effects
    // now that beginFrame proves the GPU idle, then starts the next pass. A pass started
    // first would hold `retire_mutex` while the publish waits for it.
    self.chunk.publishPending(io);
    try self.chunk.restartDrain(io);

    const extent: vk.Extent2D = .{ .width = target.width, .height = target.height };

    self.render_options_lock.lockSharedUncancelable(io);
    const aspect = @as(f32, @floatFromInt(target.width)) / @as(f32, @floatFromInt(target.height));
    const fov = std.math.degreesToRadians(self.render_options.fov);
    const day_length_sec = self.render_options.day_length_sec;
    const inside_transparent = self.render_options.inside_transparent;
    const occlusion_culling = self.render_options.occlusion_culling;
    const sky_config = self.render_options.sky;
    const shadow_config = self.render_options.shadow;
    self.render_options_lock.unlockShared(io);
    const projview = core.computeViewProjection(view_front, aspect, fov);

    // No-op when unchanged. Must run before any command buffer records.
    self.shadow.recreate(io, shadow_config) catch |err| {
        std.log.err("VulkanRenderer: shadow recreate failed: {any}", .{err});
    };

    try self.scene.ensureBatchCapacity();

    try self.dev.resetCommandBuffer(frame_ctx.cmd_buffer, .{});
    try self.dev.beginCommandBuffer(frame_ctx.cmd_buffer, &.{ .flags = .{ .one_time_submit = true }, .p_inheritance_info = null });
    errdefer self.dev.endCommandBuffer(frame_ctx.cmd_buffer) catch |err| std.log.err("VulkanRenderer: endCommandBuffer during unwind failed: {any}", .{err});
    self.vk_ctx.gpu_profiler.resetFrame(frame_ctx.cmd_buffer, current_frame);

    const depth_aspect_mask = self.depthAspectMask();
    const frame_start_ns: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);

    const sky_params = SkyRenderer.assembleParams(io, sky_config, view_front, aspect, fov, day_length_sec);
    const sun_dir: @Vector(3, f32) = sky_params.sun_dir[0..3].*;

    self.shadow.prepareFrame(current_frame, shadow_config, view_pos, sun_dir);

    self.readCullStats(current_frame);

    const msaa_enabled = self.msaa_sample_count > 1 and self.msaa_color.image != .null_handle;
    // Only a min resolve is conservative for the Hi-Z MIN-reduce: average and sample-zero
    // resolves can sit nearer than the closest sample. Single-sample depth is exact.
    const depth_resolve_conservative = !msaa_enabled or self.depth_resolve_mode.min;
    const msaa_color_image: ?vk.Image = if (msaa_enabled) self.msaa_color.image else null;
    const msaa_color_view: ?vk.ImageView = if (msaa_enabled) self.msaa_color.view else null;
    const color_resolve_view: ?vk.ImageView = if (msaa_enabled) self.render_color.view else null;
    const msaa_depth_image: ?vk.Image = if (msaa_enabled) self.msaa_depth.image else null;
    const msaa_depth_view: ?vk.ImageView = if (msaa_enabled) self.msaa_depth.view else null;
    const depth_resolve_view: ?vk.ImageView = if (msaa_enabled) self.render_depth.view else null;
    const pass_ctx: ChunkRenderer.PassContext = .{
        .cmd_buffer = frame_ctx.cmd_buffer,
        .frame_idx = current_frame,
        .extent = extent,
        .view_pos = view_pos,
        .projview = projview,
        .sun_dir = sun_dir,
        .inside_transparent = inside_transparent,
        .occlusion_culling = occlusion_culling,
        .swapchain_old_layout = frame_ctx.swapchain_image_layout.*,
        .output_image = frame_ctx.output_image,
        .output_view = frame_ctx.output_view,
        .color_image = self.render_color.image,
        .color_view = self.render_color.view,
        .depth_image = self.render_depth.image,
        .depth_view = self.render_depth.view,
        .depth_sampled_view = self.render_depth_sampled_view,
        .depth_aspect_mask = depth_aspect_mask,
        .frame_sequence = self.frame_sequence,
        .face = self.uploader.faceBinding(),
        .msaa_color_view = msaa_color_view,
        .color_resolve_view = color_resolve_view,
        .msaa_depth_view = msaa_depth_view,
        .depth_resolve_view = depth_resolve_view,
        .depth_resolve_mode = self.depth_resolve_mode,
        .depth_resolve_conservative = depth_resolve_conservative,
        .msaa_sample_count = self.msaa_sample_count,
    };
    self.sky.uploadParams(current_frame, &sky_params);
    self.sky.record(&.{
        .cmd_buffer = frame_ctx.cmd_buffer,
        .frame_idx = current_frame,
        .extent = extent,
        .color_image = self.render_color.image,
        .color_view = self.render_color.view,
        .depth_image = self.render_depth.image,
        .depth_view = self.render_depth.view,
        .depth_aspect_mask = depth_aspect_mask,
        .frame_sequence = self.frame_sequence,
        .msaa_color_image = msaa_color_image,
        .msaa_color_view = msaa_color_view,
        .color_resolve_view = color_resolve_view,
        .msaa_depth_image = msaa_depth_image,
        .msaa_depth_view = msaa_depth_view,
        .depth_resolve_view = depth_resolve_view,
        .depth_resolve_mode = self.depth_resolve_mode,
        .msaa_sample_count = self.msaa_sample_count,
    });

    self.chunk.recordPasses(&pass_ctx);
    frame_ctx.swapchain_image_layout.* = .present_src_khr;

    self.publishFrameStats(io, view_pos, view_front, frame_start_ns);

    try self.dev.endCommandBuffer(frame_ctx.cmd_buffer);
    self.frame_sequence +%= 1;
}

/// Copies the last completed frame's GPU counters into the debug stats. Call it after this
/// frame's `shadow.prepareFrame` so the shadow-tile counts are this frame's schedule.
fn readCullStats(self: *VulkanRenderer, current_frame: u32) void {
    // `beginFrame` waited on this slot's previous submission, so its readback is complete.
    // The other slot's frame may still be in flight, so reading it here would race its copy.
    const stats = self.scene.readStats(current_frame);
    const early = @backingInt(gpu.Phase.early);
    const late = @backingInt(gpu.Phase.late);
    const transparent = @backingInt(gpu.Phase.transparent);
    self.frame_stats.opaque_meshlets = stats.main_meshlets[early] + stats.main_meshlets[late];
    self.frame_stats.opaque_late_meshlets = stats.main_meshlets[late];
    self.frame_stats.transparent_meshlets = stats.main_meshlets[transparent];
    self.frame_stats.occluded_instances = stats.occluded_instances;
    self.frame_stats.occluded_meshlets = stats.occluded_meshlets;
    self.frame_stats.frustum_culled = stats.frustum_culled;
    self.frame_stats.opaque_faces = stats.main_faces[early] + stats.main_faces[late];
    self.frame_stats.transparent_faces = stats.main_faces[transparent];
    self.frame_stats.shadow_faces = stats.shadow_faces;
    self.frame_stats.batch_overflow = stats.batch_overflow;
    self.frame_stats.shadow_tiles = @intCast(self.shadow.frameTiles().len);
    self.frame_stats.shadow_valid_tiles = self.shadow.validTileCount();
}

fn publishFrameStats(self: *VulkanRenderer, io: std.Io, view_pos: @Vector(3, f64), view_front: @Vector(3, f32), frame_start_ns: u64) void {
    const frame_end_ns: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);

    if (frame_end_ns -| self.last_stat_log_ns < std.time.ns_per_s) return;
    self.last_stat_log_ns = frame_end_ns;
    // Only `log` reads these fields, so fill them at the log cadence, not every frame.
    self.frame_stats.frame_number = self.vk_ctx.frame_number.load(.acquire) + 1;
    self.frame_stats.player_pos = view_pos;
    self.frame_stats.camera_front = view_front;
    self.frame_stats.elapsed_ns = frame_end_ns -| frame_start_ns;
    // Only the log reads this count, so take the map shard locks once a second, not per frame.
    self.frame_stats.total_meshes = @intCast(self.chunk.meshes.count(io));
    self.frame_stats.log();
}

fn vtableAddChunk(user_data: *Renderer.Implementation, io: std.Io, chunk_pos: ChunkPos, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) (std.Io.Cancelable || error{AddChunkFailed})!void {
    const self: *VulkanRenderer = @ptrCast(@alignCast(user_data));
    self.chunk.addChunk(io, chunk_pos, encoding, neighbor_faces) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.AddChunkFailed,
    };
}

fn vtableRemoveChunk(user_data: *Renderer.Implementation, io: std.Io, chunk_pos: ChunkPos) (std.Io.Cancelable || error{RemoveChunkFailed})!void {
    const self: *VulkanRenderer = @ptrCast(@alignCast(user_data));
    self.chunk.removeChunk(io, chunk_pos) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.RemoveChunkFailed,
    };
}

fn vtableHasMesh(user_data: *Renderer.Implementation, io: std.Io, chunk_pos: ChunkPos) bool {
    const self: *VulkanRenderer = @ptrCast(@alignCast(user_data));
    return self.chunk.hasMesh(io, chunk_pos);
}

fn vtableDraw(user_data: *Renderer.Implementation, io: std.Io, target: Renderer.DrawTarget, frame_ctx: FrameDrawContext, view_pos: @Vector(3, f64), view_front: @Vector(3, f32)) (std.Io.Cancelable || error{DrawFailed})!void {
    const self: *VulkanRenderer = @ptrCast(@alignCast(user_data));
    self.draw(io, target, frame_ctx, view_pos, view_front) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.DrawFailed,
    };
}

fn vtableRecreateSwapchain(user_data: *Renderer.Implementation, io: std.Io) !void {
    const self: *VulkanRenderer = @ptrCast(@alignCast(user_data));
    try self.recreateSwapchainResourcesLocked(io);
}
