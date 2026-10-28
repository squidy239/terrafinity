//! GPU-voxelized triangle models (`VoxelObject`). Each object's voxel grid is split into 32^3 bricks, and every
//! brick owns a scene slot that voxelize.comp fills every frame, so the chunk cull, task, and mesh stages draw it
//! like a chunk. Nothing is capped: the buffers the CPU sizes grow before recording, and the pools the GPU fills
//! (bins, material pages, meshlets) grow from the demand it reports. Frame-thread only.

const std = @import("std");

const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const utils = @import("../../../libs/utils.zig");
const Block = @import("../../../world/Block.zig").Block;
const obj = @import("obj");
const VoxelObject = @import("../../VoxelObject.zig");
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");
const Frustum = @import("../Frustum.zig").Frustum;

const VoxelObjects = @This();

const Model = VoxelObject.Model;
const alignment = gpu.cull_buffer_alignment;
const Aligned = []align(alignment.toByteUnits()) u32;
const Vec3d = @Vector(3, f64);
const Vec3f = @Vector(3, f32);
const frames_in_flight = VulkanContext.max_frames_in_flight;

/// Voxels kept around a posed model: a crossing's first flipped voxel and the paint's second voxel lie up to one
/// voxel past a triangle, and both must land in a brick.
const brick_margin: f64 = 1;
/// Bricks the buffers hold before their first growth, with this many materials each.
const initial_bricks: u32 = 8;
const initial_palette_per_brick: u32 = 8;
/// The GPU pools' starting sizes: bin entries, material pages, and words per meshlet pool.
const initial_pools: Pools = .{ .bins = 4096, .pages = 4, .meshlet_words = 1 << 16 };

/// Where a model's triangles sit in the shared model buffers, and its normalized bounds.
const ModelInfo = struct {
    first_triangle: u32 = 0,
    triangle_count: u32 = 0,
    low: Vec3f = @splat(0),
    high: Vec3f = @splat(0),
};

/// How much each CPU-sized buffer holds.
const Capacity = struct {
    objects: u32,
    bricks: u32,
    /// Palette entries, summed over objects.
    palette: u32,
    /// Group counter words, summed over bricks.
    counters: u32,
};

/// How much each GPU-filled pool holds.
const Pools = struct {
    bins: u32,
    pages: u32,
    meshlet_words: u32,
};

/// Every size field of `current` doubled until it holds `need`'s plus `headroom` of it, or null when `current`
/// already holds `need`.
fn grownTo(comptime Sizes: type, current: Sizes, need: Sizes, comptime headroom: enum { none, half }) !?Sizes {
    var grown = current;
    var fits = true;
    inline for (@typeInfo(Sizes).@"struct".field_names) |name| {
        const have = @field(current, name);
        const want = @field(need, name);
        fits = fits and want <= have;
        const target = if (headroom == .half) want +| want / 2 else want;
        var size = @max(have, 1);
        while (size < target) size = try std.math.mul(u32, size, 2);
        @field(grown, name) = size;
    }
    return if (fits) null else grown;
}

/// A buffer slice with its Vulkan buffer and offset, taken once so transfers need no locked lookup.
const Located = struct {
    words: Aligned = &.{},
    buffer: vk.Buffer = .null_handle,
    offset: vk.DeviceSize = 0,
    address: u64 = 0,

    fn alloc(memory: *gpu.GpuMemory, dev: DeviceProxy, pool: core.MemoryPool, words: usize) !Located {
        const allocator = if (pool == .gpu_only) memory.gpuOnly() else memory.cpuToGpu();
        const slice = try allocator.alignedAlloc(u32, alignment, @max(words, 1));
        const location = memory.backing_allocator.getBufferAndOffset(pool, slice.ptr);
        // Shaders reach only device-local memory, so only it needs an address.
        const address = if (pool == .gpu_only) gpu.bufferAddress(dev, location.buffer) + location.offset else 0;
        return .{ .words = slice, .buffer = location.buffer, .offset = location.offset, .address = address };
    }

    fn free(self: Located, memory: *gpu.GpuMemory, pool: core.MemoryPool) void {
        if (self.words.len == 0) return;
        if (pool == .gpu_only) memory.gpuOnly().free(self.words) else memory.cpuToGpu().free(self.words);
    }
};

/// The buffers the CPU sizes from the frame's objects and bricks.
const FrameBuffers = struct {
    capacity: Capacity = .{ .objects = 0, .bricks = 0, .palette = 0, .counters = 0 },
    /// Per frame slot: the `VoxelFrame` header, then the objects' `VoxelParams`.
    objects: [frames_in_flight]gpu.HostMirror = @splat(.{}),
    bricks: [frames_in_flight]gpu.HostMirror = @splat(.{}),
    /// Per frame slot, every object's material texture indices, one u32 each.
    palette: [frames_in_flight]gpu.HostMirror = @splat(.{}),
    counters: Located = .{},
    occupancy: Located = .{},
    parity: Located = .{},
    state: Located = .{},
    bin_starts: Located = .{},
    /// Two pools of per-brick results, one per meshlet pool.
    results: Located = .{},

    fn init(memory: *gpu.GpuMemory, dev: DeviceProxy, capacity: Capacity) !FrameBuffers {
        var buffers: FrameBuffers = .{ .capacity = capacity };
        errdefer buffers.deinit(memory);
        for (&buffers.objects, &buffers.bricks, &buffers.palette) |*objects, *bricks, *palette| {
            objects.* = try .init(memory, @sizeOf(gpu.VoxelFrame) + @as(usize, capacity.objects) * @sizeOf(gpu.VoxelParams));
            bricks.* = try .init(memory, @as(usize, capacity.bricks) * @sizeOf(gpu.VoxelBrick));
            palette.* = try .init(memory, @as(usize, capacity.palette) * @sizeOf(u32));
        }
        const bricks: usize = capacity.bricks;
        buffers.counters = try .alloc(memory, dev, .gpu_only, capacity.counters);
        buffers.occupancy = try .alloc(memory, dev, .gpu_only, bricks * gpu.voxel_brick_columns);
        buffers.parity = try .alloc(memory, dev, .gpu_only, bricks * gpu.voxel_brick_size);
        buffers.state = try .alloc(memory, dev, .gpu_only, bricks * gpu.voxel_state_words);
        buffers.bin_starts = try .alloc(memory, dev, .gpu_only, bricks + 1);
        buffers.results = try .alloc(memory, dev, .gpu_only, 2 * bricks * gpu.voxel_result_words);
        return buffers;
    }

    fn deinit(self: FrameBuffers, memory: *gpu.GpuMemory) void {
        for (self.objects, self.bricks, self.palette) |objects, bricks, palette| {
            objects.deinit(memory);
            bricks.deinit(memory);
            palette.deinit(memory);
        }
        for ([_]Located{ self.counters, self.occupancy, self.parity, self.state, self.bin_starts, self.results }) |located| located.free(memory, .gpu_only);
    }
};

/// The pools voxelize.comp fills, sized from the demand it reports.
const PoolBuffers = struct {
    pools: Pools = .{ .bins = 0, .pages = 0, .meshlet_words = 0 },
    bins: Located = .{},
    pages: Located = .{},
    /// Two meshlet pools back to back, alternating by frame.
    faces: Located = .{},

    fn init(memory: *gpu.GpuMemory, dev: DeviceProxy, pools: Pools) !PoolBuffers {
        var buffers: PoolBuffers = .{ .pools = pools };
        errdefer buffers.deinit(memory);
        buffers.bins = try .alloc(memory, dev, .gpu_only, pools.bins);
        buffers.pages = try .alloc(memory, dev, .gpu_only, @as(usize, pools.pages) * gpu.voxel_brick_cells);
        buffers.faces = try .alloc(memory, dev, .gpu_only, 2 * @as(usize, pools.meshlet_words));
        return buffers;
    }

    fn deinit(self: PoolBuffers, memory: *gpu.GpuMemory) void {
        for ([_]Located{ self.bins, self.pages, self.faces }) |located| located.free(memory, .gpu_only);
    }
};

/// Where an object's bricks sit this frame.
const Placement = struct {
    /// Absolute position of the center of the object's voxel (0, 0, 0).
    origin: Vec3d,
    bricks: [3]u32,
    first_brick: u32,

    fn brickCount(self: Placement) u32 {
        return self.bricks[0] * self.bricks[1] * self.bricks[2];
    }
};

/// What an object index held in a frame, so the next frame can copy its bricks instead of voxelizing them again.
const Record = struct {
    object: VoxelObject,
    /// `VulkanContext.frame_number` when recorded.
    frame_number: u64,
    first_brick: u32,
};

vk_ctx: *VulkanContext,
allocator: std.mem.Allocator,
memory: *gpu.GpuMemory,
dev: DeviceProxy,
/// Every model's vertices (xyz, w unused), loaded once.
vertices: Located = .{},
/// Vertex indices, then the material.
triangles: Located = .{},
models: std.EnumArray(Model, ModelInfo) = .initFill(.{}),
frame_buffers: FrameBuffers = .{},
pool_buffers: PoolBuffers = .{},
/// The demand counters, and per frame slot the host copy the CPU reads one submission later.
demand: Located = .{},
demand_readback: [frames_in_flight]Located = @splat(.{}),
/// Every posed object from the last `setObjects`.
posed: std.ArrayList(VoxelObject) = .empty,
/// The visible posed objects the next frame draws, and the bricks they cover.
objects: std.ArrayList(VoxelObject) = .empty,
brick_count: u32 = 0,
/// Scene slot per brick index, allocated on first use and kept. The first `brick_count` are active.
slots: std.ArrayList(u32) = .empty,
/// Per object index and meshlet pool, what that pool holds. A pose unchanged since the last submitted frame is
/// copied out of the other pool.
history: std.ArrayList([2]?Record) = .empty,

/// Loads every model from `models/` in the selected pack and creates the buffers.
pub fn init(self: *VoxelObjects, io: std.Io, allocator: std.mem.Allocator, vk_ctx: *VulkanContext, memory: *gpu.GpuMemory, single_time: *core.SingleTime, selected_pack: []const u8) !void {
    self.* = .{ .vk_ctx = vk_ctx, .allocator = allocator, .memory = memory, .dev = vk_ctx.dev };
    errdefer self.deinit();
    try self.loadModels(io, single_time, selected_pack);
    self.frame_buffers = try .init(memory, self.dev, .{
        .objects = initial_bricks,
        .bricks = initial_bricks,
        .palette = initial_bricks * initial_palette_per_brick,
        .counters = initial_bricks * gpu.voxelCounterWords(initial_palette_per_brick),
    });
    self.pool_buffers = try .init(memory, self.dev, initial_pools);
    self.demand = try .alloc(memory, self.dev, .gpu_only, gpu.voxel_demand_words);
    for (&self.demand_readback) |*readback| {
        readback.* = try .alloc(memory, self.dev, .cpu_to_gpu, gpu.voxel_demand_words);
        @memset(readback.words, 0);
    }
}

pub fn deinit(self: *VoxelObjects) void {
    self.vertices.free(self.memory, .gpu_only);
    self.triangles.free(self.memory, .gpu_only);
    self.frame_buffers.deinit(self.memory);
    self.pool_buffers.deinit(self.memory);
    self.demand.free(self.memory, .gpu_only);
    for (self.demand_readback) |readback| readback.free(self.memory, .cpu_to_gpu);
    self.posed.deinit(self.allocator);
    self.objects.deinit(self.allocator);
    self.slots.deinit(self.allocator);
    self.history.deinit(self.allocator);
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
        const bounds = appendModel(self.allocator, parsed, &vertices, &triangles) catch |err| {
            std.log.err("VoxelObjects: {s}{s} has no usable faces: {any}", .{ pack.path, model.fileName(), err });
            return err;
        };
        self.models.set(model, .{
            .first_triangle = first_triangle,
            .triangle_count = @as(u32, @intCast(triangles.items.len)) - first_triangle,
            .low = bounds[0],
            .high = bounds[1],
        });
    }

    self.vertices = try .alloc(self.memory, self.dev, .gpu_only, 4 * vertices.items.len);
    self.triangles = try .alloc(self.memory, self.dev, .gpu_only, 4 * triangles.items.len);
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

/// Appends every mesh of `parsed`, centered on the origin with its largest extent scaled to one unit, and returns
/// its normalized bounds. Polygons split into triangle fans. Each distinct `usemtl` name is a material, numbered by
/// first appearance.
fn appendModel(allocator: std.mem.Allocator, parsed: obj.ObjData, vertices: *std.ArrayList([4]f32), triangles: *std.ArrayList([4]u32)) ![2]Vec3f {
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
    return .{ (low - center) * scale, (high - center) * scale };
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

    const src = self.memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, staging.ptr);
    const cmd = try single_time.begin();
    self.dev.cmdCopyBuffer(cmd, src.buffer, self.vertices.buffer, (&vk.BufferCopy{ .src_offset = src.offset, .dst_offset = self.vertices.offset, .size = vertex_bytes.len })[0..1]);
    self.dev.cmdCopyBuffer(cmd, src.buffer, self.triangles.buffer, (&vk.BufferCopy{ .src_offset = src.offset + vertex_bytes.len, .dst_offset = self.triangles.offset, .size = triangle_bytes.len })[0..1]);
    // Later frames run on the same queue, so this barrier orders the copies before every voxelize pass.
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .compute_shader = true }, .{ .shader_read = true });
    try single_time.end(io, cmd);
}

/// Materials voxelize.comp sees for an object: its palette, or one stone when empty.
fn paletteCount(object: VoxelObject) u32 {
    return @intCast(@max(object.palette.len, 1));
}

fn voxelSize(object: VoxelObject) f64 {
    return std.math.ldexp(@as(f64, 1), -@as(i32, object.voxel_shift));
}

/// The bricks covering the posed model's bounds plus `brick_margin`, centered on them. Voxel centers sit at
/// (n + 1/2) * voxel - 1/2 for whole n, so voxel corners lie on the block grid subdivided by 1 / voxel, which
/// `faceUv` needs to repeat block textures per voxel, and the voxels never move in the world as the bricks move.
fn place(info: ModelInfo, object: VoxelObject, first_brick: u32) Placement {
    const voxel = voxelSize(object);
    var low: Vec3d = @splat(std.math.inf(f64));
    var high: Vec3d = @splat(-std.math.inf(f64));
    for (0..8) |corner_index| {
        var corner: Vec3f = undefined;
        inline for (0..3) |axis| corner[axis] = if ((corner_index >> axis) & 1 == 1) info.high[axis] else info.low[axis];
        const world = @as(Vec3d, @floatCast(VoxelObject.rotate(object.rotation, corner * @as(Vec3f, @splat(object.size))))) + object.position;
        low = @min(low, world);
        high = @max(high, world);
    }
    // Lattice index of the voxel whose center is nearest each bound, widened by the margin.
    const half: Vec3d = @splat(0.5);
    const size: Vec3d = @splat(voxel);
    const first = @floor((low + half) / size - half) - @as(Vec3d, @splat(brick_margin));
    const last = @ceil((high + half) / size - half) + @as(Vec3d, @splat(brick_margin));
    const voxels = last - first + @as(Vec3d, @splat(1));
    const brick_voxels: Vec3d = @splat(gpu.voxel_brick_size);
    const bricks = @ceil(voxels / brick_voxels);
    const start = first - @floor((bricks * brick_voxels - voxels) / @as(Vec3d, @splat(2)));
    return .{
        .origin = (start + half) * size - half,
        .bricks = @as(@Vector(3, u32), @intFromFloat(bricks)),
        .first_brick = first_brick,
    };
}

/// Stores the posed objects the next frames may draw, until the next call. `cull` picks each frame's visible ones.
pub fn setObjects(self: *VoxelObjects, objects: []const VoxelObject) !void {
    self.posed.clearRetainingCapacity();
    try self.posed.appendSlice(self.allocator, objects);
}

/// Whether an object's bricks touch the view frustum. `frustum` is camera-relative, with the eye at `view_pos`.
fn isVisible(placement: Placement, object: VoxelObject, frustum: Frustum, view_pos: Vec3d) bool {
    const voxel = voxelSize(object);
    // Voxel faces sit half a voxel from the centers, so the bricks span [origin - voxel / 2, + bricks * 32 voxels].
    const low = placement.origin - @as(Vec3d, @splat(voxel / 2)) - view_pos;
    const high = low + @as(Vec3d, @floatFromInt(@as(@Vector(3, u32), placement.bricks))) * @as(Vec3d, @splat(voxel * gpu.voxel_brick_size));
    return frustum.boxInFrustum(@floatCast(low), @floatCast(high));
}

/// Picks the posed objects whose bricks touch the view frustum, so nothing off screen is voxelized. Then places their
/// bricks, grows the CPU-sized buffers, activates a scene slot per brick, and deactivates the slots of bricks gone
/// since the last call. Call it on the frame thread before recording, since growing the buffers or the scene waits
/// for submitted frames.
pub fn cull(self: *VoxelObjects, scene: *gpu.MeshletScene, frustum: Frustum, view_pos: Vec3d) !void {
    const posed = self.posed.items;
    try self.objects.ensureTotalCapacity(self.allocator, posed.len);
    try self.history.ensureTotalCapacity(self.allocator, posed.len);
    var need: Capacity = .{ .objects = 0, .bricks = 0, .palette = 0, .counters = 0 };
    for (posed) |object| {
        const placement = place(self.models.get(object.model), object, need.bricks);
        if (!isVisible(placement, object, frustum, view_pos)) continue;
        need.objects += 1;
        need.bricks += placement.brickCount();
        need.palette += paletteCount(object);
        need.counters += placement.brickCount() * gpu.voxelCounterWords(paletteCount(object));
    }
    try self.ensureFrameCapacity(need);
    try self.slots.ensureTotalCapacity(self.allocator, need.bricks);
    while (self.slots.items.len < need.bricks) self.slots.appendAssumeCapacity(try scene.allocIndex());

    // One of the two ranges is empty. A newly active brick starts from the CPU's stub instance, which the emit pass
    // overwrites before any cull reads it.
    const kept = @min(need.bricks, self.brick_count);
    for (self.slots.items[kept..need.bricks]) |slot| scene.activateVoxelInstance(slot);
    for (self.slots.items[kept..self.brick_count]) |slot| scene.markInactive(slot);
    self.brick_count = need.bricks;

    // The same test as above, so the kept objects match `need`.
    self.objects.clearRetainingCapacity();
    var first_brick: u32 = 0;
    for (posed) |object| {
        const placement = place(self.models.get(object.model), object, first_brick);
        if (!isVisible(placement, object, frustum, view_pos)) continue;
        self.objects.appendAssumeCapacity(object);
        first_brick += placement.brickCount();
    }
    const count = self.objects.items.len;
    self.history.shrinkRetainingCapacity(@min(self.history.items.len, count));
    while (self.history.items.len < count) self.history.appendAssumeCapacity(.{ null, null });
}

/// Grows the CPU-sized buffers to hold `need`. Their contents are rewritten every frame, but the results buffer holds
/// last frame's bricks, so growth forgets every record.
fn ensureFrameCapacity(self: *VoxelObjects, need: Capacity) !void {
    const capacity = try grownTo(Capacity, self.frame_buffers.capacity, need, .none) orelse return;
    std.log.info("VoxelObjects: growing to {d} objects, {d} bricks, {d} palette entries, {d} counters", .{ capacity.objects, capacity.bricks, capacity.palette, capacity.counters });
    const grown: FrameBuffers = try .init(self.memory, self.dev, capacity);
    errdefer grown.deinit(self.memory);
    try self.vk_ctx.waitSubmittedFrames();
    self.frame_buffers.deinit(self.memory);
    self.frame_buffers = grown;
    self.forgetHistory();
}

fn forgetHistory(self: *VoxelObjects) void {
    for (self.history.items) |*records| records.* = .{ null, null };
}

/// Grows every GPU-filled pool the frame slot's last submission overflowed, to 1.5 times its demand. That frame drew
/// the overflowing bricks empty, and the pools move, so growth forgets every record and the next frame voxelizes
/// everything again. Then reserves the scene batches the pool's meshlets can fill. Call it on the frame thread before
/// recording and before `MeshletScene.ensureBatchCapacity`, once that slot's submission has finished.
pub fn applyFeedback(self: *VoxelObjects, scene: *gpu.MeshletScene, frame_idx: u32) !void {
    try self.growPools(frame_idx);
    const pool_meshlets = self.pool_buffers.pools.meshlet_words / gpu.voxel_meshlet_stride;
    scene.reserveVoxelBatches(if (self.brick_count == 0) 0 else pool_meshlets / gpu.batch_meshlets);
}

fn growPools(self: *VoxelObjects, frame_idx: u32) !void {
    const demand = self.demand_readback[frame_idx].words;
    const need: Pools = .{
        .bins = demand[@backingInt(gpu.VoxelDemand.bins)],
        .pages = demand[@backingInt(gpu.VoxelDemand.pages)],
        .meshlet_words = demand[@backingInt(gpu.VoxelDemand.meshlet_words)],
    };
    const grown_pools = try grownTo(Pools, self.pool_buffers.pools, need, .half) orelse return;
    std.log.info("VoxelObjects: growing pools to {d} bin entries, {d} material pages, {d} meshlet words", .{ grown_pools.bins, grown_pools.pages, grown_pools.meshlet_words });
    const grown: PoolBuffers = try .init(self.memory, self.dev, grown_pools);
    errdefer grown.deinit(self.memory);
    try self.vk_ctx.waitSubmittedFrames();
    self.pool_buffers.deinit(self.memory);
    self.pool_buffers = grown;
    // Every slot's readback predates the growth, so none may trigger another.
    for (self.demand_readback) |readback| @memset(readback.words, 0);
    self.forgetHistory();
}

/// Bricks the next frame voxelizes.
pub fn brickCount(self: *const VoxelObjects) u32 {
    return self.brick_count;
}

/// The addresses `Globals` carries for this frame slot.
pub fn globalsAddresses(self: *const VoxelObjects, frame_idx: u32) gpu.VoxelAddresses {
    return .{
        .faces = self.pool_buffers.faces.address,
        .frame = self.frame_buffers.objects[frame_idx].deviceAddress(self.memory, self.dev),
    };
}

/// Writes this frame's header, objects, bricks, and palettes, and decides which objects copy last frame's bricks.
/// Returns the frame's bin work items: the triangles of every object voxelized again.
pub fn writeParams(self: *VoxelObjects, frame_idx: u32) u32 {
    const frame_number = self.vk_ctx.frame_number.load(.acquire);
    const pool: u1 = @truncate(frame_number);
    const buffers = &self.frame_buffers;
    const objects_host = buffers.objects[frame_idx].host;
    const params = std.mem.bytesAsSlice(gpu.VoxelParams, objects_host[@sizeOf(gpu.VoxelFrame)..][0 .. self.objects.items.len * @sizeOf(gpu.VoxelParams)]);
    const bricks = std.mem.bytesAsSlice(gpu.VoxelBrick, buffers.bricks[frame_idx].host[0 .. @as(usize, self.brick_count) * @sizeOf(gpu.VoxelBrick)]);
    const palette = std.mem.bytesAsSlice(u32, buffers.palette[frame_idx].host);
    const indexer = std.enums.EnumIndexer(Block);

    var work: u32 = 0;
    var palette_word: u32 = 0;
    var counter_word: u32 = 0;
    var first_brick: u32 = 0;
    for (params, self.objects.items, self.history.items, 0..) |*dst, object, *records, index| {
        const info = self.models.get(object.model);
        // The same placement `cull` sized the frame for: `place` depends only on the object and its first brick.
        const placement = place(info, object, first_brick);
        first_brick += placement.brickCount();
        const palette_count = paletteCount(object);
        const blocks: []const Block = if (object.palette.len > 0) object.palette else &.{.stone};
        for (palette[palette_word..][0..palette_count], blocks) |*texture, block| texture.* = @intCast(indexer.indexOf(block));

        // The other pool holds the last frame's bricks when that frame was submitted with this pose.
        const previous: ?u32 = if (records[pool ^ 1]) |last|
            if (last.frame_number +% 1 == frame_number and samePose(last.object, object)) last.first_brick else null
        else
            null;
        records[pool] = .{ .object = object, .frame_number = frame_number, .first_brick = placement.first_brick };

        dst.* = objectParams(object, placement, .{
            .info = info,
            .palette_word = palette_word,
            .palette_count = palette_count,
            .counter_word = counter_word,
            .work_first = work,
            .reuse = previous != null,
        });
        self.writeBricks(bricks, @intCast(index), object, placement, previous);
        if (previous == null) work += info.triangle_count;
        palette_word += palette_count;
        counter_word += placement.brickCount() * gpu.voxelCounterWords(palette_count);
    }
    var header = self.frameHeader(frame_idx);
    header.object_count = @intCast(self.objects.items.len);
    header.brick_count = self.brick_count;
    header.work_count = work;
    header.pool = pool;
    @memcpy(objects_host[0..@sizeOf(gpu.VoxelFrame)], std.mem.asBytes(&header));
    return work;
}

fn writeBricks(self: *const VoxelObjects, bricks: []gpu.VoxelBrick, object_index: u32, object: VoxelObject, placement: Placement, previous: ?u32) void {
    const voxel = voxelSize(object);
    var local: u32 = 0;
    for (0..placement.bricks[2]) |z| {
        for (0..placement.bricks[1]) |y| {
            for (0..placement.bricks[0]) |x| {
                defer local += 1;
                const position: @Vector(3, u32) = .{ @intCast(x), @intCast(y), @intCast(z) };
                const origin = placement.origin + @as(Vec3d, @floatFromInt(position)) * @as(Vec3d, @splat(voxel * gpu.voxel_brick_size));
                const brick = placement.first_brick + local;
                bricks[brick] = .{
                    .origin_scale = .{ @floatCast(origin[0]), @floatCast(origin[1]), @floatCast(origin[2]), @floatCast(voxel) },
                    .object = object_index,
                    .instance = self.slots.items[brick],
                    .position = position,
                    .previous = if (previous) |first| first + local else gpu.VoxelBrick.no_previous,
                };
            }
        }
    }
}

/// The header fields that change only when buffers grow.
fn frameHeader(self: *const VoxelObjects, frame_idx: u32) gpu.VoxelFrame {
    const buffers = &self.frame_buffers;
    const pools = &self.pool_buffers;
    const objects = buffers.objects[frame_idx].deviceAddress(self.memory, self.dev);
    return .{
        .objects = objects + @sizeOf(gpu.VoxelFrame),
        .bricks = buffers.bricks[frame_idx].deviceAddress(self.memory, self.dev),
        .vertices = self.vertices.address,
        .triangles = self.triangles.address,
        .palette = buffers.palette[frame_idx].deviceAddress(self.memory, self.dev),
        .counters = buffers.counters.address,
        .pages = pools.pages.address,
        .occupancy = buffers.occupancy.address,
        .parity = buffers.parity.address,
        .state = buffers.state.address,
        .bin_starts = buffers.bin_starts.address,
        .bins = pools.bins.address,
        .results = buffers.results.address,
        .demand = self.demand.address,
        .bin_capacity = pools.pools.bins,
        .page_capacity = pools.pools.pages,
        .meshlet_capacity = pools.pools.meshlet_words,
        .brick_capacity = buffers.capacity.bricks,
    };
}

/// Records the copy of this frame's header, objects, bricks, and palettes into the device copies voxelize.comp
/// reads, then clears the per-brick bin counters and the demand counters.
pub fn recordUploadAndReset(self: *const VoxelObjects, cmd: vk.CommandBuffer, frame_idx: u32) void {
    if (self.brick_count == 0) return;
    const buffers = &self.frame_buffers;
    var palette_entries: usize = 0;
    for (self.objects.items) |object| palette_entries += paletteCount(object);
    buffers.objects[frame_idx].recordPrefixUpload(self.memory, self.dev, cmd, @sizeOf(gpu.VoxelFrame) + self.objects.items.len * @sizeOf(gpu.VoxelParams));
    buffers.bricks[frame_idx].recordPrefixUpload(self.memory, self.dev, cmd, @as(usize, self.brick_count) * @sizeOf(gpu.VoxelBrick));
    buffers.palette[frame_idx].recordPrefixUpload(self.memory, self.dev, cmd, palette_entries * @sizeOf(u32));
    self.dev.cmdFillBuffer(cmd, buffers.state.buffer, buffers.state.offset, @as(vk.DeviceSize, self.brick_count) * gpu.voxel_state_words * @sizeOf(u32), 0);
    self.dev.cmdFillBuffer(cmd, self.demand.buffer, self.demand.offset, gpu.voxel_demand_words * @sizeOf(u32), 0);
}

/// Records the copy of the demand counters into the frame slot's readback, after the voxelize passes.
pub fn recordDemandCopy(self: *const VoxelObjects, cmd: vk.CommandBuffer, frame_idx: u32) void {
    if (self.brick_count == 0) return;
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .all_transfer = true }, .{ .transfer_read = true });
    const readback = self.demand_readback[frame_idx];
    self.dev.cmdCopyBuffer(cmd, self.demand.buffer, readback.buffer, (&vk.BufferCopy{ .src_offset = self.demand.offset, .dst_offset = readback.offset, .size = gpu.voxel_demand_words * @sizeOf(u32) })[0..1]);
}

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

/// Where an object's data lives in the shared buffers this frame.
const ParamsPlacement = struct {
    info: ModelInfo,
    palette_word: u32,
    palette_count: u32,
    counter_word: u32,
    work_first: u32,
    reuse: bool,
};

fn objectParams(object: VoxelObject, placement: Placement, at: ParamsPlacement) gpu.VoxelParams {
    const voxel = voxelSize(object);
    // Grid coordinates are (world - origin) / voxel, with world = rotation * model * size + position.
    const offset = (object.position - placement.origin) / @as(Vec3d, @splat(voxel));
    const model_to_grid: Vec3f = @splat(@floatCast(@as(f64, object.size) / voxel));
    var params: gpu.VoxelParams = .{
        .model_to_grid = undefined,
        .first_triangle = at.info.first_triangle,
        .triangle_count = at.info.triangle_count,
        .first_brick = placement.first_brick,
        .bricks = placement.bricks,
        .palette_word = at.palette_word,
        .palette_count = at.palette_count,
        .counter_word = at.counter_word,
        .work_first = at.work_first,
        .reuse = @intFromBool(at.reuse),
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

test "place covers the posed model with whole bricks and keeps voxel corners on the subdivided block grid" {
    const info: ModelInfo = .{ .low = @splat(-0.5), .high = @splat(0.5) };
    for ([_]f64{ 0, 0.3, -7.77, 100_000.123 }) |coordinate| {
        for ([_]i5{ -2, 4, 7 }) |shift| {
            const object: VoxelObject = .{ .model = .rolling_cube, .position = @splat(coordinate), .voxel_shift = shift, .palette = &.{} };
            const placement = place(info, object, 0);
            const voxel = voxelSize(object);
            // A voxel corner sits half a voxel below its center. Shifted by half a block, it is a whole number of voxels.
            const corner_steps = (placement.origin[0] - voxel / 2 + 0.5) / voxel;
            try std.testing.expectApproxEqAbs(@round(corner_steps), corner_steps, 1e-6);
            // The model spans 2^shift voxels, plus the margin, inside the bricks.
            const span = @as(f64, @floatFromInt(placement.bricks[0])) * gpu.voxel_brick_size * voxel;
            try std.testing.expect(placement.origin[0] <= coordinate - 0.5 and placement.origin[0] + span >= coordinate + 0.5);
        }
    }
    const small: VoxelObject = .{ .model = .rolling_cube, .position = @splat(0.3), .voxel_shift = 4, .palette = &.{} };
    try std.testing.expectEqual([3]u32{ 1, 1, 1 }, place(info, small, 0).bricks);
    const detailed: VoxelObject = .{ .model = .rolling_cube, .position = @splat(0.3), .voxel_shift = 7, .palette = &.{} };
    try std.testing.expectEqual([3]u32{ 5, 5, 5 }, place(info, detailed, 0).bricks);
}

test "isVisible keeps objects whose bricks touch the frustum, relative to the eye" {
    // The identity view-projection clips to the unit cube around the eye.
    const frustum: Frustum = .extractFrustumPlanes(.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 });
    const info: ModelInfo = .{ .low = @splat(-0.5), .high = @splat(0.5) };
    const eye: Vec3d = .{ 1000, 0, 0 };
    const near: VoxelObject = .{ .model = .rolling_cube, .position = eye, .palette = &.{} };
    const far: VoxelObject = .{ .model = .rolling_cube, .position = eye + Vec3d{ 0, 0, 50 }, .palette = &.{} };
    try std.testing.expect(isVisible(place(info, near, 0), near, frustum, eye));
    try std.testing.expect(!isVisible(place(info, far, 0), far, frustum, eye));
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
    const bounds = try appendModel(std.testing.allocator, parsed, &vertices, &triangles);
    try std.testing.expectEqual(@as(f32, 0.5), vertices.items[1][0]);
    try std.testing.expectEqual(@as(f32, -0.5), vertices.items[0][1]);
    try std.testing.expectEqual(@as(f32, 0), bounds[0][2]);
    const materials: [4]u32 = .{ triangles.items[0][3], triangles.items[1][3], triangles.items[2][3], triangles.items[3][3] };
    try std.testing.expectEqual([4]u32{ 0, 0, 1, 0 }, materials);
}
