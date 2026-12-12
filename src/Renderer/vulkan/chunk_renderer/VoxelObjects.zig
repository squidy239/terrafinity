//! GPU-voxelized triangle models (`VoxelObject`). Each object's voxel grid is split into 32^3 bricks, and every
//! brick owns a scene slot that voxelize.comp fills every frame, so the chunk cull, task, and mesh stages draw it
//! like a chunk. No buffer carries a fixed cap: the buffers the CPU sizes grow before recording, and the pools the GPU
//! fills (bins, material pages, meshlets) grow from the demand it reports. Frame-thread only.

const std = @import("std");

const vk = @import("vulkan");
const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const utils = @import("../../../libs/utils.zig");
const Block = @import("../../../world/Block.zig").Block;
const Gltf = @import("zgltf").Gltf;
const zignal = @import("zignal");
const VoxelObject = @import("../../VoxelObject.zig");
const Item = @import("../../../entity/Item.zig");
const Rigs = @import("Rigs.zig");
const gltf_read = @import("gltf_read.zig");
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");
const Frustum = @import("../Frustum.zig").Frustum;

const VoxelObjects = @This();

const Model = VoxelObject.Model;
const alignment = gpu.cull_buffer_alignment;
const Aligned = []align(alignment.toByteUnits()) u32;
const Vec3d = @Vector(3, f64);
const Vec3f = @Vector(3, f32);
const Vec2f = @Vector(2, f32);
const frames_in_flight = VulkanContext.max_frames_in_flight;

/// Voxels kept around a posed model: a crossing's first flipped voxel and the paint's second voxel lie up to one
/// voxel past a triangle, and both must land in a brick.
const brick_margin: f64 = 1;
/// Bricks a frame voxelizes at most, over all objects. `cull` skips any object that would pass it. Each brick costs
/// about 4.4 KiB of frame buffers plus a 128 KiB material page when painted, so this bounds them near 70 MiB and
/// 2 GiB, while a huge size or fine `voxel_shift` would ask for millions of bricks and overflow u32 counts.
const max_bricks: u32 = 1 << 14;
/// Bricks the buffers hold before their first growth, with this many materials each.
const initial_bricks: u32 = 8;
const initial_palette_per_brick: u32 = 8;
const initial_bones_per_brick: u32 = 8;
/// The GPU pools' starting sizes.
const initial_pools: Pools = .{ .bins = 4096, .pages = 4, .meshlet_words = 1 << 16, .scratch_words = 1 << 14 };

/// Where a model's triangles and materials sit in the shared model buffers, and its skeleton.
const ModelInfo = struct {
    first_triangle: u32 = 0,
    triangle_count: u32 = 0,
    first_material: u32 = 0,
    rig: Rigs.Rig = .{},
    /// An item icon extruded one unit deep, which `modelStretch` squashes.
    icon_slab: bool = false,
};

/// Every model's geometry, materials, and textures, gathered on the CPU for the one upload at load.
const ModelData = struct {
    /// xyz in the vertex's mesh space, normalized by its model's rig. w has no use.
    vertices: std.ArrayList([4]f32) = .empty,
    /// Per vertex: `Rigs.packSkin` joints and weights.
    skins: std.ArrayList([2]u32) = .empty,
    /// Vertex indices, then the model-local material.
    triangles: std.ArrayList([4]u32) = .empty,
    /// Per triangle: three corner uvs.
    uvs: std.ArrayList([3][2]f32) = .empty,
    /// Per material: its RGBA8 color, then its texture index or `gpu.voxel_no_texture`.
    materials: std.ArrayList([2]u32) = .empty,
    /// Per texture: its first texel, width, height, and `gpu.voxel_texture_clamp` flags.
    textures: std.ArrayList([4]u32) = .empty,
    /// RGBA8, rows top first.
    texels: std.ArrayList(u32) = .empty,

    fn deinit(self: *ModelData, allocator: std.mem.Allocator) void {
        inline for (@typeInfo(ModelData).@"struct".field_names) |name| @field(self, name).deinit(allocator);
    }
};

/// One shared model buffer per `ModelData` list, each named like its `VoxelFrame` address.
const ModelBuffer = std.meta.FieldEnum(ModelData);

/// The color of a material without a glTF base color factor.
const default_material_color: u32 = 0xFFFFFFFF;
/// The texel a missing or unreadable texture shows, like a block without a pack texture.
const missing_texture_color: u32 = 0xFFFF00FF;

/// How much each CPU-sized buffer holds.
const Capacity = struct {
    objects: u32 = 0,
    bricks: u32 = 0,
    /// Palette entries, summed over objects.
    palette: u32 = 0,
    /// Bones, summed over objects.
    bones: u32 = 0,
};

/// How much each GPU-filled pool holds.
const Pools = struct {
    bins: u32 = 0,
    pages: u32 = 0,
    meshlet_words: u32 = 0,
    /// The exposed faces and palette values emit gathers before packing them, two words each.
    scratch_words: u32 = 0,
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

/// The host-written buffers of one frame slot.
const SlotBuffers = struct {
    /// The `VoxelFrame` header, then the objects' `VoxelParams`.
    objects: gpu.HostMirror = .{},
    bricks: gpu.HostMirror = .{},
    /// Every object's material texture indices, one u32 each.
    palette: gpu.HostMirror = .{},
    /// Every object's posed bones, three rows each.
    bones: gpu.HostMirror = .{},

    fn deinit(self: SlotBuffers, memory: *gpu.GpuMemory) void {
        inline for (@typeInfo(SlotBuffers).@"struct".field_names) |name| @field(self, name).deinit(memory);
    }
};

const FrameBuffers = struct {
    capacity: Capacity = .{},
    slots: [frames_in_flight]SlotBuffers = @splat(.{}),
    occupancy: Located = .{},
    parity: Located = .{},
    state: Located = .{},
    bin_starts: Located = .{},
    /// Two pools of per-brick results, one per meshlet pool.
    results: Located = .{},

    fn init(memory: *gpu.GpuMemory, dev: DeviceProxy, capacity: Capacity) !FrameBuffers {
        var buffers: FrameBuffers = .{ .capacity = capacity };
        errdefer buffers.deinit(memory);
        for (&buffers.slots) |*slot| {
            slot.objects = try .init(memory, @sizeOf(gpu.VoxelFrame) + @as(usize, capacity.objects) * @sizeOf(gpu.VoxelParams));
            slot.bricks = try .init(memory, @as(usize, capacity.bricks) * @sizeOf(gpu.VoxelBrick));
            slot.palette = try .init(memory, @as(usize, capacity.palette) * @sizeOf(u32));
            slot.bones = try .init(memory, @as(usize, capacity.bones) * @sizeOf(BoneRows));
        }
        const bricks: usize = capacity.bricks;
        buffers.occupancy = try .alloc(memory, dev, .gpu_only, bricks * gpu.voxel_brick_columns);
        buffers.parity = try .alloc(memory, dev, .gpu_only, bricks * gpu.voxel_brick_size);
        buffers.state = try .alloc(memory, dev, .gpu_only, bricks * gpu.voxel_state_words);
        buffers.bin_starts = try .alloc(memory, dev, .gpu_only, bricks + 1);
        buffers.results = try .alloc(memory, dev, .gpu_only, 2 * bricks * gpu.voxel_result_words);
        return buffers;
    }

    fn deinit(self: FrameBuffers, memory: *gpu.GpuMemory) void {
        for (self.slots) |slot| slot.deinit(memory);
        for ([_]Located{ self.occupancy, self.parity, self.state, self.bin_starts, self.results }) |located| located.free(memory, .gpu_only);
    }
};

/// The pools voxelize.comp fills, sized from the demand it reports.
const PoolBuffers = struct {
    pools: Pools = .{},
    bins: Located = .{},
    pages: Located = .{},
    /// Two meshlet pools back to back, alternating by frame.
    faces: Located = .{},
    scratch: Located = .{},

    fn init(memory: *gpu.GpuMemory, dev: DeviceProxy, pools: Pools) !PoolBuffers {
        var buffers: PoolBuffers = .{ .pools = pools };
        errdefer buffers.deinit(memory);
        buffers.bins = try .alloc(memory, dev, .gpu_only, pools.bins);
        buffers.pages = try .alloc(memory, dev, .gpu_only, @as(usize, pools.pages) * gpu.voxel_brick_cells);
        buffers.faces = try .alloc(memory, dev, .gpu_only, 2 * @as(usize, pools.meshlet_words));
        buffers.scratch = try .alloc(memory, dev, .gpu_only, pools.scratch_words);
        return buffers;
    }

    fn deinit(self: PoolBuffers, memory: *gpu.GpuMemory) void {
        for ([_]Located{ self.bins, self.pages, self.faces, self.scratch }) |located| located.free(memory, .gpu_only);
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

/// What decides the faces an object voxelizes to. It holds values only, so a record never points into an earlier frame.
const PoseKey = struct {
    /// Entities pass at most one block, so a longer palette voxelizes every frame instead of growing every key.
    const max_palette = 16;

    model: Model,
    size: f32,
    voxel_shift: i5,
    snap_to_grid: bool,
    position: Vec3d,
    rotation: VoxelObject.Rotation,
    palette_len: u32,
    /// Block tags, zero past `palette_len`, so keys compare whole.
    palette: [max_palette]Block.Tag = @splat(0),
    /// Each playback's clip and weight, and the clip time `Rigs.pose` samples.
    playbacks: [VoxelObject.max_playbacks]?struct { clip: VoxelObject.Clip, weight: f32, time: ?f32 },

    /// The key of `object`, whose model `rig` rigs, or null when its palette is too long to hold.
    fn init(rig: Rigs.Rig, object: VoxelObject) ?PoseKey {
        if (object.palette.len > max_palette) return null;
        var key: PoseKey = .{
            .model = object.model,
            .size = object.size,
            .voxel_shift = object.voxel_shift,
            .snap_to_grid = object.snap_to_grid,
            .position = object.position,
            .rotation = object.rotation,
            .palette_len = @intCast(object.palette.len),
            .playbacks = undefined,
        };
        for (key.palette[0..object.palette.len], object.palette) |*tag, block| tag.* = @backingInt(block);
        for (&key.playbacks, object.playbacks) |*sampled, maybe_playback| sampled.* = if (maybe_playback) |playback| .{
            .clip = playback.clip,
            .weight = playback.weight,
            .time = Rigs.clipTime(rig, playback),
        } else null;
        return key;
    }
};

/// What an object index held in a frame, so the next frame can copy its bricks instead of voxelizing them again.
const Record = struct {
    key: PoseKey,
    /// `VulkanContext.frame_number` when recorded.
    frame_number: u64,
    first_brick: u32,
};

/// A visible object the next frame draws, where its bricks sit, and what its index held in the last frame that wrote
/// it. A pose unchanged since the last submitted frame lies in the other meshlet pool, so a copy reads it there.
const Drawn = struct {
    object: VoxelObject,
    placement: Placement,
    /// Null when no frame wrote it, or its pose has no key and can never be reused.
    last: ?Record = null,
};

/// One bone as voxelize.comp reads it: the rows of its affine map.
const BoneRows = [3][4]f32;

vk_ctx: *VulkanContext,
allocator: std.mem.Allocator,
memory: *gpu.GpuMemory,
dev: DeviceProxy,
/// The model buffers `ModelData` describes, loaded once.
model_buffers: std.EnumArray(ModelBuffer, Located) = .initFill(.{}),
models: std.EnumArray(Model, ModelInfo) = .initFill(.{}),
rigs: Rigs = .{},
frame_buffers: FrameBuffers = .{},
pool_buffers: PoolBuffers = .{},
/// The demand counters, and per frame slot the host copy the CPU reads one submission later.
demand: Located = .{},
demand_readback: [frames_in_flight]Located = @splat(.{}),
/// The visible posed objects the next frame draws, and the bricks they cover.
drawn: std.ArrayList(Drawn) = .empty,
/// What `drawn` fills: its objects, bricks, palette entries, and bones.
used: Capacity = .{},
/// The bones `cull` posed for every `drawn` object, in order, so a frame poses each object once.
posed_bones: std.ArrayList(Rigs.Mat4) = .empty,
/// Scene slot per brick index, allocated on first use and kept. The first `used.bricks` are active.
slots: std.ArrayList(u32) = .empty,
/// Whether `cull` warned that it cannot place an object, so the renderer warns once instead of every frame.
warned_skip: bool = false,

/// Loads every model from `models/` in the selected pack and creates the buffers.
pub fn init(self: *VoxelObjects, io: std.Io, allocator: std.mem.Allocator, vk_ctx: *VulkanContext, memory: *gpu.GpuMemory, single_time: *core.SingleTime, selected_pack: []const u8) !void {
    self.* = .{ .vk_ctx = vk_ctx, .allocator = allocator, .memory = memory, .dev = vk_ctx.dev };
    errdefer self.deinit();
    try self.loadModels(io, single_time, selected_pack);
    self.frame_buffers = try .init(memory, self.dev, .{
        .objects = initial_bricks,
        .bricks = initial_bricks,
        .palette = initial_bricks * initial_palette_per_brick,
        .bones = initial_bricks * initial_bones_per_brick,
    });
    self.pool_buffers = try .init(memory, self.dev, initial_pools);
    self.demand = try .alloc(memory, self.dev, .gpu_only, gpu.voxel_demand_words);
    for (&self.demand_readback) |*readback| {
        readback.* = try .alloc(memory, self.dev, .cpu_to_gpu, gpu.voxel_demand_words);
        @memset(readback.words, 0);
    }
}

pub fn deinit(self: *VoxelObjects) void {
    for (self.model_buffers.values) |located| located.free(self.memory, .gpu_only);
    self.rigs.deinit(self.allocator);
    self.frame_buffers.deinit(self.memory);
    self.pool_buffers.deinit(self.memory);
    self.demand.free(self.memory, .gpu_only);
    for (self.demand_readback) |readback| readback.free(self.memory, .cpu_to_gpu);
    self.drawn.deinit(self.allocator);
    self.posed_bones.deinit(self.allocator);
    self.slots.deinit(self.allocator);
}

/// The material number of a primitive without a material, which paints glTF's default white.
const no_material = std.math.maxInt(usize);

/// The pack folders models load from.
const PackDirs = struct {
    models: utils.PackDir,
    items: utils.PackDir,
    blocks: utils.PackDir,

    fn open(io: std.Io, allocator: std.mem.Allocator, selected_pack: []const u8) !PackDirs {
        const models = try utils.openPackDir(io, allocator, selected_pack, "models");
        errdefer closePackDir(io, allocator, models);
        const items = try utils.openPackDir(io, allocator, selected_pack, "items");
        errdefer closePackDir(io, allocator, items);
        return .{ .models = models, .items = items, .blocks = try utils.openPackDir(io, allocator, selected_pack, "blocks") };
    }

    fn close(self: PackDirs, io: std.Io, allocator: std.mem.Allocator) void {
        inline for (.{ self.models, self.items, self.blocks }) |pack| closePackDir(io, allocator, pack);
    }

    fn closePackDir(io: std.Io, allocator: std.mem.Allocator, pack: utils.PackDir) void {
        allocator.free(pack.path);
        pack.dir.close(io);
    }
};

/// Reads, normalizes, and uploads every model. The default pack writes its built-in entity models when they are
/// missing. An item without a `.glb` extrudes its icon.
fn loadModels(self: *VoxelObjects, io: std.Io, single_time: *core.SingleTime, selected_pack: []const u8) !void {
    const packs: PackDirs = try .open(io, self.allocator, selected_pack);
    defer packs.close(io, self.allocator);

    var data: ModelData = .{};
    defer data.deinit(self.allocator);
    for (std.enums.values(Model)) |model| {
        const first_triangle: u32 = @intCast(data.triangles.items.len);
        const first_material: u32 = @intCast(data.materials.items.len);
        const loaded = try self.appendAnyModel(io, packs, model, &data);
        const triangle_count = @as(u32, @intCast(data.triangles.items.len)) - first_triangle;
        if (triangle_count > gpu.voxel_max_model_triangles) {
            std.log.err("VoxelObjects: model {t} has {d} triangles, past the {d} the voxelizer can paint", .{ model, triangle_count, gpu.voxel_max_model_triangles });
            return error.TooManyTriangles;
        }
        self.models.set(model, .{
            .first_triangle = first_triangle,
            .triangle_count = triangle_count,
            .first_material = first_material,
            .rig = loaded.rig,
            .icon_slab = loaded.icon_slab,
        });
    }
    try self.uploadModels(single_time, &data);
}

const Loaded = struct { rig: Rigs.Rig, icon_slab: bool };

/// Appends `model` from its `.glb`, or for an item without one, from its icon.
fn appendAnyModel(self: *VoxelObjects, io: std.Io, packs: PackDirs, model: Model, data: *ModelData) !Loaded {
    const name = VoxelObject.fileName(model);
    if (VoxelObject.entityModel(model)) |entity_model| {
        if (packs.models.is_default) try writeDefaultModel(io, packs.models.dir, entity_model);
    }
    // The parser reads the GLB header and chunks as u32 words.
    const bytes = packs.models.dir.readFileAllocOptions(io, name, self.allocator, .unlimited, .@"4", null) catch |err| {
        const item_type = VoxelObject.modelItem(model) orelse return err;
        if (err != error.FileNotFound) return err;
        return .{ .rig = try self.appendIconModel(io, packs, item_type, data), .icon_slab = true };
    };
    defer self.allocator.free(bytes);
    return .{ .rig = try self.appendGlbModel(io, packs.models.path, name, bytes, data), .icon_slab = false };
}

fn appendGlbModel(self: *VoxelObjects, io: std.Io, pack_path: []const u8, name: []const u8, bytes: []align(4) const u8, data: *ModelData) !Rigs.Rig {
    var gltf: Gltf = .init(self.allocator);
    defer gltf.deinit();
    gltf_read.parseGlb(&gltf, bytes) catch |err| {
        std.log.err("VoxelObjects: {s}{s} is not a valid GLB file: {any}", .{ pack_path, name, err });
        return err;
    };
    const file: gltf_read.File = .{ .io = io, .allocator = self.allocator, .pack_path = pack_path, .name = name, .gltf = &gltf };
    var material_numbers: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
    defer material_numbers.deinit(self.allocator);
    const rig = appendModel(file, data, &self.rigs, &material_numbers) catch |err| {
        std.log.err("VoxelObjects: {s}{s} cannot be loaded: {any}", .{ pack_path, name, err });
        return err;
    };
    for (std.enums.values(VoxelObject.Clip)) |clip| {
        if (rig.clips.get(clip) == null) std.log.info("VoxelObjects: {s}{s} has no {t} clip, so it holds its rest pose for it", .{ pack_path, name, clip });
    }
    appendMaterials(file, material_numbers.keys(), data) catch |err| {
        std.log.err("VoxelObjects: {s}{s} has unusable materials: {any}", .{ pack_path, name, err });
        return err;
    };
    return rig;
}

/// Icons wider or taller than this many texels are scaled down by nearest texel before extruding. An icon only shows
/// one texel per voxel anyway, and a photo-sized icon would cost millions of texels and triangles.
const max_icon_texels = 32;

/// Appends `item_type`'s icon (`items/<item>.png`, else `blocks/<item>.png`, else one magenta texel) extruded into a
/// slab, with one textured material and a rig of one still bone.
fn appendIconModel(self: *VoxelObjects, io: std.Io, packs: PackDirs, item_type: Item.ItemType, data: *ModelData) !Rigs.Rig {
    var icon = loadIcon(io, self.allocator, packs, @tagName(item_type)) catch |err| icon: {
        std.log.warn("VoxelObjects: item {t} has no usable icon, so it drops as a magenta square: {any}", .{ item_type, err });
        break :icon try Icon.missing(self.allocator);
    };
    defer icon.deinit(self.allocator);

    const texture: u32 = @intCast(data.textures.items.len);
    try data.textures.append(self.allocator, .{ @intCast(data.texels.items.len), icon.width, icon.height, gpu.voxel_texture_clamp });
    try data.texels.appendSlice(self.allocator, icon.texels);
    try data.materials.append(self.allocator, .{ default_material_color, texture });

    var rig = try self.rigs.appendStill(self.allocator);
    const first_vertex = data.vertices.items.len;
    const triangles_before = data.triangles.items.len;
    try appendIconSlab(self.allocator, icon, data);
    if (data.triangles.items.len == triangles_before) return error.EmptyModel;
    try normalizeModel(&self.rigs, &rig, data.vertices.items[first_vertex..], data.skins.items[first_vertex..]);
    return rig;
}

/// RGBA8 texels, rows top first.
const Icon = struct {
    width: u32,
    height: u32,
    texels: []u32,

    fn missing(allocator: std.mem.Allocator) !Icon {
        const texels = try allocator.alloc(u32, 1);
        texels[0] = missing_texture_color;
        return .{ .width = 1, .height = 1, .texels = texels };
    }

    fn deinit(self: Icon, allocator: std.mem.Allocator) void {
        allocator.free(self.texels);
    }

    fn opaqueAt(self: Icon, x: i64, y: i64) bool {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return false;
        return self.texels[@intCast(y * self.width + x)] >> 24 != 0;
    }
};

/// The icon `<name>.png` from the items folder, else from the blocks folder, scaled down to `max_icon_texels`.
fn loadIcon(io: std.Io, allocator: std.mem.Allocator, packs: PackDirs, name: []const u8) !Icon {
    const file_name = try allocator.print("{s}.png", .{name});
    defer allocator.free(file_name);
    const bytes = packs.items.dir.readFileAlloc(io, file_name, allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => try packs.blocks.dir.readFileAlloc(io, file_name, allocator, .unlimited),
        else => return err,
    };
    defer allocator.free(bytes);
    var image = try zignal.Image(zignal.Rgba(u8)).loadFromBytes(io, allocator, bytes);
    defer image.deinit(allocator);
    if (image.cols == 0 or image.rows == 0) return error.EmptyImage;

    const step = std.math.divCeil(usize, @max(image.cols, image.rows), max_icon_texels) catch unreachable;
    const width = std.math.divCeil(usize, image.cols, step) catch unreachable;
    const height = std.math.divCeil(usize, image.rows, step) catch unreachable;
    const texels = try allocator.alloc(u32, width * height);
    // Each texel's bytes are R, G, B, A, which read as one little-endian u32 the shader unpacks the same way.
    const source = std.mem.bytesAsSlice(u32, image.asBytes());
    for (0..height) |y| {
        for (texels[y * width ..][0..width], 0..) |*texel, x| texel.* = std.mem.littleToNative(u32, source[y * step * image.cols + x * step]);
    }
    return .{ .width = @intCast(width), .height = @intCast(height), .texels = texels };
}

/// Appends a closed slab over the icon's opaque texels, one texel per unit, as deep as the icon's larger side and
/// centered on z = 0, so normalizing makes it one unit deep and `modelStretch` can squash it. Every texel has its own
/// quads with all uvs at its center: the voxelizer clamps a sample to the triangle that painted its voxel, so a quad
/// spanning several texels would smear them.
fn appendIconSlab(allocator: std.mem.Allocator, icon: Icon, data: *ModelData) !void {
    const slab: Slab = .{ .icon = icon, .half_depth = @as(f32, @floatFromInt(@max(icon.width, icon.height))) / 2 };
    for (0..icon.height) |row| {
        for (0..icon.width) |column| {
            const x: i64 = @intCast(column);
            const y: i64 = @intCast(row);
            if (!icon.opaqueAt(x, y)) continue;
            for (std.enums.values(Slab.Side)) |side| {
                const neighbor = side.neighbor();
                if (neighbor != null and icon.opaqueAt(x + neighbor.?[0], y + neighbor.?[1])) continue;
                try slab.appendFace(allocator, data, .{ x, y }, side);
            }
        }
    }
}

/// Writes the faces of an extruded icon.
const Slab = struct {
    icon: Icon,
    half_depth: f32,

    const Side = enum {
        front,
        back,
        left,
        right,
        top,
        bottom,

        /// The texel offset a side face borders, or null for the faces that always show.
        fn neighbor(self: Side) ?[2]i64 {
            return switch (self) {
                .front, .back => null,
                .left => .{ -1, 0 },
                .right => .{ 1, 0 },
                .top => .{ 0, -1 },
                .bottom => .{ 0, 1 },
            };
        }
    };

    /// One quad of `texel` (column, row) facing `side`, in texel coordinates with y down.
    fn appendFace(self: Slab, allocator: std.mem.Allocator, data: *ModelData, texel: [2]i64, side: Side) !void {
        const fx0: f32 = @floatFromInt(texel[0]);
        const fy0: f32 = @floatFromInt(texel[1]);
        const fx1 = fx0 + 1;
        const fy1 = fy0 + 1;
        const z = self.half_depth;
        // Corners counterclockwise seen from outside.
        const corners: [4]Vec3f = switch (side) {
            .front => .{ .{ fx0, fy1, z }, .{ fx1, fy1, z }, .{ fx1, fy0, z }, .{ fx0, fy0, z } },
            .back => .{ .{ fx0, fy1, -z }, .{ fx0, fy0, -z }, .{ fx1, fy0, -z }, .{ fx1, fy1, -z } },
            .left => .{ .{ fx0, fy1, -z }, .{ fx0, fy1, z }, .{ fx0, fy0, z }, .{ fx0, fy0, -z } },
            .right => .{ .{ fx1, fy1, z }, .{ fx1, fy1, -z }, .{ fx1, fy0, -z }, .{ fx1, fy0, z } },
            .top => .{ .{ fx0, fy0, z }, .{ fx1, fy0, z }, .{ fx1, fy0, -z }, .{ fx0, fy0, -z } },
            .bottom => .{ .{ fx0, fy1, -z }, .{ fx1, fy1, -z }, .{ fx1, fy1, z }, .{ fx0, fy1, z } },
        };
        const center: Vec2f = (Vec2f{ fx0, fy0 } + Vec2f{ 0.5, 0.5 }) / Vec2f{ @floatFromInt(self.icon.width), @floatFromInt(self.icon.height) };
        const first: u32 = @intCast(data.vertices.items.len);
        try data.vertices.ensureUnusedCapacity(allocator, 4);
        try data.skins.ensureUnusedCapacity(allocator, 4);
        try data.triangles.ensureUnusedCapacity(allocator, 2);
        try data.uvs.ensureUnusedCapacity(allocator, 2);
        for (corners) |corner| {
            data.vertices.appendAssumeCapacity(.{ corner[0], -corner[1], corner[2], 0 });
            data.skins.appendAssumeCapacity(.{ 0, 255 });
        }
        for ([2][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }) |triangle| {
            data.triangles.appendAssumeCapacity(.{ first + triangle[0], first + triangle[1], first + triangle[2], 0 });
            data.uvs.appendAssumeCapacity(@splat(center));
        }
    }
};

/// Appends one entry per material number, in order: the base color factor, and the base color texture when there is
/// one, which it uses instead of the factor. An unreadable texture logs a warning and shows magenta, so a broken pack
/// shows instead of failing.
fn appendMaterials(file: gltf_read.File, numbers: []const usize, data: *ModelData) !void {
    try data.materials.ensureUnusedCapacity(file.allocator, numbers.len);
    for (numbers) |number| {
        if (number == no_material) {
            data.materials.appendAssumeCapacity(.{ default_material_color, gpu.voxel_no_texture });
            continue;
        }
        if (number >= file.gltf.data.materials.len) return error.InvalidModel;
        const pbr = file.gltf.data.materials[number].metallic_roughness;
        const texture = if (pbr.base_color_texture) |info| try loadTexture(file, info.index, data) else gpu.voxel_no_texture;
        data.materials.appendAssumeCapacity(.{ packColor(pbr.base_color_factor), texture });
    }
}

/// Little-endian RGBA8 from four [0, 1] channels.
fn packColor(channels: [4]f32) u32 {
    var color: u32 = 0;
    for (channels, 0..) |channel, index| color |= @as(u32, @intFromFloat(@round(std.math.clamp(channel, 0, 1) * 255))) << @intCast(8 * index);
    return color;
}

/// Loads glTF texture `texture_index` into the texel buffer and returns its texture index. An unreadable image
/// becomes one magenta texel, as a block without a pack texture does.
fn loadTexture(file: gltf_read.File, texture_index: usize, data: *ModelData) !u32 {
    const gltf = file.gltf;
    if (texture_index >= gltf.data.textures.len) return error.InvalidModel;
    const texture = gltf.data.textures[texture_index];
    const sampler: Gltf.TextureSampler = if (texture.sampler) |sampler_index| sampler: {
        if (sampler_index >= gltf.data.samplers.len) return error.InvalidModel;
        break :sampler gltf.data.samplers[sampler_index];
    } else .{};
    // The voxelizer clamps both axes or neither.
    const flags: u32 = if (sampler.wrap_s == .clamp_to_edge and sampler.wrap_t == .clamp_to_edge) gpu.voxel_texture_clamp else 0;
    const index: u32 = @intCast(data.textures.items.len);
    const first_texel: u32 = @intCast(data.texels.items.len);
    const size = appendImage(file, texture.source, &data.texels) catch |err| size: {
        std.log.warn("VoxelObjects: texture {d} of {s}{s} is unreadable: {any}", .{ texture_index, file.pack_path, file.name, err });
        try data.texels.append(file.allocator, missing_texture_color);
        break :size [2]u32{ 1, 1 };
    };
    try data.textures.append(file.allocator, .{ first_texel, size[0], size[1], flags });
    return index;
}

/// Appends an embedded image's RGBA8 texels, rows top first, and returns its width and height. It appends nothing
/// on failure.
fn appendImage(file: gltf_read.File, source: ?usize, texels: *std.ArrayList(u32)) ![2]u32 {
    const image_index = source orelse return error.MissingImage;
    if (image_index >= file.gltf.data.images.len) return error.InvalidModel;
    const bytes = file.gltf.data.images[image_index].data orelse return error.MissingImage;
    var image = try zignal.Image(zignal.Rgba(u8)).loadFromBytes(file.io, file.allocator, bytes);
    defer image.deinit(file.allocator);
    if (image.cols == 0 or image.rows == 0) return error.EmptyImage;
    // Each texel's bytes are R, G, B, A, which read as one little-endian u32 the shader unpacks the same way.
    @memcpy(std.mem.sliceAsBytes(try texels.addManyAsSlice(file.allocator, image.cols * image.rows)), image.asBytes());
    return .{ @intCast(image.cols), @intCast(image.rows) };
}

fn writeDefaultModel(io: std.Io, dir: std.Io.Dir, model: VoxelObject.EntityModel) !void {
    const name = switch (model) {
        inline else => |built_in| @tagName(built_in) ++ ".glb",
    };
    if (dir.openFile(io, name, .{})) |file| {
        file.close(io);
        return;
    } else |err| if (err != error.FileNotFound) return err;
    const data = switch (model) {
        inline else => |built_in| @field(@import("models"), @tagName(built_in)),
    };
    try dir.writeFile(io, .{ .data = data, .sub_path = name });
}

/// Appends every triangle primitive of every mesh node with its corner uvs from its first texture coordinate set, and
/// the model's skeleton and clips to `rigs`. Vertices stay in mesh space, skinned by their joints or their mesh node's
/// bone. Each distinct glTF material takes its number from its first use in `material_numbers`.
fn appendModel(file: gltf_read.File, data: *ModelData, rigs: *Rigs, material_numbers: *std.AutoArrayHashMapUnmanaged(usize, void)) !Rigs.Rig {
    const skeleton = try rigs.appendSkeleton(file);
    defer skeleton.deinit(file.allocator);
    var rig = skeleton.rig;
    const first_vertex = data.vertices.items.len;
    const triangles_before = data.triangles.items.len;
    for (file.gltf.data.nodes, skeleton.mesh_bones) |node, mesh_bone| {
        const mesh_index = node.mesh orelse continue;
        if (mesh_index >= file.gltf.data.meshes.len) return error.InvalidModel;
        for (file.gltf.data.meshes[mesh_index].primitives) |primitive| try appendPrimitive(file, primitive, .{ .mesh_bone = mesh_bone, .bone_count = rig.bone_count }, data, material_numbers);
    }
    if (data.triangles.items.len == triangles_before) return error.EmptyModel;
    try normalizeModel(rigs, &rig, data.vertices.items[first_vertex..], data.skins.items[first_vertex..]);
    try rigs.appendClips(file, &rig, skeleton.rig_nodes);
    return rig;
}

/// Centers the model's rest pose on the origin and scales its largest extent to one unit, then fits its bone boxes.
fn normalizeModel(rigs: *Rigs, rig: *Rigs.Rig, vertices: [][4]f32, skins: []const [2]u32) !void {
    var rest_bones: [Rigs.max_bones]Rigs.Mat4 = undefined;
    const rest = rigs.restBones(rig.*, &rest_bones);
    var low: Vec3f = @splat(std.math.floatMax(f32));
    var high: Vec3f = @splat(-std.math.floatMax(f32));
    for (vertices, skins) |vertex, skin| {
        const posed = Rigs.skinPoint(rest, skin, vertex[0..3].*);
        low = @min(low, posed);
        high = @max(high, posed);
    }
    const extent = @reduce(.Max, high - low);
    if (!(extent > 0)) return error.EmptyModel;
    rig.center = (low + high) * @as(Vec3f, @splat(0.5));
    rig.scale = 1 / extent;
    for (vertices) |*vertex| {
        const normalized = (@as(Vec3f, vertex[0..3].*) - rig.center) * @as(Vec3f, @splat(rig.scale));
        vertex.* = .{ normalized[0], normalized[1], normalized[2], 0 };
    }
    rigs.fitBoneBounds(rig.*, vertices, skins);
}

/// How a primitive's vertices follow the skeleton.
const PrimitiveSkin = struct {
    /// The bone of the primitive's unskinned mesh node, or null when its joints and weights skin it.
    mesh_bone: ?u16,
    bone_count: u32,
};

/// Appends one primitive's vertices in its mesh's space, their skins, and its triangles.
fn appendPrimitive(file: gltf_read.File, primitive: Gltf.Primitive, skin: PrimitiveSkin, data: *ModelData, material_numbers: *std.AutoArrayHashMapUnmanaged(usize, void)) !void {
    if (primitive.mode != .triangles) return error.UnsupportedPrimitiveMode;
    var position_index: ?usize = null;
    var uv_index: ?usize = null;
    var joints_index: ?usize = null;
    var weights_index: ?usize = null;
    // zgltf lists each attribute set in order, so the first of a kind has attribute 0.
    for (primitive.attributes) |attribute| switch (attribute) {
        .position => |index| position_index = index,
        .texcoord => |index| uv_index = uv_index orelse index,
        .joints => |index| joints_index = joints_index orelse index,
        .weights => |index| weights_index = weights_index orelse index,
        else => {},
    };
    const positions = try gltf_read.accessor(file, position_index orelse return error.InvalidModel);
    if (positions.component_type != .float) return error.InvalidModel;
    const uvs = if (uv_index) |index| try gltf_read.accessor(file, index) else null;
    const indices = if (primitive.indices) |index| try gltf_read.accessor(file, index) else null;
    const corner_count = if (indices) |found| found.count else positions.count;
    if (corner_count % 3 != 0) return error.InvalidModel;
    const joints = if (skin.mesh_bone == null) try gltf_read.accessor(file, joints_index orelse return error.InvalidModel) else null;
    const weights = if (skin.mesh_bone == null) try gltf_read.accessor(file, weights_index orelse return error.InvalidModel) else null;
    const material: u32 = @intCast((try material_numbers.getOrPut(file.allocator, primitive.material orelse no_material)).index);

    const first_vertex: u32 = @intCast(data.vertices.items.len);
    try data.vertices.ensureUnusedCapacity(file.allocator, positions.count);
    try data.skins.ensureUnusedCapacity(file.allocator, positions.count);
    try data.triangles.ensureUnusedCapacity(file.allocator, corner_count / 3);
    try data.uvs.ensureUnusedCapacity(file.allocator, corner_count / 3);
    for (0..positions.count) |element| {
        const local = try gltf_read.vectorElement(3, file, positions, element);
        data.vertices.appendAssumeCapacity(.{ local[0], local[1], local[2], 0 });
        data.skins.appendAssumeCapacity(if (skin.mesh_bone) |bone|
            .{ bone, 255 }
        else
            try Rigs.packSkin(try gltf_read.integerElement(4, file, joints.?, element), try gltf_read.vectorElement(4, file, weights.?, element), skin.bone_count));
    }
    for (0..corner_count / 3) |triangle_index| {
        var triangle: [4]u32 = .{ 0, 0, 0, material };
        // A primitive without uvs samples the texture's corner.
        var corner_uvs: [3][2]f32 = @splat(.{ 0, 0 });
        for (triangle[0..3], &corner_uvs, 0..) |*vertex, *uv, corner| {
            const element = triangle_index * 3 + corner;
            const position = if (indices) |found| (try gltf_read.integerElement(1, file, found, element))[0] else element;
            if (position >= positions.count) return error.InvalidModel;
            vertex.* = first_vertex + @as(u32, @intCast(position));
            if (uvs) |found| uv.* = try gltf_read.vectorElement(2, file, found, position);
        }
        data.triangles.appendAssumeCapacity(triangle);
        data.uvs.appendAssumeCapacity(corner_uvs);
    }
}

/// Allocates the model buffers, copies `data` into them, and waits for the copy.
fn uploadModels(self: *VoxelObjects, single_time: *core.SingleTime, data: *const ModelData) !void {
    var sources: std.EnumArray(ModelBuffer, []const u8) = undefined;
    inline for (@typeInfo(ModelData).@"struct".field_names) |name| sources.set(@field(ModelBuffer, name), std.mem.sliceAsBytes(@field(data, name).items));
    var staging_bytes: usize = 0;
    for (sources.values, &self.model_buffers.values) |source, *destination| {
        destination.* = try .alloc(self.memory, self.dev, .gpu_only, source.len / @sizeOf(u32));
        staging_bytes += source.len;
    }
    const staging = try self.memory.cpuToGpu().alignedAlloc(u8, alignment, @max(staging_bytes, 1));
    defer self.memory.cpuToGpu().free(staging);
    const src = self.memory.backing_allocator.getBufferAndOffset(.cpu_to_gpu, staging.ptr);

    const cmd = try single_time.begin();
    var staged: usize = 0;
    for (sources.values, self.model_buffers.values) |source, destination| {
        if (source.len == 0) continue;
        @memcpy(staging[staged..][0..source.len], source);
        self.dev.cmdCopyBuffer(cmd, src.buffer, destination.buffer, (&vk.BufferCopy{ .src_offset = src.offset + staged, .dst_offset = destination.offset, .size = source.len })[0..1]);
        staged += source.len;
    }
    // Later frames run on the same queue, so this barrier orders the copies before every voxelize pass.
    core.memoryBarrier(cmd, self.dev, .{ .all_transfer = true }, .{ .transfer_write = true }, .{ .compute_shader = true }, .{ .shader_read = true });
    try single_time.end(cmd);
}

/// Block palette entries voxelize.comp sees for an object. Zero paints it with its model's own materials.
fn paletteCount(object: VoxelObject) u32 {
    return @intCast(object.palette.len);
}

fn voxelSize(object: VoxelObject) f64 {
    return std.math.ldexp(@as(f64, 1), -@as(i32, object.voxel_shift));
}

/// The depth of an icon slab in voxels. A slab one voxel deep, or less, can miss every voxel center, and it
/// needs two layers for the front and back each to show their own texel.
const icon_slab_voxels: f64 = 1.5;

/// The scale of each model axis before the rotation, on top of `size`. An icon slab is one model unit deep, so it
/// squashes to one voxel and always voxelizes as a flat grid of voxels.
fn modelStretch(info: ModelInfo, object: VoxelObject) Vec3f {
    if (!info.icon_slab) return @splat(1);
    return .{ 1, 1, @floatCast(icon_slab_voxels * voxelSize(object) / object.size) };
}

/// The bricks covering the posed model's `bounds` plus `brick_margin`. Snapped, voxel corners lie on the block grid
/// subdivided by 1 / voxel, which `faceUv` needs. Unsnapped, they move with the object. Null when the object needs
/// more than `max_bricks` bricks or its bounds are not finite.
fn place(bounds: [2]Vec3f, object: VoxelObject, first_brick: u32) ?Placement {
    const voxel = voxelSize(object);
    var low: Vec3d = @splat(std.math.inf(f64));
    var high: Vec3d = @splat(-std.math.inf(f64));
    for (0..8) |corner_index| {
        var corner: Vec3f = undefined;
        inline for (0..3) |axis| corner[axis] = bounds[(corner_index >> axis) & 1][axis];
        const world = @as(Vec3d, @floatCast(VoxelObject.rotate(object.rotation, corner * @as(Vec3f, @splat(object.size))))) + object.position;
        low = @min(low, world);
        high = @max(high, world);
    }
    // Voxel centers sit at anchor + n * voxel, so snapping puts corners on the block grid and the unsnapped form keeps texel borders whole.
    const anchor: Vec3d = if (object.snap_to_grid) @splat(voxel / 2 - 0.5) else object.position + @as(Vec3d, @splat(voxel / 2));
    const size: Vec3d = @splat(voxel);
    // Lattice index of the voxel whose center is nearest each bound, widened by the margin.
    const first = @floor((low - anchor) / size) - @as(Vec3d, @splat(brick_margin));
    const last = @ceil((high - anchor) / size) + @as(Vec3d, @splat(brick_margin));
    const voxels = last - first + @as(Vec3d, @splat(1));
    const brick_voxels: Vec3d = @splat(gpu.voxel_brick_size);
    const bricks = @ceil(voxels / brick_voxels);
    // Every axis holds at least one brick, so a product within the budget keeps each axis within it. NaN fails too.
    if (!(@reduce(.Mul, bricks) <= max_bricks)) return null;
    const start = first - @floor((bricks * brick_voxels - voxels) / @as(Vec3d, @splat(2)));
    return .{
        .origin = start * size + anchor,
        .bricks = @as(@Vector(3, u32), @intFromFloat(bricks)),
        .first_brick = first_brick,
    };
}

/// Whether an object's bricks touch the view frustum. `frustum` is camera-relative, with the eye at `view_pos`.
fn isVisible(placement: Placement, object: VoxelObject, frustum: Frustum, view_pos: Vec3d) bool {
    const voxel = voxelSize(object);
    // Voxel faces sit half a voxel from the centers, so the bricks span [origin - voxel / 2, + bricks * 32 voxels].
    const low = placement.origin - @as(Vec3d, @splat(voxel / 2)) - view_pos;
    const high = low + @as(Vec3d, @floatFromInt(@as(@Vector(3, u32), placement.bricks))) * @as(Vec3d, @splat(voxel * gpu.voxel_brick_size));
    return frustum.boxInFrustum(@floatCast(low), @floatCast(high));
}

/// Picks the frame's `posed` objects whose posed bricks touch the view frustum, so nothing off screen takes voxelize
/// work, then grows the CPU-sized buffers, activates a scene slot per brick, and deactivates the slots of bricks gone
/// since the last call. Call it on the frame thread before recording, since growing the buffers or the scene waits for
/// submitted frames.
pub fn cull(self: *VoxelObjects, scene: *gpu.MeshletScene, posed: []const VoxelObject, frustum: Frustum, view_pos: Vec3d) !void {
    try self.drawn.ensureTotalCapacity(self.allocator, posed.len);
    var posed_bone_count: usize = 0;
    for (posed) |*object| posed_bone_count += self.models.get(object.model).rig.bone_count;
    try self.posed_bones.ensureTotalCapacity(self.allocator, posed_bone_count);
    self.posed_bones.clearRetainingCapacity();
    var need: Capacity = .{};
    for (posed) |object| {
        const rig = self.models.get(object.model).rig;
        var bones: [Rigs.max_bones]Rigs.Mat4 = undefined;
        const object_bones = self.rigs.pose(rig, object.playbacks, &bones);
        const bounds = self.rigs.bounds(rig, object_bones);
        const stretch = modelStretch(self.models.get(object.model), object);
        const placement = place(.{ bounds[0] * stretch, bounds[1] * stretch }, object, need.bricks) orelse {
            self.warnSkip(object);
            continue;
        };
        if (!isVisible(placement, object, frustum, view_pos)) continue;
        // Both counts are within the budget, so neither the subtraction nor the sum below overflows.
        if (placement.brickCount() > max_bricks - need.bricks) {
            self.warnSkip(object);
            continue;
        }
        self.posed_bones.appendSliceAssumeCapacity(object_bones);
        const index = need.objects;
        if (index == self.drawn.items.len) self.drawn.appendAssumeCapacity(.{ .object = object, .placement = placement });
        self.drawn.items[index].object = object;
        self.drawn.items[index].placement = placement;
        need.objects += 1;
        need.bricks += placement.brickCount();
        need.palette += paletteCount(object);
        need.bones += rig.bone_count;
    }
    self.drawn.shrinkRetainingCapacity(need.objects);
    try self.ensureFrameCapacity(need);
    try self.slots.ensureTotalCapacity(self.allocator, need.bricks);
    while (self.slots.items.len < need.bricks) self.slots.appendAssumeCapacity(try scene.allocIndex());

    // One of the two ranges is empty. A newly active brick starts from the CPU's stub instance, which the emit pass
    // overwrites before any cull reads it.
    const kept = @min(need.bricks, self.used.bricks);
    for (self.slots.items[kept..need.bricks]) |slot| scene.activateVoxelInstance(slot);
    for (self.slots.items[kept..self.used.bricks]) |slot| scene.markInactive(slot);
    self.used = need;
}

fn warnSkip(self: *VoxelObjects, object: VoxelObject) void {
    if (self.warned_skip) return;
    self.warned_skip = true;
    std.log.warn("VoxelObjects: skipping a {t} of size {d} at voxel shift {d}: its bounds or the {d}-brick frame budget cannot hold it. This warns once", .{ object.model, object.size, object.voxel_shift, max_bricks });
}

/// Grows the CPU-sized buffers to hold `need`. Their contents are rewritten every frame, but the results buffer holds
/// last frame's bricks, so growth forgets every record.
fn ensureFrameCapacity(self: *VoxelObjects, need: Capacity) !void {
    const capacity = try grownTo(Capacity, self.frame_buffers.capacity, need, .none) orelse return;
    std.log.info("VoxelObjects: growing to {d} objects, {d} bricks, {d} palette entries, {d} bones", .{ capacity.objects, capacity.bricks, capacity.palette, capacity.bones });
    const grown: FrameBuffers = try .init(self.memory, self.dev, capacity);
    errdefer grown.deinit(self.memory);
    try self.vk_ctx.waitSubmittedFrames();
    self.frame_buffers.deinit(self.memory);
    self.frame_buffers = grown;
    self.forgetHistory();
}

fn forgetHistory(self: *VoxelObjects) void {
    for (self.drawn.items) |*drawn| drawn.last = null;
}

/// Grows every GPU-filled pool the frame slot's last submission overflowed, to at least 1.5 times its demand, then
/// reserves the scene batches the pool's meshlets can fill. Growth forgets every record, so the next frame voxelizes
/// everything again. Call it on the frame thread before recording and before `MeshletScene.ensureBatchCapacity`, once
/// that slot's submission finishes.
pub fn applyFeedback(self: *VoxelObjects, scene: *gpu.MeshletScene, frame_idx: u32) !void {
    // The slot holds its previous submission's demand. A frame without bricks records no copy, so after reading,
    // clear the slot rather than let those counters drive the slot's next read.
    try self.growPools(frame_idx);
    if (self.used.bricks == 0) @memset(self.demand_readback[frame_idx].words, 0);
    const pool_meshlets = self.pool_buffers.pools.meshlet_words / gpu.voxel_meshlet_stride;
    scene.reserveVoxelBatches(if (self.used.bricks == 0) 0 else pool_meshlets / gpu.batch_meshlets);
}

fn growPools(self: *VoxelObjects, frame_idx: u32) !void {
    const demand = self.demand_readback[frame_idx].words;
    const need: Pools = .{
        .bins = demand[@backingInt(gpu.VoxelDemand.bins)],
        .pages = demand[@backingInt(gpu.VoxelDemand.pages)],
        .meshlet_words = demand[@backingInt(gpu.VoxelDemand.meshlet_words)],
        .scratch_words = demand[@backingInt(gpu.VoxelDemand.scratch_words)],
    };
    const grown_pools = try grownTo(Pools, self.pool_buffers.pools, need, .half) orelse return;
    std.log.info("VoxelObjects: growing pools to {d} bin entries, {d} material pages, {d} meshlet words, {d} scratch words", .{ grown_pools.bins, grown_pools.pages, grown_pools.meshlet_words, grown_pools.scratch_words });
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
    return self.used.bricks;
}

/// The addresses `Globals` carries for this frame slot.
pub fn globalsAddresses(self: *const VoxelObjects, frame_idx: u32) gpu.VoxelAddresses {
    return .{
        .faces = self.pool_buffers.faces.address,
        .frame = self.frame_buffers.slots[frame_idx].objects.deviceAddress(self.memory, self.dev),
    };
}

/// Writes this frame's header, objects, bricks, palettes, and bones, and decides which objects copy last frame's
/// bricks, returning the frame's bin work items. Brick origins count from `eye_whole` (`gpu.Eye.wholePosition`), so
/// they stay exact far from the world origin.
pub fn writeParams(self: *VoxelObjects, frame_idx: u32, eye_whole: Vec3d) u32 {
    const frame_number = self.vk_ctx.frame_number.load(.acquire);
    const slot = &self.frame_buffers.slots[frame_idx];
    const objects_host = slot.objects.host;
    const params = std.mem.bytesAsSlice(gpu.VoxelParams, objects_host[@sizeOf(gpu.VoxelFrame)..][0 .. self.drawn.items.len * @sizeOf(gpu.VoxelParams)]);
    const bricks = std.mem.bytesAsSlice(gpu.VoxelBrick, slot.bricks.host[0 .. @as(usize, self.used.bricks) * @sizeOf(gpu.VoxelBrick)]);
    const palette = std.mem.bytesAsSlice(u32, slot.palette.host[0 .. @as(usize, self.used.palette) * @sizeOf(u32)]);
    const bone_rows = std.mem.bytesAsSlice(BoneRows, slot.bones.host);
    const indexer = std.enums.EnumIndexer(Block);
    // `cull` posed every drawn object's bones in draw order, as `first_bone` numbers them below.
    for (bone_rows[0..self.posed_bones.items.len], self.posed_bones.items) |*rows, *matrix| {
        for (rows, 0..) |*row, r| row.* = .{ matrix[0][r], matrix[1][r], matrix[2][r], matrix[3][r] };
    }

    var work: u32 = 0;
    var palette_word: u32 = 0;
    var first_bone: u32 = 0;
    for (params, self.drawn.items, 0..) |*dst, *drawn, index| {
        const object = drawn.object;
        const placement = drawn.placement;
        const info = self.models.get(object.model);
        const palette_count = paletteCount(object);
        for (palette[palette_word..][0..palette_count], object.palette) |*texture, block| texture.* = @intCast(indexer.indexOf(block.base()));

        // The other pool holds the last frame's bricks when that frame's submission used this pose.
        const key: ?PoseKey = .init(info.rig, object);
        const previous: ?u32 = if (drawn.last) |last|
            if (last.frame_number +% 1 == frame_number and std.meta.eql(key, last.key)) last.first_brick else null
        else
            null;
        drawn.last = if (key) |pose| .{ .key = pose, .frame_number = frame_number, .first_brick = placement.first_brick } else null;

        dst.* = objectParams(object, placement, .{
            .info = info,
            .palette_word = palette_word,
            .palette_count = palette_count,
            .work_first = work,
            .first_bone = first_bone,
        });
        self.writeBricks(bricks, @intCast(index), object, placement, previous, eye_whole);
        if (previous == null) work += info.triangle_count;
        palette_word += palette_count;
        first_bone += info.rig.bone_count;
    }
    std.mem.bytesAsValue(gpu.VoxelFrame, objects_host[0..@sizeOf(gpu.VoxelFrame)]).* = self.frameHeader(frame_idx, work, @truncate(frame_number));
    return work;
}

fn writeBricks(self: *const VoxelObjects, bricks: []gpu.VoxelBrick, object_index: u32, object: VoxelObject, placement: Placement, previous: ?u32, eye_whole: Vec3d) void {
    const voxel = voxelSize(object);
    var local: u32 = 0;
    for (0..placement.bricks[2]) |z| {
        for (0..placement.bricks[1]) |y| {
            for (0..placement.bricks[0]) |x| {
                const position: Vec3d = .{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(z) };
                // `eye_whole` is whole blocks, so the small difference keeps the voxel lattice exactly in f32.
                const origin: Vec3f = @floatCast(placement.origin - eye_whole + position * @as(Vec3d, @splat(voxel * gpu.voxel_brick_size)));
                const brick = placement.first_brick + local;
                bricks[brick] = .{
                    .origin_scale = .{ origin[0], origin[1], origin[2], @floatCast(voxel) },
                    .object = object_index,
                    .instance = self.slots.items[brick],
                    .previous = if (previous) |first| first + local else gpu.VoxelBrick.no_previous,
                };
                local += 1;
            }
        }
    }
}

/// This frame's header, after `writeParams` counts the `work` items. `pool` is the meshlet pool it writes.
fn frameHeader(self: *const VoxelObjects, frame_idx: u32, work: u32, pool: u1) gpu.VoxelFrame {
    const buffers = &self.frame_buffers;
    const slot = &buffers.slots[frame_idx];
    const pools = &self.pool_buffers;
    const model = &self.model_buffers;
    return .{
        .objects = slot.objects.deviceAddress(self.memory, self.dev) + @sizeOf(gpu.VoxelFrame),
        .bricks = slot.bricks.deviceAddress(self.memory, self.dev),
        .vertices = model.get(.vertices).address,
        .triangles = model.get(.triangles).address,
        .palette = slot.palette.deviceAddress(self.memory, self.dev),
        .pages = pools.pages.address,
        .occupancy = buffers.occupancy.address,
        .parity = buffers.parity.address,
        .state = buffers.state.address,
        .bin_starts = buffers.bin_starts.address,
        .bins = pools.bins.address,
        .results = buffers.results.address,
        .demand = self.demand.address,
        .materials = model.get(.materials).address,
        .textures = model.get(.textures).address,
        .texels = model.get(.texels).address,
        .uvs = model.get(.uvs).address,
        .scratch = pools.scratch.address,
        .skins = model.get(.skins).address,
        .bones = slot.bones.deviceAddress(self.memory, self.dev),
        .object_count = @intCast(self.drawn.items.len),
        .brick_count = self.used.bricks,
        .work_count = work,
        .pool = pool,
        .bin_capacity = pools.pools.bins,
        .page_capacity = pools.pools.pages,
        .meshlet_capacity = pools.pools.meshlet_words,
        .brick_capacity = buffers.capacity.bricks,
        .scratch_capacity = pools.pools.scratch_words,
    };
}

/// Records the copy of this frame's header, objects, bricks, palettes, and bones into the device copies
/// voxelize.comp reads, then clears the per-brick state words and the demand counters.
pub fn recordUploadAndReset(self: *const VoxelObjects, cmd: vk.CommandBuffer, frame_idx: u32) void {
    const used = self.used;
    if (used.bricks == 0) return;
    const buffers = &self.frame_buffers;
    const slot = &buffers.slots[frame_idx];
    slot.objects.recordPrefixUpload(self.memory, self.dev, cmd, @sizeOf(gpu.VoxelFrame) + @as(usize, used.objects) * @sizeOf(gpu.VoxelParams));
    slot.bricks.recordPrefixUpload(self.memory, self.dev, cmd, @as(usize, used.bricks) * @sizeOf(gpu.VoxelBrick));
    slot.palette.recordPrefixUpload(self.memory, self.dev, cmd, @as(usize, used.palette) * @sizeOf(u32));
    slot.bones.recordPrefixUpload(self.memory, self.dev, cmd, @as(usize, used.bones) * @sizeOf(BoneRows));
    self.dev.cmdFillBuffer(cmd, buffers.state.buffer, buffers.state.offset, @as(vk.DeviceSize, used.bricks) * gpu.voxel_state_words * @sizeOf(u32), 0);
    self.dev.cmdFillBuffer(cmd, self.demand.buffer, self.demand.offset, gpu.voxel_demand_words * @sizeOf(u32), 0);
}

/// Records the copy of the demand counters into the frame slot's readback, after the voxelize passes.
pub fn recordDemandCopy(self: *const VoxelObjects, cmd: vk.CommandBuffer, frame_idx: u32) void {
    if (self.used.bricks == 0) return;
    core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .all_transfer = true }, .{ .transfer_read = true });
    const readback = self.demand_readback[frame_idx];
    self.dev.cmdCopyBuffer(cmd, self.demand.buffer, readback.buffer, (&vk.BufferCopy{ .src_offset = self.demand.offset, .dst_offset = readback.offset, .size = gpu.voxel_demand_words * @sizeOf(u32) })[0..1]);
}

/// Where an object's data lives in the shared buffers this frame.
const ParamsPlacement = struct {
    info: ModelInfo,
    palette_word: u32,
    palette_count: u32,
    work_first: u32,
    first_bone: u32,
};

fn objectParams(object: VoxelObject, placement: Placement, at: ParamsPlacement) gpu.VoxelParams {
    const voxel = voxelSize(object);
    // Grid coordinates are (world - origin) / voxel, with world = rotation * (model * stretch) * size + position.
    const offset = (object.position - placement.origin) / @as(Vec3d, @splat(voxel));
    const model_to_grid = modelStretch(at.info, object) * @as(Vec3f, @splat(@floatCast(@as(f64, object.size) / voxel)));
    var params: gpu.VoxelParams = .{
        .model_to_grid = undefined,
        .first_triangle = at.info.first_triangle,
        .first_brick = placement.first_brick,
        .bricks = placement.bricks,
        .palette_word = at.palette_word,
        .palette_count = at.palette_count,
        .work_first = at.work_first,
        .first_material = at.info.first_material,
        .first_bone = at.first_bone,
    };
    const axis_offsets: [3]f64 = offset;
    for (&params.model_to_grid, object.rotation, axis_offsets) |*row, rotation_row, axis_offset| {
        const scaled = rotation_row * model_to_grid;
        row.* = .{ scaled[0], scaled[1], scaled[2], @floatCast(axis_offset) };
    }
    return params;
}

test {
    std.testing.refAllDecls(@This());
}

test "place covers the posed model with whole bricks and keeps voxel corners on the subdivided block grid" {
    const bounds: [2]Vec3f = .{ @splat(-0.5), @splat(0.5) };
    for ([_]f64{ 0, 0.3, -7.77, 100_000.123 }) |coordinate| {
        for ([_]i5{ -2, 4, 7 }) |shift| {
            const object: VoxelObject = .{ .model = .rolling_cube, .position = @splat(coordinate), .voxel_shift = shift, .palette = &.{} };
            const placement = place(bounds, object, 0).?;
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
    try std.testing.expectEqual([3]u32{ 1, 1, 1 }, place(bounds, small, 0).?.bricks);
    const detailed: VoxelObject = .{ .model = .rolling_cube, .position = @splat(0.3), .voxel_shift = 7, .palette = &.{} };
    try std.testing.expectEqual([3]u32{ 5, 5, 5 }, place(bounds, detailed, 0).?.bricks);
    // A cube 52 blocks wide at 1/1024-block voxels would overflow a u32 brick count, so it gets no placement.
    const huge: VoxelObject = .{ .model = .rolling_cube, .position = @splat(0), .size = 52, .voxel_shift = 10, .palette = &.{} };
    try std.testing.expectEqual(null, place(bounds, huge, 0));
    // Unsnapped, a voxel corner, half a voxel below a center, lands exactly on the object's position.
    const free: VoxelObject = .{ .model = .rolling_cube, .position = @splat(0.3), .voxel_shift = 4, .palette = &.{}, .snap_to_grid = false };
    const steps = (place(bounds, free, 0).?.origin[0] - voxelSize(free) / 2 - 0.3) / voxelSize(free);
    try std.testing.expectApproxEqAbs(@round(steps), steps, 1e-9);
}

test "isVisible keeps objects whose bricks touch the frustum, relative to the eye" {
    // The identity view-projection clips to the unit cube around the eye.
    const frustum: Frustum = .extractFrustumPlanes(.{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 });
    const bounds: [2]Vec3f = .{ @splat(-0.5), @splat(0.5) };
    const eye: Vec3d = .{ 1000, 0, 0 };
    const near: VoxelObject = .{ .model = .rolling_cube, .position = eye, .palette = &.{} };
    const far: VoxelObject = .{ .model = .rolling_cube, .position = eye + Vec3d{ 0, 0, 50 }, .palette = &.{} };
    try std.testing.expect(isVisible(place(bounds, near, 0).?, near, frustum, eye));
    try std.testing.expect(!isVisible(place(bounds, far, 0).?, far, frustum, eye));
}

test "PoseKey compares palettes by content and keys no palette longer than it holds" {
    const rig: Rigs.Rig = .{};
    const blocks: [2]Block = .{ .stone, .wood };
    // A copy at another address, as a palette built fresh each frame would be.
    var copy = blocks;
    var object: VoxelObject = .{ .model = .rolling_cube, .position = @splat(1), .palette = &blocks };
    const key = PoseKey.init(rig, object);
    object.palette = &copy;
    try std.testing.expect(std.meta.eql(key, PoseKey.init(rig, object)));
    copy[1] = .dirt;
    try std.testing.expect(!std.meta.eql(key, PoseKey.init(rig, object)));
    const long: [PoseKey.max_palette + 1]Block = @splat(.stone);
    object.palette = &long;
    try std.testing.expectEqual(null, PoseKey.init(rig, object));
}

/// A GLB file holding `json` and `binary`, each chunk padded to four bytes as the format requires.
fn testGlb(allocator: std.mem.Allocator, json: []const u8, binary: []const u8) ![]align(4) u8 {
    const json_length = std.mem.alignForward(usize, json.len, 4);
    const binary_length = std.mem.alignForward(usize, binary.len, 4);
    const total = 12 + 8 + json_length + 8 + binary_length;
    const bytes = try allocator.alignedAlloc(u8, .@"4", total);
    @memset(bytes, 0);
    const words: [5]u32 = .{ 0x46546C67, 2, @intCast(total), @intCast(json_length), 0x4E4F534A };
    @memcpy(bytes[0..20], std.mem.asBytes(&words));
    @memcpy(bytes[20..][0..json.len], json);
    @memset(bytes[20 + json.len ..][0 .. json_length - json.len], ' ');
    const binary_words: [2]u32 = .{ @intCast(binary_length), 0x004E4942 };
    @memcpy(bytes[20 + json_length ..][0..8], std.mem.asBytes(&binary_words));
    @memcpy(bytes[28 + json_length ..][0..binary.len], binary);
    return bytes;
}

test "appendModel moves meshes by their nodes' bones, fits the rest pose in one unit, and numbers materials by first use" {
    const allocator = std.testing.allocator;
    // A unit quad with uvs and u16 indices using material 1, then a triangle without material, indices, or uvs.
    const binary = std.mem.toBytes([4][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } }) ++
        std.mem.toBytes([4][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } }) ++
        std.mem.toBytes([6]u16{ 0, 1, 2, 0, 2, 3 }) ++
        std.mem.toBytes([3][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } });
    const json =
        \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],
        \\"nodes":[{"mesh":0,"translation":[5,0,0],"scale":[2,1,1]}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1},"indices":2,"material":1},
        \\{"attributes":{"POSITION":3}}]}],
        \\"materials":[{},{"pbrMetallicRoughness":{"baseColorFactor":[1,0,0.5,0.5]}}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"},
        \\{"bufferView":1,"componentType":5126,"count":4,"type":"VEC2"},
        \\{"bufferView":2,"componentType":5123,"count":6,"type":"SCALAR"},
        \\{"bufferView":3,"componentType":5126,"count":3,"type":"VEC3"}],
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":48},{"buffer":0,"byteOffset":48,"byteLength":32},
        \\{"buffer":0,"byteOffset":80,"byteLength":12},{"buffer":0,"byteOffset":92,"byteLength":36}],
        \\"buffers":[{"byteLength":128}]}
    ;
    const bytes = try testGlb(allocator, json, &binary);
    defer allocator.free(bytes);
    var gltf: Gltf = .init(allocator);
    defer gltf.deinit();
    try gltf_read.parseGlb(&gltf, bytes);
    const file: gltf_read.File = .{ .io = std.testing.io, .allocator = allocator, .pack_path = "", .name = "test.glb", .gltf = &gltf };

    var data: ModelData = .{};
    defer data.deinit(allocator);
    var rigs: Rigs = .{};
    defer rigs.deinit(allocator);
    var material_numbers: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
    defer material_numbers.deinit(allocator);
    const rig = try appendModel(file, &data, &rigs, &material_numbers);
    // The mesh node is the model's one bone, and every vertex follows it fully.
    try std.testing.expectEqual(1, rig.bone_count);
    try std.testing.expectEqual([2]u32{ 0, 255 }, data.skins.items[1]);
    // The node's scale doubles x, so the rest pose spans the unit in x and half of it in y, both centered.
    var bones: [Rigs.max_bones]Rigs.Mat4 = undefined;
    const rest = rigs.pose(rig, @splat(null), &bones);
    const posed = Rigs.transformPoint(rest[0], data.vertices.items[1][0..3].*);
    for ([3]f32{ 0.5, -0.25, 0 }, @as([3]f32, posed)) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-6);
    const bounds = rigs.bounds(rig, rest);
    for ([3]f32{ -0.5, -0.25, 0 }, @as([3]f32, bounds[0])) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-6);
    for ([3]f32{ 0.5, 0.25, 0 }, @as([3]f32, bounds[1])) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-6);
    const triangles = data.triangles.items;
    try std.testing.expectEqual(3, triangles.len);
    try std.testing.expectEqual([4]u32{ 0, 2, 3, 0 }, triangles[1]);
    try std.testing.expectEqual([4]u32{ 4, 5, 6, 1 }, triangles[2]);
    try std.testing.expectEqualSlices(usize, &.{ 1, no_material }, material_numbers.keys());
    try std.testing.expectEqual([3][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 } }, data.uvs.items[0]);
    try std.testing.expectEqual([3][2]f32{ .{ 0, 0 }, .{ 0, 0 }, .{ 0, 0 } }, data.uvs.items[2]);

    try appendMaterials(file, material_numbers.keys(), &data);
    try std.testing.expectEqualSlices([2]u32, &.{ .{ 0x80_80_00_FF, gpu.voxel_no_texture }, .{ default_material_color, gpu.voxel_no_texture } }, data.materials.items);
}

test "appendModel skins a mesh by its joint and plays a cubic spline clip by its key values" {
    const allocator = std.testing.allocator;
    // A unit right triangle skinned fully to joint node 1, which an `Armature|Walk` cubic spline clip moves from x 0
    // to x 1 over one second. Every tangent is 9, so reading one as a value shows.
    const binary = std.mem.toBytes([3][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } }) ++
        std.mem.toBytes([3][4]u8{ .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 } }) ++
        std.mem.toBytes([3][4]f32{ .{ 1, 0, 0, 0 }, .{ 1, 0, 0, 0 }, .{ 1, 0, 0, 0 } }) ++
        std.mem.toBytes([2]f32{ 0, 1 }) ++
        std.mem.toBytes([6][3]f32{ @splat(9), .{ 0, 0, 0 }, @splat(9), @splat(9), .{ 1, 0, 0 }, @splat(9) });
    const json =
        \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0,1]}],
        \\"nodes":[{"mesh":0,"skin":0},{}],
        \\"skins":[{"joints":[1]}],
        \\"meshes":[{"primitives":[{"attributes":{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2}}]}],
        \\"animations":[{"name":"Armature|Walk","channels":[{"sampler":0,"target":{"node":1,"path":"translation"}}],
        \\"samplers":[{"input":3,"output":4,"interpolation":"CUBICSPLINE"}]}],
        \\"accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"},
        \\{"bufferView":1,"componentType":5121,"count":3,"type":"VEC4"},
        \\{"bufferView":2,"componentType":5126,"count":3,"type":"VEC4"},
        \\{"bufferView":3,"componentType":5126,"count":2,"type":"SCALAR"},
        \\{"bufferView":4,"componentType":5126,"count":6,"type":"VEC3"}],
        \\"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36},{"buffer":0,"byteOffset":36,"byteLength":12},
        \\{"buffer":0,"byteOffset":48,"byteLength":48},{"buffer":0,"byteOffset":96,"byteLength":8},
        \\{"buffer":0,"byteOffset":104,"byteLength":72}],
        \\"buffers":[{"byteLength":176}]}
    ;
    const bytes = try testGlb(allocator, json, &binary);
    defer allocator.free(bytes);
    var gltf: Gltf = .init(allocator);
    defer gltf.deinit();
    try gltf_read.parseGlb(&gltf, bytes);
    const file: gltf_read.File = .{ .io = std.testing.io, .allocator = allocator, .pack_path = "", .name = "test.glb", .gltf = &gltf };

    var data: ModelData = .{};
    defer data.deinit(allocator);
    var rigs: Rigs = .{};
    defer rigs.deinit(allocator);
    var material_numbers: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
    defer material_numbers.deinit(allocator);
    const rig = try appendModel(file, &data, &rigs, &material_numbers);
    try std.testing.expectEqual(1, rig.bone_count);
    try std.testing.expectEqual([2]u32{ 0, 255 }, data.skins.items[2]);
    try std.testing.expect(rig.clips.get(.walk) != null);
    // Half a cycle in, the joint sits at x 0.5, which the unit extent keeps at 0.5 in normalized space.
    var bones: [Rigs.max_bones]Rigs.Mat4 = undefined;
    var playbacks: [VoxelObject.max_playbacks]?VoxelObject.Playback = @splat(null);
    playbacks[0] = .{ .clip = .walk, .unit = .cycles, .time = 0.5 };
    const posed = rigs.pose(rig, playbacks, &bones);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), posed[0][3][0], 1e-6);
}
