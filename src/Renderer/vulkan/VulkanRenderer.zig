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
    .setVoxelObjects = vtableSetVoxelObjects,
    .draw = vtableDraw,
    .recreateSwapchain = vtableRecreateSwapchain,
};

const FrameDebugStats = struct {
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
dev: DeviceProxy,

render_color: core.RenderTarget = .{},
render_depth: core.RenderTarget = .{},
render_depth_sampled_view: vk.ImageView = .null_handle,
/// Multisampled targets, or null while MSAA is off.
msaa: ?SkyRenderer.RecordContext.Msaa = null,
msaa_sample_count: u32 = 1,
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

/// Whether the render targets still hold their initial layout: no frame recorded since init or
/// swapchain recreation. A reset elsewhere would use the wrong old layout.
first_frame: bool = true,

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

    self.uploader = try .init(allocator, vk_ctx, &self.memory, &self.single_time, initial_face_buffer_bytes, meshlet.max_mesh_words * @sizeOf(u32) * max_staged_meshes);
    errdefer self.uploader.deinit();

    try self.scene.init(allocator, vk_ctx, &self.memory, initial_scene_instances, initial_batch_capacity);
    errdefer self.scene.deinit();

    self.pyramid = try .init(vk_ctx, &self.single_time);
    errdefer self.pyramid.deinit();

    self.shadow = try .init(vk_ctx, &self.memory, &self.single_time, &self.pyramid);
    errdefer self.shadow.deinit();

    self.render_options_lock.lockSharedUncancelable(io);
    const initial_shadow_config = self.render_options.shadow;
    const selected_pack = self.render_options.selected_pack;
    self.render_options_lock.unlockShared(io);
    try self.shadow.recreate(io, initial_shadow_config);

    self.oit = try .init(vk_ctx);
    errdefer self.oit.deinit();

    self.sky = try .init(allocator, vk_ctx, &self.memory);
    errdefer self.sky.deinit();

    try self.chunk.init(io, allocator, vk_ctx, &self.memory, &self.single_time, &self.uploader, &self.scene, &self.oit, &self.shadow, &self.pyramid, selected_pack);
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
        self.dev.deviceWaitIdle() catch {
            @panic("VulkanRenderer.deinit: deviceWaitIdle failed - cannot safely release GPU resources");
        };

        self.dev.resetCommandPool(self.vk_ctx.upload_command_pool, .{}) catch |err| std.log.err("upload command pool reset failed during deinit: {}", .{err});
        self.dev.resetCommandPool(self.vk_ctx.command_pool, .{ .release_resources = true }) catch |err| std.log.err("command pool reset failed during deinit: {}", .{err});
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
    try self.sky.createPipelines(msaa_samples);
}

fn destroyRendererSwapchainResources(self: *VulkanRenderer) void {
    core.destroyRenderTarget(self.vk_ctx, &self.render_color);
    core.destroyRenderTarget(self.vk_ctx, &self.render_depth);
    core.destroyIfValid(self.dev, &self.render_depth_sampled_view, &self.vk_ctx.vkalloc);
    if (self.msaa) |*msaa| {
        core.destroyRenderTarget(self.vk_ctx, &msaa.color);
        core.destroyRenderTarget(self.vk_ctx, &msaa.depth);
    }
    self.msaa = null;
}

fn createRenderTargets(self: *VulkanRenderer, io: std.Io, extent: vk.Extent2D, anti_aliasing: Renderer.AntiAliasing) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "createRenderTargets" });
    defer zone.end();
    errdefer self.destroyRendererSwapchainResources();

    // Nothing uses stencil, so a depth-only format comes first: less bandwidth, and float depth suits reversed-Z.
    const depth_formats: [3]vk.Format = .{ .d32_sfloat, .d32_sfloat_s8_uint, .d24_unorm_s8_uint };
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
        // Set before the depth target so the errdefer destroys the color target if it fails.
        self.msaa = .{
            .color = try core.createImageWithMemory(self.vk_ctx, extent, self.vk_ctx.swapchain_format, .{ .color_attachment = true }, .{ .color = true }, msaa_samples),
            .depth = .{},
            .depth_resolve_mode = self.getDepthResolveMode(),
        };
        self.msaa.?.depth = try core.createImageWithMemory(self.vk_ctx, extent, self.depth_format, .{ .depth_stencil_attachment = true }, self.depthAspectMask(), msaa_samples);
        std.log.info("VulkanRenderer: MSAA enabled {d}x (samples={any}) depth_resolve={any}", .{ self.msaa_sample_count, msaa_samples, self.msaa.?.depth_resolve_mode });
    } else {
        std.log.info("VulkanRenderer: MSAA disabled", .{});
    }

    try self.pyramid.recreate(io, extent);

    try self.oit.recreate(extent, self.render_color.view);

    std.log.info("VulkanRenderer.createRenderTargets: SUCCESS - Created render targets: color {any}, depth {any}, msaa {any}, accum {any}, reveal {any}\n", .{ self.render_color.image, self.render_depth.image, self.msaa, self.oit.accum.image, self.oit.reveal.image });
    self.first_frame = true;
}

/// The sample counts the framebuffer limits and both MSAA image formats support, as a bitmask:
/// the formats can each be lower than the color limit alone.
fn msaaSampleCounts(self: *const VulkanRenderer) !u32 {
    const instance = self.vk_ctx.instance;
    const pdev = self.vk_ctx.pdev;
    const limits = self.vk_ctx.props.limits;
    var counts = limits.framebuffer_color_sample_counts.toInt() & limits.framebuffer_depth_sample_counts.toInt();
    if (self.depthAspectMask().stencil) counts &= limits.framebuffer_stencil_sample_counts.toInt();
    const color = try instance.getPhysicalDeviceImageFormatProperties(pdev, self.vk_ctx.swapchain_format, .@"2d", .optimal, .{ .color_attachment = true }, .{});
    const depth = try instance.getPhysicalDeviceImageFormatProperties(pdev, self.depth_format, .@"2d", .optimal, .{ .depth_stencil_attachment = true }, .{});
    return counts & color.sample_counts.toInt() & depth.sample_counts.toInt();
}

fn depthAspectMask(self: *const VulkanRenderer) vk.ImageAspectFlags {
    // Every candidate format except d32_sfloat carries stencil.
    return .{ .depth = true, .stencil = self.depth_format != .d32_sfloat };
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
    // before it records the first cull, then starts the next pass. A pass started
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
    try self.shadow.recreate(io, shadow_config);

    // Culled before voxelizing, so off-screen objects take no voxelize work, pool space, or scene slots.
    try self.chunk.cullVoxelObjects(projview, view_pos);
    // `beginFrame` waited on this slot's previous submission, so its voxel demand readback is complete.
    try self.chunk.applyVoxelFeedback(current_frame);
    // `cullVoxelObjects`, `applyVoxelFeedback`, and `publishPending` add to the batch total checked here.
    try self.scene.ensureBatchCapacity();

    try self.dev.resetCommandBuffer(frame_ctx.cmd_buffer, .{});
    try self.dev.beginCommandBuffer(frame_ctx.cmd_buffer, &.{ .flags = .{ .one_time_submit = true }, .p_inheritance_info = null });
    errdefer self.dev.endCommandBuffer(frame_ctx.cmd_buffer) catch |err| std.log.err("VulkanRenderer: endCommandBuffer during unwind failed: {any}", .{err});
    self.vk_ctx.gpu_profiler.resetFrame(frame_ctx.cmd_buffer, current_frame);

    const depth_aspect_mask = self.depthAspectMask();
    const frame_start_ns: u64 = @intCast(std.Io.Timestamp.now(io, .real).nanoseconds);

    const sky_params = SkyRenderer.assembleParams(io, sky_config, view_front, aspect, fov, day_length_sec);
    const sun_dir: @Vector(3, f32) = sky_params.sun_dir[0..3].*;

    self.shadow.prepareFrame(current_frame, view_pos, sun_dir);

    self.readCullStats(current_frame);

    const pass_ctx: ChunkRenderer.PassContext = .{
        .io = io,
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
        .first_frame = self.first_frame,
        .face = self.uploader.faceBinding(),
        .msaa = if (self.msaa) |msaa| .{ .color_view = msaa.color.view, .depth_view = msaa.depth.view, .depth_resolve_mode = msaa.depth_resolve_mode } else null,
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
        .first_frame = self.first_frame,
        .msaa = self.msaa,
    });

    self.chunk.recordPasses(&pass_ctx);
    frame_ctx.swapchain_image_layout.* = .present_src_khr;

    self.publishFrameStats(io, view_pos, view_front, frame_start_ns);

    try self.dev.endCommandBuffer(frame_ctx.cmd_buffer);
    self.first_frame = false;
}

/// Copies the last completed frame's GPU counters into the debug stats. Call it after this
/// frame's `shadow.prepareFrame` so the shadow-tile counts are this frame's schedule.
fn readCullStats(self: *VulkanRenderer, current_frame: u32) void {
    // `beginFrame` waited on this slot's previous submission, so its readback is complete.
    // The other slot's frame may still be in flight, so reading it here would race its copy.
    const cull = self.scene.readStats(current_frame);
    const stats = &self.frame_stats;
    const early = @backingInt(gpu.Phase.early);
    const late = @backingInt(gpu.Phase.late);
    const transparent = @backingInt(gpu.Phase.transparent);
    stats.opaque_meshlets = cull.main_meshlets[early] + cull.main_meshlets[late];
    stats.opaque_late_meshlets = cull.main_meshlets[late];
    stats.transparent_meshlets = cull.main_meshlets[transparent];
    stats.occluded_instances = cull.occluded_instances;
    stats.occluded_meshlets = cull.occluded_meshlets;
    stats.frustum_culled = cull.frustum_culled;
    stats.opaque_faces = cull.main_faces[early] + cull.main_faces[late];
    stats.transparent_faces = cull.main_faces[transparent];
    stats.shadow_faces = cull.shadow_faces;
    stats.batch_overflow = cull.batch_overflow;
    stats.shadow_tiles = @intCast(self.shadow.frameTiles().len);
    stats.shadow_valid_tiles = self.shadow.validTileCount();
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

fn vtableSetVoxelObjects(user_data: *Renderer.Implementation, objects: []const Renderer.VoxelObject) anyerror!void {
    try rendererFrom(user_data).chunk.setVoxelObjects(objects);
}

fn vtableDraw(user_data: *Renderer.Implementation, io: std.Io, target: Renderer.DrawTarget, frame_ctx: FrameDrawContext, view_pos: @Vector(3, f64), view_front: @Vector(3, f32)) (std.Io.Cancelable || error{DrawFailed})!void {
    const self = rendererFrom(user_data);
    self.draw(io, target, frame_ctx, view_pos, view_front) catch |err| switch (err) {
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
