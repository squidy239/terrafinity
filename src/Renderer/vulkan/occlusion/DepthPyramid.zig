const std = @import("std");
const tracy = @import("tracy");
const vk = @import("vulkan");

const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const core = @import("../core.zig");

const depth_pyramid_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("depth_pyramid_spv")));

/// Mirrors depth_pyramid.comp's PushConsts.
const BuildPushConstants = extern struct {
    src_size: [2]i32,
    src_offset: [2]i32,
    reduce_max: u32,
};

/// Must match depth_pyramid.comp's local_size_x/y.
const build_workgroup_size: u32 = 8;

comptime {
    std.debug.assert(@sizeOf(BuildPushConstants) == 20);
}

/// Hierarchical depth (Hi-Z) pyramids for GPU occlusion culling.
pub const DepthPyramid = @This();

/// One pyramid image: mip 0 is half its source, so the first reduce is also the copy.
pub const Mips = struct {
    image: vk.Image = .null_handle,
    memory: vk.DeviceMemory = .null_handle,
    full_view: vk.ImageView = .null_handle,
    /// One view per mip; a u32 extent has at most 32 levels.
    mip_view_buffer: [32]vk.ImageView = @splat(.null_handle),
    /// The exact depth extent every build reduces into mip 0.
    source_extent: vk.Extent2D = .{ .width = 0, .height = 0 },
    /// Fixes both the cleared far value and every build's reduce, so the two cannot disagree.
    reduce: Reduce = .min,

    /// The mip count, or 0 for an uncreated pyramid.
    pub fn mipCount(self: Mips) u32 {
        if (self.source_extent.width == 0) return 0;
        const extent = self.mipExtent(0);
        return std.math.log2_int(u32, @max(extent.width, extent.height)) + 1;
    }

    /// Mip `mip` is the source halved `mip + 1` times.
    pub fn mipExtent(self: Mips, mip: usize) vk.Extent2D {
        return .{ .width = @max(1, self.source_extent.width >> @intCast(mip + 1)), .height = @max(1, self.source_extent.height >> @intCast(mip + 1)) };
    }

    pub fn size(self: Mips) [2]f32 {
        const extent = self.mipExtent(0);
        return .{ @floatFromInt(extent.width), @floatFromInt(extent.height) };
    }
};

/// The depth region a build reduces into mip 0. Its extent is the pyramid's `source_extent`.
pub const Source = struct {
    view: vk.ImageView,
    layout: vk.ImageLayout,
    offset: [2]u32 = .{ 0, 0 },
};

/// The reduce direction, which also fixes the pyramid's cleared value: reversed-Z depth
/// reduces with MIN (far is 0.0), shadow tiles with MAX (far is 1.0).
pub const Reduce = enum(u32) {
    min = 0,
    max = 1,

    /// The far-plane value an unsampled mip holds, which every test reads as visible.
    fn farValue(self: Reduce) f32 {
        return @floatFromInt(@backingInt(self));
    }
};

vk_ctx: *VulkanContext,
dev: DeviceProxy,
single_time: *core.SingleTime,

sampler: vk.Sampler = .null_handle,
build_set_layout: vk.DescriptorSetLayout = .null_handle,
build_pipeline_layout: vk.PipelineLayout = .null_handle,
build_pipeline: vk.Pipeline = .null_handle,

/// The main view's pyramid, sized for the depth buffer.
main: Mips = .{},

pub fn init(vk_ctx: *VulkanContext, single_time: *core.SingleTime) !DepthPyramid {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "DepthPyramid.init" });
    defer zone.end();

    var self: DepthPyramid = .{
        .vk_ctx = vk_ctx,
        .dev = vk_ctx.dev,
        .single_time = single_time,
    };
    errdefer self.deinit();

    self.sampler = try core.createSampler(vk_ctx, .{ .mag_filter = .nearest, .min_filter = .nearest, .mipmap_mode = .nearest });

    const build_bindings: [2]vk.DescriptorSetLayoutBinding = .{
        .{ .binding = 0, .descriptor_type = .combined_image_sampler, .descriptor_count = 1, .stage_flags = .{ .compute = true }, .p_immutable_samplers = null },
        .{ .binding = 1, .descriptor_type = .storage_image, .descriptor_count = 1, .stage_flags = .{ .compute = true }, .p_immutable_samplers = null },
    };
    self.build_set_layout = try core.createDescriptorSetLayout(self.dev, &vk_ctx.vkalloc, .{ .push_descriptor = true }, &build_bindings);

    const pc_range: vk.PushConstantRange = .{ .stage_flags = .{ .compute = true }, .offset = 0, .size = @sizeOf(BuildPushConstants) };
    self.build_pipeline_layout = try self.dev.createPipelineLayout(&.{
        .flags = .{},
        .set_layout_count = 1,
        .p_set_layouts = (&self.build_set_layout)[0..1],
        .push_constant_range_count = 1,
        .p_push_constant_ranges = (&pc_range)[0..1],
    }, &vk_ctx.vkalloc);

    const comp_module = try core.createShaderModule(vk_ctx, depth_pyramid_spv);
    defer self.dev.destroyShaderModule(comp_module, &vk_ctx.vkalloc);
    const cpci: vk.ComputePipelineCreateInfo = .{
        .flags = .{},
        .stage = core.shaderStageCreateInfo(.{ .compute = true }, comp_module),
        .layout = self.build_pipeline_layout,
        .base_pipeline_handle = .null_handle,
        .base_pipeline_index = -1,
    };
    const res = try self.dev.createComputePipelines(.null_handle, (&cpci)[0..1], &vk_ctx.vkalloc, (&self.build_pipeline)[0..1]);
    if (res != .success) return error.PipelineCreationFailed;

    return self;
}

pub fn deinit(self: *DepthPyramid) void {
    self.destroyMips(&self.main);
    core.destroyIfValid(self.dev, &self.build_pipeline, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.build_pipeline_layout, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.build_set_layout, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &self.sampler, &self.vk_ctx.vkalloc);
}

/// (Re)creates the main pyramid for `depth_extent`. The caller must guarantee device idle.
pub fn recreate(self: *DepthPyramid, io: std.Io, depth_extent: vk.Extent2D) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "DepthPyramid.recreate" });
    defer zone.end();
    if (std.meta.eql(depth_extent, self.main.source_extent)) return;

    self.destroyMips(&self.main);
    self.main = try self.createMips(io, depth_extent, .min);
    std.log.info("DepthPyramid.recreate: pyramid image {any}", .{self.main.image});
}

/// Creates a pyramid for `source_extent`, every mip cleared to `reduce`'s far plane.
pub fn createMips(self: *DepthPyramid, io: std.Io, source_extent: vk.Extent2D, reduce: Reduce) !Mips {
    var mips: Mips = .{ .source_extent = source_extent, .reduce = reduce };
    errdefer self.destroyMips(&mips);
    const extent = mips.mipExtent(0);
    const mip_count = mips.mipCount();
    const image_info: vk.ImageCreateInfo = .{
        .image_type = .@"2d",
        .extent = .{ .width = extent.width, .height = extent.height, .depth = 1 },
        .mip_levels = mip_count,
        .array_layers = 1,
        .format = .r32_sfloat,
        .tiling = .optimal,
        .initial_layout = .undefined,
        .usage = .{ .sampled = true, .storage = true, .transfer_dst = true },
        .sharing_mode = .exclusive,
        .samples = .{ .@"1" = true },
    };
    mips.image, mips.memory = try core.allocateImageWithMemory(self.vk_ctx, &image_info);

    const view_info = core.imageViewCreateInfo(mips.image, .r32_sfloat, .{ .color = true });
    var full_info = view_info;
    full_info.subresource_range.level_count = mip_count;
    mips.full_view = try self.dev.createImageView(&full_info, &self.vk_ctx.vkalloc);

    for (mips.mip_view_buffer[0..mip_count], 0..) |*view, mip| {
        var mip_info = view_info;
        mip_info.subresource_range.base_mip_level = @intCast(mip);
        view.* = try self.dev.createImageView(&mip_info, &self.vk_ctx.vkalloc);
    }

    // Clear every mip to `reduce`'s far plane in shader_read_only_optimal, the layout every
    // build starts from and leaves behind. The caller must guarantee device idle.
    const cmd = try self.single_time.begin();
    const range = fullRange(mips);
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(mips.image, range, .undefined, .general, .{ .top_of_pipe = true }, .{}, .{ .all_transfer = true }, .{ .transfer_write = true }))[0..1]);
    self.dev.cmdClearColorImage(cmd, mips.image, .general, &vk.ClearColorValue{ .float_32 = .{ reduce.farValue(), 0, 0, 0 } }, (&range)[0..1]);
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(mips.image, range, .general, .shader_read_only_optimal, .{ .all_transfer = true }, .{ .transfer_write = true }, occlusion_readers, .{ .shader_read = true }))[0..1]);
    try self.single_time.end(io, cmd);
    return mips;
}

pub fn destroyMips(self: *DepthPyramid, mips: *Mips) void {
    for (&mips.mip_view_buffer) |*view| core.destroyIfValid(self.dev, view, &self.vk_ctx.vkalloc);
    core.destroyIfValid(self.dev, &mips.full_view, &self.vk_ctx.vkalloc);
    core.destroyImageWithMemory(self.vk_ctx, &mips.image, &mips.memory);
    // A zero source extent marks an uncreated pyramid, which `recreate` never matches.
    mips.* = .{};
}

/// The descriptor the culling shaders sample `mips` with (occlusion.glsl).
pub fn imageInfo(self: *const DepthPyramid, mips: Mips) vk.DescriptorImageInfo {
    return .{ .sampler = self.sampler, .image_view = mips.full_view, .image_layout = .shader_read_only_optimal };
}

/// Records a full pyramid build from `source`. Every write is visible to the culls.
pub fn recordBuild(self: *DepthPyramid, cmd: vk.CommandBuffer, mips: Mips, source: Source) void {
    const mip_views = mips.mip_view_buffer[0..mips.mipCount()];
    if (mip_views.len == 0) return;
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "DepthPyramid.recordBuild" });
    defer zone.end();

    self.dev.cmdBindPipeline(cmd, .compute, self.build_pipeline);

    // One barrier at each end of the chain replaces a per-mip read/write pair: the chain
    // waits for the culls' reads before the build and publishes its writes after it.
    const full = fullRange(mips);
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(mips.image, full, .shader_read_only_optimal, .general, occlusion_readers, .{ .shader_read = true }, .{ .compute_shader = true }, .{ .shader_write = true }))[0..1]);

    for (mip_views, 0..) |dst_view, mip| {
        // The previous mip's write must be visible to this dispatch's read. The layout stays
        // general, so a memory barrier replaces an image barrier.
        if (mip > 0) core.memoryBarrier(cmd, self.dev, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .compute_shader = true }, .{ .shader_read = true });

        const src_size = if (mip == 0) mips.source_extent else mips.mipExtent(mip - 1);
        const dst_size = mips.mipExtent(mip);
        const src_view = if (mip == 0) source.view else mip_views[mip - 1];
        self.pushBuildSet(cmd, src_view, if (mip == 0) source.layout else .general, dst_view);

        const push_constants: BuildPushConstants = .{
            .src_size = .{ @intCast(src_size.width), @intCast(src_size.height) },
            .src_offset = if (mip == 0) .{ @intCast(source.offset[0]), @intCast(source.offset[1]) } else .{ 0, 0 },
            .reduce_max = @backingInt(mips.reduce),
        };
        self.dev.cmdPushConstants(cmd, self.build_pipeline_layout, .{ .compute = true }, 0, @sizeOf(BuildPushConstants), &push_constants);
        self.dev.cmdDispatch(cmd, @divCeil(dst_size.width, build_workgroup_size), @divCeil(dst_size.height, build_workgroup_size), 1);
    }

    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(mips.image, full, .general, .shader_read_only_optimal, .{ .compute_shader = true }, .{ .shader_read = true, .shader_write = true }, occlusion_readers, .{ .shader_read = true }))[0..1]);
}

/// The stages that sample a finished pyramid.
const occlusion_readers: vk.PipelineStageFlags2 = .{ .compute_shader = true, .task_shader_ext = true };

/// The whole mip chain of one pyramid: the range a clear or build-wide barrier covers.
fn fullRange(mips: Mips) vk.ImageSubresourceRange {
    return .{ .aspect_mask = .{ .color = true }, .base_mip_level = 0, .level_count = mips.mipCount(), .base_array_layer = 0, .layer_count = 1 };
}

fn pushBuildSet(self: *DepthPyramid, cmd: vk.CommandBuffer, src_view: vk.ImageView, src_layout: vk.ImageLayout, dst_view: vk.ImageView) void {
    const src_info: vk.DescriptorImageInfo = .{ .sampler = self.sampler, .image_view = src_view, .image_layout = src_layout };
    const dst_info: vk.DescriptorImageInfo = .{ .sampler = .null_handle, .image_view = dst_view, .image_layout = .general };
    const writes: [2]vk.WriteDescriptorSet = .{
        core.imageWriteDescriptorSet(.null_handle, 0, &src_info),
        core.storageImageWriteDescriptorSet(.null_handle, 1, &dst_info),
    };
    self.dev.cmdPushDescriptorSetKHR(cmd, .compute, self.build_pipeline_layout, 0, &writes);
}

test "farValue is the clear that reads visible" {
    try std.testing.expectEqual(@as(f32, 0.0), Reduce.min.farValue());
    try std.testing.expectEqual(@as(f32, 1.0), Reduce.max.farValue());
}

test {
    std.testing.refAllDecls(@This());
}
