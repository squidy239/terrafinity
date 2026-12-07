const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const BackgroundTask = @import("../../../libs/background_task.zig").BackgroundTask;
const ConcurrentHashMap = @import("../../../libs/ConcurrentHashMap.zig").ConcurrentHashMap;
const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const Chunk = @import("../../../world/Chunk.zig");
const World = @import("../../../world/World.zig");
const ChunkPos = World.ChunkPos;
const Renderer = @import("../../../Renderer.zig");
const meshlet = @import("../../meshlet.zig");
const Mesher = @import("../../Mesher.zig");
const core = @import("../core.zig");
const Frustum = @import("../Frustum.zig").Frustum;
const gpu = @import("../gpu.zig");
const GpuProfiler = @import("../tracy_gpu.zig").GpuProfiler;
const DepthPyramid = @import("../occlusion/DepthPyramid.zig").DepthPyramid;
const OitCompositor = @import("../OitCompositor.zig").OitCompositor;
const ShadowRenderer = @import("../shadow/ShadowRenderer.zig").ShadowRenderer;
const BlockMaterials = @import("BlockMaterials.zig").BlockMaterials;
const textures = @import("textures.zig");
const VoxelObject = @import("../../VoxelObject.zig");
const VoxelObjects = @import("VoxelObjects.zig");

const Vec3d = @Vector(3, f64);
const FreedRegion = gpu.GpuRegionAllocator.FreedRegion;
const Vec3f = @Vector(3, f32);

const task_shader_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("chunk_task_spv")));
const mesh_shader_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("chunk_mesh_spv")));
const fragment_shader_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("frag_spv")));
const transparent_frag_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("trans_frag_spv")));
const instance_cull_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("instance_cull_spv")));
const list_finalize_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("list_finalize_spv")));
const voxelize_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("voxelize_spv")));
const composite_vert_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("comp_vert_spv")));
const composite_frag_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("comp_frag_spv")));
const grass_task_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("grass_task_spv")));
const grass_mesh_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("grass_mesh_spv")));
const grass_wind_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("grass_wind_spv")));
const clouds_comp_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("clouds_comp_spv")));
const clouds_task_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("clouds_task_spv")));
const clouds_mesh_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("clouds_mesh_spv")));

/// The voxel clouds' heightfield lattice in device memory (clouds.glsl), which clouds.comp rewrites every frame before
/// any read. Like `GrassWind`, one buffer serves every frame slot. It grows to what the frame's clouds need
/// (`ensureCloudCapacity`).
const CloudBuffers = struct {
    memory: *gpu.GpuMemory,
    lattice: []u32,
    /// Set once a growth failed for lack of memory, so the warning shows once.
    warned_out_of_memory: bool = false,

    /// The lattice points the buffer starts with, which the default clouds fit.
    const initial_points = 1 << 16;

    fn init(memory: *gpu.GpuMemory) !CloudBuffers {
        return .{ .memory = memory, .lattice = try memory.gpuOnly().alloc(u32, initial_points) };
    }

    fn deinit(self: CloudBuffers) void {
        self.memory.gpuOnly().free(self.lattice);
    }

    /// Grows the lattice to hold `params`, with half again as much to spare, once every submitted frame finished with
    /// the old one. Call it on the frame thread before recording.
    fn ensureCapacity(self: *CloudBuffers, vk_ctx: *VulkanContext, params: gpu.CloudParams) !void {
        const points: usize = params.lattice_points;
        if (points <= self.lattice.len) return;
        const alloc = self.memory.gpuOnly();
        const lattice = try alloc.alloc(u32, points + points / 2);
        errdefer alloc.free(lattice);
        try vk_ctx.waitSubmittedFrames();
        alloc.free(self.lattice);
        self.lattice = lattice;
    }

    /// Fills in the buffer addresses of the frame's `params`.
    fn address(self: CloudBuffers, dev: DeviceProxy, params: gpu.CloudParams) gpu.CloudParams {
        var result = params;
        result.lattice = self.memory.deviceAddress(dev, .gpu_only, self.lattice.ptr);
        return result;
    }
};

/// The grass wind grid in device memory, which grass_wind.comp writes and grass.mesh reads later in the same frame. One
/// buffer serves every frame slot: the frame reset's barriers order the previous frame's reads before the next write.
const GrassWind = struct {
    memory: *gpu.GpuMemory,
    cells: []u32,
    address: u64,

    fn init(memory: *gpu.GpuMemory, dev: DeviceProxy) !GrassWind {
        const cells = try memory.gpuOnly().alloc(u32, gpu.grass_wind_max_cells * gpu.grass_wind_max_cells);
        return .{ .memory = memory, .cells = cells, .address = memory.deviceAddress(dev, .gpu_only, cells.ptr) };
    }

    fn deinit(self: GrassWind) void {
        self.memory.gpuOnly().free(self.cells);
    }
};

const RenderBufferKey = union(enum) {
    @"opaque": ChunkPos,
    transparent: ChunkPos,

    fn chunkPos(key: RenderBufferKey) ChunkPos {
        return switch (key) {
            inline else => |position| position,
        };
    }
};

const batch_size = 64;
const pending_queue_size = 512;
/// Stack scratch for one chunk's meshing. Larger meshes spill to the fallback allocator.
const mesh_scratch_bytes = 64 * 1024;

const SubmissionBatch = struct {
    entries: [batch_size]Entry = undefined,
    count: usize = 0,
    mutex: std.Io.Mutex = .init,

    /// One mesh replacement: a clear has no upload, and an upload always owns a pool and command buffer.
    const Entry = struct {
        chunk_pos: ChunkPos,
        upload: ?Upload,
    };

    const Upload = struct {
        borrowed: gpu.CommandPoolReservoir.Borrowed,
        opaque_mesh: ?gpu.UploadResult,
        transparent_mesh: ?gpu.UploadResult,
    };
};

const PendingMeshUpload = struct {
    timeline_value: u64,
    entry: SubmissionBatch.Entry,
};

const RetiredMeshEntry = struct {
    mesh: gpu.MeshBuffer,
    graphics_timeline_value: u64,
    /// Whether the retirement frees the mesh's candidate slot once the graphics timeline passes.
    free_index: bool,
};

/// Scene effect of a completed upload, applied by publishPending in the frame's GPU-idle window.
const Publication = union(enum) {
    /// Uploaded mesh to publish at the key.
    retire: struct {
        mesh: gpu.MeshBuffer,
        key: RenderBufferKey,
    },
    /// No mesh arrived for the key: drop whatever sits there.
    remove: RenderBufferKey,
    /// A retired mesh's candidate slot is safe to free now.
    free_index: u32,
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
allocator: std.mem.Allocator,
dev: DeviceProxy,
uploader: *gpu.MeshUploader,
scene: *gpu.MeshletScene,
oit: *OitCompositor,
shadow: *ShadowRenderer,
pyramid: *DepthPyramid,

texture_manager: textures.TextureManager,
block_materials: BlockMaterials,
voxel_objects: VoxelObjects,
grass_wind: GrassWind,
cloud_buffers: CloudBuffers,
pipelines: Pipelines = .{},
meshes: ConcurrentHashMap(RenderBufferKey, gpu.MeshBuffer, std.hash_map.AutoContext(RenderBufferKey), 32),
pending_uploads_queue: std.Io.Queue(PendingMeshUpload) = undefined,
pending_uploads_queue_buffer: [pending_queue_size]PendingMeshUpload = undefined,
peeked_upload: ?PendingMeshUpload = null,
submission_batch: SubmissionBatch = .{},
/// Held from taking a batch until the batch queues its entries, so batches reach the pending queue in order.
submit_order_mutex: std.Io.Mutex = .init,
retire_mutex: std.Io.Mutex = .init,
retired_meshes_mutex: std.Io.Mutex = .init,
retired_meshes: std.ArrayList(RetiredMeshEntry) = undefined,
/// Recorded publications, under `retire_mutex`.
pending_publications: std.ArrayList(Publication) = undefined,
/// Frame-thread-only backlog in record order. Publications before `publish_head` already applied.
publish_scratch: std.ArrayList(Publication) = undefined,
publish_head: usize = 0,
/// Frame-thread-only: the keys that hold a mesh once every taken publication applies. At a
/// remove's turn it matches `meshes`, so it drops a remove of any other key without applying it.
shown_keys: KeySet = .empty,
/// Frame-thread-only: frames in a row whose take found `retire_mutex` held.
take_skips: u8 = 0,
/// Frame-thread-only: the whole-block world point static instance origins count from (`gpu.Eye`). `rebase` keeps it
/// within `rebase_distance` of the camera.
anchor: Vec3d = @splat(0),
drain_task: BackgroundTask(drainOnce) = .{},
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
        .allocator = allocator,
        .dev = vk_ctx.dev,
        .uploader = uploader,
        .scene = scene,
        .oit = oit,
        .shadow = shadow,
        .pyramid = pyramid,
        .meshes = .init,
        .retired_meshes = .empty,
        .pending_publications = .empty,
        .publish_scratch = .empty,
        .texture_manager = undefined,
        .block_materials = undefined,
        .voxel_objects = undefined,
        .grass_wind = undefined,
        .cloud_buffers = undefined,
    };

    self.pending_uploads_queue = std.Io.Queue(PendingMeshUpload).init(&self.pending_uploads_queue_buffer);

    self.uploader.setFlush(self, &flushUploads);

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

    self.grass_wind = try .init(memory, vk_ctx.dev);
    errdefer self.grass_wind.deinit();

    self.cloud_buffers = try .init(memory);
    errdefer self.cloud_buffers.deinit();

    try self.createLayoutAndComputePipelines();
}

/// Cancels and awaits the background drain. Does nothing when none runs. Teardown calls it before
/// waiting for device idle, since the drain submits on the transfer queue.
pub fn stopDrain(self: *ChunkRenderer, io: std.Io) void {
    self.drain_task.cancel(io);
}

/// Frees every pending, retired, and shown resource, then the pipelines and loaded assets.
pub fn deinit(self: *ChunkRenderer, io: std.Io) void {
    // Stop the background drain before touching any state it shares with the queues.
    self.stopDrain(io);

    // Every region belongs to the shared face buffer. Collect them and free with one sorted merge, so teardown does
    // not pay a sorted insert (and memmove) per mesh.
    var regions: std.ArrayList(FreedRegion) = .empty;
    defer regions.deinit(self.allocator);

    if (self.peeked_upload) |pending| self.collectPendingUpload(pending, &regions);
    while (true) {
        var buf: PendingMeshUpload = undefined;
        const got = self.pending_uploads_queue.getUncancelable(io, (&buf)[0..1], 0) catch unreachable;
        if (got == 0) break;
        self.collectPendingUpload(buf, &regions);
    }
    for (self.retired_meshes.items) |entry| appendTeardownRegion(self.allocator, &regions, entry.mesh);
    self.retired_meshes.deinit(self.allocator);
    collectPublications(self.allocator, self.pending_publications.items, &regions);
    self.pending_publications.deinit(self.allocator);
    // publishPending keeps unapplied publications here. Collect those meshes too.
    collectPublications(self.allocator, self.publish_scratch.items[self.publish_head..], &regions);
    self.publish_scratch.deinit(self.allocator);
    self.shown_keys.deinit(self.allocator);

    var it = self.meshes.iterator();
    defer it.deinit(io);
    while (it.next(io) catch unreachable) |entry| appendTeardownRegion(self.allocator, &regions, entry.value_ptr.*);
    self.meshes.deinit(io, self.allocator);

    self.uploader.freeMeshRegions(io, regions.items);

    self.destroyPipelines();

    self.cloud_buffers.deinit();
    self.grass_wind.deinit();
    self.voxel_objects.deinit();
    self.block_materials.deinit();
    self.texture_manager.deinit();
}

fn appendTeardownRegion(allocator: std.mem.Allocator, regions: *std.ArrayList(FreedRegion), mesh: gpu.MeshBuffer) void {
    regions.append(allocator, .{ .offset = mesh.byte_offset, .length = mesh.byte_count }) catch @panic("ChunkRenderer.deinit: out of memory collecting meshes");
}

/// Releases a pending upload's pool and collects its regions for the teardown free. The command buffer is already
/// finished: stopDrain and the device-idle wait ran first.
fn collectPendingUpload(self: *ChunkRenderer, pending: PendingMeshUpload, regions: *std.ArrayList(FreedRegion)) void {
    const upload = pending.entry.upload orelse return;
    if (upload.opaque_mesh) |half| appendTeardownRegion(self.allocator, regions, half.mesh);
    if (upload.transparent_mesh) |half| appendTeardownRegion(self.allocator, regions, half.mesh);
    self.uploader.returnPool(upload.borrowed);
}

fn destroyPipelines(self: *ChunkRenderer) void {
    const vkalloc = &self.vk_ctx.vkalloc;
    if (self.pipelines.shadow) |*shadow| core.destroyIfValid(self.dev, &shadow.pipeline, vkalloc);
    self.pipelines.shadow = null;
    for ([_]*vk.Pipeline{ &self.pipelines.@"opaque", &self.pipelines.transparent, &self.pipelines.grass, &self.pipelines.composite, &self.pipelines.instance_cull, &self.pipelines.list_finalize, &self.pipelines.voxelize, &self.pipelines.grass_wind, &self.pipelines.clouds_build, &self.pipelines.clouds }) |pipeline| core.destroyIfValid(self.dev, pipeline, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.layout, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.frame_set_layout, vkalloc);
}

fn collectPublications(allocator: std.mem.Allocator, publications: []const Publication, regions: *std.ArrayList(FreedRegion)) void {
    for (publications) |publication| switch (publication) {
        .retire => |r| appendTeardownRegion(allocator, regions, r.mesh),
        else => {},
    };
}

fn flushUploads(ctx: *anyopaque, io: std.Io) !void {
    const self: *ChunkRenderer = @ptrCast(@alignCast(ctx));
    try self.processPendingUploads(io);
}

/// Meshes one chunk and records its upload.
pub fn addChunk(self: *ChunkRenderer, io: std.Io, chunk_pos: ChunkPos, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "addChunk" });
    defer zone.end();

    var buffer: [mesh_scratch_bytes]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&buffer, self.allocator);
    var output: Mesher.Output = .{};
    defer output.deinit(bfa.allocator());
    {
        const zone_mesh = tracy.Zone.begin(.{ .src = @src(), .name = "mesh" });
        defer zone_mesh.end();
        try Mesher.mesh(bfa.allocator(), encoding, neighbor_faces, self.block_materials.grassBlocks(), &output);
    }

    try self.addMesh(io, chunk_pos, output.get(.@"opaque"), output.get(.transparent));
}

/// Clears both mesh halves at the position through the upload batch.
pub fn removeChunk(self: *ChunkRenderer, io: std.Io, chunk_pos: ChunkPos) !void {
    const empty: meshlet.Mesh = .{};
    try self.addMesh(io, chunk_pos, &empty, &empty);
}

/// Returns true when an opaque or transparent mesh currently exists at the position.
pub fn hasMesh(self: *ChunkRenderer, io: std.Io, chunk_pos: ChunkPos) bool {
    return self.meshes.get(io, .{ .@"opaque" = chunk_pos }) != null or
        self.meshes.get(io, .{ .transparent = chunk_pos }) != null;
}

/// Records an upload of both mesh halves, or a clear when both hold no meshlet.
pub fn addMesh(self: *ChunkRenderer, io: std.Io, chunk_pos: ChunkPos, opaque_mesh: *const meshlet.Mesh, transparent_mesh: *const meshlet.Mesh) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "addMesh" });
    defer zone.end();

    // Skip acquisition when empty, but still join the batch so the clear cannot overtake an earlier upload.
    if (opaque_mesh.meshletCount() == 0 and transparent_mesh.meshletCount() == 0) {
        return self.appendToBatch(io, .{ .chunk_pos = chunk_pos, .upload = null });
    }

    // Acquire every bounded resource up front, so past this point the upload never blocks on acquisition.
    const reservation = blk: {
        const zone_reserve = tracy.Zone.begin(.{ .src = @src(), .name = "reserve_upload" });
        defer zone_reserve.end();
        break :blk try self.uploader.reserveUpload(io, .{ opaque_mesh.byteCount(), transparent_mesh.byteCount() });
    };
    // Until the reservation reaches the batch, this call owns the pool, staging, and face regions.
    errdefer self.uploader.cancelReservation(io, reservation);

    const cmd = reservation.borrowed.cmd;

    try self.dev.resetCommandPool(reservation.borrowed.pool, .{});

    try self.dev.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true }, .p_inheritance_info = null });

    const opaque_res = if (opaque_mesh.meshletCount() > 0) self.recordMeshUpload(opaque_mesh, cmd, reservation.staging[0].?, reservation.regions[0].?) else null;
    const transparent_res = if (transparent_mesh.meshletCount() > 0) self.recordMeshUpload(transparent_mesh, cmd, reservation.staging[1].?, reservation.regions[1].?) else null;

    try self.dev.endCommandBuffer(cmd);

    try self.appendToBatch(io, .{ .chunk_pos = chunk_pos, .upload = .{ .borrowed = reservation.borrowed, .opaque_mesh = opaque_res, .transparent_mesh = transparent_res } });
    self.uploader.closeReservation();
}

/// Adds `entry` to the submission batch.
fn appendToBatch(self: *ChunkRenderer, io: std.Io, entry: SubmissionBatch.Entry) !void {
    const batch = &self.submission_batch;
    while (true) {
        const zone_batch = tracy.Zone.begin(.{ .src = @src(), .name = "addMesh_lock_batch" });
        batch.mutex.lockUncancelable(io);
        zone_batch.end();
        if (batch.count < batch_size) break;
        batch.mutex.unlock(io);
        // The batch is full: flush outside the lock, since submit can block on the GPU.
        try self.submitBatch(io);
    }
    defer batch.mutex.unlock(io);

    batch.entries[batch.count] = entry;
    batch.count += 1;
}

/// Fills the pre-reserved staging slice and records the copy into the pre-reserved face region.
fn recordMeshUpload(self: *ChunkRenderer, mesh: *const meshlet.Mesh, cmd: vk.CommandBuffer, staging_slice: []u8, face_alloc: gpu.GpuRegionAllocator.AllocResult) gpu.UploadResult {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordMeshUpload" });
    defer zone.end();

    const buffer_size: vk.DeviceSize = mesh.byteCount();
    @memcpy(staging_slice, std.mem.sliceAsBytes(mesh.words.items));

    const staging_info = self.uploader.stagingBinding(staging_slice);

    const face_buf = face_alloc.buffer;
    const dst_offset = face_alloc.buffer_offset + face_alloc.offset;

    // Hazard barrier: prior writes to this possibly reused region must finish before the copy overwrites it.
    core.pipelineBarrier(cmd, self.dev, vk.BufferMemoryBarrier2, (&core.makeBufferBarrier2(face_buf, dst_offset, buffer_size, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .all_transfer = true }, .{ .transfer_write = true }))[0..1]);

    self.dev.cmdCopyBuffer2(cmd, &.{
        .src_buffer = staging_info.buffer,
        .dst_buffer = face_buf,
        .region_count = 1,
        .p_regions = (&vk.BufferCopy2{
            .src_offset = staging_info.offset,
            .dst_offset = dst_offset,
            .size = buffer_size,
        })[0..1],
    });

    // Release: make the copy's writes available to the graphics queue's later acquire.
    core.pipelineBarrier(cmd, self.dev, vk.BufferMemoryBarrier2, (&core.makeBufferBarrier2(face_buf, dst_offset, buffer_size, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .all_transfer = true }, .{}))[0..1]);

    return .{
        .mesh = .{
            .byte_offset = face_alloc.offset,
            .byte_count = buffer_size,
            .group_ends = mesh.group_ends,
            .gpu_index = 0,
        },
        .staging_slice = staging_slice,
        .safe_graphics = face_alloc.safe_graphics,
    };
}

fn submitBatch(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "submitBatch" });
    defer zone.end();

    // Otherwise another flush could queue a later batch first and reorder a position's uploads.
    self.submit_order_mutex.lockUncancelable(io);
    defer self.submit_order_mutex.unlock(io);

    var batch_entries: [batch_size]SubmissionBatch.Entry = undefined;
    const count = self.takeBatch(io, &batch_entries);
    if (count == 0) return;
    try self.submitEntries(io, batch_entries[0..count]);
}

/// Swaps the submission batch out under its lock and returns its entry count. Submit and pushes run outside the lock and can block.
fn takeBatch(self: *ChunkRenderer, io: std.Io, entries: *[batch_size]SubmissionBatch.Entry) usize {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "submitBatch_lock" });
    defer zone.end();

    const batch = &self.submission_batch;
    batch.mutex.lockUncancelable(io);
    defer batch.mutex.unlock(io);
    // Copy only the used prefix: another thread must be free to fill the cleared batch while the
    // submitted copies run. The tail stays undefined.
    const count = batch.count;
    @memcpy(entries[0..count], batch.entries[0..count]);
    batch.count = 0;
    return count;
}

/// Submits one taken batch on the transfer queue and queues its entries for publishing.
fn submitEntries(self: *ChunkRenderer, io: std.Io, entries: []const SubmissionBatch.Entry) !void {
    // Wait only on the batch's oldest reused region, so fresh regions drain ungated.
    var max_safe_graphics: u64 = 0;
    var cmds: [batch_size]vk.CommandBuffer = undefined;
    var cmd_count: usize = 0;
    for (entries) |entry| if (entry.upload) |upload| {
        cmds[cmd_count] = upload.borrowed.cmd;
        cmd_count += 1;
        if (upload.opaque_mesh) |half| max_safe_graphics = @max(max_safe_graphics, half.safe_graphics);
        if (upload.transparent_mesh) |half| max_safe_graphics = @max(max_safe_graphics, half.safe_graphics);
    };

    // A clears-only batch submits nothing and gets the newest transfer value, so it retires last.
    const next_val = self.uploader.submitToTransferQueue(io, cmds[0..cmd_count], max_safe_graphics) catch |err| {
        // The submit failed, so staging, regions, and pools can be released safely.
        for (entries) |entry| if (entry.upload) |upload| {
            if (upload.opaque_mesh) |half| self.cancelUpload(io, half);
            if (upload.transparent_mesh) |half| self.cancelUpload(io, half);
            self.uploader.returnPool(upload.borrowed);
        };
        return err;
    };

    // Bind every slice before pushing any item, or retire stops at the first unbound staging entry.
    for (entries) |entry| if (entry.upload) |upload| {
        if (upload.opaque_mesh) |half| self.uploader.bindStaging(io, half.staging_slice, next_val);
        if (upload.transparent_mesh) |half| self.uploader.bindStaging(io, half.staging_slice, next_val);
    };

    for (entries, 0..) |entry, queued| {
        self.pushPendingUpload(io, .{ .timeline_value = next_val, .entry = entry }) catch |err| {
            self.destroyUnqueuedUploads(io, entries[queued..], next_val);
            return err;
        };
    }
}

/// Frees submitted entries that never reached the pending queue. Their command buffers may still
/// run, so the pools go back only after the transfer finishes. Their staging is bound and retires normally.
fn destroyUnqueuedUploads(self: *ChunkRenderer, io: std.Io, entries: []const SubmissionBatch.Entry, timeline_value: u64) void {
    const result = self.dev.waitSemaphores(&.{
        .semaphore_count = 1,
        .p_semaphores = (&self.vk_ctx.transfer_semaphore)[0..1],
        .p_values = (&timeline_value)[0..1],
    }, gpu.transfer_wait_timeout_ns) catch .timeout;
    if (result != .success) {
        std.log.err("ChunkRenderer: transfer {d} did not finish; leaking {d} unqueued uploads", .{ timeline_value, entries.len });
        return;
    }
    for (entries) |entry| self.destroyPendingUpload(io, .{ .timeline_value = timeline_value, .entry = entry });
}

fn pushPendingUpload(self: *ChunkRenderer, io: std.Io, pending: PendingMeshUpload) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "pushPendingUpload" });
    defer zone.end();

    while (true) {
        if (try self.pending_uploads_queue.put(io, &.{pending}, 0) == 1) return;
        // The queue is full. A retire pass frees a slot or peeks the front. Either way the next put fits.
        try self.retireCompletedUploads(io);
        // Writers set this under retire_mutex. Read a stable copy under the same lock.
        self.retire_mutex.lockUncancelable(io);
        const front = self.peeked_upload;
        self.retire_mutex.unlock(io);
        if (front) |front_upload| {
            // The front item is the oldest pending transfer, so submitted work already satisfies a wait on its value.
            const result = try self.dev.waitSemaphores(&.{
                .semaphore_count = 1,
                .p_semaphores = (&self.vk_ctx.transfer_semaphore)[0..1],
                .p_values = (&front_upload.timeline_value)[0..1],
            }, gpu.transfer_wait_timeout_ns);
            if (result != .success) std.log.warn("ChunkRenderer: pending upload queue stalled waiting for transfer value {d}; GPU may be stuck", .{front_upload.timeline_value});
        }
    }
}

fn destroyMeshBuffer(self: *ChunkRenderer, io: std.Io, mesh: gpu.MeshBuffer) void {
    self.uploader.freeMesh(io, mesh, self.vk_ctx.frame_number.load(.acquire));
}

fn cancelUpload(self: *ChunkRenderer, io: std.Io, result: gpu.UploadResult) void {
    self.uploader.cancelStaging(io, result.staging_slice);
    self.destroyMeshBuffer(io, result.mesh);
}

fn destroyPendingUpload(self: *ChunkRenderer, io: std.Io, pending: PendingMeshUpload) void {
    const upload = pending.entry.upload orelse return;
    if (upload.opaque_mesh) |half| self.destroyMeshBuffer(io, half.mesh);
    if (upload.transparent_mesh) |half| self.destroyMeshBuffer(io, half.mesh);
    self.uploader.returnPool(upload.borrowed);
}

/// Reserves capacity for one retirement before a map mutation, so its later append cannot fail.
fn reserveRetiredMeshes(self: *ChunkRenderer, io: std.Io, count: usize) !void {
    if (count == 0) return;
    self.retired_meshes_mutex.lockUncancelable(io);
    defer self.retired_meshes_mutex.unlock(io);
    try self.retired_meshes.ensureUnusedCapacity(self.allocator, count);
}

/// Appends a retirement. The caller must have reserved its slot first.
fn enqueueRetiredMesh(self: *ChunkRenderer, io: std.Io, mesh: gpu.MeshBuffer, free_index: bool) void {
    const retire_frame = self.vk_ctx.frame_number.load(.acquire);
    // The drain task frees entries while the frame publishes, so the list has its own lock.
    self.retired_meshes_mutex.lockUncancelable(io);
    defer self.retired_meshes_mutex.unlock(io);
    self.retired_meshes.appendAssumeCapacity(.{
        .mesh = mesh,
        .graphics_timeline_value = retire_frame + VulkanContext.max_frames_in_flight,
        .free_index = free_index,
    });
}

/// Records one half of a completed upload for publishPending. Callers hold `retire_mutex`
/// and reserve before appending.
fn recordHalf(self: *ChunkRenderer, key: RenderBufferKey, upload: ?gpu.UploadResult) void {
    self.pending_publications.appendAssumeCapacity(if (upload) |half| .{ .retire = .{ .mesh = half.mesh, .key = key } } else .{ .remove = key });
}

fn applyRemoveUpload(self: *ChunkRenderer, io: std.Io, key: RenderBufferKey) !void {
    const removed = self.meshes.fetchRemove(io, key);
    if (removed) |old_mesh| {
        self.scene.markInactive(old_mesh.gpu_index);
        self.enqueueRetiredMesh(io, old_mesh, true);
        self.markShadowCaster(key);
    }
}

/// Where a chunk's mesh sits in the world.
const ChunkPlacement = struct {
    /// Absolute position of block (0, 0, 0)'s center.
    origin: Vec3d,
    /// Blocks per voxel.
    scale: f32,

    fn of(chunk_pos: ChunkPos) ChunkPlacement {
        const ratio = ChunkPos.levelToBlockRatioFloat(chunk_pos.level);
        const scale = ChunkPos.toScale(chunk_pos.level);
        // Bias by (scale-1)/2 blocks so each coarse voxel contains its children and levels share one face grid.
        const origin = @as(Vec3d, @floatFromInt(chunk_pos.position)) * @as(Vec3d, @splat(ratio)) +
            @as(Vec3d, @splat(0.5 * (@as(f64, scale) - 1.0)));
        return .{ .origin = origin, .scale = scale };
    }

    /// The box the mesh's faces span: half a voxel around every block center.
    fn bounds(self: ChunkPlacement) [2]Vec3d {
        const scale: f64 = self.scale;
        return .{ self.origin - @as(Vec3d, @splat(0.5 * scale)), self.origin + @as(Vec3d, @splat((@as(f64, World.ChunkSize) - 0.5) * scale)) };
    }

    /// The instance origin: exact in f32 within `rebase_distance` of the whole-block `anchor`, down to the finest
    /// level's 1/512-block lattice. Coarse chunks millions of blocks away round to a fraction of their voxel.
    fn anchored(self: ChunkPlacement, anchor: Vec3d) Vec3f {
        return @floatCast(self.origin - anchor);
    }
};

/// How far the camera may move from the scene anchor before `rebase` moves it. The eye's whole blocks stay exact in
/// f32, and the finest level's origins (multiples of 1/512 block) stay exact within twice this distance.
const rebase_distance: f64 = 8192;

/// The frame's eye against the scene anchor. When the camera moves `rebase_distance` from the anchor, re-centers
/// it on the camera and rewrites every published instance origin, one full instance upload. Call it on the frame
/// thread after `publishPending` and before recording, like every other instance write.
pub fn rebase(self: *ChunkRenderer, io: std.Io, view_pos: Vec3d) gpu.Eye {
    if (@reduce(.Max, @abs(view_pos - self.anchor)) > rebase_distance) {
        self.anchor = @round(view_pos);
        // Every origin must follow the anchor, so the walk cannot stop halfway.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        var it = self.meshes.iterator();
        defer it.deinit(io);
        while (it.next(io) catch unreachable) |entry| {
            self.scene.setInstanceOrigin(entry.value_ptr.gpu_index, ChunkPlacement.of(entry.key_ptr.chunkPos()).anchored(self.anchor));
        }
    }
    return .init(self.anchor, view_pos);
}

/// Opaque meshes cast shadows: a change dirties the shadow tiles under the chunk.
fn markShadowCaster(self: *ChunkRenderer, key: RenderBufferKey) void {
    if (key != .@"opaque") return;
    const placement: ChunkPlacement = .of(key.@"opaque");
    const box = placement.bounds();
    self.shadow.markCasterChanged(box[0], box[1], placement.scale * World.ChunkSize);
}

fn applyRetireUpload(self: *ChunkRenderer, io: std.Io, new_mesh_in: gpu.MeshBuffer, key: RenderBufferKey) !void {
    var new_mesh = new_mesh_in;
    const placement: ChunkPlacement = .of(key.chunkPos());
    const origin = placement.anchored(self.anchor);

    // The frame thread is the map's only writer, so the put replaces exactly `existing`. A
    // replacement keeps the old mesh's slot.
    const existing = self.meshes.get(io, key);
    new_mesh.gpu_index = if (existing) |old_mesh| old_mesh.gpu_index else try self.scene.allocIndex();
    _ = self.meshes.fetchPut(io, self.allocator, key, new_mesh) catch |err| {
        // Roll back so a retry starts clean, or the index leaks.
        if (existing == null) self.scene.releaseInstance(new_mesh.gpu_index);
        return err;
    };
    self.scene.writeInstance(new_mesh, key == .transparent, origin, placement.scale);
    if (existing) |old_mesh| self.enqueueRetiredMesh(io, old_mesh, false);
    self.markShadowCaster(key);
}

fn retireCompletedUploads(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "retireCompletedUploads" });
    defer zone.end();

    self.retire_mutex.lockUncancelable(io);
    defer self.retire_mutex.unlock(io);

    const current_transfer_val = try self.dev.getSemaphoreCounterValue(self.vk_ctx.transfer_semaphore);
    self.uploader.retireStaging(io, current_transfer_val);

    while (true) {
        const pending = self.peeked_upload orelse blk: {
            var pending_buffer: PendingMeshUpload = undefined;
            const got = try self.pending_uploads_queue.get(io, (&pending_buffer)[0..1], 0);
            if (got == 0) return;
            break :blk pending_buffer;
        };

        // An unfinished or unrecordable item stays as the peek so ordering holds.
        self.peeked_upload = pending;
        if (current_transfer_val < pending.timeline_value) return;
        // Reserve two records first.
        try self.pending_publications.ensureUnusedCapacity(self.allocator, 2);
        const upload = pending.entry.upload;
        self.recordHalf(.{ .@"opaque" = pending.entry.chunk_pos }, if (upload) |u| u.opaque_mesh else null);
        self.recordHalf(.{ .transparent = pending.entry.chunk_pos }, if (upload) |u| u.transparent_mesh else null);

        if (upload) |u| self.uploader.returnPool(u.borrowed);
        self.peeked_upload = null;
    }
}

/// Time the stream backlog may take per frame: a teleport can publish thousands at once, and the rest
/// carry over in streamer order. A time rather than a count keeps the drain rate proportional to cost.
const publish_budget_ns = 250 * std.time.ns_per_us;
const publish_reserve_batch = 64;
/// Frames in a row a take may skip while another task holds `retire_mutex`, before it waits instead.
const max_take_skips = 4;

/// Applies completed uploads in the frame's GPU-idle window. The next frame retries a failed apply.
pub fn publishPending(self: *ChunkRenderer, io: std.Io) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "publishPending" });
    defer zone.end();

    self.takePublications(io);
    self.applyBacklog(io);
}

/// Moves the drain's publications behind the unapplied backlog.
fn takePublications(self: *ChunkRenderer, io: std.Io) void {
    const start = self.publish_scratch.items.len;
    {
        // A retire pass can hold the lock for milliseconds, so skip a take rather than stall
        // the frame, but wait once `max_take_skips` frames in a row skipped so nothing starves.
        if (!self.retire_mutex.tryLock()) {
            if (self.take_skips < max_take_skips) {
                self.take_skips += 1;
                return;
            }
            self.retire_mutex.lockUncancelable(io);
        }
        self.take_skips = 0;
        defer self.retire_mutex.unlock(io);
        const recorded = &self.pending_publications;
        // A failed reserve leaves the publications with the drain until a later frame. Each
        // taken publication adds at most one shown key.
        self.shown_keys.ensureUnusedCapacity(self.allocator, @intCast(recorded.items.len)) catch return;
        if (start == 0) {
            // Swap whole lists, never steal a slice: the drain keeps appending to its own buffer.
            std.mem.swap(std.ArrayList(Publication), &self.publish_scratch, recorded);
        } else {
            self.publish_scratch.appendSlice(self.allocator, recorded.items) catch return;
            recorded.clearRetainingCapacity();
        }
    }
    const kept = dropNoOpRemoves(&self.shown_keys, self.publish_scratch.items[start..]);
    self.publish_scratch.items.len = start + kept;
}

const KeySet = std.AutoHashMapUnmanaged(RenderBufferKey, void);

/// Tracks the keys the newly taken publications leave shown, in record order, and compacts
/// `taken` to the publications that change something: a remove of a key that is not shown
/// would remove nothing. `shown` must have room for one insert per publication.
fn dropNoOpRemoves(shown: *KeySet, taken: []Publication) usize {
    var kept: usize = 0;
    for (taken) |publication| {
        switch (publication) {
            .retire => |retire| shown.putAssumeCapacity(retire.key, {}),
            .remove => |key| if (!shown.remove(key)) continue,
            .free_index => {},
        }
        taken[kept] = publication;
        kept += 1;
    }
    return kept;
}

/// Applies publications in record order until `publish_budget_ns` runs out.
fn applyBacklog(self: *ChunkRenderer, io: std.Io) void {
    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + publish_budget_ns;
    // Each publication retires at most one mesh. Reserving a batch at a time takes one lock per
    // batch and keeps every append below infallible.
    var reserved: usize = 0;
    while (self.publish_head < self.publish_scratch.items.len) {
        if (reserved == 0) {
            self.reserveRetiredMeshes(io, publish_reserve_batch) catch |err| return logPublishRetry(err);
            reserved = publish_reserve_batch;
        }
        self.applyPublication(io, self.publish_scratch.items[self.publish_head]) catch |err| {
            logPublishRetry(err);
            break;
        };
        self.publish_head += 1;
        reserved -= 1;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) break;
    }
    self.compactBacklog();
}

/// Drops the applied prefix once it outgrows the rest, so each publication moves O(1) times.
fn compactBacklog(self: *ChunkRenderer) void {
    const remaining = self.publish_scratch.items.len - self.publish_head;
    if (remaining > self.publish_head) return;
    @memmove(self.publish_scratch.items[0..remaining], self.publish_scratch.items[self.publish_head..]);
    self.publish_scratch.items.len = remaining;
    self.publish_head = 0;
}

fn logPublishRetry(err: anyerror) void {
    std.log.err("ChunkRenderer: publication failed (error {s}); retrying next frame", .{@errorName(err)});
}

fn applyPublication(self: *ChunkRenderer, io: std.Io, publication: Publication) !void {
    switch (publication) {
        .retire => |r| try self.applyRetireUpload(io, r.mesh, r.key),
        .remove => |key| try self.applyRemoveUpload(io, key),
        .free_index => |gpu_index| self.scene.releaseInstance(gpu_index),
    }
}

/// Submits the pending upload batch and retires completed transfers. Runs on the drain
/// task or the uploader's flush, never on the frame path.
fn processPendingUploads(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "processPendingUploads" });
    defer zone.end();

    try self.submitBatch(io);
    try self.retireCompletedUploads(io);
}

/// Submits the pending upload batch without retiring completed transfers.
pub fn flushPendingUploads(self: *ChunkRenderer, io: std.Io) !void {
    try self.submitBatch(io);
}

/// One drain pass on a background task: flush the batch, retire completed uploads, free
/// retired GPU resources. Scene writes go through `publishPending`.
fn drainOnce(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "drainOnce" });
    defer zone.end();

    try self.processPendingUploads(io);
    try self.processRetired(io);
}

/// Reaps the finished drain pass, returning its error, and dispatches the next. The frame never waits on a
/// running pass.
pub fn restartDrain(self: *ChunkRenderer, io: std.Io) !void {
    if (self.drain_task.is_running.load(.seq_cst)) return;
    try self.drain_task.start(io, .{ self, io });
}

/// Retires GPU resources once the graphics timeline passes their recorded frame.
fn processRetired(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "processRetired" });
    defer zone.end();

    self.retire_mutex.lockUncancelable(io);
    defer self.retire_mutex.unlock(io);

    const current_graphics_val = try self.dev.getSemaphoreCounterValue(self.vk_ctx.graphics_timeline_semaphore);

    self.uploader.processRetiredFaceBuffers(io, current_graphics_val);

    const items = &self.retired_meshes;
    self.retired_meshes_mutex.lockUncancelable(io);
    defer self.retired_meshes_mutex.unlock(io);
    var i: usize = items.items.len;
    while (i > 0) {
        i -= 1;
        const entry = items.items[i];
        if (current_graphics_val >= entry.graphics_timeline_value) {
            if (entry.free_index) {
                // Freeing a slot writes the candidate buffer, so route it through publishPending.
                self.pending_publications.append(self.allocator, .{ .free_index = entry.mesh.gpu_index }) catch |err| {
                    std.log.warn("ChunkRenderer: deferring candidate slot free (error {s}); retrying next pass", .{@errorName(err)});
                    continue; // The entry stays queued. Retry on the next pass.
                };
            }
            self.uploader.freeMesh(io, entry.mesh, current_graphics_val);
            _ = items.swapRemove(i);
        }
    }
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
    self.cloud_buffers.ensureCapacity(self.vk_ctx, clouds.*) catch |err| switch (err) {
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
        .globals = self.scene.frameResources(ctx.frame_idx).globals_address,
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
    self.dev.cmdDrawMeshTasksIndirectEXT(ctx.cmd_buffer, self.scene.batch_buffer, self.scene.batch_offset + @offsetOf(gpu.FrameCounters, "lists") + @as(vk.DeviceSize, list) * @sizeOf(gpu.ListState), 1, @sizeOf(gpu.ListState));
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
    self.dev.cmdUpdateBuffer(cmd, self.scene.batch_buffer, self.scene.batch_offset, @sizeOf(gpu.FrameCounters), &counters);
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
        self.dev.cmdFillBuffer(cmd, self.scene.instance_visibility_buffer, self.scene.instance_visibility_offset, @as(vk.DeviceSize, self.scene.instance_visibility.len) * @sizeOf(u32), 0);
    } else if (shadow_tiles > 0 and self.scene.max_allocated_index > 0) {
        // Cascade bits change only in the shadow late culls at the frame tail, so this copy holds what the shadow early cull reads.
        // The culls read only slots below `max_allocated_index` (the globals' `instance_count`), so the copy stops there.
        const range = self.scene.shadowHistoryRange();
        const copy: vk.BufferCopy = .{ .src_offset = self.scene.instance_visibility_offset, .dst_offset = range.offset, .size = @as(vk.DeviceSize, self.scene.max_allocated_index) * @sizeOf(u32) };
        self.dev.cmdCopyBuffer(cmd, self.scene.instance_visibility_buffer, self.scene.instance_visibility_buffer, (&copy)[0..1]);
    }
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, scene_stages.merge(.{ .draw_indirect = true, .fragment_shader = true }), .{ .shader_read = true, .shader_write = true, .indirect_command_read = true });
}

/// Copies the counters into the host-visible readback for this frame slot's next use.
fn recordStatsCopy(self: *ChunkRenderer, ctx: *const PassContext) void {
    const cmd = ctx.cmd_buffer;
    const frame = self.scene.frameResources(ctx.frame_idx);
    core.memoryBarrier(cmd, self.dev, scene_stages, .{ .shader_write = true }, .{ .all_transfer = true }, .{ .transfer_read = true });
    self.dev.cmdCopyBuffer(cmd, self.scene.batch_buffer, frame.readback_buffer, (&vk.BufferCopy{ .src_offset = self.scene.batch_offset + @offsetOf(gpu.FrameCounters, "stats"), .dst_offset = frame.readback_offset, .size = @sizeOf(gpu.Stats) })[0..1]);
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
        .{ .blend_enable = .true, .src_color_blend_factor = .one, .dst_color_blend_factor = .one, .color_blend_op = .add, .src_alpha_blend_factor = .one, .dst_alpha_blend_factor = .one, .alpha_blend_op = .add, .color_write_mask = .{ .r = true, .g = false, .b = false, .a = false } },
    };
    const formats: [3]vk.Format = .{ .r16g16b16a16_sfloat, .r16g16b16a16_sfloat, .r16_sfloat };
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
    // fragshader.frag's `grass_faces` (constant_id 0) skips the texture fetch and filters no shadow.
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
            .clamp = if (self.vk_ctx.depth_bias_clamp) config.depth_bias_clamp else 0.0,
        },
        .depth_clamp = self.vk_ctx.depth_clamp,
    });
    if (self.pipelines.shadow) |*shadow| core.destroyIfValid(self.dev, &shadow.pipeline, &self.vk_ctx.vkalloc);
    self.pipelines.shadow = .{ .pipeline = pipeline, .version = self.shadow.pipeline_version };
}

/// Records culls, opaque and transparent draws, OIT composition, shadow tiles, and the stats copy.
pub fn recordPasses(self: *ChunkRenderer, ctx: *const PassContext) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordPasses" });
    defer zone.end();
    self.uploader.cmdAcquireFaceBuffer(ctx.cmd_buffer, ctx.face);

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

    const main_lists = gpu.mainLists();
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
    self.uploader.cmdReleaseFaceBuffer(ctx.cmd_buffer, ctx.face);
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
    grass.wind = self.grass_wind.address;
    self.scene.writeGlobals(ctx.frame_idx, .{
        .faces = gpu.bufferAddress(self.dev, ctx.face.buffer) + ctx.face.offset,
        .voxel = self.voxel_objects.globalsAddresses(ctx.frame_idx),
        .debug_flags = .{ .meshlet_colors = ctx.debug_overlay.meshlet_colors, .no_volume_scatter = ctx.inside_transparent },
        .materials = self.block_materials.deviceAddress(),
        .sky = ctx.sky_params,
        .water = ctx.water,
        .grass = grass,
        .clouds = self.cloud_buffers.address(self.dev, ctx.clouds),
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
        .lists = gpu.mainLists(),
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

fn testRetire(key: RenderBufferKey) Publication {
    const mesh: gpu.MeshBuffer = .{ .byte_offset = 0, .byte_count = 4, .group_ends = @splat(1), .gpu_index = 0 };
    return .{ .retire = .{ .mesh = mesh, .key = key } };
}

test "dropNoOpRemoves drops removes of keys that are not shown at their turn" {
    const gpa = std.testing.allocator;
    var shown: KeySet = .empty;
    defer shown.deinit(gpa);
    const chunk_pos: ChunkPos = .{ .level = 0, .position = .{ 1, 2, 3 } };
    const solid: RenderBufferKey = .{ .@"opaque" = chunk_pos };
    const water: RenderBufferKey = .{ .transparent = chunk_pos };

    // The water retire lands between the two water removes, so only the later one stays.
    var taken: [7]Publication = .{ testRetire(solid), .{ .remove = water }, testRetire(water), .{ .remove = water }, .{ .remove = solid }, .{ .free_index = 7 }, .{ .remove = solid } };
    try shown.ensureUnusedCapacity(gpa, taken.len);
    const kept = dropNoOpRemoves(&shown, &taken);
    const expected: [5]Publication = .{ testRetire(solid), testRetire(water), .{ .remove = water }, .{ .remove = solid }, .{ .free_index = 7 } };
    try std.testing.expectEqualDeep(&expected, taken[0..kept]);
    try std.testing.expectEqual(@as(u32, 0), shown.count());

    // Shown keys carry over to later takes.
    var later: [2]Publication = .{ testRetire(solid), .{ .remove = solid } };
    try shown.ensureUnusedCapacity(gpa, later.len);
    try std.testing.expectEqual(@as(usize, 2), dropNoOpRemoves(&shown, &later));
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

test "anchored chunk corners rebuild exactly far from the origin" {
    // Levels -8 (1/256-block voxels), 0 and 1 (half-block origin bias), near cameras at 1e6 and 1e7 blocks.
    const levels: [3]i32 = .{ -8, 0, 1 };
    const cameras: [2]Vec3d = .{ .{ 1_000_000.37, 64.81, -999_999.6 }, .{ -10_000_000.2, 100.05, 10_000_000.9 } };
    for (cameras) |camera| for (levels) |level| {
        // The anchor lags the camera by almost `rebase_distance` blocks, the worst case before a rebase.
        const anchor = @round(camera) - @as(Vec3d, @splat(rebase_distance - 1));
        const eye: gpu.Eye = .init(anchor, camera);
        const chunk_pos = ChunkPos.fromGlobalBlockPos(@intFromFloat(@floor(camera)), level);
        const placement: ChunkPlacement = .of(chunk_pos);
        const origin = placement.anchored(anchor);
        // chunk.mesh: the corner offset and whole offset add exactly, then the fraction rounds once.
        const whole = origin - eye.block;
        try std.testing.expectEqual(placement.origin - eye.wholePosition(), @as(Vec3d, whole));
        const local: Vec3f = @splat((31 + 0.5) * placement.scale);
        const corner = (local + whole) - eye.fraction;
        const truth = placement.origin + @as(Vec3d, local) - eye.position;
        // One rounding at the corner's own camera distance, as near the world origin.
        const err: [3]f64 = @abs(@as(Vec3d, corner) - truth);
        const bound: [3]f64 = @abs(truth) * @as(Vec3d, @splat(std.math.floatEps(f32)));
        for (err, bound) |axis_err, axis_bound| try std.testing.expect(axis_err <= axis_bound);
    };
}

test "projview transpose shuffle matches scalar loop" {
    const src: @Vector(16, f32) = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const shuffled: [16]f32 = @bitCast(@shuffle(f32, src, undefined, projview_transpose_mask));
    var expected: [16]f32 = undefined;
    for (&expected, 0..) |*element, i| element.* = src[(i % 4) * 4 + i / 4];
    try std.testing.expectEqual(expected, shuffled);
}
