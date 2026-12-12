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
const meshlet = @import("../../meshlet.zig");
const Mesher = @import("../../Mesher.zig");
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");
const ShadowRenderer = @import("../shadow/ShadowRenderer.zig").ShadowRenderer;

const Vec3d = @Vector(3, f64);
const FreedRegion = gpu.GpuRegionAllocator.FreedRegion;
const Vec3f = @Vector(3, f32);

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

/// Meshes chunks, uploads the meshes, and publishes the finished uploads into the scene.
pub const MeshPublisher = @This();

vk_ctx: *VulkanContext,
allocator: std.mem.Allocator,
dev: DeviceProxy,
uploader: *gpu.MeshUploader,
scene: *gpu.MeshletScene,
shadow: *ShadowRenderer,

meshes: ConcurrentHashMap(RenderBufferKey, gpu.MeshBuffer, std.hash_map.AutoContext(RenderBufferKey), 32) = .init,
/// Submitted uploads in submission order, under `pending_mutex`. Unbounded: every upload with a command buffer holds
/// a pooled command pool, and a clear holds nothing.
pending_uploads: std.Deque(PendingMeshUpload) = .empty,
/// Leaf lock for one peek, pop, push, or capacity reserve of `pending_uploads`. Lock order: `retirer_mutex` and
/// `submit_order_mutex` each before it.
pending_mutex: std.Io.Mutex = .init,
submission_batch: SubmissionBatch = .{},
/// Held from taking a batch until the batch queues its entries, so batches reach the pending deque in order.
submit_order_mutex: std.Io.Mutex = .init,
/// Serializes the retirers, the only consumers of `pending_uploads`, so the front is stable between peek and pop. May
/// be held for a whole pass. The frame thread never takes it.
retirer_mutex: std.Io.Mutex = .init,
retired_meshes_mutex: std.Io.Mutex = .init,
retired_meshes: std.ArrayList(RetiredMeshEntry) = .empty,
/// Guards only `pending_publications`, for appends and the frame's list swap. Lock order: `retirer_mutex` and
/// `retired_meshes_mutex` each before `publications_mutex`; the frame thread takes it alone.
publications_mutex: std.Io.Mutex = .init,
/// Recorded publications, under `publications_mutex`.
pending_publications: std.ArrayList(Publication) = .empty,
/// Frame-thread-only: publications swapped out of `pending_publications` and not yet moved to the backlog.
taken: std.ArrayList(Publication) = .empty,
/// Frame-thread-only backlog in record order, applied from the front.
publish_backlog: std.Deque(Publication) = .empty,
/// Frame-thread-only: the keys that hold a mesh once every taken publication applies. At a
/// remove's turn it matches `meshes`, so it drops a remove of any other key without applying it.
shown_keys: KeySet = .empty,
/// Frame-thread-only: the whole-block world point static instance origins count from (`gpu.Eye`). `rebase` keeps it
/// within `rebase_distance` of the camera.
anchor: Vec3d = @splat(0),
drain_task: BackgroundTask(drainOnce) = .{},

/// Initializes in place: the uploader keeps `self` as its flush context.
pub fn init(
    self: *MeshPublisher,
    allocator: std.mem.Allocator,
    vk_ctx: *VulkanContext,
    uploader: *gpu.MeshUploader,
    scene: *gpu.MeshletScene,
    shadow: *ShadowRenderer,
) void {
    self.* = .{
        .vk_ctx = vk_ctx,
        .allocator = allocator,
        .dev = vk_ctx.dev,
        .uploader = uploader,
        .scene = scene,
        .shadow = shadow,
    };
    uploader.setFlush(self, &flushUploads);
}

/// Cancels and awaits the background drain. Does nothing when none runs. Teardown calls it before
/// waiting for device idle, since the drain submits on the transfer queue.
pub fn stopDrain(self: *MeshPublisher, io: std.Io) void {
    self.drain_task.cancel(io);
}

/// Frees every pending, retired, and shown mesh.
pub fn deinit(self: *MeshPublisher, io: std.Io) void {
    // Stop the background drain before touching any state it shares with the queues.
    self.stopDrain(io);

    // Every region belongs to the shared face buffer. Collect them and free with one sorted merge, so teardown does
    // not pay a sorted insert (and memmove) per mesh.
    var regions: std.ArrayList(FreedRegion) = .empty;
    defer regions.deinit(self.allocator);

    var pending = self.pending_uploads.iterator();
    while (pending.next()) |upload| self.collectPendingUpload(upload, &regions);
    self.pending_uploads.deinit(self.allocator);
    for (self.retired_meshes.items) |entry| appendTeardownRegion(self.allocator, &regions, entry.mesh);
    self.retired_meshes.deinit(self.allocator);
    collectPublications(self.allocator, self.pending_publications.items, &regions);
    self.pending_publications.deinit(self.allocator);
    collectPublications(self.allocator, self.taken.items, &regions);
    self.taken.deinit(self.allocator);
    // publishPending keeps unapplied publications here. Collect those meshes too.
    var backlog = self.publish_backlog.iterator();
    while (backlog.next()) |publication| collectPublications(self.allocator, &.{publication}, &regions);
    self.publish_backlog.deinit(self.allocator);
    self.shown_keys.deinit(self.allocator);

    var it = self.meshes.iterator();
    defer it.deinit(io);
    while (it.next(io) catch unreachable) |entry| appendTeardownRegion(self.allocator, &regions, entry.value_ptr.*);
    self.meshes.deinit(io, self.allocator);

    self.uploader.freeMeshRegions(io, regions.items);
}

fn appendTeardownRegion(allocator: std.mem.Allocator, regions: *std.ArrayList(FreedRegion), mesh: gpu.MeshBuffer) void {
    regions.append(allocator, .{ .offset = mesh.byte_offset, .length = mesh.byte_count }) catch @panic("MeshPublisher.deinit: out of memory collecting meshes");
}

/// Releases a pending upload's pool and collects its regions for the teardown free. The command buffer is already
/// finished: stopDrain and the device-idle wait ran first.
fn collectPendingUpload(self: *MeshPublisher, pending: PendingMeshUpload, regions: *std.ArrayList(FreedRegion)) void {
    const upload = pending.entry.upload orelse return;
    if (upload.opaque_mesh) |half| appendTeardownRegion(self.allocator, regions, half.mesh);
    if (upload.transparent_mesh) |half| appendTeardownRegion(self.allocator, regions, half.mesh);
    self.uploader.returnPool(upload.borrowed);
}

fn collectPublications(allocator: std.mem.Allocator, publications: []const Publication, regions: *std.ArrayList(FreedRegion)) void {
    for (publications) |publication| switch (publication) {
        .retire => |r| appendTeardownRegion(allocator, regions, r.mesh),
        else => {},
    };
}

fn flushUploads(ctx: *anyopaque, io: std.Io) !void {
    const self: *MeshPublisher = @ptrCast(@alignCast(ctx));
    try self.processPendingUploads(io);
}

/// Meshes one chunk and records its upload.
pub fn addChunk(self: *MeshPublisher, io: std.Io, chunk_pos: ChunkPos, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face, grass_blocks: std.EnumSet(World.Block)) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "addChunk" });
    defer zone.end();

    var buffer: [mesh_scratch_bytes]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&buffer, self.allocator);
    var output: Mesher.Output = .{};
    defer output.deinit(bfa.allocator());
    {
        const zone_mesh = tracy.Zone.begin(.{ .src = @src(), .name = "mesh" });
        defer zone_mesh.end();
        try Mesher.mesh(bfa.allocator(), encoding, neighbor_faces, grass_blocks, &output);
    }

    try self.addMesh(io, chunk_pos, output.get(.@"opaque"), output.get(.transparent));
}

/// Clears both mesh halves at the position through the upload batch.
pub fn removeChunk(self: *MeshPublisher, io: std.Io, chunk_pos: ChunkPos) !void {
    const empty: meshlet.Mesh = .{};
    try self.addMesh(io, chunk_pos, &empty, &empty);
}

/// Returns true when an opaque or transparent mesh currently exists at the position.
pub fn hasMesh(self: *MeshPublisher, io: std.Io, chunk_pos: ChunkPos) bool {
    return self.meshes.get(io, .{ .@"opaque" = chunk_pos }) != null or
        self.meshes.get(io, .{ .transparent = chunk_pos }) != null;
}

/// Records an upload of both mesh halves, or a clear when both hold no meshlet.
fn addMesh(self: *MeshPublisher, io: std.Io, chunk_pos: ChunkPos, opaque_mesh: *const meshlet.Mesh, transparent_mesh: *const meshlet.Mesh) !void {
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

    // The pool is already reset: a fresh pool is, and `returnPool` resets on every return.
    try self.dev.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true }, .p_inheritance_info = null });

    const opaque_res = if (opaque_mesh.meshletCount() > 0) self.recordMeshUpload(opaque_mesh, cmd, reservation.staging[0].?, reservation.regions[0].?) else null;
    const transparent_res = if (transparent_mesh.meshletCount() > 0) self.recordMeshUpload(transparent_mesh, cmd, reservation.staging[1].?, reservation.regions[1].?) else null;

    try self.dev.endCommandBuffer(cmd);

    try self.appendToBatch(io, .{ .chunk_pos = chunk_pos, .upload = .{ .borrowed = reservation.borrowed, .opaque_mesh = opaque_res, .transparent_mesh = transparent_res } });
    self.uploader.closeReservation();
}

/// Adds `entry` to the submission batch.
fn appendToBatch(self: *MeshPublisher, io: std.Io, entry: SubmissionBatch.Entry) !void {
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
fn recordMeshUpload(self: *MeshPublisher, mesh: *const meshlet.Mesh, cmd: vk.CommandBuffer, staging_slice: []u8, face_alloc: gpu.GpuRegionAllocator.AllocResult) gpu.UploadResult {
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

fn submitBatch(self: *MeshPublisher, io: std.Io) !void {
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
fn takeBatch(self: *MeshPublisher, io: std.Io, entries: *[batch_size]SubmissionBatch.Entry) usize {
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
fn submitEntries(self: *MeshPublisher, io: std.Io, entries: []const SubmissionBatch.Entry) !void {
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
    // The pending slots are reserved first, so the pushes after the submit cannot fail.
    const submitted = if (self.reservePendingUploads(io, entries.len)) |_|
        self.uploader.submitToTransferQueue(io, cmds[0..cmd_count], max_safe_graphics)
    else |err|
        err;
    const next_val = submitted catch |err| {
        // The reserve or submit failed, so staging, regions, and pools can be released safely.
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

    self.pending_mutex.lockUncancelable(io);
    defer self.pending_mutex.unlock(io);
    for (entries) |entry| self.pending_uploads.pushBackAssumeCapacity(.{ .timeline_value = next_val, .entry = entry });
}

fn reservePendingUploads(self: *MeshPublisher, io: std.Io, count: usize) !void {
    self.pending_mutex.lockUncancelable(io);
    defer self.pending_mutex.unlock(io);
    try self.pending_uploads.ensureUnusedCapacity(self.allocator, count);
}

fn destroyMeshBuffer(self: *MeshPublisher, io: std.Io, mesh: gpu.MeshBuffer) void {
    self.uploader.freeMesh(io, mesh, self.vk_ctx.frame_number.load(.acquire));
}

fn cancelUpload(self: *MeshPublisher, io: std.Io, result: gpu.UploadResult) void {
    self.uploader.cancelStaging(io, result.staging_slice);
    self.destroyMeshBuffer(io, result.mesh);
}

/// Reserves capacity for one retirement before a map mutation, so its later append cannot fail.
fn reserveRetiredMeshes(self: *MeshPublisher, io: std.Io, count: usize) !void {
    if (count == 0) return;
    self.retired_meshes_mutex.lockUncancelable(io);
    defer self.retired_meshes_mutex.unlock(io);
    try self.retired_meshes.ensureUnusedCapacity(self.allocator, count);
}

/// Appends a retirement. The caller must have reserved its slot first.
fn enqueueRetiredMesh(self: *MeshPublisher, io: std.Io, mesh: gpu.MeshBuffer, free_index: bool) void {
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

fn halfPublication(key: RenderBufferKey, upload: ?gpu.UploadResult) Publication {
    return if (upload) |half| .{ .retire = .{ .mesh = half.mesh, .key = key } } else .{ .remove = key };
}

/// Records both halves of a completed upload for publishPending, or neither on a failed reserve.
fn recordUpload(self: *MeshPublisher, io: std.Io, entry: SubmissionBatch.Entry) !void {
    self.publications_mutex.lockUncancelable(io);
    defer self.publications_mutex.unlock(io);
    const halves = [2]Publication{
        halfPublication(.{ .@"opaque" = entry.chunk_pos }, if (entry.upload) |u| u.opaque_mesh else null),
        halfPublication(.{ .transparent = entry.chunk_pos }, if (entry.upload) |u| u.transparent_mesh else null),
    };
    try self.pending_publications.appendSlice(self.allocator, &halves);
}

fn applyRemoveUpload(self: *MeshPublisher, io: std.Io, key: RenderBufferKey) !void {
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
pub fn rebase(self: *MeshPublisher, io: std.Io, view_pos: Vec3d) gpu.Eye {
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
fn markShadowCaster(self: *MeshPublisher, key: RenderBufferKey) void {
    if (key != .@"opaque") return;
    const placement: ChunkPlacement = .of(key.@"opaque");
    const box = placement.bounds();
    self.shadow.markCasterChanged(box[0], box[1], placement.scale * World.ChunkSize);
}

fn applyRetireUpload(self: *MeshPublisher, io: std.Io, new_mesh_in: gpu.MeshBuffer, key: RenderBufferKey) !void {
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

fn retireCompletedUploads(self: *MeshPublisher, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "retireCompletedUploads" });
    defer zone.end();

    self.retirer_mutex.lockUncancelable(io);
    defer self.retirer_mutex.unlock(io);

    const current_transfer_val = try self.dev.getSemaphoreCounterValue(self.vk_ctx.transfer_semaphore);
    self.uploader.retireStaging(io, current_transfer_val);

    while (true) {
        self.pending_mutex.lockUncancelable(io);
        const front = self.pending_uploads.front();
        self.pending_mutex.unlock(io);
        const pending = front orelse return;

        // An unfinished or unrecordable item stays at the front so ordering holds.
        if (current_transfer_val < pending.timeline_value) return;
        try self.recordUpload(io, pending.entry);

        if (pending.entry.upload) |u| self.uploader.returnPool(u.borrowed);
        self.pending_mutex.lockUncancelable(io);
        _ = self.pending_uploads.popFront();
        self.pending_mutex.unlock(io);
    }
}

/// Time the stream backlog may take per frame: a teleport can publish thousands at once, and the rest
/// carry over in streamer order. A time rather than a count keeps the drain rate proportional to cost.
const publish_budget_ns = 250 * std.time.ns_per_us;
const publish_reserve_batch = 64;

/// Applies completed uploads in the frame's GPU-idle window. The next frame retries a failed apply.
pub fn publishPending(self: *MeshPublisher, io: std.Io) void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "publishPending" });
    defer zone.end();

    self.takePublications(io);
    self.applyBacklog(io);
}

/// Moves the drain's publications behind the unapplied backlog, dropping the removes that would remove nothing.
fn takePublications(self: *MeshPublisher, io: std.Io) void {
    // Only swap once the last swap's publications moved on, so they stay ahead of newer records.
    if (self.taken.items.len == 0) {
        self.publications_mutex.lockUncancelable(io);
        std.mem.swap(std.ArrayList(Publication), &self.taken, &self.pending_publications);
        self.publications_mutex.unlock(io);
    }
    const taken = &self.taken;
    // A failed reserve keeps `taken` for the next frame. Each publication adds at most one shown key.
    self.shown_keys.ensureUnusedCapacity(self.allocator, @intCast(taken.items.len)) catch return;
    self.publish_backlog.ensureUnusedCapacity(self.allocator, taken.items.len) catch return;
    for (taken.items) |publication| if (keepsPublication(&self.shown_keys, publication)) self.publish_backlog.pushBackAssumeCapacity(publication);
    taken.clearRetainingCapacity();
}

const KeySet = std.AutoHashMapUnmanaged(RenderBufferKey, void);

/// Tracks the key the publication leaves shown, in record order, and returns whether it changes
/// something: a remove of a key that is not shown would remove nothing. `shown` must have room for one insert.
fn keepsPublication(shown: *KeySet, publication: Publication) bool {
    switch (publication) {
        .retire => |retire| shown.putAssumeCapacity(retire.key, {}),
        .remove => |key| return shown.remove(key),
        .free_index => {},
    }
    return true;
}

/// Applies publications in record order until `publish_budget_ns` runs out.
fn applyBacklog(self: *MeshPublisher, io: std.Io) void {
    const deadline = std.Io.Timestamp.now(io, .awake).nanoseconds + publish_budget_ns;
    // Each publication retires at most one mesh. Reserving a batch at a time takes one lock per
    // batch and keeps every append below infallible.
    var reserved: usize = 0;
    while (self.publish_backlog.frontPtr()) |publication| {
        if (reserved == 0) {
            self.reserveRetiredMeshes(io, publish_reserve_batch) catch |err| return logPublishRetry(err);
            reserved = publish_reserve_batch;
        }
        self.applyPublication(io, publication.*) catch |err| {
            logPublishRetry(err);
            break;
        };
        _ = self.publish_backlog.popFront();
        reserved -= 1;
        if (std.Io.Timestamp.now(io, .awake).nanoseconds >= deadline) break;
    }
}

fn logPublishRetry(err: anyerror) void {
    std.log.err("MeshPublisher: publication failed (error {s}); retrying next frame", .{@errorName(err)});
}

fn applyPublication(self: *MeshPublisher, io: std.Io, publication: Publication) !void {
    switch (publication) {
        .retire => |r| try self.applyRetireUpload(io, r.mesh, r.key),
        .remove => |key| try self.applyRemoveUpload(io, key),
        .free_index => |gpu_index| self.scene.releaseInstance(gpu_index),
    }
}

/// Submits the pending upload batch and retires completed transfers. Runs on the drain
/// task or the uploader's flush, never on the frame path.
fn processPendingUploads(self: *MeshPublisher, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "processPendingUploads" });
    defer zone.end();

    try self.submitBatch(io);
    try self.retireCompletedUploads(io);
}

/// Submits the pending upload batch without retiring completed transfers.
pub fn flushPendingUploads(self: *MeshPublisher, io: std.Io) !void {
    try self.submitBatch(io);
}

/// One drain pass on a background task: flush the batch, retire completed uploads, free
/// retired GPU resources. Scene writes go through `publishPending`.
fn drainOnce(self: *MeshPublisher, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "drainOnce" });
    defer zone.end();

    try self.processPendingUploads(io);
    try self.processRetired(io);
}

/// Reaps the finished drain pass, returning its error, and dispatches the next. The frame never waits on a
/// running pass.
pub fn restartDrain(self: *MeshPublisher, io: std.Io) !void {
    if (self.drain_task.is_running.load(.seq_cst)) return;
    try self.drain_task.start(io, .{ self, io });
}

fn recordFreeIndex(self: *MeshPublisher, io: std.Io, gpu_index: u32) !void {
    self.publications_mutex.lockUncancelable(io);
    defer self.publications_mutex.unlock(io);
    try self.pending_publications.append(self.allocator, .{ .free_index = gpu_index });
}

/// Retires GPU resources once the graphics timeline passes their recorded frame. It needs no `retirer_mutex`: it
/// touches only `retired_meshes`, the uploader's own locked lists, and `pending_publications`.
fn processRetired(self: *MeshPublisher, io: std.Io) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "processRetired" });
    defer zone.end();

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
                self.recordFreeIndex(io, entry.mesh.gpu_index) catch |err| {
                    std.log.warn("MeshPublisher: deferring candidate slot free (error {s}); retrying next pass", .{@errorName(err)});
                    continue; // The entry stays queued. Retry on the next pass.
                };
            }
            self.uploader.freeMesh(io, entry.mesh, current_graphics_val);
            _ = items.swapRemove(i);
        }
    }
}

fn testRetire(key: RenderBufferKey) Publication {
    const mesh: gpu.MeshBuffer = .{ .byte_offset = 0, .byte_count = 4, .group_ends = @splat(1), .gpu_index = 0 };
    return .{ .retire = .{ .mesh = mesh, .key = key } };
}

test "keepsPublication drops removes of keys that are not shown at their turn" {
    const gpa = std.testing.allocator;
    var shown: KeySet = .empty;
    defer shown.deinit(gpa);
    const chunk_pos: ChunkPos = .{ .level = 0, .position = .{ 1, 2, 3 } };
    const solid: RenderBufferKey = .{ .@"opaque" = chunk_pos };
    const water: RenderBufferKey = .{ .transparent = chunk_pos };

    // The water retire lands between the two water removes, so only the later one stays.
    const taken: [7]Publication = .{ testRetire(solid), .{ .remove = water }, testRetire(water), .{ .remove = water }, .{ .remove = solid }, .{ .free_index = 7 }, .{ .remove = solid } };
    const expected: [5]Publication = .{ testRetire(solid), testRetire(water), .{ .remove = water }, .{ .remove = solid }, .{ .free_index = 7 } };
    try shown.ensureUnusedCapacity(gpa, taken.len);
    var kept: usize = 0;
    for (taken) |publication| {
        if (!keepsPublication(&shown, publication)) continue;
        try std.testing.expectEqualDeep(expected[kept], publication);
        kept += 1;
    }
    try std.testing.expectEqual(expected.len, kept);
    try std.testing.expectEqual(@as(u32, 0), shown.count());

    // Shown keys carry over to later takes.
    try shown.ensureUnusedCapacity(gpa, 2);
    try std.testing.expect(keepsPublication(&shown, testRetire(solid)));
    try std.testing.expect(keepsPublication(&shown, .{ .remove = solid }));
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

test {
    std.testing.refAllDecls(@This());
}
