const std = @import("std");
const vk = @import("vulkan");

const DeviceProxy = vk.DeviceProxy;

const utils = @import("../../../libs/utils.zig");
const World = @import("../../../world/World.zig");
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");
const textures = @import("textures.zig");

/// One block's material, as materials.zon sets it and as the shaders read it. Mirrors `Material` in meshlet.glsl.
pub const BlockMaterial = extern struct {
    density: f32 = 0.0,
    /// Reflectance looking straight at a transparent face (Schlick's F0; real water is 0.02), rising toward 1 at
    /// grazing angles. Above zero, the face's surface is only that Fresnel reflection of what the reflected ray meets on
    /// screen, or of the sky, and the volume term gives the block's color. At zero the face shows its texture at the
    /// texture's own alpha.
    reflectance: f32 = 0.0,
    /// How strongly the frame's wind waves tilt the block's top faces, from 0 (flat) up.
    waves: f32 = 0.0,
    /// How long the grass blades out of the block's open top and side faces grow, relative to the Grass page's Height:
    /// 1 grows that many blocks, 0.5 half as long. Zero grows none.
    grass_height: f32 = 0.0,
    // align(16) matches GLSL std430 vec3 slots. Without it, every block's material reads garbage.
    volume_color: [3]f32 align(16) = .{ 1.0, 1.0, 1.0 },
    /// How strongly the waves on the block's top faces focus sunlight into caustics on whatever lies below them.
    /// Zero turns them off.
    caustics: f32 = 0.0,
    /// The block's index of refraction relative to air (water is 1.33). Seen from inside the block, its surface bends
    /// the view by it, and past the critical angle it mirrors the inside.
    refraction_index: f32 = 1.0,
    /// The grass blades' tip color, raw like the block textures. Their bases are darker.
    grass_color: [3]f32 = .{ 0.4, 0.66, 0.28 },
};

const BlockMaterialsZon = blk: {
    const vis_count = World.Block.textured_count;
    const names = textures.visible_block_names;
    const types: [vis_count]type = @splat(BlockMaterial);
    const default_mat: BlockMaterial = .{};
    var attrs: [vis_count]std.lang.Type.Struct.FieldAttributes = undefined;
    for (&attrs) |*a| a.* = .{ .default_value_ptr = @as(?*const anyopaque, @ptrCast(&default_mat)) };
    break :blk @Struct(.auto, null, &names, &types, &attrs);
};

comptime {
    // `recordUpdate` writes every material with one vkCmdUpdateBuffer, which takes at most 65536 bytes.
    std.debug.assert(std.enums.EnumIndexer(World.Block).count * @sizeOf(BlockMaterial) <= 65536);
    // GLSL std430 layout of the material array.
    std.debug.assert(@sizeOf(BlockMaterial) == 48 and @offsetOf(BlockMaterial, "reflectance") == 4 and @offsetOf(BlockMaterial, "waves") == 8 and @offsetOf(BlockMaterial, "grass_height") == 12 and @offsetOf(BlockMaterial, "volume_color") == 16 and @offsetOf(BlockMaterial, "caustics") == 28 and @offsetOf(BlockMaterial, "refraction_index") == 32 and @offsetOf(BlockMaterial, "grass_color") == 36);
}

/// GPU-side block material constants loaded from the selected resource pack, which shaders reach through
/// `Globals.materials`.
pub const BlockMaterials = struct {
    dev: DeviceProxy,
    memory: *gpu.GpuMemory,

    /// The materials, indexed by block texture. Shaders read the device copy, which `load` fills once.
    materials: gpu.HostMirror = .{},
    /// The blocks whose loaded material grows grass and the tallest such `grass_height`. Only `load` writes them, so any
    /// thread may read them.
    grass_blocks: std.EnumSet(World.Block) = .empty,
    tallest_grass: f32 = 0,

    /// Loads the selected pack's block materials, uploads them, and creates the descriptor that binds them.
    pub fn load(self: *BlockMaterials, io: std.Io, allocator: std.mem.Allocator, single_time: *core.SingleTime, selected_pack: []const u8) !void {
        const pack = try utils.openPackDir(io, allocator, selected_pack, "blocks");
        defer allocator.free(pack.path);
        defer pack.dir.close(io);

        if (pack.is_default) {
            const default_materials_zon = @import("materials").default;
            if (pack.dir.openFile(io, "materials.zon", .{})) |f| f.close(io) else |err| switch (err) {
                error.FileNotFound => try pack.dir.writeFile(io, .{ .data = default_materials_zon, .sub_path = "materials.zon" }),
                else => return err,
            }
        }

        const indexer = std.enums.EnumIndexer(World.Block);
        const count = indexer.count;
        var materials: gpu.HostMirror = try .init(self.memory, count * @sizeOf(BlockMaterial));
        errdefer materials.deinit(self.memory);
        const slice = std.mem.bytesAsSlice(BlockMaterial, materials.host);
        @memset(slice, .{});

        const zon_file: ?std.Io.File = pack.dir.openFile(io, "materials.zon", .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| return e,
        };
        defer if (zon_file) |f| f.close(io);

        if (zon_file) |f| {
            var temp_arena = std.heap.ArenaAllocator.init(allocator);
            defer temp_arena.deinit();
            const parsed = try utils.loadZon(BlockMaterialsZon, io, f, allocator, &temp_arena);

            inline for (@typeInfo(World.Block).@"enum".field_names) |name| {
                if (!@field(World.Block, name).isTextured()) continue;
                slice[indexer.indexOf(@field(World.Block, name))] = @field(parsed, name);
            }
        } else {
            std.log.warn("No materials.zon found in pack, using defaults for all blocks", .{});
        }

        // `single_time.end` waits for the copy's fence, so every later frame's read sees it.
        const cmd = try single_time.begin();
        materials.recordUpload(self.memory, self.dev, cmd);
        try single_time.end(cmd);

        self.materials = materials;
        self.grass_blocks = .empty;
        self.tallest_grass = 0;
        for (std.enums.values(World.Block)) |block| {
            const grass_height = slice[materialIndex(block)].grass_height;
            self.tallest_grass = @max(self.tallest_grass, grass_height);
            if (block.isVisible() and grass_height > 0) self.grass_blocks.insert(block);
        }
    }

    pub fn deinit(self: *BlockMaterials) void {
        self.materials.deinit(self.memory);
    }

    /// The device copy's address, for `Globals.materials`.
    pub fn deviceAddress(self: *const BlockMaterials) u64 {
        return self.materials.deviceAddress(self.memory, self.dev);
    }

    /// The materials as loaded and as settings changed them, indexed by `materialIndex`. Empty before `load`.
    pub fn hostMaterials(self: *const BlockMaterials) []const BlockMaterial {
        return std.mem.bytesAsSlice(BlockMaterial, self.materials.host);
    }

    /// Sets `block`'s density, which a setting owns instead of materials.zon. The next `recordUpdate` sends it to the
    /// shaders. Call it on the frame thread.
    pub fn setDensity(self: *BlockMaterials, block: World.Block, density: f32) void {
        std.mem.bytesAsSlice(BlockMaterial, self.materials.host)[materialIndex(block)].density = density;
    }

    /// Rewrites the device copy from the host materials inside the frame's command buffer. `cmdUpdateBuffer` copies
    /// the data into the command buffer as it records, so no submitted frame reads host memory the frame thread writes.
    /// The caller orders it after earlier reads of the device copy and before this frame's reads.
    pub fn recordUpdate(self: *const BlockMaterials, cmd: vk.CommandBuffer) void {
        const location = self.memory.backing_allocator.getBufferAndOffset(.gpu_only, self.materials.device.ptr);
        self.dev.cmdUpdateBuffer(cmd, location.buffer, location.offset, self.materials.host.len, self.materials.host.ptr);
    }
};

/// The index of `block`'s material, which is also its block texture's. Finite fluid levels share their source's.
pub fn materialIndex(block: World.Block) u32 {
    return @intCast(std.enums.EnumIndexer(World.Block).indexOf(block.base()));
}

test {
    std.testing.refAllDecls(@This());
}
