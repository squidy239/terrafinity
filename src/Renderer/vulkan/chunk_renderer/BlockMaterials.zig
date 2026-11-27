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
    /// How far below the top of its block the block's top surface sits, in blocks: exposed top faces move down by it
    /// and exposed side faces end there.
    surface_drop: f32 = 0.0,
    // align(16) matches GLSL std430 vec3 slots. Without it, every block's material reads garbage.
    volume_color: [3]f32 align(16) = .{ 1.0, 1.0, 1.0 },
    /// How strongly the waves on the block's top faces focus sunlight into caustics on whatever lies below them.
    /// Zero turns them off.
    caustics: f32 = 0.0,
    /// The block's index of refraction relative to air (water is 1.33). Seen from inside the block, its surface bends
    /// the view by it, and past the critical angle it mirrors the inside.
    refraction_index: f32 = 1.0,
    _pad: [3]f32 = @splat(0),
};

const BlockMaterialsZon = blk: {
    const vis_count = World.Block.visible_count;
    const names = textures.visible_block_names;
    const types: [vis_count]type = @splat(BlockMaterial);
    const default_mat: BlockMaterial = .{};
    var attrs: [vis_count]std.lang.Type.Struct.FieldAttributes = undefined;
    for (&attrs) |*a| a.* = .{ .default_value_ptr = @as(?*const anyopaque, @ptrCast(&default_mat)) };
    break :blk @Struct(.auto, null, &names, &types, &attrs);
};

comptime {
    // GLSL std430 layout of the material array.
    std.debug.assert(@sizeOf(BlockMaterial) == 48 and @offsetOf(BlockMaterial, "reflectance") == 4 and @offsetOf(BlockMaterial, "waves") == 8 and @offsetOf(BlockMaterial, "surface_drop") == 12 and @offsetOf(BlockMaterial, "volume_color") == 16 and @offsetOf(BlockMaterial, "caustics") == 28 and @offsetOf(BlockMaterial, "refraction_index") == 32);
}

/// GPU-side block material constants loaded from the selected resource pack, which shaders reach through
/// `Globals.materials`.
pub const BlockMaterials = struct {
    dev: DeviceProxy,
    memory: *gpu.GpuMemory,

    /// The materials, indexed by block texture. Shaders read the device copy, which `load` fills once.
    materials: gpu.HostMirror = .{},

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
            const parsed = try utils.loadZon(BlockMaterialsZon, io, f, temp_arena.allocator(), allocator);

            inline for (@typeInfo(World.Block).@"enum".field_names) |name| {
                if (!@field(World.Block, name).isVisible()) continue;
                slice[indexer.indexOf(@field(World.Block, name))] = @field(parsed, name);
            }
        } else {
            std.log.warn("No materials.zon found in pack, using defaults for all blocks", .{});
        }

        // `single_time.end` waits for the copy's fence, so every later frame's read sees it.
        const cmd = try single_time.begin();
        materials.recordUpload(self.memory, self.dev, cmd);
        try single_time.end(io, cmd);

        self.materials = materials;
    }

    pub fn deinit(self: *BlockMaterials) void {
        self.materials.deinit(self.memory);
    }

    /// The device copy's address, for `Globals.materials`.
    pub fn deviceAddress(self: *const BlockMaterials) u64 {
        return self.materials.deviceAddress(self.memory, self.dev);
    }

    /// The materials as loaded, indexed by `materialIndex`. Empty before `load`.
    pub fn hostMaterials(self: *const BlockMaterials) []const BlockMaterial {
        return std.mem.bytesAsSlice(BlockMaterial, self.materials.host);
    }
};

/// The index of `block`'s material, which is also its block texture's.
pub fn materialIndex(block: World.Block) u32 {
    return @intCast(std.enums.EnumIndexer(World.Block).indexOf(block));
}

test {
    std.testing.refAllDecls(@This());
}
