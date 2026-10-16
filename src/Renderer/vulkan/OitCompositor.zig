const std = @import("std");
const tracy = @import("tracy");
const vk = @import("vulkan");

const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../VulkanContext.zig").VulkanContext;
const core = @import("core.zig");

const composite_vert_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("comp_vert_spv")));
const composite_frag_spv: []const u32 = @alignCast(std.mem.bytesAsSlice(u32, @embedFile("comp_frag_spv")));

const RenderTarget = core.RenderTarget;

/// Every OIT target and the composite output share the color aspect.
const color_aspect: vk.ImageAspectFlags = .{ .color = true };

// Day/night endpoints for the volume scatter term; they match ambient_min/ambient_max
// in transparent_frag.frag, so surface and volume brightness agree.
const scatter_ambient_min = 0.3;
const scatter_ambient_max = 0.5;

const CompositionPushConstants = extern struct {
    scatter_enabled: u32,
    scatter_light: f32,
};

/// Weighted-blended order-independent transparency (accumulate / reveal / volume weight)
/// render targets plus the fullscreen composition pass that writes to the swapchain.
pub const OitCompositor = struct {
    dev: DeviceProxy,
    vk_ctx: *VulkanContext,

    accum: RenderTarget = .{},
    reveal: RenderTarget = .{},
    volume_weight: RenderTarget = .{},
    sampler: vk.Sampler = .null_handle,
    composition_pipeline: vk.Pipeline = .null_handle,
    composition_layout: vk.PipelineLayout = .null_handle,
    descriptor_set_layout: vk.DescriptorSetLayout = .null_handle,
    /// One set serves every frame: its four views change only in recreate, which runs
    /// after the frames referencing it have finished.
    descriptor_set: vk.DescriptorSet = .null_handle,
    descriptor_pool: vk.DescriptorPool = .null_handle,

    pub fn init(_: std.mem.Allocator, vk_ctx: *VulkanContext) !OitCompositor {
        return .{
            .dev = vk_ctx.dev,
            .vk_ctx = vk_ctx,
            .sampler = try core.createSampler(vk_ctx, .{}),
        };
    }

    pub fn deinit(self: *OitCompositor) void {
        self.destroyTransientResources();
        core.destroyIfValid(self.dev, &self.sampler, &self.vk_ctx.vkalloc);
    }

    /// The three OIT targets in binding order: accumulate, reveal, volume weight.
    fn oitTargets(self: *OitCompositor) [3]*RenderTarget {
        return .{ &self.accum, &self.reveal, &self.volume_weight };
    }

    fn destroyTransientResources(self: *OitCompositor) void {
        core.destroyIfValid(self.dev, &self.composition_pipeline, &self.vk_ctx.vkalloc);
        core.destroyIfValid(self.dev, &self.composition_layout, &self.vk_ctx.vkalloc);
        core.destroyIfValid(self.dev, &self.descriptor_pool, &self.vk_ctx.vkalloc);
        self.descriptor_set = .null_handle;
        core.destroyIfValid(self.dev, &self.descriptor_set_layout, &self.vk_ctx.vkalloc);
        for (self.oitTargets()) |target| core.destroyRenderTarget(self.vk_ctx, target);
    }

    /// Recreates the composition pipeline/layout, descriptor resources, and OIT targets.
    pub fn recreate(self: *OitCompositor, extent: vk.Extent2D, color_view: vk.ImageView) !void {
        self.destroyTransientResources();

        const oit_usage: vk.ImageUsageFlags = .{ .color_attachment = true, .sampled = true };
        const oit_formats: [3]vk.Format = .{ .r16g16b16a16_sfloat, .r16g16b16a16_sfloat, .r16_sfloat };
        errdefer self.destroyTransientResources();
        for (self.oitTargets(), oit_formats) |target, format| {
            target.* = try core.createImageWithMemory(self.vk_ctx, extent, format, oit_usage, color_aspect, .{ .@"1" = true });
        }

        var bindings: [4]vk.DescriptorSetLayoutBinding = undefined;
        for (&bindings, 0..) |*binding, index| binding.* = .{
            .binding = @intCast(index),
            .descriptor_type = .combined_image_sampler,
            .descriptor_count = 1,
            .stage_flags = .{ .fragment = true },
            .p_immutable_samplers = null,
        };
        self.descriptor_set_layout = try core.createDescriptorSetLayout(self.dev, &self.vk_ctx.vkalloc, .{}, &bindings);

        const pc_range: vk.PushConstantRange = .{ .stage_flags = .{ .fragment = true }, .offset = 0, .size = @sizeOf(CompositionPushConstants) };
        self.composition_layout = try self.dev.createPipelineLayout(&.{
            .flags = .{},
            .set_layout_count = 1,
            .p_set_layouts = (&self.descriptor_set_layout)[0..1],
            .push_constant_range_count = 1,
            .p_push_constant_ranges = (&pc_range)[0..1],
        }, &self.vk_ctx.vkalloc);

        const vert_module = try core.createShaderModule(self.vk_ctx, composite_vert_spv);
        defer self.dev.destroyShaderModule(vert_module, &self.vk_ctx.vkalloc);
        const frag_module = try core.createShaderModule(self.vk_ctx, composite_frag_spv);
        defer self.dev.destroyShaderModule(frag_module, &self.vk_ctx.vkalloc);

        self.composition_pipeline = try core.buildGraphicsPipeline(self.vk_ctx, .{
            .geometry = .{ .vertex = vert_module },
            .frag_module = frag_module,
            .color_formats = &.{self.vk_ctx.swapchain_format},
            .blend_attachments = &.{core.opaque_blend_attachment},
            .layout = self.composition_layout,
        });

        const pool_size: vk.DescriptorPoolSize = .{ .type = .combined_image_sampler, .descriptor_count = 4 };
        self.descriptor_pool = try self.dev.createDescriptorPool(&.{ .max_sets = 1, .pool_size_count = 1, .p_pool_sizes = (&pool_size)[0..1] }, &self.vk_ctx.vkalloc);
        try self.dev.allocateDescriptorSets(&.{ .descriptor_pool = self.descriptor_pool, .descriptor_set_count = 1, .p_set_layouts = (&self.descriptor_set_layout)[0..1] }, (&self.descriptor_set)[0..1]);

        const views: [4]vk.ImageView = .{ color_view, self.accum.view, self.reveal.view, self.volume_weight.view };
        var image_infos: [4]vk.DescriptorImageInfo = undefined;
        for (&image_infos, views) |*info, view| info.* = .{ .sampler = self.sampler, .image_view = view, .image_layout = .shader_read_only_optimal };
        var writes: [4]vk.WriteDescriptorSet = undefined;
        for (&writes, &image_infos, 0..) |*write, *info, binding| write.* = core.imageWriteDescriptorSet(self.descriptor_set, @intCast(binding), info);
        self.dev.updateDescriptorSets(&writes, null);
    }

    /// Day/night light for the volume scatter term. Absorption stays position-independent,
    /// so entry and exit pairs cancel; the sun term enters here.
    pub fn volumeScatterLight(sun_dir: @Vector(3, f32)) f32 {
        const t = std.math.clamp((sun_dir[1] + 0.1) / 0.35, 0.0, 1.0);
        const sun_day = t * t * (3.0 - 2.0 * t);
        const sun_up = @max(sun_dir[1], 0);
        return std.math.lerp(scatter_ambient_min, scatter_ambient_max, sun_day) + sun_up * sun_day;
    }

    /// Inputs for one fullscreen composition into the swapchain image.
    pub const CompositionContext = struct {
        cmd_buffer: vk.CommandBuffer,
        extent: vk.Extent2D,
        output_image: vk.Image,
        output_view: vk.ImageView,
        frame_idx: u32,
        /// Zero while the camera sits inside a transparent volume, so the composite
        /// skips the volume scatter term.
        scatter_enabled: u32,
        /// Day/night light factor for the scatter color. See volumeScatterLight.
        scatter_light: f32,
        swapchain_old_layout: vk.ImageLayout,
        /// Written with the final present layout when non-null.
        swapchain_layout_ptr: ?*vk.ImageLayout,
    };

    /// Draws the fullscreen composition of the opaque color and OIT targets into the swapchain.
    pub fn recordCompositionPass(self: *OitCompositor, ctx: CompositionContext, color_image: vk.Image) void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "recordCompositionPass" });
        defer zone.end();
        const gpu_zone = self.vk_ctx.gpu_profiler.beginZone(ctx.cmd_buffer, ctx.frame_idx, .{ .src = @src(), .name = "oit_composition" });
        defer gpu_zone.end();

        var pre_comp_barriers: [5]vk.ImageMemoryBarrier2 = undefined;
        const read_images: [4]vk.Image = .{ color_image, self.accum.image, self.reveal.image, self.volume_weight.image };
        for (pre_comp_barriers[0..4], read_images) |*barrier, image| {
            barrier.* = core.makeImageBarrier2(image, .color_attachment_optimal, .shader_read_only_optimal, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, .{ .fragment_shader = true }, .{ .shader_read = true }, color_aspect);
        }
        const src_stage, const src_access = switch (ctx.swapchain_old_layout) {
            .undefined => .{ @as(vk.PipelineStageFlags2, .{ .top_of_pipe = true }), @as(vk.AccessFlags2, .{}) },
            .present_src_khr => .{ @as(vk.PipelineStageFlags2, .{ .color_attachment_output = true }), @as(vk.AccessFlags2, .{}) },
            else => .{ @as(vk.PipelineStageFlags2, .{ .all_commands = true }), @as(vk.AccessFlags2, .{ .memory_write = true }) },
        };
        pre_comp_barriers[4] = core.makeImageBarrier2(
            ctx.output_image,
            ctx.swapchain_old_layout,
            .color_attachment_optimal,
            src_stage,
            src_access,
            .{ .color_attachment_output = true },
            .{ .color_attachment_write = true, .color_attachment_read = true },
            color_aspect,
        );
        core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, &pre_comp_barriers);

        const swapchain_attachment = core.renderingAttachmentColor(ctx.output_view, .dont_care, .{ 0.0, 0.0, 0.0, 0.0 });
        self.dev.cmdBeginRendering(ctx.cmd_buffer, &core.renderingInfo(ctx.extent, &.{swapchain_attachment}, null));

        self.dev.cmdBindPipeline(ctx.cmd_buffer, .graphics, self.composition_pipeline);
        core.setDynamicState(self.dev, ctx.cmd_buffer, ctx.extent, .{}, null);

        const push: CompositionPushConstants = .{ .scatter_enabled = ctx.scatter_enabled, .scatter_light = ctx.scatter_light };
        self.dev.cmdPushConstants(ctx.cmd_buffer, self.composition_layout, .{ .fragment = true }, 0, @sizeOf(CompositionPushConstants), &push);

        self.dev.cmdBindDescriptorSets(ctx.cmd_buffer, .graphics, self.composition_layout, 0, (&self.descriptor_set)[0..1], null);
        self.dev.cmdDraw(ctx.cmd_buffer, core.fullscreen_triangle_vertices, 1, 0, 0);

        self.dev.cmdEndRendering(ctx.cmd_buffer);
        core.pipelineBarrier(ctx.cmd_buffer, self.dev, vk.ImageMemoryBarrier2, (&core.makeImageBarrier2(ctx.output_image, .color_attachment_optimal, .present_src_khr, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, .{ .color_attachment_output = true }, .{}, color_aspect))[0..1]);

        if (ctx.swapchain_layout_ptr) |ptr| ptr.* = .present_src_khr;
    }
};

test {
    std.testing.refAllDecls(@This());
}
