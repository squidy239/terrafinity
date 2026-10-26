const std = @import("std");
const vk = @import("vulkan");

const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const utils = @import("../../../libs/utils.zig");
const World = @import("../../../world/World.zig");
const core = @import("../core.zig");
const gpu = @import("../gpu.zig");
const textures = @import("textures.zig");

const BlockMaterial = extern struct {
    volume_color: [3]f32 align(4) = .{ 1.0, 1.0, 1.0 },
    density: f32 = 0.0,
    fresnel_power: f32 = 5.0,
    min_opacity: f32 = 0.15,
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

pub const MaterialGpu = extern struct {
    density: f32,
    fresnel_power: f32,
    min_opacity: f32,
    // align(16) matches GLSL std430 vec3 slots. Without it, every block's material reads garbage.
    volume_color: [3]f32 align(16),
};

fn materialGpu(material: BlockMaterial) MaterialGpu {
    return .{
        .density = material.density,
        .fresnel_power = material.fresnel_power,
        .min_opacity = material.min_opacity,
        .volume_color = material.volume_color,
    };
}

comptime {
    // GLSL std430 layout of the material array.
    std.debug.assert(@sizeOf(MaterialGpu) == 32);
}

/// GPU-side block material constants loaded from the selected resource pack,
/// exposed to the transparent fragment shader as a storage buffer descriptor.
pub const BlockMaterials = struct {
    dev: DeviceProxy,
    vk_ctx: *VulkanContext,
    memory: *gpu.GpuMemory,

    /// The materials, indexed by block. Every transparent fragment reads them, so the descriptor
    /// binds the device copy.
    materials: gpu.HostMirror = .{},
    /// The frame number that recorded the one upload, or null before it. A match means that
    /// frame never reached submit, so the next frame records it again.
    upload_frame: ?u64 = null,
    descriptor_set_layout: vk.DescriptorSetLayout = .null_handle,
    descriptor_pool: vk.DescriptorPool = .null_handle,
    descriptor_set: vk.DescriptorSet = .null_handle,

    pub fn load(self: *BlockMaterials, io: std.Io, allocator: std.mem.Allocator, selected_pack: []const u8) !void {
        const pack = try utils.openPackDir(io, allocator, selected_pack, "blocks");
        defer allocator.free(pack.path);
        defer pack.dir.close(io);

        if (pack.is_default) {
            const default_materials_zon = @import("materials").default;
            if (pack.dir.openFile(io, "materials.zon", .{})) |f| {
                f.close(io);
            } else |err| switch (err) {
                error.FileNotFound => try pack.dir.writeFile(io, .{ .data = default_materials_zon, .sub_path = "materials.zon" }),
                else => |e| return e,
            }
        }

        const indexer = std.enums.EnumIndexer(World.Block);
        const count = indexer.count;
        var materials: gpu.HostMirror = try .init(self.memory, count * @sizeOf(MaterialGpu));
        errdefer materials.deinit(self.memory);
        const slice = std.mem.bytesAsSlice(MaterialGpu, materials.host);
        @memset(slice, materialGpu(.{}));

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
                slice[indexer.indexOf(@field(World.Block, name))] = materialGpu(@field(parsed, name));
            }
        } else {
            std.log.warn("No materials.zon found in pack, using defaults for all blocks", .{});
        }

        self.materials = materials;
        errdefer self.materials = .{};
        self.upload_frame = null;
        try self.createDescriptorResources();
    }

    /// Records the materials' upload until a frame carrying it is submitted. Call it inside the
    /// frame-reset transfer section, whose barriers order it before the transparent pass.
    pub fn recordUpload(self: *BlockMaterials, cmd: vk.CommandBuffer, frame_number: u64) void {
        if (self.materials.host.len == 0) return;
        if (self.upload_frame) |recorded| if (recorded != frame_number) return;
        self.upload_frame = frame_number;
        self.materials.recordUpload(self.memory, self.dev, cmd);
    }

    pub fn deinit(self: *BlockMaterials) void {
        core.destroyIfValid(self.dev, &self.descriptor_pool, &self.vk_ctx.vkalloc);
        self.materials.deinit(self.memory);
        core.destroyIfValid(self.dev, &self.descriptor_set_layout, &self.vk_ctx.vkalloc);
    }

    fn createDescriptorResources(self: *BlockMaterials) !void {
        if (self.descriptor_set_layout == .null_handle) {
            const binding = vk.DescriptorSetLayoutBinding{
                .binding = 0,
                .descriptor_type = .storage_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .fragment = true },
                .p_immutable_samplers = null,
            };
            self.descriptor_set_layout = try core.createDescriptorSetLayout(self.dev, &self.vk_ctx.vkalloc, .{}, (&binding)[0..1]);
        }

        if (self.descriptor_pool == .null_handle) {
            const pool_size = vk.DescriptorPoolSize{ .type = .storage_buffer, .descriptor_count = 1 };
            self.descriptor_pool = try self.dev.createDescriptorPool(&.{ .flags = .{}, .max_sets = 1, .pool_size_count = 1, .p_pool_sizes = (&pool_size)[0..1].ptr }, &self.vk_ctx.vkalloc);
        }

        if (self.descriptor_set == .null_handle) {
            try self.dev.allocateDescriptorSets(&.{
                .descriptor_pool = self.descriptor_pool,
                .descriptor_set_count = 1,
                .p_set_layouts = (&self.descriptor_set_layout)[0..1],
            }, (&self.descriptor_set)[0..1]);
        }

        const buf_info = self.materials.deviceInfo(self.memory);
        self.dev.updateDescriptorSets((&core.bufferWriteDescriptorSet(self.descriptor_set, 0, .storage_buffer, &buf_info))[0..1], null);
    }
};

test {
    std.testing.refAllDecls(@This());
}
