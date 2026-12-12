const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const Renderer = @import("../../../Renderer.zig");
const core = @import("../core.zig");
const Frustum = @import("../Frustum.zig").Frustum;
const gpu = @import("../gpu.zig");
const GpuProfiler = @import("../tracy_gpu.zig").GpuProfiler;
const DepthPyramid = @import("../occlusion/DepthPyramid.zig").DepthPyramid;
const OitCompositor = @import("../OitCompositor.zig").OitCompositor;
const ShadowRenderer = @import("../shadow/ShadowRenderer.zig").ShadowRenderer;
const BlockMaterials = @import("BlockMaterials.zig").BlockMaterials;
const MeshPublisher = @import("MeshPublisher.zig");
const textures = @import("textures.zig");
const VoxelObject = @import("../../VoxelObject.zig");
const VoxelObjects = @import("VoxelObjects.zig");

const Vec3d = @Vector(3, f64);
const Vec3f = @Vector(3, f32);

/// Inline so the `@embedFile` pointer stays comptime-known for the alignment cast.
inline fn embedSpirv(comptime name: []const u8) []const u32 {
    return @alignCast(std.mem.bytesAsSlice(u32, @embedFile(name)));
}

const task_shader_spv = embedSpirv("chunk_task_spv");
const mesh_shader_spv = embedSpirv("chunk_mesh_spv");
const fragment_shader_spv = embedSpirv("frag_spv");
const transparent_frag_spv = embedSpirv("trans_frag_spv");
const instance_cull_spv = embedSpirv("instance_cull_spv");
const list_finalize_spv = embedSpirv("list_finalize_spv");
const voxelize_spv = embedSpirv("voxelize_spv");
const composite_vert_spv = embedSpirv("comp_vert_spv");
const composite_frag_spv = embedSpirv("comp_frag_spv");
const grass_task_spv = embedSpirv("grass_task_spv");
const grass_mesh_spv = embedSpirv("grass_mesh_spv");
const grass_wind_spv = embedSpirv("grass_wind_spv");
const clouds_comp_spv = embedSpirv("clouds_comp_spv");
const clouds_task_spv = embedSpirv("clouds_task_spv");
const clouds_mesh_spv = embedSpirv("clouds_mesh_spv");

/// The voxel clouds' heightfield lattice in device memory (clouds.glsl), which clouds.comp rewrites every frame before
/// any read. Like the grass wind grid, one buffer serves every frame slot. It grows to what the frame's clouds need
/// (`ensureCloudCapacity`).
const CloudBuffers = struct {
    lattice: []u32,
    /// Set once a growth failed for lack of memory, so the warning shows once.
    warned_out_of_memory: bool = false,

    /// The lattice points the buffer starts with, which the default clouds fit.
    const initial_points = 1 << 16;

    /// Grows the lattice to hold `params`, with half again as much to spare, once every submitted frame finished with
    /// the old one. Call it on the frame thread before recording.
    fn ensureCapacity(self: *CloudBuffers, memory: *gpu.GpuMemory, vk_ctx: *VulkanContext, params: gpu.CloudParams) !void {
        const points: usize = params.lattice_points;
        if (points <= self.lattice.len) return;
        const alloc = memory.gpuOnly();
        const lattice = try alloc.alloc(u32, points + points / 2);
        errdefer alloc.free(lattice);
        try vk_ctx.waitSubmittedFrames();
        alloc.free(self.lattice);
        self.lattice = lattice;
    }
};

/// Row-major zm Mat4f flattened into column-major GLSL mat4: dst[row * 4 + col] = src[col * 4 + row].
const projview_transpose_mask: [16]i32 = .{ 0, 4, 8, 12, 1, 5, 9, 13, 2, 6, 10, 14, 3, 7, 11, 15 };

/// Invocations per instance_cull.comp workgroup.
const cull_workgroup_size: u32 = 64;

/// Every stage that reads the push constants.
const push_stages: vk.ShaderStageFlags = .{ .compute = true, .task_ext = true, .mesh_ext = true, .fragment = true };
/// Every shader stage that reads or writes the scene buffers.
const scene_stages: vk.PipelineStageFlags2 = .{ .compute_shader = true, .task_shader_ext = true, .mesh_shader_ext = true };

/// Set indices of the shared chunk pipeline layout.
const texture_set: u32 = 0;
/// The pushed frame set: opaque depth, shadow array, shadow params, occlusion pyramid, opaque color.
const frame_set: u32 = 1;

const Pipelines = struct {
    /// One layout for every chunk pipeline, compute included, so bound state carries over.
    layout: vk.PipelineLayout = .null_handle,
    frame_set_layout: vk.DescriptorSetLayout = .null_handle,
    instance_cull: vk.Pipeline = .null_handle,
    list_finalize: vk.Pipeline = .null_handle,
    voxelize: vk.Pipeline = .null_handle,
    /// Fills the grass wind grid each frame.
    grass_wind: vk.Pipeline = .null_handle,
    /// Builds the voxel clouds' heightfield lattice each frame.
    clouds_build: vk.Pipeline = .null_handle,
    @"opaque": vk.Pipeline = .null_handle,
    transparent: vk.Pipeline = .null_handle,
    /// Draws the voxel clouds' volumes in the transparent pass.
    clouds: vk.Pipeline = .null_handle,
    /// Draws the grass list's voxel blades in the final opaque pass.
    grass: vk.Pipeline = .null_handle,
    /// Composes the opaque scene, the OIT targets, and the camera's medium into the swapchain image.
    composite: vk.Pipeline = .null_handle,
    /// The depth-only shadow pipeline, tagged with the ShadowRenderer.pipeline_version that built it.
    shadow: ?struct {
        pipeline: vk.Pipeline,
        version: u32,
    } = null,
};

/// Per-frame data the composer gathers before it records the chunk passes.
pub const PassContext = struct {
    io: std.Io,
    cmd_buffer: vk.CommandBuffer,
    frame_idx: u32,
    extent: vk.Extent2D,
    /// From `rebase`.
    eye: gpu.Eye,
    projview: @Vector(16, f32),
    /// The unit sun direction, and its day factor in w: the push constants' `sun`.
    sun: [4]f32,
    /// The volumes only absorb (`RenderOptions.inside_transparent`).
    inside_transparent: bool,
    occlusion_culling: bool,
    debug_overlay: Renderer.DebugOverlay,
    /// From `water.params`.
    water: gpu.WaterParams,
    /// A zero radius draws no grass.
    grass: gpu.GrassParams,
    /// From `clouds.params`; a zero level count draws no clouds.
    clouds: gpu.CloudParams,
    /// `SkyRenderer.paramsAddress` for this frame slot.
    sky_params: u64,
    output_image: vk.Image,
    output_view: vk.ImageView,
    targets: *const core.SceneTargets,
    /// The face buffer every barrier and draw uses, snapshotted once so a concurrent grow cannot split the frame.
    face: gpu.GpuRegionAllocator.Binding,
};

/// Renders the voxel chunk scene with task/mesh shaders: two-phase occlusion, opaque and transparent passes, shadow tiles.
pub const ChunkRenderer = @This();

vk_ctx: *VulkanContext,
dev: DeviceProxy,
scene: *gpu.MeshletScene,
oit: *OitCompositor,
shadow: *ShadowRenderer,
pyramid: *DepthPyramid,

memory: *gpu.GpuMemory,
texture_manager: textures.TextureManager,
block_materials: BlockMaterials,
voxel_objects: VoxelObjects,
/// The grass wind grid in device memory, which grass_wind.comp writes and grass.mesh reads later in the same frame. One
/// buffer serves every frame slot: the frame reset's barriers order the previous frame's reads before the next write.
grass_wind: []u32,
cloud_buffers: CloudBuffers,
pipelines: Pipelines = .{},
/// Meshes, uploads, and publishes the chunk meshes this renderer draws.
publisher: MeshPublisher,

/// Loads the texture pack and block materials, then builds the shared layout and compute pipelines.
pub fn init(
    self: *ChunkRenderer,
    io: std.Io,
    allocator: std.mem.Allocator,
    vk_ctx: *VulkanContext,
    memory: *gpu.GpuMemory,
    single_time: *core.SingleTime,
    uploader: *gpu.MeshUploader,
    scene: *gpu.MeshletScene,
    oit: *OitCompositor,
    shadow: *ShadowRenderer,
    pyramid: *DepthPyramid,
    /// Borrowed only for the duration of the call, to load the pack's textures and materials.
    selected_pack: []const u8,
) !void {
    self.* = .{
        .vk_ctx = vk_ctx,
        .dev = vk_ctx.dev,
        .scene = scene,
        .oit = oit,
        .shadow = shadow,
        .pyramid = pyramid,
        .memory = memory,
        .texture_manager = undefined,
        .block_materials = undefined,
        .voxel_objects = undefined,
        .grass_wind = undefined,
        .cloud_buffers = undefined,
        .publisher = undefined,
    };

    self.publisher.init(allocator, vk_ctx, uploader, scene, shadow);

    try self.texture_manager.load(io, allocator, .{
        .dev = vk_ctx.dev,
        .vk_ctx = vk_ctx,
        .memory = memory,
        .single_time = single_time,
    }, selected_pack);
    errdefer self.texture_manager.deinit();

    self.block_materials = .{ .dev = vk_ctx.dev, .memory = memory };
    try self.block_materials.load(io, allocator, single_time, selected_pack);
    errdefer self.block_materials.deinit();

    try self.voxel_objects.init(io, allocator, vk_ctx, memory, single_time, selected_pack);
    errdefer self.voxel_objects.deinit();

    self.grass_wind = try memory.gpuOnly().alloc(u32, gpu.grass_wind_max_cells * gpu.grass_wind_max_cells);
    errdefer memory.gpuOnly().free(self.grass_wind);

    self.cloud_buffers = .{ .lattice = try memory.gpuOnly().alloc(u32, CloudBuffers.initial_points) };
    errdefer memory.gpuOnly().free(self.cloud_buffers.lattice);

    try self.createLayoutAndComputePipelines();
}

/// Frees every pending, retired, and shown mesh, then the pipelines and loaded assets.
pub fn deinit(self: *ChunkRenderer, io: std.Io) void {
    self.publisher.deinit(io);

    self.destroyPipelines();

    self.memory.gpuOnly().free(self.cloud_buffers.lattice);
    self.memory.gpuOnly().free(self.grass_wind);
    self.voxel_objects.deinit();
    self.block_materials.deinit();
    self.texture_manager.deinit();
}

fn destroyPipelines(self: *ChunkRenderer) void {
    const vkalloc = &self.vk_ctx.vkalloc;
    if (self.pipelines.shadow) |*shadow| core.destroyIfValid(self.dev, &shadow.pipeline, vkalloc);
    self.pipelines.shadow = null;
    for ([_]*vk.Pipeline{ &self.pipelines.@"opaque", &self.pipelines.transparent, &self.pipelines.grass, &self.pipelines.composite, &self.pipelines.instance_cull, &self.pipelines.list_finalize, &self.pipelines.voxelize, &self.pipelines.grass_wind, &self.pipelines.clouds_build, &self.pipelines.clouds }) |pipeline| core.destroyIfValid(self.dev, pipeline, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.layout, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.frame_set_layout, vkalloc);
}

/// Creates the shared pipeline layout and the compute pipelines. `createPipelines` adds
/// the graphics pipelines once the render targets exist.
fn createLayoutAndComputePipelines(self: *ChunkRenderer) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "createLayoutAndComputePipelines" });
    defer zone.end();
    errdefer self.destroyPipelines();
    const vkalloc = &self.vk_ctx.vkalloc;

    var frame_bindings: [frame_set_bindings]vk.DescriptorSetLayoutBinding = undefined;
    for (&frame_bindings, 0..) |*binding, index| binding.* = .{
        .binding = @intCast(index),
        .descriptor_type = if (index == 2) .uniform_buffer else .combined_image_sampler,
        .descriptor_count = 1,
        .stage_flags = if (index == 3) .{ .compute = true, .task_ext = true } else .{ .fragment = true },
        .p_immutable_samplers = null,
    };
    self.pipelines.frame_set_layout = try core.createDescriptorSetLayout(self.dev, vkalloc, .{ .push_descriptor = true }, &frame_bindings);

    const set_layouts: [2]vk.DescriptorSetLayout = .{ self.texture_manager.descriptor_set_layout, self.pipelines.frame_set_layout };
    const pc_range: vk.PushConstantRange = .{ .stage_flags = push_stages, .offset = 0, .size = @sizeOf(gpu.PushConstants) };
    self.pipelines.layout = try self.dev.createPipelineLayout(&.{
        .flags = .{},
        .set_layout_count = set_layouts.len,
        .p_set_layouts = &set_layouts,
        .push_constant_range_count = 1,
        .p_push_constant_ranges = (&pc_range)[0..1],
    }, vkalloc);

    self.pipelines.instance_cull = try self.createComputePipeline(instance_cull_spv);
    self.pipelines.list_finalize = try self.createComputePipeline(list_finalize_spv);
    self.pipelines.voxelize = try self.createComputePipeline(voxelize_spv);
    self.pipelines.grass_wind = try self.createComputePipeline(grass_wind_spv);
    self.pipelines.clouds_build = try self.createComputePipeline(clouds_comp_spv);
}

/// Keeps the posed `objects` inside the camera-relative view `projview` and gives their bricks scene slots, then grows
/// the voxel pools that frame slot `frame_idx`'s last submission overflowed and reserves their batches. Call it on the
/// frame thread before recording, like `publishPending`, after the wait on that slot's fence.
pub fn prepareVoxelObjects(self: *ChunkRenderer, objects: []const VoxelObject, projview: @Vector(16, f32), view_pos: Vec3d, frame_idx: u32) !void {
    try self.voxel_objects.cull(self.scene, objects, Frustum.extractFrustumPlanes(projview), view_pos);
    try self.voxel_objects.applyFeedback(self.scene, frame_idx);
}

/// Invocations per voxelize.comp workgroup.
const voxelize_workgroup_size: u32 = 128;

/// Voxelizes this frame's objects brick by brick into the dynamic face buffer and writes their instances. Runs after
/// the instance upload, which would overwrite the instances, and before the first cull.
fn recordVoxelize(self: *ChunkRenderer, ctx: *const PassContext, work: u32) void {
    const brick_count = self.voxel_objects.brickCount();
    if (brick_count == 0) return;
    const work_groups = std.math.divCeil(u32, work, voxelize_workgroup_size) catch unreachable;
    const cmd = ctx.cmd_buffer;
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "voxelize" });
        defer gpu_zone.end();
        self.dev.cmdBindPipeline(cmd, .compute, self.pipelines.voxelize);
        const passes: [5]struct { gpu.VoxelPass, u32 } = .{
            .{ .bin_count, work_groups },
            .{ .bin_scan, 1 },
            .{ .bin_scatter, work_groups },
            .{ .fill, brick_count },
            .{ .emit, brick_count },
        };
        for (passes, 0..) |pass, index| {
            if (index > 0) self.computeBarrier(cmd);
            self.pushConstantsRaw(ctx, gpu.main_view, @backingInt(pass[0]));
            if (pass[1] > 0) self.dev.cmdDispatch(cmd, pass[1], 1, 1);
        }
    }
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, scene_stages, .{ .shader_read = true });
    self.voxel_objects.recordDemandCopy(cmd, ctx.frame_idx);
}

/// Invocations along each side of a grass_wind.comp workgroup.
const grass_wind_workgroup_side: u32 = 8;

/// Fills the grass wind grid for this frame's grass draw. It runs after the frame reset, whose barriers order the
/// previous frame's grass reads before this write.
fn recordGrassWind(self: *ChunkRenderer, ctx: *const PassContext) void {
    const size = ctx.grass.wind_size;
    if (size == 0 or ctx.grass.radius <= 0) return;
    const cmd = ctx.cmd_buffer;
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "grass_wind" });
        defer gpu_zone.end();
        self.dev.cmdBindPipeline(cmd, .compute, self.pipelines.grass_wind);
        self.pushConstants(ctx, gpu.main_view, .early);
        const groups = std.math.divCeil(u32, size, grass_wind_workgroup_side) catch unreachable;
        self.dev.cmdDispatch(cmd, groups, groups, 1);
    }
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .mesh_shader_ext = true }, .{ .shader_read = true });
}

/// Invocations in a clouds.comp workgroup.
const clouds_workgroup_size: u32 = 64;

/// A dispatch of `groups` workgroups spread over rows of `cloud_dispatch_row` (clouds.glsl `cloudWorkgroupIndex`),
/// so a large one stays within the per-dimension limit. The shaders skip the last row's spare workgroups.
fn cloudDispatch(groups: u32) [2]u32 {
    return .{ @min(groups, gpu.cloud_dispatch_row), std.math.divCeil(u32, groups, gpu.cloud_dispatch_row) catch unreachable };
}

/// Grows the cloud buffers to this frame's `clouds`. Without the memory for them, it warns once and draws no clouds.
/// Call it on the frame thread before recording.
pub fn ensureCloudCapacity(self: *ChunkRenderer, clouds: *gpu.CloudParams) !void {
    if (clouds.level_count == 0) return;
    self.cloud_buffers.ensureCapacity(self.memory, self.vk_ctx, clouds.*) catch |err| switch (err) {
        error.OutOfMemory => {
            if (!self.cloud_buffers.warned_out_of_memory) std.log.warn("ChunkRenderer: no memory for {d} cloud lattice points; drawing no clouds. This warns once", .{clouds.lattice_points});
            self.cloud_buffers.warned_out_of_memory = true;
            clouds.* = .{};
        },
        else => |other| return other,
    };
}

/// Builds the clouds' heightfield lattice for every later reader: the opaque pass's shadow, the cloud draw, and the
/// transparent and composite passes' camera medium. Like the grass wind, it runs after the frame reset, whose barriers
/// order the previous frame's reads before these writes.
fn recordClouds(self: *ChunkRenderer, ctx: *const PassContext) void {
    const clouds = ctx.clouds;
    if (clouds.level_count == 0) return;
    const cmd = ctx.cmd_buffer;
    const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "clouds" });
    defer gpu_zone.end();
    self.dev.cmdBindPipeline(cmd, .compute, self.pipelines.clouds_build);
    self.pushConstants(ctx, gpu.main_view, .early);
    const groups = cloudDispatch(std.math.divCeil(u32, clouds.lattice_points, clouds_workgroup_size) catch unreachable);
    self.dev.cmdDispatch(cmd, groups[0], groups[1], 1);
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .task_shader_ext = true, .mesh_shader_ext = true, .fragment_shader = true }, .{ .shader_read = true });
}

fn createComputePipeline(self: *ChunkRenderer, spv: []const u32) !vk.Pipeline {
    const module = try core.createShaderModule(self.vk_ctx, spv);
    defer self.dev.destroyShaderModule(module, &self.vk_ctx.vkalloc);
    const info: vk.ComputePipelineCreateInfo = .{
        .flags = .{},
        .stage = core.shaderStageCreateInfo(.{ .compute = true }, module),
        .layout = self.pipelines.layout,
        .base_pipeline_handle = .null_handle,
        .base_pipeline_index = -1,
    };
    var pipeline: vk.Pipeline = undefined;
    const res = try self.dev.createComputePipelines(.null_handle, (&info)[0..1], &self.vk_ctx.vkalloc, (&pipeline)[0..1]);
    if (res != .success) return error.PipelineCreationFailed;
    return pipeline;
}

fn pushConstants(self: *ChunkRenderer, ctx: *const PassContext, view: u32, phase: gpu.Phase) void {
    self.pushConstantsRaw(ctx, view, @backingInt(phase));
}

/// Pushes the constants with a raw phase word, which voxelize.comp reads as its pass.
fn pushConstantsRaw(self: *ChunkRenderer, ctx: *const PassContext, view: u32, phase: u32) void {
    const constants: gpu.PushConstants = .{
        .globals = self.scene.frameResources(ctx.frame_idx).globals.deviceAddress(self.memory, self.dev),
        .view = view,
        .phase = phase,
        .sun = ctx.sun,
    };
    self.dev.cmdPushConstants(ctx.cmd_buffer, self.pipelines.layout, push_stages, 0, @sizeOf(gpu.PushConstants), &constants);
}

/// Bindings in the frame set: the opaque depth, the shadow array and params, the occlusion pyramid, the opaque
/// color, and the OIT accumulate, reveal, and volume targets.
const frame_set_bindings = 8;

/// What a pass reads from the frame set beyond the shadows and the occlusion pyramid.
const FrameSetReads = enum {
    none,
    /// The opaque depth and color, which the transparent pass reflects and integrates against.
    opaque_scene,
    /// The opaque scene and the OIT targets, which the composite combines.
    composite,
};

/// Pushes the frame set: 1-2 the shadow array and params and 3 the occlusion pyramid always, 0 the opaque depth and 4
/// the opaque color for `opaque_scene` and `composite`, and 5-7 the OIT targets for `composite`. Robustness2 nulls
/// whatever a pass does not read.
fn pushFrameSet(self: *ChunkRenderer, ctx: *const PassContext, bind_point: vk.PipelineBindPoint, pyramid: DepthPyramid.Mips, reads: FrameSetReads) void {
    const null_info = self.shadow.nullImageInfo();
    const sampler = self.texture_manager.sampler;
    const scene = reads != .none;
    const depth_info: vk.DescriptorImageInfo = if (scene) .{ .image_layout = .depth_stencil_read_only_optimal, .image_view = ctx.targets.depth_sampled_view, .sampler = sampler } else null_info;
    const color_info: vk.DescriptorImageInfo = if (scene) .{ .image_layout = .shader_read_only_optimal, .image_view = ctx.targets.color.view, .sampler = sampler } else null_info;
    const shadow_info = self.shadow.shadowImageInfo();
    const params_info = self.shadow.paramsBufferInfo(ctx.frame_idx);
    const pyramid_info = self.pyramid.imageInfo(pyramid);
    var oit_infos: [3]vk.DescriptorImageInfo = @splat(null_info);
    if (reads == .composite) {
        const views: [3]vk.ImageView = .{ self.oit.accum.view, self.oit.reveal.view, self.oit.volume_weight.view };
        for (&oit_infos, views) |*info, view| info.* = .{ .image_layout = .shader_read_only_optimal, .image_view = view, .sampler = sampler };
    }
    const writes: [frame_set_bindings]vk.WriteDescriptorSet = .{
        core.imageWriteDescriptorSet(.null_handle, 0, &depth_info),
        core.imageWriteDescriptorSet(.null_handle, 1, &shadow_info),
        core.bufferWriteDescriptorSet(.null_handle, 2, .uniform_buffer, &params_info),
        core.imageWriteDescriptorSet(.null_handle, 3, &pyramid_info),
        core.imageWriteDescriptorSet(.null_handle, 4, &color_info),
        core.imageWriteDescriptorSet(.null_handle, 5, &oit_infos[0]),
        core.imageWriteDescriptorSet(.null_handle, 6, &oit_infos[1]),
        core.imageWriteDescriptorSet(.null_handle, 7, &oit_infos[2]),
    };
    self.dev.cmdPushDescriptorSetKHR(ctx.cmd_buffer, bind_point, self.pipelines.layout, frame_set, &writes);
}

/// Orders the next compute dispatch after the reads and writes of the previous one.
fn computeBarrier(self: *ChunkRenderer, cmd: vk.CommandBuffer) void {
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_read = true, .shader_write = true }, .{ .compute_shader = true }, .{ .shader_read = true, .shader_write = true });
}

/// Orders the scene stages after the earlier draws' indirect reads and the scene stages' reads and writes.
fn drawToCullBarrier(self: *ChunkRenderer, cmd: vk.CommandBuffer) void {
    core.memoryBarrier(cmd, self.dev, scene_stages.merge(.{ .draw_indirect = true }), .{ .shader_read = true, .shader_write = true, .indirect_command_read = true }, scene_stages, .{ .shader_read = true, .shader_write = true });
}

/// A GPU zone (Tracy timestamps plus a debug label) on the frame's command buffer.
fn gpuZone(self: *ChunkRenderer, ctx: *const PassContext, comptime location: tracy.SourceLocation.InitOptions) GpuProfiler.Zone {
    return self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, location);
}

/// Culls every instance for one phase of `view_count` consecutive views into their batch
/// lists, then turns the counts into dispatch sizes for the draws.
fn recordCull(self: *ChunkRenderer, ctx: *const PassContext, first_view: u32, view_count: u32, phase: gpu.Phase, pyramid: DepthPyramid.Mips) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordCull" });
    defer zone.end();
    const cmd = ctx.cmd_buffer;
    const instance_count = self.scene.max_allocated_index;
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "instance_cull" });
        defer gpu_zone.end();
        self.dev.cmdBindPipeline(cmd, .compute, self.pipelines.instance_cull);
        self.pushFrameSet(ctx, .compute, pyramid, .none);
        self.pushConstants(ctx, first_view, phase);
        if (instance_count > 0) self.dev.cmdDispatch(cmd, std.math.divCeil(u32, instance_count, cull_workgroup_size) catch unreachable, view_count, 1);
    }
    self.computeBarrier(cmd);
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "list_finalize" });
        defer gpu_zone.end();
        self.dev.cmdBindPipeline(cmd, .compute, self.pipelines.list_finalize);
        self.dev.cmdDispatch(cmd, view_count, 1, 1);
    }
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .draw_indirect = true, .task_shader_ext = true, .mesh_shader_ext = true }, .{ .indirect_command_read = true, .shader_read = true });
}

/// Draws one list with the bound mesh pipeline. The frame set and pipeline must be bound.
fn recordDraw(self: *ChunkRenderer, ctx: *const PassContext, view: u32, phase: gpu.Phase, list: u32) void {
    self.pushConstants(ctx, view, phase);
    self.dev.cmdDrawMeshTasksIndirectEXT(ctx.cmd_buffer, self.scene.batch_device.buffer, self.scene.batch_device.offset + @offsetOf(gpu.FrameCounters, "lists") + @as(vk.DeviceSize, list) * @sizeOf(gpu.ListState), 1, @sizeOf(gpu.ListState));
}

/// Resets this frame's lists and counters and clears a fresh visibility buffer. The frame
/// slot's previous submission had no memory dependency on them.
fn recordFrameReset(self: *ChunkRenderer, ctx: *const PassContext) void {
    const cmd = ctx.cmd_buffer;
    // The history copy reads the last frame's culls' writes.
    // Fragment stages read the views for `viewFragPos`, so they guard the globals copy too.
    core.memoryBarrier(cmd, self.dev, scene_stages.merge(.{ .draw_indirect = true, .all_transfer = true, .fragment_shader = true }), .{ .shader_read = true, .shader_write = true, .indirect_command_read = true, .transfer_read = true }, .{ .all_transfer = true }, .{ .transfer_write = true, .transfer_read = true });
    const shadow_tiles: u32 = @intCast(self.shadow.frameTiles().len);
    const counters = self.scene.initialCounters(shadow_tiles);
    self.dev.cmdUpdateBuffer(cmd, self.scene.batch_device.buffer, self.scene.batch_device.offset, @sizeOf(gpu.FrameCounters), &counters);
    self.scene.recordGlobalsUpload(cmd, ctx.frame_idx, shadowViewIndex(shadow_tiles));
    self.shadow.recordParamsUpload(cmd, ctx.frame_idx);
    self.voxel_objects.recordUploadAndReset(cmd, ctx.frame_idx);
    self.block_materials.recordUpdate(cmd);
    const frame_number = self.vk_ctx.frame_number.load(.acquire);
    self.scene.recordInstanceUpload(cmd, ctx.frame_idx);
    // The full clear covers the history copy too. A fill and an overlapping copy would race.
    const clear_frame = self.scene.instance_visibility_clear_frame;
    if (clear_frame == null or clear_frame == frame_number) {
        self.scene.instance_visibility_clear_frame = frame_number;
        self.dev.cmdFillBuffer(cmd, self.scene.instance_visibility.buffer, self.scene.instance_visibility.offset, @as(vk.DeviceSize, self.scene.instance_visibility.items.len) * @sizeOf(u32), 0);
    } else if (shadow_tiles > 0 and self.scene.max_allocated_index > 0) {
        // Cascade bits change only in the shadow late culls at the frame tail, so this copy holds what the shadow early cull reads.
        // The culls read only slots below `max_allocated_index` (the globals' `instance_count`), so the copy stops there.
        const range = self.scene.shadowHistoryRange();
        const copy: vk.BufferCopy = .{ .src_offset = self.scene.instance_visibility.offset, .dst_offset = range.offset, .size = @as(vk.DeviceSize, self.scene.max_allocated_index) * @sizeOf(u32) };
        self.dev.cmdCopyBuffer(cmd, self.scene.instance_visibility.buffer, self.scene.instance_visibility.buffer, (&copy)[0..1]);
    }
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, scene_stages.merge(.{ .draw_indirect = true, .fragment_shader = true }), .{ .shader_read = true, .shader_write = true, .indirect_command_read = true });
}

/// Copies the counters into the host-visible readback for this frame slot's next use.
fn recordStatsCopy(self: *ChunkRenderer, ctx: *const PassContext) void {
    const cmd = ctx.cmd_buffer;
    const frame = self.scene.frameResources(ctx.frame_idx);
    core.memoryBarrier(cmd, self.dev, scene_stages, .{ .shader_write = true }, .{ .all_transfer = true }, .{ .transfer_read = true });
    self.dev.cmdCopyBuffer(cmd, self.scene.batch_device.buffer, frame.readback.buffer, (&vk.BufferCopy{ .src_offset = self.scene.batch_device.offset + @offsetOf(gpu.FrameCounters, "stats"), .dst_offset = frame.readback.offset, .size = @sizeOf(gpu.Stats) })[0..1]);
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .host = true, .all_transfer = true }, .{ .host_read = true, .transfer_write = true });
}

/// Mesh-stage specialization: the workgroup size and whether the mesh needs only positions.
const MeshSpecialization = extern struct {
    workgroup_size: u32,
    depth_only: vk.Bool32,
};

const mesh_specialization_entries: [2]vk.SpecializationMapEntry = .{
    .{ .constant_id = 0, .offset = @offsetOf(MeshSpecialization, "workgroup_size"), .size = @sizeOf(u32) },
    .{ .constant_id = 1, .offset = @offsetOf(MeshSpecialization, "depth_only"), .size = @sizeOf(vk.Bool32) },
};

/// The task and mesh modules for one specialization. The opaque and transparent pipelines share a pair.
const MeshStages = struct {
    task: vk.ShaderModule,
    mesh: vk.ShaderModule,
    specialization: MeshSpecialization,
    info: vk.SpecializationInfo = undefined,

    fn geometry(self: *MeshStages) core.Geometry {
        self.info = .{ .map_entry_count = mesh_specialization_entries.len, .p_map_entries = &mesh_specialization_entries, .data_size = @sizeOf(MeshSpecialization), .p_data = &self.specialization };
        return .{ .mesh = .{ .task_module = self.task, .mesh_module = self.mesh, .mesh_specialization = &self.info } };
    }
};

fn createMeshStages(self: *ChunkRenderer, depth_only: bool) !MeshStages {
    const task = try core.createShaderModule(self.vk_ctx, task_shader_spv);
    errdefer self.dev.destroyShaderModule(task, &self.vk_ctx.vkalloc);
    return .{
        .task = task,
        .mesh = try core.createShaderModule(self.vk_ctx, mesh_shader_spv),
        .specialization = .{ .workgroup_size = self.vk_ctx.mesh_workgroup_size, .depth_only = .fromBool(depth_only) },
    };
}

fn destroyMeshStages(self: *ChunkRenderer, stages: MeshStages) void {
    self.dev.destroyShaderModule(stages.task, &self.vk_ctx.vkalloc);
    self.dev.destroyShaderModule(stages.mesh, &self.vk_ctx.vkalloc);
}

const write_all_color: vk.ColorComponentFlags = .{ .r = true, .g = true, .b = true, .a = true };

/// Builds the opaque and transparent pipelines for the depth target, then the shadow pipeline.
pub fn createPipelines(self: *ChunkRenderer, depth_format: vk.Format, samples: vk.SampleCountFlags) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "createGraphicsPipelines" });
    defer zone.end();
    core.destroyIfValid(self.dev, &self.pipelines.@"opaque", &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.transparent, &self.vk_ctx.vkalloc);

    var stages = try self.createMeshStages(false);
    defer self.destroyMeshStages(stages);

    const opaque_frag = try core.createShaderModule(self.vk_ctx, fragment_shader_spv);
    defer self.dev.destroyShaderModule(opaque_frag, &self.vk_ctx.vkalloc);
    self.pipelines.@"opaque" = try core.buildGraphicsPipeline(self.vk_ctx, .{
        .geometry = stages.geometry(),
        .frag_module = opaque_frag,
        .color_formats = &.{self.vk_ctx.swapchain_format},
        .blend_attachments = &.{core.opaque_blend_attachment},
        .depth_format = depth_format,
        .depth_test = true,
        .layout = self.pipelines.layout,
        .samples = samples,
    });
    try self.createGrassPipeline(opaque_frag, depth_format, samples);

    const transparent_frag = try core.createShaderModule(self.vk_ctx, transparent_frag_spv);
    defer self.dev.destroyShaderModule(transparent_frag, &self.vk_ctx.vkalloc);
    const blend_attachments: [3]vk.PipelineColorBlendAttachmentState = .{
        .{ .blend_enable = .true, .src_color_blend_factor = .one, .dst_color_blend_factor = .one, .color_blend_op = .add, .src_alpha_blend_factor = .zero, .dst_alpha_blend_factor = .one_minus_src_alpha, .alpha_blend_op = .add, .color_write_mask = write_all_color },
        .{ .blend_enable = .true, .src_color_blend_factor = .one, .dst_color_blend_factor = .one, .color_blend_op = .add, .src_alpha_blend_factor = .one, .dst_alpha_blend_factor = .one, .alpha_blend_op = .add, .color_write_mask = write_all_color },
        .{ .blend_enable = .true, .src_color_blend_factor = .one, .dst_color_blend_factor = .one, .color_blend_op = .add, .src_alpha_blend_factor = .one, .dst_alpha_blend_factor = .one, .alpha_blend_op = .add, .color_write_mask = .{ .r = true, .g = true, .b = false, .a = false } },
    };
    const formats: [3]vk.Format = .{ .r16g16b16a16_sfloat, .r16g16b16a16_sfloat, .r16g16_sfloat };
    self.pipelines.transparent = try core.buildGraphicsPipeline(self.vk_ctx, .{
        .geometry = stages.geometry(),
        .frag_module = transparent_frag,
        .color_formats = &formats,
        .blend_attachments = &blend_attachments,
        .depth_format = depth_format,
        .depth_test = true,
        .layout = self.pipelines.layout,
    });
    try self.createCloudPipeline(transparent_frag, &formats, &blend_attachments, depth_format);

    // The composite shares the chunk layout, so it reads the globals, the frame set, and the shadows.
    core.destroyIfValid(self.dev, &self.pipelines.composite, &self.vk_ctx.vkalloc);
    const composite_vert = try core.createShaderModule(self.vk_ctx, composite_vert_spv);
    defer self.dev.destroyShaderModule(composite_vert, &self.vk_ctx.vkalloc);
    const composite_frag = try core.createShaderModule(self.vk_ctx, composite_frag_spv);
    defer self.dev.destroyShaderModule(composite_frag, &self.vk_ctx.vkalloc);
    self.pipelines.composite = try core.buildGraphicsPipeline(self.vk_ctx, .{
        .geometry = .{ .vertex = composite_vert },
        .frag_module = composite_frag,
        .color_formats = &.{self.vk_ctx.swapchain_format},
        .blend_attachments = &.{core.opaque_blend_attachment},
        .layout = self.pipelines.layout,
    });

    // Build the depth-only shadow pipeline now that the shadow image exists. Otherwise the first frame to
    // schedule a shadow tile pays the full pipeline compile, a visible hitch. A no-op once the version matches.
    _ = self.ensureShadowPipeline();
}

/// Builds the grass pipeline, which shades its colored faces with the opaque fragment stage in the same pass.
fn createGrassPipeline(self: *ChunkRenderer, opaque_frag: vk.ShaderModule, depth_format: vk.Format, samples: vk.SampleCountFlags) !void {
    core.destroyIfValid(self.dev, &self.pipelines.grass, &self.vk_ctx.vkalloc);
    const task = try core.createShaderModule(self.vk_ctx, grass_task_spv);
    defer self.dev.destroyShaderModule(task, &self.vk_ctx.vkalloc);
    const mesh = try core.createShaderModule(self.vk_ctx, grass_mesh_spv);
    defer self.dev.destroyShaderModule(mesh, &self.vk_ctx.vkalloc);
    // fragshader.frag's `grass_faces` (constant_id 0) skips the texture fetch.
    const grass_faces: vk.Bool32 = .true;
    const entry: vk.SpecializationMapEntry = .{ .constant_id = 0, .offset = 0, .size = @sizeOf(vk.Bool32) };
    const specialization: vk.SpecializationInfo = .{ .map_entry_count = 1, .p_map_entries = (&entry)[0..1], .data_size = @sizeOf(vk.Bool32), .p_data = &grass_faces };
    self.pipelines.grass = try core.buildGraphicsPipeline(self.vk_ctx, .{
        .geometry = .{ .mesh = .{ .task_module = task, .mesh_module = mesh } },
        .frag_module = opaque_frag,
        .frag_specialization = &specialization,
        .color_formats = &.{self.vk_ctx.swapchain_format},
        .blend_attachments = &.{core.opaque_blend_attachment},
        .depth_format = depth_format,
        .depth_test = true,
        .layout = self.pipelines.layout,
        .samples = samples,
    });
}

/// Builds the cloud pipeline: the cloud cubes' faces, shaded by the transparent fragment stage like any water face.
fn createCloudPipeline(self: *ChunkRenderer, transparent_frag: vk.ShaderModule, formats: []const vk.Format, blend_attachments: []const vk.PipelineColorBlendAttachmentState, depth_format: vk.Format) !void {
    core.destroyIfValid(self.dev, &self.pipelines.clouds, &self.vk_ctx.vkalloc);
    const task = try core.createShaderModule(self.vk_ctx, clouds_task_spv);
    defer self.dev.destroyShaderModule(task, &self.vk_ctx.vkalloc);
    const mesh = try core.createShaderModule(self.vk_ctx, clouds_mesh_spv);
    defer self.dev.destroyShaderModule(mesh, &self.vk_ctx.vkalloc);
    self.pipelines.clouds = try core.buildGraphicsPipeline(self.vk_ctx, .{
        .geometry = .{ .mesh = .{ .task_module = task, .mesh_module = mesh } },
        .frag_module = transparent_frag,
        .color_formats = formats,
        .blend_attachments = blend_attachments,
        .depth_format = depth_format,
        .depth_test = true,
        .layout = self.pipelines.layout,
    });
}

/// Rebuilds the depth-only shadow pipeline when the shadow format or bias changed.
/// Returns whether a pipeline exists.
fn ensureShadowPipeline(self: *ChunkRenderer) bool {
    const shadow = self.shadow;
    if (self.pipelines.shadow) |built| if (built.version == shadow.pipeline_version) return true;
    if (shadow.image == .null_handle) return false;
    self.buildShadowPipeline() catch |err| {
        std.log.err("ChunkRenderer: shadow pipeline creation failed: {any}", .{err});
        return false;
    };
    return true;
}

fn buildShadowPipeline(self: *ChunkRenderer) !void {
    var stages = try self.createMeshStages(true);
    defer self.destroyMeshStages(stages);
    const config = self.shadow.config_applied;
    const pipeline = try core.buildGraphicsPipeline(self.vk_ctx, .{
        .geometry = stages.geometry(),
        .depth_format = self.shadow.format,
        .depth_test = true,
        .layout = self.pipelines.layout,
        .depth_bias = .{
            .constant = config.depth_bias_constant,
            .slope = config.depth_bias_slope,
            .clamp = if (self.vk_ctx.features.depth_bias_clamp == .true) config.depth_bias_clamp else 0.0,
        },
        .depth_clamp = self.vk_ctx.features.depth_clamp == .true,
    });
    if (self.pipelines.shadow) |*shadow| core.destroyIfValid(self.dev, &shadow.pipeline, &self.vk_ctx.vkalloc);
    self.pipelines.shadow = .{ .pipeline = pipeline, .version = self.shadow.pipeline_version };
}

/// Records culls, opaque and transparent draws, OIT composition, shadow tiles, and the stats copy.
pub fn recordPasses(self: *ChunkRenderer, ctx: *const PassContext) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordPasses" });
    defer zone.end();
    self.publisher.uploader.cmdAcquireFaceBuffer(ctx.cmd_buffer, ctx.face);

    // Hi-Z needs a conservative depth resolve: an average or sample-zero MSAA resolve can
    // sit nearer than the closest sample and cull visible silhouettes. Single-sample depth is exact.
    const depth_conservative = if (ctx.targets.msaa) |msaa| msaa.depth_resolve_mode.min else true;
    const hiz_enabled = ctx.occlusion_culling and depth_conservative;
    self.writeFrameViews(ctx, hiz_enabled);
    const voxel_work = self.voxel_objects.writeParams(ctx.frame_idx, ctx.eye.wholePosition());
    // A HOST→shader barrier makes the host writes to `globals` and the `instances` mirror visible
    // to the device, after every host write and before the instance upload and first cull.
    core.memoryBarrier(ctx.cmd_buffer, self.dev, .{ .host = true }, .{ .host_write = true }, scene_stages.merge(.{ .all_transfer = true }), .{ .shader_read = true, .transfer_read = true });
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "frame_reset" });
        defer gpu_zone.end();
        self.recordFrameReset(ctx);
    }
    self.recordVoxelize(ctx, voxel_work);
    self.recordGrassWind(ctx);
    self.recordClouds(ctx);

    const main_lists = gpu.main_lists;
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "cull" });
        defer gpu_zone.end();
        self.recordCull(ctx, gpu.main_view, 1, .early, self.pyramid.main);
    }
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "opaque_early" });
        defer gpu_zone.end();
        self.recordOpaquePass(ctx, .early, main_lists[0], !hiz_enabled);
    }
    // The late cull judges skipped chunks against the current view, so camera disocclusions draw
    // this frame instead of vanishing. Without Hi-Z there is no pyramid to build and nothing to draw late.
    self.recordLateOcclusion(ctx, main_lists[1], hiz_enabled);
    // Depth is final now. Transparent tests against it and samples it in the shader.
    self.depthToSampledBarrier(ctx, .{ .early_fragment_tests = true, .late_fragment_tests = true, .fragment_shader = true }, .{ .depth_stencil_attachment_read = true, .shader_read = true });
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "transparent" });
        defer gpu_zone.end();
        self.recordTransparentPass(ctx, main_lists[2]);
    }

    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "oit_composition" });
        defer gpu_zone.end();
        self.recordComposition(ctx);
    }

    // Shadow tiles fill the frame tail, overlapping the next frame's culls. The next frame samples them.
    if (self.shadow.frameTiles().len > 0 and self.ensureShadowPipeline()) {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "shadow" });
        defer gpu_zone.end();
        self.recordShadowTiles(ctx);
    }

    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "stats_copy" });
        defer gpu_zone.end();
        self.recordStatsCopy(ctx);
    }
    self.publisher.uploader.cmdReleaseFaceBuffer(ctx.cmd_buffer, ctx.face);
}

/// Culls the main view again after the early pass. With Hi-Z it also builds the pyramid and draws the skipped chunks.
fn recordLateOcclusion(self: *ChunkRenderer, ctx: *const PassContext, list: u32, hiz_enabled: bool) void {
    if (hiz_enabled) {
        self.depthToSampledBarrier(ctx, .{ .compute_shader = true }, .{ .shader_read = true });
        {
            const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "hiz_build" });
            defer gpu_zone.end();
            self.pyramid.recordBuild(ctx.cmd_buffer, self.pyramid.main, .{
                .view = ctx.targets.depth_sampled_view,
                .layout = .depth_stencil_read_only_optimal,
            });
        }
        self.depthToAttachmentBarrier(ctx, .{ .compute_shader = true }, .{ .shader_read = true });
    }
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "hiz_late_cull" });
        defer gpu_zone.end();
        // Orders the early pass's visibility reads before the late tasks write them.
        core.memoryBarrier(ctx.cmd_buffer, self.dev, scene_stages, .{ .shader_read = true, .shader_write = true }, scene_stages, .{ .shader_read = true, .shader_write = true });
        self.recordCull(ctx, gpu.main_view, 1, .late, self.pyramid.main);
    }
    if (!hiz_enabled) return;
    const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "opaque_late" });
    defer gpu_zone.end();
    // The late pass loads the early pass's attachments, which the depth barriers above do not cover.
    core.memoryBarrier(ctx.cmd_buffer, self.dev, depth_write_stages, .{ .color_attachment_write = true, .depth_stencil_attachment_write = true }, depth_write_stages, .{ .color_attachment_read = true, .color_attachment_write = true, .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true });
    self.recordOpaquePass(ctx, .late, list, true);
}

/// Writes this frame's globals, the main view, and one view per scheduled shadow tile.
fn writeFrameViews(self: *ChunkRenderer, ctx: *const PassContext, hiz_enabled: bool) void {
    var grass = ctx.grass;
    grass.wind = self.memory.deviceAddress(self.dev, .gpu_only, self.grass_wind.ptr);
    var clouds = ctx.clouds;
    clouds.lattice = self.memory.deviceAddress(self.dev, .gpu_only, self.cloud_buffers.lattice.ptr);
    self.scene.writeGlobals(ctx.frame_idx, .{
        .instances = undefined,
        .instance_visibility = undefined,
        .shadow_history = undefined,
        .batches = undefined,
        .lists = undefined,
        .stats = undefined,
        .instance_count = undefined,
        .faces = gpu.bufferAddress(self.dev, ctx.face.buffer) + ctx.face.offset,
        .dynamic_faces = self.voxel_objects.facesAddress(),
        .voxel_frame = self.voxel_objects.frameAddress(ctx.frame_idx),
        .debug_flags = .{ .meshlet_colors = ctx.debug_overlay.meshlet_colors, .no_volume_scatter = ctx.inside_transparent },
        .materials = self.block_materials.deviceAddress(),
        .sky = ctx.sky_params,
        .water = ctx.water,
        .grass = grass,
        .clouds = clouds,
    });
    const eye_block: [3]f32 = ctx.eye.block;
    const eye_fraction: [3]f32 = ctx.eye.fraction;
    var planes: [6][4]f32 = undefined;
    for (&planes, Frustum.extractFrustumPlanes(ctx.projview).planes) |*dst, plane| dst.* = plane;
    const projview: [16]f32 = @bitCast(@shuffle(f32, ctx.projview, undefined, projview_transpose_mask));
    var rays = pixelRays(projview, ctx.extent);
    for (&rays, eye_fraction) |*ray, fraction| ray[3] = textureShift(fraction);
    self.scene.writeView(ctx.frame_idx, gpu.main_view, .{
        .projview = projview,
        .ray_x = rays[0],
        .ray_y = rays[1],
        .ray_origin = rays[2],
        .planes = planes,
        .eye = .{ eye_block[0], eye_block[1], eye_block[2], 0 },
        .eye_fraction = eye_fraction,
        .pyramid_size = self.pyramid.main.size(),
        .mip_count = self.pyramid.main.mipCount(),
        .flags = .{ .occlusion = hiz_enabled, .shadow = false },
        .direction_mask = gpu.View.all_directions,
        .visibility_bit = 0,
        .lists = gpu.main_lists,
    });
    for (self.shadow.frameTiles(), 0..) |tile, slot| self.scene.writeView(ctx.frame_idx, shadowViewIndex(@intCast(slot)), tile.view);
}

/// One axis of `fract(eye + 0.5)`, in f64 from `Eye.fraction`: the eye's anchor and whole blocks are
/// whole numbers. A face's uv is its camera-relative position plus this shift (`faceUv`), because
/// every face's min corner is a whole block coordinate and the textures repeat per block.
fn textureShift(eye_fraction: f32) f32 {
    const shifted = @as(f64, eye_fraction) + 0.5;
    return @floatCast(shifted - @floor(shifted));
}

fn matrixRow(m: *const [16]f32, r: usize) Vec3d {
    return .{ m[r], m[4 + r], m[8 + r] };
}

fn crossProduct(a: Vec3d, b: Vec3d) Vec3d {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// The `View.ray_*` vectors for a camera-relative GLSL column-major `projview` with the eye at the
/// origin, so clip x, y and w are linear in position. The ray with clip w = 1 through NDC (x, y)
/// solves rows (x, y, w) · d = (x, y, 1). NDC is affine in the pixel coordinate.
fn pixelRays(projview: [16]f32, extent: vk.Extent2D) [3][4]f32 {
    const x_row = matrixRow(&projview, 0);
    const y_row = matrixRow(&projview, 1);
    const w_row = matrixRow(&projview, 3);
    const inv_det = 1.0 / @reduce(.Add, x_row * crossProduct(y_row, w_row));
    // Columns of the inverse of the matrix with rows x, y, w.
    const per_ndc_x = crossProduct(y_row, w_row) * @as(Vec3d, @splat(inv_det));
    const per_ndc_y = crossProduct(w_row, x_row) * @as(Vec3d, @splat(inv_det));
    const at_ndc_center = crossProduct(x_row, y_row) * @as(Vec3d, @splat(inv_det));
    // NDC = pixel * 2 / size - 1 on both axes.
    const ray_x = per_ndc_x * @as(Vec3d, @splat(2.0 / @as(f64, @floatFromInt(extent.width))));
    const ray_y = per_ndc_y * @as(Vec3d, @splat(2.0 / @as(f64, @floatFromInt(extent.height))));
    const ray_origin = at_ndc_center - per_ndc_x - per_ndc_y;
    var rays: [3][4]f32 = undefined;
    for (&rays, [3]Vec3d{ ray_x, ray_y, ray_origin }) |*dst, src| dst.* = .{ @floatCast(src[0]), @floatCast(src[1]), @floatCast(src[2]), 0 };
    return rays;
}

fn shadowViewIndex(tile_slot: u32) u32 {
    return gpu.main_view + 1 + tile_slot;
}

/// Draws every scheduled shadow tile: one early cull of last frame's casters for all tiles,
/// then per tile its early pass and, with occlusion on, a pyramid of that depth and a late
/// pass of what it did not hide.
fn recordShadowTiles(self: *ChunkRenderer, ctx: *const PassContext) void {
    const cmd = ctx.cmd_buffer;
    const shadow = self.shadow;
    const tile_count: u32 = @intCast(shadow.frameTiles().len);
    shadow.recordTilesBegin(ctx.io, cmd, ctx.frame_idx);
    // The main view's passes write the instance and meshlet history the shadow culls and tasks read.
    self.drawToCullBarrier(cmd);
    // The first tile's measured cost includes the shared early cull, so the budget still sees it.
    shadow.recordTileStart(cmd, ctx.frame_idx, 0);
    // Each tile's early list has its own slice of the early region, so one dispatch culls them all.
    {
        const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "shadow_early_cull" });
        defer gpu_zone.end();
        self.recordCull(ctx, shadowViewIndex(0), tile_count, .early, shadow.tile_pyramid);
    }
    for (0..tile_count) |slot| {
        const tile_slot: u32 = @intCast(slot);
        const tile_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "shadow_tile" });
        defer tile_zone.end();
        const lists = gpu.shadowLists(tile_slot);
        if (tile_slot > 0) {
            // The previous tile's late tasks write the meshlet history this tile's early tasks read.
            if (ctx.occlusion_culling) core.memoryBarrier(cmd, self.dev, .{ .task_shader_ext = true }, .{ .shader_write = true }, .{ .task_shader_ext = true }, .{ .shader_read = true, .shader_write = true });
            shadow.recordTileStart(cmd, ctx.frame_idx, tile_slot);
        }
        {
            const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "shadow_draw_early" });
            defer gpu_zone.end();
            self.recordShadowDraw(ctx, tile_slot, .early, lists[0], true);
        }
        if (ctx.occlusion_culling) {
            {
                const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "shadow_pyramid" });
                defer gpu_zone.end();
                shadow.recordTilePyramid(cmd, tile_slot);
            }
            // Tiles share the late region, so the previous tile's late draw must finish reading it, and
            // this tile's early tasks must read the meshlet history before the late tasks rewrite it.
            self.drawToCullBarrier(cmd);
            {
                const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "shadow_late_cull" });
                defer gpu_zone.end();
                self.recordCull(ctx, shadowViewIndex(tile_slot), 1, .late, shadow.tile_pyramid);
            }
            const gpu_zone = self.gpuZone(ctx, .{ .src = @src(), .name = "shadow_draw_late" });
            defer gpu_zone.end();
            self.recordShadowDraw(ctx, tile_slot, .late, lists[1], false);
        }
        shadow.recordTileFinish(ctx.io, cmd, ctx.frame_idx, tile_slot);
    }
}

fn recordShadowDraw(self: *ChunkRenderer, ctx: *const PassContext, tile_slot: u32, phase: gpu.Phase, list: u32, clear: bool) void {
    self.shadow.recordTileRenderingBegin(ctx.cmd_buffer, tile_slot, clear);
    self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.shadow.?.pipeline);
    self.pushFrameSet(ctx, .graphics, self.shadow.tile_pyramid, .none);
    self.recordDraw(ctx, shadowViewIndex(tile_slot), phase, list);
    self.dev.cmdEndRendering(ctx.cmd_buffer);
}

/// Depth tests, plus the MSAA depth resolve, which runs in the color output stage.
const depth_write_stages: vk.PipelineStageFlags2 = .{ .early_fragment_tests = true, .late_fragment_tests = true, .color_attachment_output = true };

/// Transitions depth from attachment to read-only, visible to the given consumers.
fn depthToSampledBarrier(self: *ChunkRenderer, ctx: *const PassContext, dst_stage: vk.PipelineStageFlags2, dst_access: vk.AccessFlags2) void {
    core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, (&core.makeImageBarrier2(
        ctx.targets.depth.image,
        .depth_stencil_attachment_optimal,
        .depth_stencil_read_only_optimal,
        depth_write_stages,
        .{ .depth_stencil_attachment_write = true, .color_attachment_write = true },
        dst_stage,
        dst_access,
        ctx.targets.depthAspectMask(),
    ))[0..1]);
}

/// Transitions depth back from read-only to attachment so the next pass can depth-test and write.
fn depthToAttachmentBarrier(self: *ChunkRenderer, ctx: *const PassContext, src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2) void {
    core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, (&core.makeImageBarrier2(
        ctx.targets.depth.image,
        .depth_stencil_read_only_optimal,
        .depth_stencil_attachment_optimal,
        src_stage,
        src_access,
        depth_write_stages,
        .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true, .color_attachment_write = true },
        ctx.targets.depthAspectMask(),
    ))[0..1]);
}

/// `final` marks the last opaque pass of the frame. With MSAA only it resolves color, since each
/// resolve reads every sample of the screen, and it drops the samples, which nothing reads later.
/// Every pass resolves depth: Hi-Z reads the early pass's, the transparent pass the final one's.
fn recordOpaquePass(self: *ChunkRenderer, ctx: *const PassContext, phase: gpu.Phase, list: u32, final: bool) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordOpaquePass" });
    defer zone.end();

    // The early pass clears depth itself so ZCULL starts from a clear in the pass that tests against it.
    const depth_load: vk.AttachmentLoadOp = if (phase == .early) .clear else .load;
    const clear_color: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 };
    const targets = ctx.targets;
    var color_attachment = core.renderingAttachmentColor(targets.color.view, .load, clear_color);
    var depth_attachment = core.renderingAttachmentDepth(targets.depth.view, .depth_stencil_attachment_optimal, depth_load, 0.0);
    if (targets.msaa) |msaa| {
        const sample_store: vk.AttachmentStoreOp = if (final) .dont_care else .store;
        color_attachment = if (final) core.renderingAttachmentColorResolve(msaa.color.view, targets.color.view, .load, clear_color) else core.renderingAttachmentColor(msaa.color.view, .load, clear_color);
        color_attachment.store_op = sample_store;
        depth_attachment = core.renderingAttachmentDepthResolve(msaa.depth.view, targets.depth.view, .depth_stencil_attachment_optimal, depth_load, 0.0, msaa.depth_resolve_mode);
        depth_attachment.store_op = sample_store;
    }

    self.dev.cmdBeginRendering(ctx.cmd_buffer, &core.renderingInfo(ctx.extent, &.{color_attachment}, &depth_attachment));

    self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.@"opaque");
    core.setDynamicState(self.dev, ctx.cmd_buffer, ctx.extent, .{ .back = true }, .{ .compare_op = .greater, .write = true });
    self.dev.cmdBindDescriptorSets(ctx.cmd_buffer, .graphics, self.pipelines.layout, texture_set, (&self.texture_manager.descriptor_set)[0..1], null);
    self.pushFrameSet(ctx, .graphics, self.pyramid.main, .none);
    self.recordDraw(ctx, gpu.main_view, phase, list);
    // Grass draws in the final pass, so MSAA resolves it with the rest. Only camera-facing faces are emitted.
    if (final and ctx.grass.radius > 0) {
        self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.grass);
        core.setDynamicState(self.dev, ctx.cmd_buffer, ctx.extent, .{}, .{ .compare_op = .greater, .write = true });
        self.recordDraw(ctx, gpu.main_view, phase, gpu.grass_list);
    }

    self.dev.cmdEndRendering(ctx.cmd_buffer);
}

fn recordTransparentPass(self: *ChunkRenderer, ctx: *const PassContext, list: u32) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordTransparentPass" });
    defer zone.end();
    // The pass clears every OIT target, so each starts from UNDEFINED after last frame's composite read. The opaque
    // color is final: the water reflects it here, and the composite reads it after.
    var oit_pre_barriers: [4]vk.ImageMemoryBarrier2 = undefined;
    const oit_images: [3]vk.Image = .{ self.oit.accum.image, self.oit.reveal.image, self.oit.volume_weight.image };
    for (oit_images, oit_pre_barriers[0..3]) |image, *barrier| {
        barrier.* = core.makeImageBarrier2(image, .undefined, .color_attachment_optimal, .{ .fragment_shader = true }, .{ .shader_read = true }, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, .{ .color = true });
    }
    oit_pre_barriers[3] = core.makeImageBarrier2(ctx.targets.color.image, .color_attachment_optimal, .shader_read_only_optimal, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, .{ .fragment_shader = true }, .{ .shader_read = true }, .{ .color = true });
    core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, &oit_pre_barriers);

    const oit_accum_attachment = core.renderingAttachmentColor(self.oit.accum.view, .clear, .{ 0.0, 0.0, 0.0, 1.0 });
    const oit_reveal_attachment = core.renderingAttachmentColor(self.oit.reveal.view, .clear, .{ 0.0, 0.0, 0.0, 0.0 });
    const oit_volume_attachment = core.renderingAttachmentColor(self.oit.volume_weight.view, .clear, .{ 0.0, 0.0, 0.0, 0.0 });
    const oit_depth_attachment = core.renderingAttachmentDepth(ctx.targets.depth.view, .depth_stencil_read_only_optimal, .load, 0.0);
    self.dev.cmdBeginRendering(ctx.cmd_buffer, &core.renderingInfo(ctx.extent, &.{ oit_accum_attachment, oit_reveal_attachment, oit_volume_attachment }, &oit_depth_attachment));

    self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.transparent);
    core.setDynamicState(self.dev, ctx.cmd_buffer, ctx.extent, .{}, .{ .compare_op = .greater_or_equal, .write = false });
    self.dev.cmdBindDescriptorSets(ctx.cmd_buffer, .graphics, self.pipelines.layout, texture_set, (&self.texture_manager.descriptor_set)[0..1], null);

    self.pushFrameSet(ctx, .graphics, self.pyramid.main, .opaque_scene);
    self.recordDraw(ctx, gpu.main_view, .transparent, list);
    if (ctx.clouds.level_count != 0) {
        // One task workgroup per tile of every level; each culls itself against the view and the frame set's depth
        // pyramid. The dynamic state carries over.
        self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.clouds);
        self.pushConstants(ctx, gpu.main_view, .transparent);
        const groups = cloudDispatch(ctx.clouds.tile_count);
        self.dev.cmdDrawMeshTasksEXT(ctx.cmd_buffer, groups[0], groups[1], 1);
    }

    self.dev.cmdEndRendering(ctx.cmd_buffer);
}

/// Composes the opaque scene, the OIT targets, and the volume of the medium the camera sits in into the swapchain
/// image, leaving it ready to present.
fn recordComposition(self: *ChunkRenderer, ctx: *const PassContext) void {
    self.oit.beginComposition(ctx.cmd_buffer, ctx.output_image, ctx.output_view);
    self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.composite);
    core.setDynamicState(self.dev, ctx.cmd_buffer, ctx.extent, .{}, null);
    self.pushFrameSet(ctx, .graphics, self.pyramid.main, .composite);
    self.pushConstants(ctx, gpu.main_view, .transparent);
    self.dev.cmdDraw(ctx.cmd_buffer, core.fullscreen_triangle_vertices, 1, 0, 0);
    self.oit.endComposition(ctx.cmd_buffer, ctx.output_image);
}

test {
    std.testing.refAllDecls(@This());
}

test "pixelRays rebuilds the camera-relative position from pixel and clip w" {
    const extent: vk.Extent2D = .{ .width = 1920, .height = 1080 };
    const front: Vec3f = .{ 0.6, -0.3, -0.742 };
    const projview: [16]f32 = @bitCast(@shuffle(f32, core.computeViewProjection(front, 16.0 / 9.0, 1.2), undefined, projview_transpose_mask));
    const rays = pixelRays(projview, extent);
    const position: [3]f32 = .{ 37.5, -12.25, -41.0 };
    // clip[r] = sum_c projview[c * 4 + r] * (position, 1)[c], as GLSL multiplies.
    var clip: [4]f32 = @splat(0);
    for (&clip, 0..) |*component, r| {
        for (0..4) |c| component.* += projview[c * 4 + r] * (if (c < 3) position[c] else 1.0);
    }
    const pixel: [2]f32 = .{ (clip[0] / clip[3] + 1) * 0.5 * @as(f32, @floatFromInt(extent.width)), (clip[1] / clip[3] + 1) * 0.5 * @as(f32, @floatFromInt(extent.height)) };
    for (position, 0..) |expected, axis| {
        const rebuilt = (pixel[0] * rays[0][axis] + pixel[1] * rays[1][axis] + rays[2][axis]) * clip[3];
        try std.testing.expectApproxEqAbs(expected, rebuilt, 1e-3);
    }
}

test "textureShift matches the per-face uv origin modulo whole blocks" {
    const eyes: [5]f64 = .{ 0.0, 12.3, -7.75, 1_000_000.3, -10_000_000.71 };
    const corners: [3]f64 = .{ 0, -5, 100_000 };
    for (eyes) |eye| for (corners) |corner| {
        const split: gpu.Eye = .init(@splat(@round(eye)), @splat(eye));
        // The removed per-face form: uv = relative position - (corner - eye - 0.5).
        const relative: f64 = 0.37;
        const per_face = relative - (corner - split.position[0] - 0.5);
        const shifted = relative + textureShift(split.fraction[0]);
        const difference = per_face - shifted;
        try std.testing.expectApproxEqAbs(@round(difference), difference, 1e-6);
    };
}

test "projview transpose shuffle matches scalar loop" {
    const src: @Vector(16, f32) = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const shuffled: [16]f32 = @bitCast(@shuffle(f32, src, undefined, projview_transpose_mask));
    var expected: [16]f32 = undefined;
    for (&expected, 0..) |*element, i| element.* = src[(i % 4) * 4 + i / 4];
    try std.testing.expectEqual(expected, shuffled);
}
