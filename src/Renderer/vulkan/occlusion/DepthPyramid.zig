const std = @import("std");
const tracy = @import("tracy");
const vk = @import("vulkan");

const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../../VulkanContext.zig").VulkanContext;
const core = @import("../core.zig");

const depth_pyramid_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("depth_pyramid_spv")));

const build_workgroup_size: u32 = 8;

const BuildPushConstants = extern struct {
    src_width: i32,
    src_height: i32,
    dst_width: i32,
    dst_height: i32,
    src_offset_x: i32,
    src_offset_y: i32,
    reduce_max: u32,
};

comptime {
    if (@sizeOf(BuildPushConstants) != 28) @compileError("BuildPushConstants size mismatch with depth_pyramid.comp");
}

/// Hierarchical depth (Hi-Z) pyramids for GPU occlusion culling. The main pyramid is
/// built each frame from the early opaque pass's reversed-Z depth with a MIN reduce;
/// shadow tiles build their own `Mips` from a tile of a shadow layer with a MAX reduce.
/// Culling shaders include occlusion.glsl and sample a pyramid through `imageInfo`.
pub const DepthPyramid = @This();

/// One pyramid image: mip 0 is half its source, so the first reduce is also the copy.
pub const Mips = struct {
    image: vk.Image = .null_handle,
    memory: vk.DeviceMemory = .null_handle,
    /// View over the whole mip chain, sampled by occlusion tests via texelFetch.
    full_view: vk.ImageView = .null_handle,
    /// One single-mip view per level, used as reduce source and storage destination.
    mip_views: []vk.ImageView = &.{},
    width: u32 = 0,
    height: u32 = 0,

    pub fn size(self: Mips) [2]f32 {
        return .{ @floatFromInt(self.width), @floatFromInt(self.height) };
    }
};

/// The depth region a build reduces into mip 0.
pub const Source = struct {
    view: vk.ImageView,
    layout: vk.ImageLayout,
    offset: [2]u32 = .{ 0, 0 },
    extent: vk.Extent2D,
    reduce: enum(u32) { min, max },
};

vk_ctx: *VulkanContext,
allocator: std.mem.Allocator,
dev: DeviceProxy,
single_time: *core.SingleTime,

sampler: vk.Sampler = .null_handle,
build_set_layout: vk.DescriptorSetLayout = .null_handle,
build_pipeline_layout: vk.PipelineLayout = .null_handle,
build_pipeline: vk.Pipeline = .null_handle,

/// The main view's pyramid, sized for the depth buffer.
main: Mips = .{},
depth_extent: vk.Extent2D = .{ .width = 0, .height = 0 },

pub fn init(allocator: std.mem.Allocator, vk_ctx: *VulkanContext, single_time: *core.SingleTime) !DepthPyramid {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "DepthPyramid.init" });
    defer zone.end();

    var self: DepthPyramid = .{
        .vk_ctx = vk_ctx,
        .allocator = allocator,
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

/// (Re)creates the main pyramid for the given depth buffer extent. The caller must
/// guarantee the device is idle (same contract as the other render targets).
pub fn recreate(self: *DepthPyramid, io: std.Io, depth_extent: vk.Extent2D) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "DepthPyramid.recreate" });
    defer zone.end();
    if (self.main.image != .null_handle and depth_extent.width == self.depth_extent.width and depth_extent.height == self.depth_extent.height) return;

    self.destroyMips(&self.main);
    self.depth_extent = depth_extent;
    self.main = try self.createMips(io, depth_extent);
    std.log.info("DepthPyramid.recreate: pyramid image {any}", .{self.main.image});
}

/// Creates a pyramid for a depth source of `source_extent`, every mip cleared and in
/// shader_read_only_optimal, the layout each build starts from and leaves behind.
pub fn createMips(self: *DepthPyramid, io: std.Io, source_extent: vk.Extent2D) !Mips {
    var mips: Mips = .{
        .width = @max(1, source_extent.width / 2),
        .height = @max(1, source_extent.height / 2),
    };
    errdefer self.destroyMips(&mips);
    const mip_count = std.math.log2_int(u32, @max(mips.width, mips.height)) + 1;

    const image_info: vk.ImageCreateInfo = .{
        .image_type = .@"2d",
        .extent = .{ .width = mips.width, .height = mips.height, .depth = 1 },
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

    var full_info = core.imageViewCreateInfo(mips.image, .r32_sfloat, .{ .color = true });
    full_info.subresource_range.level_count = mip_count;
    mips.full_view = try self.dev.createImageView(&full_info, &self.vk_ctx.vkalloc);

    const mip_views = try self.allocator.alloc(vk.ImageView, mip_count);
    @memset(mip_views, .null_handle);
    mips.mip_views = mip_views;
    for (mip_views, 0..) |*view, mip| {
        var info = core.imageViewCreateInfo(mips.image, .r32_sfloat, .{ .color = true });
        info.subresource_range.base_mip_level = @intCast(mip);
        view.* = try self.dev.createImageView(&info, &self.vk_ctx.vkalloc);
    }

    try self.transitionToSampled(io, mips);
    return mips;
}

pub fn destroyMips(self: *DepthPyramid, mips: *Mips) void {
    for (mips.mip_views) |*view| core.destroyIfValid(self.dev, view, &self.vk_ctx.vkalloc);
    if (mips.mip_views.len > 0) self.allocator.free(mips.mip_views);
    mips.mip_views = &.{};
    core.destroyIfValid(self.dev, &mips.full_view, &self.vk_ctx.vkalloc);
    core.destroyImageWithMemory(self.vk_ctx, &mips.image, &mips.memory);
}

/// The descriptor the culling shaders sample `mips` through (occlusion.glsl).
pub fn imageInfo(self: *const DepthPyramid, mips: Mips) vk.DescriptorImageInfo {
    return .{ .sampler = self.sampler, .image_view = mips.full_view, .image_layout = .shader_read_only_optimal };
}

/// Records a full pyramid build from `source`, whose writes must be visible to compute
/// sampling. Ends with every mip in shader_read_only_optimal, visible to compute and
/// task shader reads.
pub fn recordBuild(self: *DepthPyramid, cmd: vk.CommandBuffer, mips: Mips, source: Source) void {
    if (mips.image == .null_handle or mips.mip_views.len == 0) return;
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "DepthPyramid.recordBuild" });
    defer zone.end();

    self.dev.cmdBindPipeline(cmd, .compute, self.build_pipeline);

    var src_width = source.extent.width;
    var src_height = source.extent.height;
    for (mips.mip_views, 0..) |dst_view, mip| {
        const dst_width = mipDim(mips.width, mip);
        const dst_height = mipDim(mips.height, mip);

        var barriers: [2]vk.ImageMemoryBarrier2 = undefined;
        var barrier_count: usize = 0;
        if (mip > 0) {
            barriers[barrier_count] = mipBarrier(mips, mip - 1, .general, .shader_read_only_optimal, .{ .compute_shader = true }, .{ .shader_write = true }, .{ .compute_shader = true }, .{ .shader_read = true });
            barrier_count += 1;
        }
        // Earlier culls already read every mip; the rebuild must wait for those reads.
        barriers[barrier_count] = mipBarrier(mips, mip, .shader_read_only_optimal, .general, occlusion_readers, .{ .shader_read = true }, .{ .compute_shader = true }, .{ .shader_write = true });
        barrier_count += 1;
        core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, barriers[0..barrier_count]);

        const src_view = if (mip == 0) source.view else mips.mip_views[mip - 1];
        const src_layout: vk.ImageLayout = if (mip == 0) source.layout else .shader_read_only_optimal;
        self.pushBuildSet(cmd, src_view, src_layout, dst_view);

        const offset: [2]u32 = if (mip == 0) source.offset else .{ 0, 0 };
        const push_constants: BuildPushConstants = .{
            .src_width = @intCast(src_width),
            .src_height = @intCast(src_height),
            .dst_width = @intCast(dst_width),
            .dst_height = @intCast(dst_height),
            .src_offset_x = @intCast(offset[0]),
            .src_offset_y = @intCast(offset[1]),
            .reduce_max = @backingInt(source.reduce),
        };
        self.dev.cmdPushConstants(cmd, self.build_pipeline_layout, .{ .compute = true }, 0, @sizeOf(BuildPushConstants), &push_constants);
        self.dev.cmdDispatch(cmd, ceilDiv(dst_width, build_workgroup_size), ceilDiv(dst_height, build_workgroup_size), 1);

        src_width = dst_width;
        src_height = dst_height;
    }

    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&mipBarrier(mips, mips.mip_views.len - 1, .general, .shader_read_only_optimal, .{ .compute_shader = true }, .{ .shader_write = true }, occlusion_readers, .{ .shader_read = true }))[0..1]);
}

/// The stages that sample a finished pyramid.
const occlusion_readers: vk.PipelineStageFlags2 = .{ .compute_shader = true, .task_shader_ext = true };

/// Clears every mip to the far plane and puts them in shader_read_only_optimal. Called
/// on creation, when the device is idle. Reversed-Z far is 0.0; a stale shadow pyramid
/// is never sampled before its first build, so one clear value serves both.
fn transitionToSampled(self: *DepthPyramid, io: std.Io, mips: Mips) !void {
    const cmd = try self.single_time.begin();
    const range = vk.ImageSubresourceRange{
        .aspect_mask = .{ .color = true },
        .base_mip_level = 0,
        .level_count = @intCast(mips.mip_views.len),
        .base_array_layer = 0,
        .layer_count = 1,
    };
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(mips.image, range, .undefined, .general, .{ .top_of_pipe = true }, .{}, .{ .all_transfer = true }, .{ .transfer_write = true }))[0..1]);
    self.dev.cmdClearColorImage(cmd, mips.image, .general, &vk.ClearColorValue{ .float_32 = .{ 0, 0, 0, 0 } }, (&range)[0..1]);
    core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.imageBarrier2Range(mips.image, range, .general, .shader_read_only_optimal, .{ .all_transfer = true }, .{ .transfer_write = true }, occlusion_readers, .{ .shader_read = true }))[0..1]);
    try self.single_time.end(io, cmd);
}

fn pushBuildSet(self: *DepthPyramid, cmd: vk.CommandBuffer, src_view: vk.ImageView, src_layout: vk.ImageLayout, dst_view: vk.ImageView) void {
    const src_info: vk.DescriptorImageInfo = .{ .sampler = self.sampler, .image_view = src_view, .image_layout = src_layout };
    const dst_info: vk.DescriptorImageInfo = .{ .sampler = .null_handle, .image_view = dst_view, .image_layout = .general };
    var writes: [2]vk.WriteDescriptorSet = .{
        core.imageWriteDescriptorSet(.null_handle, 0, &src_info),
        core.storageImageWriteDescriptorSet(.null_handle, 1, &dst_info),
    };
    self.dev.cmdPushDescriptorSetKHR(cmd, .compute, self.build_pipeline_layout, 0, &writes);
}

fn mipBarrier(
    mips: Mips,
    mip: usize,
    old_layout: vk.ImageLayout,
    new_layout: vk.ImageLayout,
    src_stage: vk.PipelineStageFlags2,
    src_access: vk.AccessFlags2,
    dst_stage: vk.PipelineStageFlags2,
    dst_access: vk.AccessFlags2,
) vk.ImageMemoryBarrier2 {
    return core.imageBarrier2Range(
        mips.image,
        .{ .aspect_mask = .{ .color = true }, .base_mip_level = @intCast(mip), .level_count = 1, .base_array_layer = 0, .layer_count = 1 },
        old_layout,
        new_layout,
        src_stage,
        src_access,
        dst_stage,
        dst_access,
    );
}

fn mipDim(base: u32, mip: usize) u32 {
    return @max(1, base >> @as(u5, @intCast(mip)));
}

fn ceilDiv(value: u32, divisor: u32) u32 {
    return (value + divisor - 1) / divisor;
}

test "mipDim halves down to one" {
    try std.testing.expectEqual(@as(u32, 640), mipDim(640, 0));
    try std.testing.expectEqual(@as(u32, 5), mipDim(640, 7));
    try std.testing.expectEqual(@as(u32, 1), mipDim(640, 12));
}

test {
    std.testing.refAllDecls(@This());
}
