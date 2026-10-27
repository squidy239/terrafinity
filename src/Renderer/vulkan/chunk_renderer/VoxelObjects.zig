//! GPU-voxelized triangle models (`VoxelObject`). Each of the frame's objects owns a scene slot and a fixed region
//! of the dynamic face buffer, which voxelize.comp refills every frame from the posed model, so the chunk cull,
//! task, and mesh stages draw it like a chunk. Every per-object buffer grows on demand. Frame-thread only.

const std = @import("std");

const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const utils = @import("../../../libs/utils.zig");
const Block = @import("../../../world/Block.zig").Block;
const Chunk = @import("../../../world/Chunk.zig");
const obj = @import("obj");
const VoxelObject = @import("../../VoxelObject.zig");
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");

const VoxelObjects = @This();

const Model = VoxelObject.Model;
const alignment = gpu.cull_buffer_alignment;
const Vec3d = @Vector(3, f64);
const Vec3f = @Vector(3, f32);

/// Objects the per-object buffers hold before their first growth.
const initial_objects: u32 = 8;
/// Palette entries per object the buffers start with.
const initial_palette_per_object: u32 = 8;

/// Where a model's triangles sit in the shared model buffers.
const ModelRange = struct {
    first_triangle: u32,
    triangle_count: u32,
};

/// How much each per-object buffer holds.
const Capacity = struct {
    objects: u32,
    /// Palette entries, summed over objects.
    palette: u32,
    /// Counter words, summed over objects.
    counters: u32,

    fn fits(self: Capacity, need: Capacity) bool {
        return need.objects <= self.objects and need.palette <= self.palette and need.counters <= self.counters;
    }

    /// Each field doubled until it holds `need`.
    fn grownTo(self: Capacity, need: Capacity) !Capacity {
        return .{ .objects = try doubledTo(self.objects, need.objects), .palette = try doubledTo(self.palette, need.palette), .counters = try doubledTo(self.counters, need.counters) };
    }

    fn doubledTo(current: u32, need: u32) !u32 {
        var grown = @max(current, 1);
        while (grown < need) grown = try std.math.mul(u32, grown, 2);
        return grown;
    }
};

/// The per-object GPU buffers. Their contents are rewritten every frame, so growth copies nothing.
const ObjectBuffers = struct {
    capacity: Capacity = .{ .objects = 0, .palette = 0, .counters = 0 },
    /// voxelize.comp output: `gpu.voxel_object_words` per object.
    faces: []align(alignment.toByteUnits()) u32 = &.{},
    /// voxelize.comp scratch: one painted palette index per voxel per object.
    materials: []align(alignment.toByteUnits()) u32 = &.{},
    /// voxelize.comp scratch: `gpu.voxelCounterWords` per object.
    counters: []align(alignment.toByteUnits()) u32 = &.{},
    /// Per frame slot, the frame's `gpu.VoxelParams`.
    params: [VulkanContext.max_frames_in_flight]gpu.HostMirror = @splat(.{}),
    /// Per frame slot, every object's material texture indices, one u32 each.
    palette: [VulkanContext.max_frames_in_flight]gpu.HostMirror = @splat(.{}),

    fn init(memory: *gpu.GpuMemory, capacity: Capacity) !ObjectBuffers {
        var buffers: ObjectBuffers = .{ .capacity = capacity };
        errdefer buffers.deinit(memory);
        const gpu_only = memory.gpuOnly();
        buffers.faces = try gpu_only.alignedAlloc(u32, alignment, @as(usize, capacity.objects) * gpu.voxel_object_words);
        buffers.materials = try gpu_only.alignedAlloc(u32, alignment, @as(usize, capacity.objects) * gpu.voxel_grid_cells);
        buffers.counters = try gpu_only.alignedAlloc(u32, alignment, capacity.counters);
        for (&buffers.params) |*params| params.* = try .init(memory, @as(usize, capacity.objects) * @sizeOf(gpu.VoxelParams));
        for (&buffers.palette) |*palette| palette.* = try .init(memory, @as(usize, capacity.palette) * @sizeOf(u32));
        return buffers;
    }

    fn deinit(self: ObjectBuffers, memory: *gpu.GpuMemory) void {
        const gpu_only = memory.gpuOnly();
        if (self.faces.len > 0) gpu_only.free(self.faces);
        if (self.materials.len > 0) gpu_only.free(self.materials);
        if (self.counters.len > 0) gpu_only.free(self.counters);
        for (self.params) |params| params.deinit(memory);
        for (self.palette) |palette| palette.deinit(memory);
    }
};

vk_ctx: *VulkanContext,
allocator: std.mem.Allocator,
memory: *gpu.GpuMemory,
dev: DeviceProxy,
/// Every model's vertices (xyz, w unused), loaded once.
vertices: []align(alignment.toByteUnits()) [4]f32 = &.{},
/// Vertex indices, then the material.
triangles: []align(alignment.toByteUnits()) [4]u32 = &.{},
models: std.EnumArray(Model, ModelRange) = .initFill(.{ .first_triangle = 0, .triangle_count = 0 }),
buffers: ObjectBuffers = .{},
/// Fixed until the buffers grow, so taken then instead of a locked lookup per frame.
addresses: [VulkanContext.max_frames_in_flight]gpu.VoxelAddresses = undefined,
/// The objects the next frame draws.
objects: std.ArrayList(VoxelObject) = .empty,
/// Scene slot per object index, allocated on first use and kept. The first `objects.items.len` are active.
slots: std.ArrayList(u32) = .empty,
/// Per object index, the pose its face region holds and the frame that recorded it, or null when it holds nothing
/// usable. An unchanged pose from a submitted frame is reused instead of voxelized again.
voxelized: std.ArrayList(?Voxelized) = .empty,

const Voxelized = struct {
    object: VoxelObject,
    /// `VulkanContext.frame_number` when recorded. It advances only on submit, so an equal number means that frame
    /// was abandoned and the region may not hold the pose.
    frame_number: u64,
};

/// Loads every model from `models/` in the selected pack and creates the buffers.
pub fn init(self: *VoxelObjects, io: std.Io, allocator: std.mem.Allocator, vk_ctx: *VulkanContext, memory: *gpu.GpuMemory, single_time: *core.SingleTime, selected_pack: []const u8) !void {
    self.* = .{ .vk_ctx = vk_ctx, .allocator = allocator, .memory = memory, .dev = vk_ctx.dev };
    errdefer self.deinit();
    try self.loadModels(io, single_time, selected_pack);
    self.buffers = try .init(memory, .{
        .objects = initial_objects,
        .palette = initial_objects * initial_palette_per_object,
        .counters = initial_objects * gpu.voxelCounterWords(initial_palette_per_object),
    });
    self.takeAddresses();
}

pub fn deinit(self: *VoxelObjects) void {
    const gpu_only = self.memory.gpuOnly();
    if (self.vertices.len > 0) gpu_only.free(self.vertices);
    if (self.triangles.len > 0) gpu_only.free(self.triangles);
    self.buffers.deinit(self.memory);
    self.objects.deinit(self.allocator);
    self.slots.deinit(self.allocator);
    self.voxelized.deinit(self.allocator);
}

/// Reads, normalizes, and uploads every model. The default pack writes its built-in files when they are missing.
fn loadModels(self: *VoxelObjects, io: std.Io, single_time: *core.SingleTime, selected_pack: []const u8) !void {
    const pack = try utils.openPackDir(io, self.allocator, selected_pack, "models");
    defer self.allocator.free(pack.path);
    defer pack.dir.close(io);

    var vertices: std.ArrayList([4]f32) = .empty;
    defer vertices.deinit(self.allocator);
    var triangles: std.ArrayList([4]u32) = .empty;
    defer triangles.deinit(self.allocator);
    for (std.enums.values(Model)) |model| {
        if (pack.is_default) try writeDefaultModel(io, pack.dir, model);
        const bytes = try pack.dir.readFileAlloc(io, model.fileName(), self.allocator, .unlimited);
        defer self.allocator.free(bytes);
        var parsed = obj.parseObj(self.allocator, bytes) catch |err| {
            std.log.err("VoxelObjects: {s}{s} is not a valid OBJ file: {any}", .{ pack.path, model.fileName(), err });
            return err;
        };
        defer parsed.deinit(self.allocator);
        const first_triangle: u32 = @intCast(triangles.items.len);
        appendModel(self.allocator, parsed, &vertices, &triangles) catch |err| {
            std.log.err("VoxelObjects: {s}{s} has no usable faces: {any}", .{ pack.path, model.fileName(), err });
            return err;
        };
        self.models.set(model, .{ .first_triangle = first_triangle, .triangle_count = @as(u32, @intCast(triangles.items.len)) - first_triangle });
    }

    const gpu_only = self.memory.gpuOnly();
    self.vertices = try gpu_only.alignedAlloc([4]f32, alignment, vertices.items.len);
    self.triangles = try gpu_only.alignedAlloc([4]u32, alignment, triangles.items.len);
    try self.uploadModels(io, single_time, std.mem.sliceAsBytes(vertices.items), std.mem.sliceAsBytes(triangles.items));
}

fn writeDefaultModel(io: std.Io, dir: std.Io.Dir, model: Model) !void {
    if (dir.openFile(io, model.fileName(), .{})) |file| {
        file.close(io);
        return;
    } else |err| if (err != error.FileNotFound) return err;
    const data = switch (model) {
        inline else => |built_in| @field(@import("models"), @tagName(built_in)),
    };
    try dir.writeFile(io, .{ .data = data, .sub_path = model.fileName() });
}

/// Appends every mesh of `parsed`, centered on the origin with its largest extent scaled to one unit. Polygons
/// split into triangle fans. Each distinct `usemtl` name is a material, numbered by first appearance.
fn appendModel(allocator: std.mem.Allocator, parsed: obj.ObjData, vertices: *std.ArrayList([4]f32), triangles: *std.ArrayList([4]u32)) !void {
    const positions = std.mem.bytesAsSlice([3]f32, std.mem.sliceAsBytes(parsed.vertices));
    if (positions.len == 0) return error.EmptyModel;
    var low: Vec3f = @splat(std.math.floatMax(f32));
    var high: Vec3f = @splat(-std.math.floatMax(f32));
    for (positions) |position| {
        low = @min(low, @as(Vec3f, position));
        high = @max(high, @as(Vec3f, position));
    }
    const extent = @reduce(.Max, high - low);
    if (!(extent > 0)) return error.EmptyModel;
    const center = (low + high) * @as(Vec3f, @splat(0.5));
    const scale: Vec3f = @splat(1 / extent);

    const first_vertex: u32 = @intCast(vertices.items.len);
    try vertices.ensureUnusedCapacity(allocator, positions.len);
    for (positions) |position| {
        const normalized = (@as(Vec3f, position) - center) * scale;
        vertices.appendAssumeCapacity(.{ normalized[0], normalized[1], normalized[2], 0 });
    }

    var material_names: std.StringArrayHashMapUnmanaged(void) = .empty;
    defer material_names.deinit(allocator);
    const triangles_before = triangles.items.len;
    for (parsed.meshes) |mesh| {
        var first_index: usize = 0;
        for (mesh.num_vertices) |corner_count| {
            defer first_index += corner_count;
            const material = try faceMaterial(allocator, mesh, first_index, &material_names);
            const corners = mesh.indices[first_index..][0..corner_count];
            if (corners.len < 3) continue;
            for (corners[1 .. corners.len - 1], corners[2..]) |second, third| {
                const fan: [3]obj.Mesh.Index = .{ corners[0], second, third };
                var triangle: [4]u32 = .{ 0, 0, 0, material };
                for (triangle[0..3], fan) |*vertex, index| {
                    const position = index.vertex orelse return error.InvalidModel;
                    if (position >= positions.len) return error.InvalidModel;
                    vertex.* = first_vertex + position;
                }
                try triangles.append(allocator, triangle);
            }
        }
    }
    if (triangles.items.len == triangles_before) return error.EmptyModel;
}

/// The material number of the face starting at index `first_index`, from the `usemtl` range covering it.
fn faceMaterial(allocator: std.mem.Allocator, mesh: obj.Mesh, first_index: usize, names: *std.StringArrayHashMapUnmanaged(void)) !u32 {
    for (mesh.materials) |range| {
        if (first_index < range.start_index or first_index >= range.end_index) continue;
        const entry = try names.getOrPut(allocator, range.material);
        return @intCast(entry.index);
    }
    return 0;
}

/// Copies the model geometry into its device buffers and waits for the copy.
fn uploadModels(self: *VoxelObjects, io: std.Io, single_time: *core.SingleTime, vertex_bytes: []const u8, triangle_bytes: []const u8) !void {
    const staging = try self.memory.cpuToGpu().alignedAlloc(u8, alignment, vertex_bytes.len + triangle_bytes.len);
    defer self.memory.cpuToGpu().free(staging);
    @memcpy(staging[0..vertex_bytes.len], vertex_bytes);
    @memcpy(staging[vertex_bytes.len..], triangle_bytes);

    const backing = &self.memory.backing_allocator;
    const src = backing.getBufferAndOffset(.cpu_to_gpu, staging.ptr);
    const vertices = backing.getBufferAndOffset(.gpu_only, self.vertices.ptr);
    const triangles = backing.getBufferAndOffset(.gpu_only, self.triangles.ptr);
    const cmd = try single_time.begin();
    self.dev.cmdCopyBuffer(cmd, src.buffer, vertices.buffer, (&vk.BufferCopy{ .src_offset = src.offset, .dst_offset = vertices.offset, .size = vertex_bytes.len })[0..1]);
    self.dev.cmdCopyBuffer(cmd, src.buffer, triangles.buffer, (&vk.BufferCopy{ .src_offset = src.offset + vertex_bytes.len, .dst_offset = triangles.offset, .size = triangle_bytes.len })[0..1]);
    // Later frames run on the same queue, so this barrier orders the copies before every voxelize pass.
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .compute_shader = true }, .{ .shader_read = true });
    try single_time.end(io, cmd);
}

fn takeAddresses(self: *VoxelObjects) void {
    for (&self.addresses, self.buffers.params, self.buffers.palette) |*addresses, params, palette| addresses.* = .{
        .faces = self.memory.deviceAddress(self.dev, .gpu_only, self.buffers.faces.ptr),
        .objects = params.deviceAddress(self.memory, self.dev),
        .vertices = self.memory.deviceAddress(self.dev, .gpu_only, self.vertices.ptr),
        .triangles = self.memory.deviceAddress(self.dev, .gpu_only, self.triangles.ptr),
        .materials = self.memory.deviceAddress(self.dev, .gpu_only, self.buffers.materials.ptr),
        .palette = palette.deviceAddress(self.memory, self.dev),
        .counters = self.memory.deviceAddress(self.dev, .gpu_only, self.buffers.counters.ptr),
    };
}

/// Materials voxelize.comp sees for an object: its palette, or one stone when empty.
fn paletteCount(object: VoxelObject) u32 {
    return @intCast(@max(object.palette.len, 1));
}

/// Grows the buffers until they hold `objects`. Runs on the frame thread before recording, so only submitted frames
/// can read the old buffers.
fn ensureCapacity(self: *VoxelObjects, objects: []const VoxelObject) !void {
    var need: Capacity = .{ .objects = @intCast(objects.len), .palette = 0, .counters = 0 };
    for (objects) |object| {
        need.palette += paletteCount(object);
        need.counters += gpu.voxelCounterWords(paletteCount(object));
    }
    if (self.buffers.capacity.fits(need)) return;
    const capacity = try self.buffers.capacity.grownTo(need);
    std.log.info("VoxelObjects: growing to {d} objects, {d} palette entries, {d} counters", .{ capacity.objects, capacity.palette, capacity.counters });
    const grown: ObjectBuffers = try .init(self.memory, capacity);
    errdefer grown.deinit(self.memory);
    try self.vk_ctx.waitSubmittedFrames();
    self.buffers.deinit(self.memory);
    self.buffers = grown;
    self.takeAddresses();
    // The new face buffer holds no meshlets yet.
    for (self.voxelized.items) |*voxelized| voxelized.* = null;
}

/// Sets the objects the next frame draws, activating a scene slot per object and deactivating the slots of objects
/// gone since the last call. Call it on the frame thread before recording, since growing the buffers or the scene
/// waits for submitted frames.
pub fn setObjects(self: *VoxelObjects, scene: *gpu.MeshletScene, objects: []const VoxelObject) !void {
    // Reserve everything first, so a failure leaves every slot and object as it was.
    try self.ensureCapacity(objects);
    try self.objects.ensureTotalCapacity(self.allocator, objects.len);
    try self.slots.ensureTotalCapacity(self.allocator, objects.len);
    try self.voxelized.ensureTotalCapacity(self.allocator, objects.len);
    while (self.slots.items.len < objects.len) self.slots.appendAssumeCapacity(try scene.allocIndex());
    // A newly active index starts from the CPU's stub instance, so it voxelizes in full.
    self.voxelized.shrinkRetainingCapacity(@min(self.voxelized.items.len, objects.len));
    while (self.voxelized.items.len < objects.len) self.voxelized.appendAssumeCapacity(null);
    const previous_count = self.objects.items.len;
    // One of the two ranges is empty.
    const kept = @min(objects.len, previous_count);
    for (self.slots.items[kept..objects.len]) |slot| scene.activateVoxelInstance(slot);
    for (self.slots.items[kept..previous_count]) |slot| scene.markInactive(slot);
    self.objects.clearRetainingCapacity();
    self.objects.appendSliceAssumeCapacity(objects);
}

/// Objects the next frame voxelizes.
pub fn count(self: *const VoxelObjects) u32 {
    return @intCast(self.objects.items.len);
}

/// Writes this frame's voxelize parameters and palettes.
pub fn writeParams(self: *VoxelObjects, frame_idx: u32) void {
    const params = std.mem.bytesAsSlice(gpu.VoxelParams, self.buffers.params[frame_idx].host[0 .. self.objects.items.len * @sizeOf(gpu.VoxelParams)]);
    const palette = std.mem.bytesAsSlice(u32, self.buffers.palette[frame_idx].host);
    const indexer = std.enums.EnumIndexer(Block);
    const frame_number = self.vk_ctx.frame_number.load(.acquire);
    var palette_word: u32 = 0;
    var counter_word: u32 = 0;
    for (params, self.objects.items, self.slots.items[0..self.objects.items.len], self.voxelized.items, 0..) |*dst, object, slot, *voxelized, index| {
        const palette_count = paletteCount(object);
        const blocks: []const Block = if (object.palette.len > 0) object.palette else &.{.stone};
        for (palette[palette_word..][0..palette_count], blocks) |*texture, block| texture.* = @intCast(indexer.indexOf(block));
        const reuse = if (voxelized.*) |last| last.frame_number < frame_number and samePose(last.object, object) else false;
        if (!reuse) voxelized.* = .{ .object = object, .frame_number = frame_number };
        dst.* = self.voxelParams(object, .{
            .instance = slot,
            .data_word = @intCast(index * gpu.voxel_object_words),
            .palette_word = palette_word,
            .palette_count = palette_count,
            .counter_word = counter_word,
            .reuse = reuse,
        });
        palette_word += palette_count;
        counter_word += gpu.voxelCounterWords(palette_count);
    }
}

/// Records the copy of this frame's parameters and palettes into the device copies voxelize.comp reads.
pub fn recordParamsUpload(self: *const VoxelObjects, cmd: vk.CommandBuffer, frame_idx: u32) void {
    if (self.objects.items.len == 0) return;
    var palette_entries: usize = 0;
    for (self.objects.items) |object| palette_entries += paletteCount(object);
    self.buffers.params[frame_idx].recordPrefixUpload(self.memory, self.dev, cmd, self.objects.items.len * @sizeOf(gpu.VoxelParams));
    self.buffers.palette[frame_idx].recordPrefixUpload(self.memory, self.dev, cmd, palette_entries * @sizeOf(u32));
}

/// The center of voxel (0, 0, 0): the point (m + 1/2) * voxel - 1/2 nearest to centering `center` in the grid.
/// Voxel corners then sit on the block grid subdivided by 1 / voxel, which `faceUv` needs to repeat block textures
/// per voxel, and moving the grid by whole voxels never moves a voxel in the world.
fn gridOrigin(center: Vec3d, voxel: f64) Vec3d {
    const half: Vec3d = @splat(0.5);
    const size: Vec3d = @splat(voxel);
    const first = @floor((center + half) / size) - @as(Vec3d, @splat(Chunk.ChunkSize / 2));
    return (first + half) * size - half;
}

/// Where an object's data lives in the shared buffers.
const Placement = struct {
    instance: u32,
    data_word: u32,
    palette_word: u32,
    palette_count: u32,
    counter_word: u32,
    reuse: bool,
};

/// Whether two objects voxelize to the same faces. Palettes compare by identity, since entities pass static tables.
fn samePose(a: VoxelObject, b: VoxelObject) bool {
    if (a.model != b.model or a.size != b.size or a.voxel_shift != b.voxel_shift) return false;
    if (a.palette.ptr != b.palette.ptr or a.palette.len != b.palette.len) return false;
    if (@reduce(.Or, a.position != b.position)) return false;
    for (a.rotation, b.rotation) |a_row, b_row| {
        if (@reduce(.Or, a_row != b_row)) return false;
    }
    return true;
}

fn voxelParams(self: *const VoxelObjects, object: VoxelObject, placement: Placement) gpu.VoxelParams {
    const voxel = std.math.ldexp(@as(f64, 1), -@as(i32, object.voxel_shift));
    const origin = gridOrigin(object.position, voxel);
    // Grid coordinates are (world - origin) / voxel, with world = rotation * model * size + position.
    const offset = (object.position - origin) / @as(Vec3d, @splat(voxel));
    const model_to_grid: Vec3f = @splat(@floatCast(@as(f64, object.size) / voxel));
    const range = self.models.get(object.model);
    var params: gpu.VoxelParams = .{
        .model_to_grid = undefined,
        .origin_scale = .{ @floatCast(origin[0]), @floatCast(origin[1]), @floatCast(origin[2]), @floatCast(voxel) },
        .instance = placement.instance,
        .data_word = placement.data_word,
        .first_triangle = range.first_triangle,
        .triangle_count = range.triangle_count,
        .palette_word = placement.palette_word,
        .palette_count = placement.palette_count,
        .counter_word = placement.counter_word,
        .reuse = @intFromBool(placement.reuse),
    };
    const offsets: [3]f64 = offset;
    for (&params.model_to_grid, object.rotation, offsets) |*row, rotation_row, axis_offset| {
        const scaled = rotation_row * model_to_grid;
        row.* = .{ scaled[0], scaled[1], scaled[2], @floatCast(axis_offset) };
    }
    return params;
}

test {
    std.testing.refAllDecls(@This());
}

test "gridOrigin centers the grid with voxel corners on the subdivided block grid" {
    const voxel: f64 = 1.0 / 16.0;
    for ([_]f64{ 0, 0.3, -7.77, 100_000.123 }) |coordinate| {
        const center: Vec3d = @splat(coordinate);
        const origin = gridOrigin(center, voxel);
        // A voxel corner sits half a voxel below its center. Shifted by half a block, it is a whole number of voxels.
        const corner_steps = (origin[0] - voxel / 2 + 0.5) / voxel;
        try std.testing.expectApproxEqAbs(@round(corner_steps), corner_steps, 1e-6);
        const grid_center = (center[0] - origin[0]) / voxel;
        try std.testing.expect(grid_center >= 15.5 - 1e-9 and grid_center < 16.5);
    }
}

test "appendModel fits the model in one unit, fans polygons, and numbers materials by first use" {
    const source =
        \\v 0 0 4
        \\v 2 0 4
        \\v 2 2 4
        \\v 0 2 4
        \\usemtl red
        \\f 1 2 3 4
        \\usemtl blue
        \\f 1 2 3
        \\usemtl red
        \\f 1 3 4
    ;
    var parsed = try obj.parseObj(std.testing.allocator, source);
    defer parsed.deinit(std.testing.allocator);
    var vertices: std.ArrayList([4]f32) = .empty;
    defer vertices.deinit(std.testing.allocator);
    var triangles: std.ArrayList([4]u32) = .empty;
    defer triangles.deinit(std.testing.allocator);
    try appendModel(std.testing.allocator, parsed, &vertices, &triangles);
    try std.testing.expectEqual(@as(f32, 0.5), vertices.items[1][0]);
    try std.testing.expectEqual(@as(f32, -0.5), vertices.items[0][1]);
    const materials: [4]u32 = .{ triangles.items[0][3], triangles.items[1][3], triangles.items[2][3], triangles.items[3][3] };
    try std.testing.expectEqual([4]u32{ 0, 0, 1, 0 }, materials);
}
