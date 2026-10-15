const std = @import("std");

const tracy = @import("tracy");
const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const ConcurrentHashMap = @import("../../../libs/ConcurrentHashMap.zig").ConcurrentHashMap;
const Renderer = @import("../../../Renderer.zig");
const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const Chunk = @import("../../../world/Chunk.zig");
const World = @import("../../../world/World.zig");
const ChunkPos = World.ChunkPos;
const meshlet = @import("../../meshlet.zig");
const Mesher = @import("../../Mesher.zig");
const core = @import("../core.zig");
const Csm = @import("../shadow/Csm.zig");
const Frustum = @import("../Frustum.zig").Frustum;
const gpu = @import("../gpu.zig");
const DepthPyramid = @import("../occlusion/DepthPyramid.zig").DepthPyramid;
const OitCompositor = @import("../OitCompositor.zig").OitCompositor;
const ShadowRenderer = @import("../shadow/ShadowRenderer.zig").ShadowRenderer;
const BlockMaterials = @import("BlockMaterials.zig").BlockMaterials;
const textures = @import("textures.zig");

const task_shader_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("chunk_task_spv")));
const mesh_shader_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("chunk_mesh_spv")));
const fragment_shader_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("frag_spv")));
const transparent_frag_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("trans_frag_spv")));
const instance_cull_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("instance_cull_spv")));
const list_finalize_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("list_finalize_spv")));

const RenderBufferKey = union(enum) {
    @"opaque": ChunkPos,
    transparent: ChunkPos,
};

const batch_size = 64;
const pending_queue_size = 512;
/// Stack scratch for one chunk's meshing; larger meshes spill to the fallback allocator.
const mesh_scratch_bytes = 64 * 1024;

const SubmissionBatch = struct {
    /// Command buffers of the entries that upload faces. Clears record none.
    cmds: [batch_size]vk.CommandBuffer = undefined,
    cmd_count: usize = 0,
    entries: [batch_size]Entry = undefined,
    count: usize = 0,
    /// Max graphics value the batch's face regions depend on; the transfer submit
    /// waits for this instead of the newest frame so fresh regions drain ungated.
    max_safe_graphics: u64 = 0,
    mutex: std.Io.Mutex = .init,

    /// One mesh replacement. An entry without meshes clears the position and holds no pool.
    const Entry = struct {
        chunk_pos: ChunkPos,
        pool: vk.CommandPool,
        opaque_mesh: ?gpu.UploadResult,
        transparent_mesh: ?gpu.UploadResult,
    };
};

const PendingMeshUpload = struct {
    chunk_pos: ChunkPos,
    timeline_value: u64,
    pool: vk.CommandPool,
    opaque_mesh: ?gpu.MeshBuffer,
    transparent_mesh: ?gpu.MeshBuffer,
};

const RetiredMeshEntry = struct {
    gpu_index: u32,
    mesh: gpu.MeshBuffer,
    graphics_timeline_value: u64,
    free_index: bool,
};

/// Scene-side effect of a completed upload, applied by publishPending inside the
/// frame's GPU-idle window. Recording is cheap so the drain task can defer every
/// candidate-buffer write until the cull cannot be reading it.
const Publication = union(enum) {
    /// Uploaded mesh to publish at the key.
    retire: struct {
        mesh: gpu.MeshBuffer,
        key: RenderBufferKey,
        chunk_pos: ChunkPos,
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
const material_set: u32 = 1;
/// The pushed frame set: opaque depth, shadow array, shadow params, occlusion pyramid.
const frame_set: u32 = 2;

const Pipelines = struct {
    /// One layout for every chunk pipeline, compute included, so bound state carries over.
    layout: vk.PipelineLayout = .null_handle,
    frame_set_layout: vk.DescriptorSetLayout = .null_handle,
    instance_cull: vk.Pipeline = .null_handle,
    list_finalize: vk.Pipeline = .null_handle,
    @"opaque": vk.Pipeline = .null_handle,
    transparent: vk.Pipeline = .null_handle,
    shadow: vk.Pipeline = .null_handle,
    /// The ShadowRenderer.pipeline_version `shadow` was built for.
    shadow_version: ?u32 = null,
};

/// Per-frame data the composer gathers before chunk passes are recorded.
pub const PassContext = struct {
    cmd_buffer: vk.CommandBuffer,
    frame_idx: u32,
    extent: vk.Extent2D,
    view_pos: @Vector(3, f64),
    projview: @Vector(16, f32),
    frustum: Frustum,
    sun_dir: @Vector(3, f32),
    inside_transparent: bool,
    occlusion_culling: bool,
    swapchain_old_layout: vk.ImageLayout,
    swapchain_layout_ptr: ?*vk.ImageLayout,
    output_image: vk.Image,
    output_view: vk.ImageView,
    color_image: vk.Image,
    color_view: vk.ImageView,
    depth_image: vk.Image,
    depth_view: vk.ImageView,
    depth_sampled_view: vk.ImageView,
    depth_aspect_mask: vk.ImageAspectFlags,
    frame_sequence: u64,
    /// The face buffer every barrier and draw of this frame uses, snapshotted once so a
    /// concurrent grow cannot split the frame across two buffers.
    face: gpu.GpuRegionAllocator.Binding,
    msaa_color_view: ?vk.ImageView = null,
    color_resolve_view: ?vk.ImageView = null,
    msaa_depth_view: ?vk.ImageView = null,
    depth_resolve_view: ?vk.ImageView = null,
    depth_resolve_mode: vk.ResolveModeFlags = .{},
    /// Whether the depth resolve is conservative for the Hi-Z MIN-reduce. A
    /// non-conservative (average/sample-zero) resolve disables occlusion culling.
    depth_resolve_conservative: bool = false,
    msaa_sample_count: u32 = 1,
};

/// Renders the voxel chunk scene with task and mesh shaders: per-instance and
/// per-meshlet culling with two-phase occlusion, the opaque and weighted-blended
/// transparent passes, and the shadow tiles the ShadowRenderer schedules.
pub const ChunkRenderer = @This();

vk_ctx: *VulkanContext,
allocator: std.mem.Allocator,
dev: DeviceProxy,
memory: *gpu.GpuMemory,
single_time: *core.SingleTime,
uploader: *gpu.MeshUploader,
scene: *gpu.MeshletScene,
oit: *OitCompositor,
render_options: *const Renderer.RenderOptions,
render_options_lock: *std.Io.RwLock,
shadow: *ShadowRenderer,
pyramid: *DepthPyramid,

texture_manager: textures.TextureManager,
block_materials: BlockMaterials,
pipelines: Pipelines = .{},
meshes: ConcurrentHashMap(RenderBufferKey, gpu.MeshBuffer, std.hash_map.AutoContext(RenderBufferKey), 32),
pending_uploads_queue: std.Io.Queue(PendingMeshUpload) = undefined,
pending_uploads_queue_buffer: [pending_queue_size]PendingMeshUpload = undefined,
peeked_upload: ?PendingMeshUpload = null,
submission_batch: SubmissionBatch = .{},
/// Held from taking a batch until its entries are queued, so batches reach the pending
/// queue in the order they left `submission_batch`.
submit_order_mutex: std.Io.Mutex = .init,
retire_mutex: std.Io.Mutex = .init,
retired_meshes_mutex: std.Io.Mutex = .init,
retired_meshes: std.ArrayList(RetiredMeshEntry) = undefined,
pending_publications: std.ArrayList(Publication) = undefined,
/// Frame-thread-only scratch that receives the stolen publication list each publish.
publish_scratch: std.ArrayList(Publication) = undefined,
drain_is_running: std.atomic.Value(bool) = .init(false),
drain_future: ?std.Io.Future(@typeInfo(@TypeOf(drainOnce)).@"fn".return_type.?) = null,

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
    render_options: *const Renderer.RenderOptions,
    render_options_lock: *std.Io.RwLock,
) !void {
    self.* = .{
        .vk_ctx = vk_ctx,
        .allocator = allocator,
        .dev = vk_ctx.dev,
        .memory = memory,
        .single_time = single_time,
        .uploader = uploader,
        .scene = scene,
        .oit = oit,
        .shadow = shadow,
        .pyramid = pyramid,
        .render_options = render_options,
        .render_options_lock = render_options_lock,
        .meshes = .init,
        .texture_manager = undefined,
        .block_materials = undefined,
    };
    self.retired_meshes = .empty;
    self.pending_publications = .empty;
    self.publish_scratch = .empty;

    self.pending_uploads_queue = std.Io.Queue(PendingMeshUpload).init(&self.pending_uploads_queue_buffer);
    self.peeked_upload = null;

    self.uploader.setFlush(self, &flushUploads);

    self.render_options_lock.lockSharedUncancelable(io);
    const gamma_correction = self.render_options.gamma_correction;
    const selected_pack = self.render_options.selected_pack;
    self.render_options_lock.unlockShared(io);

    self.texture_manager = textures.TextureManager.init(.{
        .dev = vk_ctx.dev,
        .vk_ctx = vk_ctx,
        .memory = memory,
        .single_time = single_time,
    }, gamma_correction);
    try self.texture_manager.loadTextures(io, allocator, selected_pack);
    errdefer self.texture_manager.deinit();

    self.block_materials = .{ .dev = vk_ctx.dev, .vk_ctx = vk_ctx, .memory = memory };
    try self.block_materials.load(io, allocator, selected_pack);
    errdefer self.block_materials.deinit();

    try self.createLayoutAndComputePipelines();
}

pub fn deinit(self: *ChunkRenderer, io: std.Io) void {
    // Stop the background drain before touching any state it shares with the queues.
    if (self.drain_future) |*future| {
        // Cancel waits for the drain and reports its final result; error.Canceled means it stopped.
        _ = future.cancel(io) catch |err| {
            if (err != error.Canceled) std.log.err("ChunkRenderer: background drain failed during deinit: {any}", .{err});
        };
        self.drain_future = null;
    }
    if (self.peeked_upload) |pending| self.destroyPendingUpload(io, pending);
    while (true) {
        var buf: PendingMeshUpload = undefined;
        const got = self.pending_uploads_queue.getUncancelable(io, (&buf)[0..1], 0) catch unreachable;
        if (got == 0) break;
        self.destroyPendingUpload(io, buf);
    }
    for (self.retired_meshes.items) |entry| self.uploader.freeMesh(io, entry.mesh, 0);
    self.retired_meshes.deinit(self.allocator);
    self.freePublications(io, self.pending_publications.items);
    self.pending_publications.deinit(self.allocator);
    // publishPending keeps a failed unapplied tail here; free those meshes too.
    self.freePublications(io, self.publish_scratch.items);
    self.publish_scratch.deinit(self.allocator);

    var it = self.meshes.iterator();
    defer it.deinit(io);
    while (it.next(io) catch unreachable) |entry| self.uploader.freeMesh(io, entry.value_ptr.*, 0);
    self.meshes.deinit(io, self.allocator);

    self.destroyPipelines();

    self.block_materials.deinit();
    self.texture_manager.deinit();
}

fn destroyPipelines(self: *ChunkRenderer) void {
    const vkalloc = &self.vk_ctx.vkalloc;
    core.destroyIfValid(self.dev, &self.pipelines.@"opaque", vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.transparent, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.shadow, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.instance_cull, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.list_finalize, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.layout, vkalloc);
    core.destroyIfValid(self.dev, &self.pipelines.frame_set_layout, vkalloc);
}

fn freePublications(self: *ChunkRenderer, io: std.Io, publications: []const Publication) void {
    for (publications) |publication| switch (publication) {
        .retire => |r| self.uploader.freeMesh(io, r.mesh, 0),
        .remove => {},
        .free_index => {},
    };
}

fn flushUploads(ctx: *anyopaque, io: std.Io) !void {
    const self: *ChunkRenderer = @ptrCast(@alignCast(ctx));
    try self.processPendingUploads(io);
}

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
        try Mesher.mesh(bfa.allocator(), encoding, neighbor_faces, &output);
    }

    try self.addMesh(io, chunk_pos, output.get(.@"opaque"), output.get(.transparent));
}

pub fn removeChunk(self: *ChunkRenderer, io: std.Io, chunk_pos: ChunkPos) !void {
    const empty: meshlet.Mesh = .{};
    try self.addMesh(io, chunk_pos, &empty, &empty);
}

/// Returns true when an opaque or transparent mesh currently exists at the position.
pub fn hasMesh(self: *ChunkRenderer, io: std.Io, chunk_pos: ChunkPos) bool {
    return self.meshes.get(io, .{ .@"opaque" = chunk_pos }) != null or
        self.meshes.get(io, .{ .transparent = chunk_pos }) != null;
}

pub fn addMesh(self: *ChunkRenderer, io: std.Io, chunk_pos: ChunkPos, opaque_mesh: *const meshlet.Mesh, transparent_mesh: *const meshlet.Mesh) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "addMesh" });
    defer zone.end();

    // Nothing to upload: skip command resource acquisition entirely. The clear still
    // joins the batch, so it cannot overtake an earlier upload of this position that
    // is waiting there.
    if (opaque_mesh.meshlet_count == 0 and transparent_mesh.meshlet_count == 0) {
        return self.appendToBatch(io, null, .{ .chunk_pos = chunk_pos, .pool = .null_handle, .opaque_mesh = null, .transparent_mesh = null });
    }

    // Acquire every bounded resource up front, all or nothing: past this point the
    // upload never blocks on acquisition, so whatever it holds is on a bounded path
    // to submission and the uploader's backpressure loops can always make progress.
    const reservation = blk: {
        const zone_reserve = tracy.Zone.begin(.{ .src = @src(), .name = "reserve_upload" });
        defer zone_reserve.end();
        break :blk try self.uploader.reserveUpload(io, .{ opaque_mesh.byteCount(), transparent_mesh.byteCount() });
    };
    // Until the reservation is handed to the submission batch, this call owns the pool,
    // both staging slices and both face regions. Leaking them on an error path strands
    // an unbound staging entry, which wedges the FIFO ring permanently.
    errdefer self.uploader.cancelReservation(io, reservation);

    const pool = reservation.borrowed.pool;
    const cmd = reservation.borrowed.cmd;

    try self.dev.resetCommandPool(pool, .{});

    try self.dev.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true }, .p_inheritance_info = null });

    var opaque_res: ?gpu.UploadResult = null;
    var transparent_res: ?gpu.UploadResult = null;
    if (opaque_mesh.meshlet_count > 0) opaque_res = self.recordMeshUpload(opaque_mesh, cmd, reservation.staging[0].?, reservation.regions[0].?);
    if (transparent_mesh.meshlet_count > 0) transparent_res = self.recordMeshUpload(transparent_mesh, cmd, reservation.staging[1].?, reservation.regions[1].?);

    try self.dev.endCommandBuffer(cmd);

    try self.appendToBatch(io, cmd, .{ .chunk_pos = chunk_pos, .pool = pool, .opaque_mesh = opaque_res, .transparent_mesh = transparent_res });
}

/// Adds `entry` and its command buffer, if it records one, to the submission batch.
fn appendToBatch(self: *ChunkRenderer, io: std.Io, cmd: ?vk.CommandBuffer, entry: SubmissionBatch.Entry) !void {
    const batch = &self.submission_batch;
    while (true) {
        const zone_batch = tracy.Zone.begin(.{ .src = @src(), .name = "addMesh_lock_batch" });
        batch.mutex.lockUncancelable(io);
        zone_batch.end();
        if (batch.count < batch_size) break;
        batch.mutex.unlock(io);
        // The batch is full: flush it outside the lock. Submit and queue pushes can
        // block on the GPU, which must not stall other addMesh calls.
        try self.submitBatch(io);
    }
    defer batch.mutex.unlock(io);

    if (cmd) |command_buffer| {
        batch.cmds[batch.cmd_count] = command_buffer;
        batch.cmd_count += 1;
    }
    batch.entries[batch.count] = entry;
    batch.count += 1;
    const uploads: [2]?gpu.UploadResult = .{ entry.opaque_mesh, entry.transparent_mesh };
    for (uploads) |result| {
        if (result) |upload| batch.max_safe_graphics = @max(batch.max_safe_graphics, upload.safe_graphics);
    }
}

/// Fills the pre-reserved staging slice and records the copy into the pre-reserved
/// face region. Performs no resource acquisition and cannot block.
fn recordMeshUpload(self: *ChunkRenderer, mesh: *const meshlet.Mesh, cmd: vk.CommandBuffer, staging_slice: []u8, face_alloc: gpu.GpuRegionAllocator.AllocResult) gpu.UploadResult {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordMeshUpload" });
    defer zone.end();

    const buffer_size: vk.DeviceSize = mesh.byteCount();
    @memcpy(staging_slice, std.mem.sliceAsBytes(mesh.words.items));

    const staging_info = self.memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, staging_slice.ptr);

    const face_byte_offset = face_alloc.offset;
    const face_buf = face_alloc.buffer;
    const face_buf_offset = face_alloc.buffer_offset;

    // Hazard barrier on the transfer queue: prior transfer writes to this region (which may
    // have been reused) must finish before the copy overwrites it. No ownership transfer:
    // the buffer is concurrent-shared, so both family indices stay QUEUE_FAMILY_IGNORED.
    core.pipelineBarrier(cmd, self.dev, vk.BufferMemoryBarrier2, (&core.makeBufferBarrier2(face_buf, face_buf_offset + face_byte_offset, buffer_size, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .all_transfer = true }, .{ .transfer_write = true }))[0..1]);

    self.dev.cmdCopyBuffer2(cmd, &.{
        .src_buffer = staging_info.buffer,
        .dst_buffer = face_buf,
        .region_count = 1,
        .p_regions = (&vk.BufferCopy2{
            .src_offset = staging_info.offset,
            .dst_offset = face_buf_offset + face_byte_offset,
            .size = buffer_size,
        })[0..1],
    });

    // Release: make the copy's writes available to the graphics queue, which acquires
    // them in cmdAcquireFaceBuffer after the transfer semaphore signals.
    core.pipelineBarrier(cmd, self.dev, vk.BufferMemoryBarrier2, (&core.makeBufferBarrier2(face_buf, face_buf_offset + face_byte_offset, buffer_size, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .all_transfer = true }, .{}))[0..1]);

    return .{
        .mesh = .{
            .byte_offset = face_byte_offset,
            .byte_count = buffer_size,
            .meshlet_count = mesh.meshlet_count,
            .direction_ends = mesh.direction_ends,
            .gpu_index = 0,
        },
        .staging_slice = staging_slice,
        .safe_graphics = face_alloc.safe_graphics,
    };
}

fn submitBatch(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "submitBatch" });
    defer zone.end();

    // Another flush could otherwise queue a later batch first, and an older upload of a
    // position would then replace its newer mesh or survive its clear.
    self.submit_order_mutex.lockUncancelable(io);
    defer self.submit_order_mutex.unlock(io);

    // Swap the batch out under the lock; submit and queue pushes happen outside it
    // because they can block on the GPU and must not hold up other addMesh calls.
    const zone_lock = tracy.Zone.begin(.{ .src = @src(), .name = "submitBatch_lock" });
    self.submission_batch.mutex.lockUncancelable(io);
    if (self.submission_batch.count == 0) {
        self.submission_batch.mutex.unlock(io);
        zone_lock.end();
        return;
    }
    var batch_copy: SubmissionBatch = self.submission_batch;
    self.submission_batch.count = 0;
    self.submission_batch.cmd_count = 0;
    self.submission_batch.max_safe_graphics = 0;
    self.submission_batch.mutex.unlock(io);
    zone_lock.end();
    const entries = batch_copy.entries[0..batch_copy.count];

    // A batch of only clears submits nothing and gets the newest transfer value, so
    // its clears retire after every upload submitted before them.
    const next_val = self.uploader.submitToTransferQueue(io, batch_copy.cmds[0..batch_copy.cmd_count], batch_copy.max_safe_graphics) catch |err| {
        // Nothing was submitted, so staging, regions, and pools can be released safely.
        for (entries) |entry| {
            if (entry.opaque_mesh) |upload| self.cancelUpload(io, upload);
            if (entry.transparent_mesh) |upload| self.cancelUpload(io, upload);
            if (entry.pool != .null_handle) self.uploader.returnPool(entry.pool);
        }
        return err;
    };

    // Bind every slice before pushing any item: a push that fails partway through
    // the batch must not leave unbound staging entries behind, or retire stops at
    // the first entry without a timeline value and the ring wedges permanently.
    for (entries) |entry| {
        if (entry.opaque_mesh) |upload| self.uploader.bindStaging(io, upload.staging_slice, next_val);
        if (entry.transparent_mesh) |upload| self.uploader.bindStaging(io, upload.staging_slice, next_val);
    }

    for (entries) |entry| {
        try self.pushPendingUpload(io, .{
            .chunk_pos = entry.chunk_pos,
            .timeline_value = next_val,
            .pool = entry.pool,
            .opaque_mesh = if (entry.opaque_mesh) |upload| upload.mesh else null,
            .transparent_mesh = if (entry.transparent_mesh) |upload| upload.mesh else null,
        });
    }
}

fn pushPendingUpload(self: *ChunkRenderer, io: std.Io, pending: PendingMeshUpload) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "pushPendingUpload" });
    defer zone.end();

    while (true) {
        if (try self.pending_uploads_queue.put(io, &.{pending}, 0) == 1) return;
        // The queue is full. A retire pass either frees a slot (something retired)
        // or holds the front item out as the peek; in both cases the next put
        // succeeds against the freed slot.
        try self.retireCompletedUploads(io);
        // Writers set this under retire_mutex; read a stable copy under the same lock.
        self.retire_mutex.lockUncancelable(io);
        const front = self.peeked_upload;
        self.retire_mutex.unlock(io);
        if (front) |front_upload| {
            // The front item's batch is the oldest pending transfer, so waiting on
            // its timeline value is satisfied by already-submitted work; the next
            // retire pass then consumes it and frees its slot. The wait is bounded
            // in normal operation; a timeout means the GPU is stalled and must be
            // reported instead of hanging silently.
            const result = try self.dev.waitSemaphores(&.{
                .semaphore_count = 1,
                .p_semaphores = (&self.vk_ctx.transfer_semaphore)[0..1],
                .p_values = (&front_upload.timeline_value)[0..1],
            }, gpu.transfer_wait_timeout_ns);
            if (result != .success) std.log.warn("ChunkRenderer: pending upload queue stalled waiting for transfer value {d}; GPU may be stuck", .{front_upload.timeline_value});
        }
    }
}

/// Returns a failed pending upload to the tail of the queue so later retire passes
/// retry it while the rest of the queue keeps draining. Cannot block: the item's
/// pool is still held (it is returned only on a successful retire), so the queue
/// can hold at most 511 other items and one slot is always free.
fn requeuePendingUpload(self: *ChunkRenderer, io: std.Io, pending: PendingMeshUpload) void {
    _ = self.pending_uploads_queue.putUncancelable(io, (&pending)[0..1], 1) catch unreachable;
}

fn destroyMeshBuffer(self: *ChunkRenderer, io: std.Io, mesh: gpu.MeshBuffer) void {
    self.uploader.freeMesh(io, mesh, self.vk_ctx.frame_number.load(.acquire));
}

fn cancelUpload(self: *ChunkRenderer, io: std.Io, result: gpu.UploadResult) void {
    self.uploader.cancelStaging(io, result.staging_slice);
    self.uploader.freeMesh(io, result.mesh, self.vk_ctx.frame_number.load(.acquire));
}

fn destroyPendingUpload(self: *ChunkRenderer, io: std.Io, pending: PendingMeshUpload) void {
    if (pending.opaque_mesh) |opaque_m| self.destroyMeshBuffer(io, opaque_m);
    if (pending.transparent_mesh) |transparent| self.destroyMeshBuffer(io, transparent);
    if (pending.pool != .null_handle) self.uploader.returnPool(pending.pool);
}

/// Reserves capacity for one retirement before a map mutation, so the matching
/// enqueueRetiredMesh append cannot fail once the mutation is applied.
fn reserveRetiredMesh(self: *ChunkRenderer, io: std.Io) !void {
    self.retired_meshes_mutex.lockUncancelable(io);
    defer self.retired_meshes_mutex.unlock(io);
    try self.retired_meshes.ensureUnusedCapacity(self.allocator, 1);
}

/// Appends a retirement; the caller must have reserved via reserveRetiredMesh first.
/// The frame thread is the only appender, so the reservation survives until here.
fn enqueueRetiredMesh(self: *ChunkRenderer, io: std.Io, gpu_index: u32, mesh: gpu.MeshBuffer, free_index: bool) void {
    const retire_frame = self.vk_ctx.frame_number.load(.acquire);
    // The frame publishes while the drain task frees due entries, so the list needs
    // its own lock: publishPending never holds retire_mutex across an apply.
    self.retired_meshes_mutex.lockUncancelable(io);
    defer self.retired_meshes_mutex.unlock(io);
    self.retired_meshes.appendAssumeCapacity(.{
        .gpu_index = gpu_index,
        .mesh = mesh,
        .graphics_timeline_value = retire_frame + VulkanContext.max_frames_in_flight,
        .free_index = free_index,
    });
}

/// Records one half of a completed upload for publishPending. Callers reserve before
/// appending; on failure the whole item is requeued because its pool is still held.
fn recordHalf(self: *ChunkRenderer, pending: PendingMeshUpload, key: RenderBufferKey, mesh: ?gpu.MeshBuffer) void {
    if (mesh) |uploaded_mesh| {
        self.pending_publications.appendAssumeCapacity(.{ .retire = .{
            .mesh = uploaded_mesh,
            .key = key,
            .chunk_pos = pending.chunk_pos,
        } });
    } else {
        self.pending_publications.appendAssumeCapacity(.{ .remove = key });
    }
}

fn applyRemoveUpload(self: *ChunkRenderer, io: std.Io, key: RenderBufferKey) !void {
    const existing = self.meshes.fetchRemove(io, key);
    if (existing) |old_mesh| {
        self.scene.markInactive(old_mesh.gpu_index);
        self.enqueueRetiredMesh(io, old_mesh.gpu_index, old_mesh, true);
        self.markShadowCaster(key);
    }
}

/// Where a chunk's mesh sits in the world.
const ChunkPlacement = struct {
    /// Absolute position of block (0, 0, 0)'s center.
    origin: @Vector(3, f64),
    /// Blocks per voxel.
    scale: f32,

    fn of(chunk_pos: ChunkPos) ChunkPlacement {
        const ratio = ChunkPos.levelToBlockRatioFloat(chunk_pos.level);
        const scale = ChunkPos.toScale(chunk_pos.level);
        // Centered cubes put faces at +-0.5*scale around integer centers, so a
        // coarse face lands on integer grid lines while fine faces sit on
        // half-integers. Bias the origin by (scale-1)/2 blocks so each coarse
        // voxel exactly contains its children and all levels share one face grid.
        const origin = @as(@Vector(3, f64), @floatFromInt(chunk_pos.position)) * @as(@Vector(3, f64), @splat(ratio)) +
            @as(@Vector(3, f64), @splat(0.5 * (@as(f64, scale) - 1.0)));
        return .{ .origin = origin, .scale = scale };
    }

    /// The box the mesh's faces span: half a voxel around every block center.
    fn bounds(self: ChunkPlacement) [2]@Vector(3, f64) {
        const scale: f64 = self.scale;
        return .{ self.origin - @as(@Vector(3, f64), @splat(0.5 * scale)), self.origin + @as(@Vector(3, f64), @splat((@as(f64, World.ChunkSize) - 0.5) * scale)) };
    }
};

/// Opaque meshes cast shadows: a change dirties the shadow tiles under the chunk.
fn markShadowCaster(self: *ChunkRenderer, key: RenderBufferKey) void {
    const chunk_pos = switch (key) {
        .@"opaque" => |position| position,
        .transparent => return,
    };
    const placement: ChunkPlacement = .of(chunk_pos);
    const box = placement.bounds();
    self.shadow.markCasterChanged(box[0], box[1], placement.scale * World.ChunkSize);
}

fn applyRetireUpload(self: *ChunkRenderer, io: std.Io, new_mesh_in: gpu.MeshBuffer, key: RenderBufferKey, chunk_pos: ChunkPos) !void {
    var new_mesh = new_mesh_in;
    const placement: ChunkPlacement = .of(chunk_pos);
    const origin: @Vector(3, f32) = @floatCast(placement.origin);
    const is_transparent = key == .transparent;

    const existing = self.meshes.get(io, key);
    if (existing) |old_mesh| {
        // A previous attempt may have fully retired this upload before failing on the
        // other half; re-processing it would free a region the live mesh still reads.
        if (old_mesh.byte_offset == new_mesh.byte_offset and old_mesh.byte_count == new_mesh.byte_count) return;
        new_mesh.gpu_index = old_mesh.gpu_index;
        self.scene.writeInstance(new_mesh, is_transparent, origin, placement.scale);
        const removed = try self.meshes.fetchPut(io, self.allocator, key, new_mesh);
        if (removed) |old| self.enqueueRetiredMesh(io, old.gpu_index, old, false);
    } else {
        new_mesh.gpu_index = try self.scene.allocIndex();
        self.scene.writeInstance(new_mesh, is_transparent, origin, placement.scale);

        const removed = self.meshes.fetchPut(io, self.allocator, key, new_mesh) catch |err| {
            // Roll back so a retry of this publish starts from a clean slate:
            // without this the slot would keep drawing an unregistered mesh and the
            // index would be permanently consumed.
            self.scene.releaseInstance(new_mesh.gpu_index);
            return err;
        };
        if (removed) |old| {
            self.scene.markInactive(old.gpu_index);
            self.enqueueRetiredMesh(io, old.gpu_index, old, true);
        }
    }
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
        const pending = if (self.peeked_upload) |pending_upload| pending_upload else blk: {
            var pending_buffer: PendingMeshUpload = undefined;
            const got = try self.pending_uploads_queue.get(io, (&pending_buffer)[0..1], 0);
            if (got == 0) return;
            break :blk pending_buffer;
        };

        if (current_transfer_val >= pending.timeline_value) {
            // Two records per item; reserve first so the appends cannot fail, and a
            // failed reserve requeues the untouched item for the next pass.
            self.pending_publications.ensureUnusedCapacity(self.allocator, 2) catch |err| {
                self.requeuePendingUpload(io, pending);
                self.peeked_upload = null;
                return err;
            };
            self.recordHalf(pending, .{ .@"opaque" = pending.chunk_pos }, pending.opaque_mesh);
            self.recordHalf(pending, .{ .transparent = pending.chunk_pos }, pending.transparent_mesh);

            if (pending.pool != .null_handle) self.uploader.returnPool(pending.pool);
            self.peeked_upload = null;
        } else {
            self.peeked_upload = pending;
            break;
        }
    }
}

/// Applies completed uploads in the frame's GPU-idle window; never waits on the drain.
/// A failed apply is refunded and retried next frame instead of failing the frame.
pub fn publishPending(self: *ChunkRenderer, io: std.Io) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "publishPending" });
    defer zone.end();

    // Swap the whole list out rather than stealing a slice: the drain task appends to
    // the same backing buffer, so a stolen slice would be clobbered mid-iteration.
    self.retire_mutex.lockUncancelable(io);
    std.mem.swap(std.ArrayList(Publication), &self.publish_scratch, &self.pending_publications);
    self.retire_mutex.unlock(io);
    var clear_scratch = true;
    defer if (clear_scratch) self.publish_scratch.clearRetainingCapacity();

    const pending = self.publish_scratch.items;
    for (pending, 0..) |publication, i| {
        self.applyPublication(io, publication) catch |err| {
            std.log.err("ChunkRenderer: publication failed (error {s}); retrying next frame", .{@errorName(err)});
            // Keep the unapplied tail in the scratch list. The next call swaps it
            // back into pending_publications without needing another allocation.
            const tail_len = pending.len - i;
            @memmove(self.publish_scratch.items[0..tail_len], pending[i..]);
            self.publish_scratch.items.len = tail_len;
            clear_scratch = false;
            return;
        };
    }
}

fn applyPublication(self: *ChunkRenderer, io: std.Io, publication: Publication) !void {
    switch (publication) {
        .retire => |r| {
            // Reserve before any map mutation so the displaced mesh can always be retired.
            try self.reserveRetiredMesh(io);
            try self.applyRetireUpload(io, r.mesh, r.key, r.chunk_pos);
        },
        .remove => |key| {
            try self.reserveRetiredMesh(io);
            try self.applyRemoveUpload(io, key);
        },
        .free_index => |gpu_index| self.scene.releaseInstance(gpu_index),
    }
}

/// Submits the pending upload batch and retires completed transfers. Called by the
/// drain task and by the uploader's flush backpressure; never runs on the frame path.
fn processPendingUploads(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "processPendingUploads" });
    defer zone.end();

    try self.submitBatch(io);
    try self.retireCompletedUploads(io);
}

pub fn flushPendingUploads(self: *ChunkRenderer, io: std.Io) !void {
    try self.submitBatch(io);
}

/// One full drain pass: flush the submission batch, retire completed uploads and
/// free retired GPU resources. Runs to completion on a background task without any
/// frame time budget; scene-side writes go through publishPending's idle window.
fn drainOnce(self: *ChunkRenderer, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "drainOnce" });
    defer zone.end();
    defer self.drain_is_running.store(false, .seq_cst);

    try self.processPendingUploads(io);
    try self.processRetired(io);
}

/// Mirrors the loader's restartFuture: when the previous pass finished, reap it and
/// dispatch the next one. The frame never waits on a pass that is still running.
pub fn restartDrain(self: *ChunkRenderer, io: std.Io) !void {
    if (self.drain_is_running.load(.seq_cst)) return;
    if (self.drain_future) |*future| future.await(io) catch |err| {
        // Drop the poisoned future so one transient drain error cannot wedge every later frame.
        self.drain_future = null;
        return err;
    };

    self.drain_is_running.store(true, .seq_cst);
    self.drain_future = io.concurrent(drainOnce, .{ self, io }) catch io.async(drainOnce, .{ self, io });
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
                // Freeing a candidate slot writes the candidate buffer, so it is routed
                // through publishPending's idle window like every other scene write.
                self.pending_publications.append(self.allocator, .{ .free_index = entry.gpu_index }) catch |err| {
                    std.log.warn("ChunkRenderer: deferring candidate slot free (error {s}); retrying next pass", .{@errorName(err)});
                    continue; // entry stays queued; retry on the next pass
                };
            }
            self.uploader.freeMesh(io, entry.mesh, current_graphics_val);
            _ = items.swapRemove(i);
        }
    }
}

/// Creates the shared pipeline layout and the two compute pipelines. The graphics
/// pipelines follow in `createPipelines` once the render targets exist.
fn createLayoutAndComputePipelines(self: *ChunkRenderer) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "createLayoutAndComputePipelines" });
    defer zone.end();
    errdefer self.destroyPipelines();
    const vkalloc = &self.vk_ctx.vkalloc;

    const frame_bindings: [4]vk.DescriptorSetLayoutBinding = .{
        .{ .binding = 0, .descriptor_type = .combined_image_sampler, .descriptor_count = 1, .stage_flags = .{ .fragment = true }, .p_immutable_samplers = null },
        .{ .binding = 1, .descriptor_type = .combined_image_sampler, .descriptor_count = 1, .stage_flags = .{ .fragment = true }, .p_immutable_samplers = null },
        .{ .binding = 2, .descriptor_type = .storage_buffer, .descriptor_count = 1, .stage_flags = .{ .fragment = true }, .p_immutable_samplers = null },
        .{ .binding = 3, .descriptor_type = .combined_image_sampler, .descriptor_count = 1, .stage_flags = .{ .compute = true, .task_ext = true }, .p_immutable_samplers = null },
    };
    self.pipelines.frame_set_layout = try core.createDescriptorSetLayout(self.dev, vkalloc, .{ .push_descriptor = true }, &frame_bindings);

    const set_layouts: [3]vk.DescriptorSetLayout = .{ self.texture_manager.descriptor_set_layout, self.block_materials.descriptor_set_layout, self.pipelines.frame_set_layout };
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
    const sun = Csm.normalize3f(ctx.sun_dir);
    const constants: gpu.PushConstants = .{
        .globals = self.scene.frameResources(ctx.frame_idx).globals_address,
        .view = view,
        .phase = @backingInt(phase),
        .sun = .{ sun[0], sun[1], sun[2], Csm.sunDayFromSunDir(sun) },
    };
    self.dev.cmdPushConstants(ctx.cmd_buffer, self.pipelines.layout, push_stages, 0, @sizeOf(gpu.PushConstants), &constants);
}

/// Pushes the frame set for `bind_point`: binding 0 is the opaque depth (transparent
/// pass only, NULL elsewhere; robustness2 null descriptors make that legal), 1 and 2
/// the shadow array and params, 3 the occlusion pyramid the culling stages sample.
fn pushFrameSet(self: *ChunkRenderer, ctx: *const PassContext, bind_point: vk.PipelineBindPoint, pyramid: DepthPyramid.Mips, opaque_depth: ?*const vk.DescriptorImageInfo) void {
    const depth_info = if (opaque_depth) |info| info.* else self.shadow.nullImageInfo();
    const shadow_info = self.shadow.shadowImageInfo();
    const params_info = self.shadow.paramsBufferInfo(ctx.frame_idx);
    const pyramid_info = self.pyramid.imageInfo(pyramid);
    const writes: [4]vk.WriteDescriptorSet = .{
        core.imageWriteDescriptorSet(.null_handle, 0, &depth_info),
        core.imageWriteDescriptorSet(.null_handle, 1, &shadow_info),
        core.bufferWriteDescriptorSet(.null_handle, 2, .storage_buffer, &params_info),
        core.imageWriteDescriptorSet(.null_handle, 3, &pyramid_info),
    };
    self.dev.cmdPushDescriptorSetKHR(ctx.cmd_buffer, bind_point, self.pipelines.layout, frame_set, &writes);
}

/// Culls every instance for one view and phase into the view's batch lists, then
/// turns the counts into dispatch sizes. Ends with the lists visible to the draws.
fn recordCull(self: *ChunkRenderer, ctx: *const PassContext, view: u32, phase: gpu.Phase, pyramid: DepthPyramid.Mips) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordCull" });
    defer zone.end();
    const cmd = ctx.cmd_buffer;
    const instance_count = self.scene.max_allocated_index;
    self.dev.cmdBindPipeline(cmd, .compute, self.pipelines.instance_cull);
    self.pushFrameSet(ctx, .compute, pyramid, null);
    self.pushConstants(ctx, view, phase);
    if (instance_count > 0) self.dev.cmdDispatch(cmd, std.math.divCeil(u32, instance_count, cull_workgroup_size) catch unreachable, 1, 1);
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_read = true, .shader_write = true }, .{ .compute_shader = true }, .{ .shader_read = true, .shader_write = true });
    self.dev.cmdBindPipeline(cmd, .compute, self.pipelines.list_finalize);
    self.dev.cmdDispatch(cmd, 1, 1, 1);
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .draw_indirect = true, .task_shader_ext = true, .mesh_shader_ext = true }, .{ .indirect_command_read = true, .shader_read = true });
}

/// Draws one list with the bound mesh pipeline; the frame set and pipeline must be bound.
fn recordDraw(self: *ChunkRenderer, ctx: *const PassContext, view: u32, phase: gpu.Phase, list: u32) void {
    self.pushConstants(ctx, view, phase);
    const frame = self.scene.frameResources(ctx.frame_idx);
    self.dev.cmdDrawMeshTasksIndirectEXT(ctx.cmd_buffer, frame.device_buffer, @offsetOf(gpu.FrameCounters, "lists") + @as(vk.DeviceSize, list) * @sizeOf(gpu.ListState), 1, @sizeOf(gpu.ListState));
}

/// Resets this frame's lists and counters and clears a fresh instance visibility
/// buffer. The previous submission of the frame slot read and wrote all of them, and
/// queue order alone gives no memory dependency, so the barrier covers those accesses.
fn recordFrameReset(self: *ChunkRenderer, ctx: *const PassContext) void {
    const cmd = ctx.cmd_buffer;
    const frame = self.scene.frameResources(ctx.frame_idx);
    core.memoryBarrier(cmd, self.dev, scene_stages.merge(.{ .draw_indirect = true, .all_transfer = true }), .{ .shader_read = true, .shader_write = true, .indirect_command_read = true, .transfer_read = true }, .{ .all_transfer = true }, .{ .transfer_write = true });
    const counters = self.scene.initialCounters();
    self.dev.cmdUpdateBuffer(cmd, frame.device_buffer, 0, @sizeOf(gpu.FrameCounters), &counters);
    if (self.scene.instance_visibility_needs_clear) {
        self.scene.instance_visibility_needs_clear = false;
        self.dev.cmdFillBuffer(cmd, self.scene.instance_visibility_buffer, 0, vk.WHOLE_SIZE, 0);
    }
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, scene_stages.merge(.{ .draw_indirect = true }), .{ .shader_read = true, .shader_write = true, .indirect_command_read = true });
}

/// Copies the counters into the host-visible readback the next use of this frame
/// slot reads.
fn recordStatsCopy(self: *ChunkRenderer, ctx: *const PassContext) void {
    const cmd = ctx.cmd_buffer;
    const frame = self.scene.frameResources(ctx.frame_idx);
    core.memoryBarrier(cmd, self.dev, scene_stages, .{ .shader_write = true }, .{ .all_transfer = true }, .{ .transfer_read = true });
    self.dev.cmdCopyBuffer(cmd, frame.device_buffer, frame.readback_buffer, (&vk.BufferCopy{ .src_offset = @offsetOf(gpu.FrameCounters, "stats"), .dst_offset = frame.readback_offset, .size = @sizeOf(gpu.Stats) })[0..1]);
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .host = true, .all_transfer = true }, .{ .host_read = true, .transfer_write = true });
}

/// Mesh-stage specialization: the workgroup size and whether only positions are needed.
const MeshSpecialization = extern struct {
    workgroup_size: u32,
    depth_only: vk.Bool32,
};

const mesh_specialization_entries: [2]vk.SpecializationMapEntry = .{
    .{ .constant_id = 0, .offset = @offsetOf(MeshSpecialization, "workgroup_size"), .size = @sizeOf(u32) },
    .{ .constant_id = 1, .offset = @offsetOf(MeshSpecialization, "depth_only"), .size = @sizeOf(vk.Bool32) },
};

/// The task and mesh modules every chunk pipeline shares, with their specialization.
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

    const transparent_frag = try core.createShaderModule(self.vk_ctx, transparent_frag_spv);
    defer self.dev.destroyShaderModule(transparent_frag, &self.vk_ctx.vkalloc);
    const blend_attachments: [3]vk.PipelineColorBlendAttachmentState = .{
        .{ .blend_enable = .true, .src_color_blend_factor = .one, .dst_color_blend_factor = .one, .color_blend_op = .add, .src_alpha_blend_factor = .zero, .dst_alpha_blend_factor = .one_minus_src_alpha, .alpha_blend_op = .add, .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true } },
        .{ .blend_enable = .true, .src_color_blend_factor = .one, .dst_color_blend_factor = .one, .color_blend_op = .add, .src_alpha_blend_factor = .one, .dst_alpha_blend_factor = .one, .alpha_blend_op = .add, .color_write_mask = .{ .r = true, .g = true, .b = true, .a = true } },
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
}

/// Rebuilds the depth-only shadow pipeline when the shadow image's format or bias
/// changed since it was built. Returns whether a pipeline exists.
fn ensureShadowPipeline(self: *ChunkRenderer) bool {
    const shadow = self.shadow;
    if (self.pipelines.shadow_version == shadow.pipeline_version and self.pipelines.shadow != .null_handle) return true;
    if (shadow.image_grid == null) return false;
    self.buildShadowPipeline() catch |err| {
        std.log.err("ChunkRenderer: shadow pipeline creation failed: {any}", .{err});
        return false;
    };
    self.pipelines.shadow_version = shadow.pipeline_version;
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
    core.destroyIfValid(self.dev, &self.pipelines.shadow, &self.vk_ctx.vkalloc);
    self.pipelines.shadow = pipeline;
}

pub fn recordPasses(self: *ChunkRenderer, ctx: *const PassContext) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordPasses" });
    defer zone.end();
    self.uploader.cmdAcquireFaceBuffer(ctx.cmd_buffer, ctx.face);

    // The Hi-Z test is only sound against a conservative depth resolve: an average or
    // sample-zero MSAA resolve can sit nearer than the closest sample, which would cull
    // visible silhouettes. Disable occlusion culling rather than test a bad pyramid.
    const hiz_enabled = ctx.occlusion_culling and ctx.depth_resolve_conservative;
    self.writeFrameViews(ctx, hiz_enabled);
    self.recordFrameReset(ctx);

    const main_lists = gpu.mainLists();
    {
        const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "cull" });
        defer gpu_zone.end();
        self.recordCull(ctx, gpu.main_view, .early, self.pyramid.main);
    }
    {
        const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "opaque_early" });
        defer gpu_zone.end();
        self.recordOpaquePass(ctx, .early, main_lists[0]);
    }
    // Build the occlusion pyramid from the early pass's depth so the late cull judges
    // skipped chunks with the current view: camera disocclusions draw this frame, in the
    // late pass, instead of vanishing for a frame. Late-pass geometry is not in it; that
    // only costs a wasted draw for chunks it newly revealed, never a hole. Skipped when
    // no Hi-Z test consumes it: the barrier pair is layout-neutral and the late opaque
    // pass already expects the depth in attachment layout.
    if (hiz_enabled) {
        self.depthToSampledBarrier(ctx, .{ .compute_shader = true }, .{ .shader_read = true });
        {
            const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "hiz_build" });
            defer gpu_zone.end();
            self.pyramid.recordBuild(ctx.cmd_buffer, self.pyramid.main, .{
                .view = ctx.depth_sampled_view,
                .layout = .depth_stencil_read_only_optimal,
                .extent = self.pyramid.depth_extent,
                .reduce = .min,
            });
        }
        self.depthToAttachmentBarrier(ctx, .{ .compute_shader = true }, .{ .shader_read = true });
    }
    {
        const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "hiz_late_cull" });
        defer gpu_zone.end();
        // Orders the early pass's visibility reads before the late tasks write them.
        core.memoryBarrier(ctx.cmd_buffer, self.dev, scene_stages, .{ .shader_read = true, .shader_write = true }, scene_stages, .{ .shader_read = true, .shader_write = true });
        self.recordCull(ctx, gpu.main_view, .late, self.pyramid.main);
    }
    if (hiz_enabled) {
        const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "opaque_late" });
        defer gpu_zone.end();
        // The late pass loads the attachments the early pass stored. The depth barriers
        // above cover only the resolved depth image, not the color or MSAA images.
        core.memoryBarrier(ctx.cmd_buffer, self.dev, depth_write_stages, .{ .color_attachment_write = true, .depth_stencil_attachment_write = true }, depth_write_stages, .{ .color_attachment_read = true, .color_attachment_write = true, .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true });
        self.recordOpaquePass(ctx, .late, main_lists[1]);
    }
    // Depth is final now; transparent tests against it and samples it in the shader.
    self.depthToSampledBarrier(ctx, .{ .early_fragment_tests = true, .late_fragment_tests = true, .fragment_shader = true }, .{ .depth_stencil_attachment_read = true, .shader_read = true });
    {
        const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "transparent" });
        defer gpu_zone.end();
        self.recordTransparentPass(ctx, main_lists[2]);
    }

    self.oit.recordCompositionPass(.{
        .cmd_buffer = ctx.cmd_buffer,
        .extent = ctx.extent,
        .output_image = ctx.output_image,
        .output_view = ctx.output_view,
        .frame_idx = ctx.frame_idx,
        .scatter_enabled = @intFromBool(!ctx.inside_transparent),
        .scatter_light = OitCompositor.volumeScatterLight(ctx.sun_dir),
        .swapchain_old_layout = ctx.swapchain_old_layout,
        .swapchain_layout_ptr = ctx.swapchain_layout_ptr,
    }, ctx.color_image);

    // The shadow tiles fill the tail of the frame, where the GPU is draining and can
    // overlap the next frame's culls; they are sampled from the next frame on.
    if (self.shadow.frameTiles().len > 0 and self.ensureShadowPipeline()) {
        const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "shadow" });
        defer gpu_zone.end();
        self.recordShadowTiles(ctx);
    }

    self.recordStatsCopy(ctx);
    self.uploader.cmdReleaseFaceBuffer(ctx.cmd_buffer, ctx.face);
}

/// Writes this frame's globals, the main view, and one view per scheduled shadow tile.
fn writeFrameViews(self: *ChunkRenderer, ctx: *const PassContext, hiz_enabled: bool) void {
    self.scene.writeGlobals(ctx.frame_idx, gpu.bufferAddress(self.dev, ctx.face.buffer) + ctx.face.offset);
    const eye: @Vector(3, f32) = @floatCast(ctx.view_pos);
    const main_lists = gpu.mainLists();
    var planes: [6][4]f32 = undefined;
    for (&planes, ctx.frustum.planes) |*dst, plane| dst.* = plane;
    self.scene.writeView(ctx.frame_idx, gpu.main_view, .{
        .projview = @bitCast(@shuffle(f32, ctx.projview, undefined, projview_transpose_mask)),
        .planes = planes,
        .eye = .{ eye[0], eye[1], eye[2], 0 },
        .pyramid_size = self.pyramid.main.size(),
        .mip_count = @intCast(self.pyramid.main.mip_views.len),
        .flags = .{ .occlusion = hiz_enabled, .shadow = false },
        .direction_mask = gpu.View.all_directions,
        .visibility_bit = 0,
        .early_list = main_lists[0],
        .late_list = main_lists[1],
        .transparent_list = main_lists[2],
    });
    for (self.shadow.frameTiles(), 0..) |tile, tile_slot| {
        var view = tile.view;
        const lists = gpu.shadowLists(@intCast(tile_slot));
        view.flags.occlusion = ctx.occlusion_culling;
        view.early_list = lists[0];
        view.late_list = lists[1];
        self.scene.writeView(ctx.frame_idx, shadowViewIndex(@intCast(tile_slot)), view);
    }
}

fn shadowViewIndex(tile_slot: u32) u32 {
    return gpu.main_view + 1 + tile_slot;
}

/// Draws every scheduled shadow tile: an early pass of the casters the cascade saw
/// last time, then, with occlusion on, a pyramid of that depth and a late pass of
/// everything it did not hide.
fn recordShadowTiles(self: *ChunkRenderer, ctx: *const PassContext) void {
    const cmd = ctx.cmd_buffer;
    const shadow = self.shadow;
    shadow.recordTilesBegin(cmd, ctx.frame_idx);
    for (shadow.frameTiles(), 0..) |_, slot| {
        const tile_slot: u32 = @intCast(slot);
        const view = shadowViewIndex(tile_slot);
        const lists = gpu.shadowLists(tile_slot);
        // Tiles share batch regions: the previous tile's draws must finish reading them.
        core.memoryBarrier(cmd, self.dev, scene_stages.merge(.{ .draw_indirect = true }), .{ .shader_read = true, .shader_write = true, .indirect_command_read = true }, .{ .compute_shader = true }, .{ .shader_read = true, .shader_write = true });
        shadow.recordTileStart(cmd, ctx.frame_idx, tile_slot);
        self.recordCull(ctx, view, .early, shadow.tile_pyramid);
        self.recordShadowDraw(ctx, tile_slot, .early, lists[0], true);
        if (ctx.occlusion_culling) {
            shadow.recordTilePyramid(cmd, tile_slot);
            core.memoryBarrier(cmd, self.dev, scene_stages, .{ .shader_read = true, .shader_write = true }, scene_stages, .{ .shader_read = true, .shader_write = true });
            self.recordCull(ctx, view, .late, shadow.tile_pyramid);
            self.recordShadowDraw(ctx, tile_slot, .late, lists[1], false);
        }
        shadow.recordTileFinish(cmd, ctx.frame_idx, tile_slot);
    }
}

fn recordShadowDraw(self: *ChunkRenderer, ctx: *const PassContext, tile_slot: u32, phase: gpu.Phase, list: u32, clear: bool) void {
    self.shadow.recordTileRenderingBegin(ctx.cmd_buffer, tile_slot, clear);
    self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.shadow);
    self.pushFrameSet(ctx, .graphics, self.shadow.tile_pyramid, null);
    self.recordDraw(ctx, shadowViewIndex(tile_slot), phase, list);
    self.dev.cmdEndRendering(ctx.cmd_buffer);
}

/// Depth tests, plus the MSAA depth resolve, which runs in the color output stage.
const depth_write_stages: vk.PipelineStageFlags2 = .{ .early_fragment_tests = true, .late_fragment_tests = true, .color_attachment_output = true };

/// Transitions depth from attachment to read-only, visible to the given consumers.
fn depthToSampledBarrier(self: *ChunkRenderer, ctx: *const PassContext, dst_stage: vk.PipelineStageFlags2, dst_access: vk.AccessFlags2) void {
    core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, (&core.makeImageBarrier2(
        ctx.depth_image,
        .depth_stencil_attachment_optimal,
        .depth_stencil_read_only_optimal,
        depth_write_stages,
        .{ .depth_stencil_attachment_write = true, .color_attachment_write = true },
        dst_stage,
        dst_access,
        ctx.depth_aspect_mask,
    ))[0..1]);
}

/// Transitions depth back from read-only to attachment after the given sampled readers,
/// so the following pass can depth-test and write again.
fn depthToAttachmentBarrier(self: *ChunkRenderer, ctx: *const PassContext, src_stage: vk.PipelineStageFlags2, src_access: vk.AccessFlags2) void {
    core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, (&core.makeImageBarrier2(
        ctx.depth_image,
        .depth_stencil_read_only_optimal,
        .depth_stencil_attachment_optimal,
        src_stage,
        src_access,
        depth_write_stages,
        .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true, .color_attachment_write = true },
        ctx.depth_aspect_mask,
    ))[0..1]);
}

fn recordOpaquePass(self: *ChunkRenderer, ctx: *const PassContext, phase: gpu.Phase, list: u32) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordOpaquePass" });
    defer zone.end();

    const use_msaa = ctx.msaa_color_view != null and ctx.color_resolve_view != null and ctx.msaa_sample_count > 1;
    const use_msaa_depth = ctx.msaa_depth_view != null and ctx.depth_resolve_view != null and ctx.msaa_sample_count > 1;
    const color_attachment = if (use_msaa) core.renderingAttachmentColorResolve(ctx.msaa_color_view.?, ctx.color_resolve_view.?, .load, .{ 0.0, 0.0, 0.0, 1.0 }) else core.renderingAttachmentColor(ctx.color_view, .load, .{ 0.0, 0.0, 0.0, 1.0 });
    const depth_attachment = if (use_msaa_depth) core.renderingAttachmentDepthResolve(ctx.msaa_depth_view.?, ctx.depth_resolve_view.?, .depth_stencil_attachment_optimal, .load, 0.0, ctx.depth_resolve_mode) else core.renderingAttachmentDepth(ctx.depth_view, .depth_stencil_attachment_optimal, .load, 0.0);

    self.dev.cmdBeginRendering(ctx.cmd_buffer, &core.renderingInfo(ctx.extent, &.{color_attachment}, &depth_attachment));

    self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.@"opaque");
    core.setDynamicState(self.dev, ctx.cmd_buffer, ctx.extent, .{ .back = true }, .{ .compare_op = .greater, .write = true });
    self.dev.cmdBindDescriptorSets(ctx.cmd_buffer, .graphics, self.pipelines.layout, texture_set, (&self.texture_manager.descriptor_set)[0..1], null);
    self.pushFrameSet(ctx, .graphics, self.pyramid.main, null);
    self.recordDraw(ctx, gpu.main_view, phase, list);

    self.dev.cmdEndRendering(ctx.cmd_buffer);
}

fn recordTransparentPass(self: *ChunkRenderer, ctx: *const PassContext, list: u32) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordTransparentPass" });
    defer zone.end();
    const oit_color_aspect: vk.ImageAspectFlags = .{ .color = true };
    const oit_old_layout: vk.ImageLayout = if (ctx.frame_sequence > 0) .shader_read_only_optimal else .undefined;
    const oit_src_stage: vk.PipelineStageFlags2 = if (ctx.frame_sequence > 0) .{ .fragment_shader = true } else .{ .top_of_pipe = true };
    const oit_src_access: vk.AccessFlags2 = if (ctx.frame_sequence > 0) .{ .shader_read = true } else .{};
    var oit_pre_barriers: [3]vk.ImageMemoryBarrier2 = undefined;
    const oit_images: [3]vk.Image = .{ self.oit.accum.image, self.oit.reveal.image, self.oit.volume_weight.image };
    for (oit_images, &oit_pre_barriers) |image, *barrier| {
        barrier.* = core.makeImageBarrier2(image, oit_old_layout, .color_attachment_optimal, oit_src_stage, oit_src_access, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, oit_color_aspect);
    }
    core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, &oit_pre_barriers);

    const oit_accum_attachment = core.renderingAttachmentColor(self.oit.accum.view, .clear, .{ 0.0, 0.0, 0.0, 1.0 });
    const oit_reveal_attachment = core.renderingAttachmentColor(self.oit.reveal.view, .clear, .{ 0.0, 0.0, 0.0, 0.0 });
    const oit_volume_attachment = core.renderingAttachmentColor(self.oit.volume_weight.view, .clear, .{ 0.0, 0.0, 0.0, 0.0 });
    const oit_depth_attachment = core.renderingAttachmentDepth(ctx.depth_view, .depth_stencil_read_only_optimal, .load, 0.0);
    self.dev.cmdBeginRendering(ctx.cmd_buffer, &core.renderingInfo(ctx.extent, &.{ oit_accum_attachment, oit_reveal_attachment, oit_volume_attachment }, &oit_depth_attachment));

    self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.pipelines.transparent);
    core.setDynamicState(self.dev, ctx.cmd_buffer, ctx.extent, .{}, .{ .compare_op = .greater_or_equal, .write = false });
    self.dev.cmdBindDescriptorSets(ctx.cmd_buffer, .graphics, self.pipelines.layout, texture_set, (&self.texture_manager.descriptor_set)[0..1], null);
    if (self.block_materials.descriptor_set != .null_handle) self.dev.cmdBindDescriptorSets(ctx.cmd_buffer, .graphics, self.pipelines.layout, material_set, (&self.block_materials.descriptor_set)[0..1], null);

    const depth_image_info: vk.DescriptorImageInfo = .{
        .image_layout = .depth_stencil_read_only_optimal,
        .image_view = ctx.depth_sampled_view,
        .sampler = self.texture_manager.sampler,
    };
    self.pushFrameSet(ctx, .graphics, self.pyramid.main, &depth_image_info);
    self.recordDraw(ctx, gpu.main_view, .transparent, list);

    self.dev.cmdEndRendering(ctx.cmd_buffer);
}

test "projview transpose shuffle matches scalar loop" {
    const src: @Vector(16, f32) = .{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const shuffled: [16]f32 = @bitCast(@shuffle(f32, src, undefined, projview_transpose_mask));
    var expected: [16]f32 = undefined;
    for (0..16) |i| {
        const row = i / 4;
        const col = i % 4;
        expected[i] = src[col * 4 + row];
    }
    try std.testing.expectEqual(expected, shuffled);
}
