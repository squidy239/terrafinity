const std = @import("std");
const vk = @import("vulkan");

const DeviceProxy = vk.DeviceProxy;

const VulkanContext = @import("../../VulkanContext.zig").VulkanContext;
const core = @import("core.zig");

const RenderTarget = core.RenderTarget;

/// Every OIT target and the composite output share the color aspect.
const color_aspect: vk.ImageAspectFlags = .{ .color = true };

/// Weighted-blended order-independent transparency (accumulate / reveal / optical depth and light-weighted depth)
/// render targets, and the barriers around the composition into the swapchain. The composite pipeline itself shares
/// the chunk pipeline layout (`ChunkRenderer.recordComposition`), so it reads the targets through the frame set.
pub const OitCompositor = struct {
    dev: DeviceProxy,
    vk_ctx: *VulkanContext,

    accum: RenderTarget = .{},
    reveal: RenderTarget = .{},
    volume_weight: RenderTarget = .{},

    pub fn init(vk_ctx: *VulkanContext) OitCompositor {
        return .{ .dev = vk_ctx.dev, .vk_ctx = vk_ctx };
    }

    pub fn deinit(self: *OitCompositor) void {
        self.destroyTargets();
    }

    /// The three OIT targets in binding order: accumulate, reveal, volume weight.
    fn oitTargets(self: *OitCompositor) [3]*RenderTarget {
        return .{ &self.accum, &self.reveal, &self.volume_weight };
    }

    fn destroyTargets(self: *OitCompositor) void {
        for (self.oitTargets()) |target| core.destroyRenderTarget(self.vk_ctx, target);
    }

    /// Recreates the OIT targets for the swapchain's extent.
    pub fn recreate(self: *OitCompositor, extent: vk.Extent2D) !void {
        self.destroyTargets();
        const oit_usage: vk.ImageUsageFlags = .{ .color_attachment = true, .sampled = true };
        const oit_formats: [3]vk.Format = .{ .r16g16b16a16_sfloat, .r16g16b16a16_sfloat, .r16g16_sfloat };
        errdefer self.destroyTargets();
        for (self.oitTargets(), oit_formats) |target, format| {
            target.* = try core.createImageWithMemory(self.vk_ctx, extent, format, oit_usage, color_aspect, .{ .@"1" = true });
        }
    }

    /// Makes the OIT targets shader-readable and begins rendering into `output_image`, which the composite overwrites
    /// whole. The opaque color is already shader-readable: the transparent pass, which reflects it, moved it there.
    pub fn beginComposition(self: *OitCompositor, cmd: vk.CommandBuffer, output_image: vk.Image, output_view: vk.ImageView) void {
        var barriers: [4]vk.ImageMemoryBarrier2 = undefined;
        const read_images: [3]vk.Image = .{ self.accum.image, self.reveal.image, self.volume_weight.image };
        for (barriers[0..3], read_images) |*barrier, image| {
            barrier.* = core.makeImageBarrier2(image, .color_attachment_optimal, .shader_read_only_optimal, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, .{ .fragment_shader = true }, .{ .shader_read = true }, color_aspect);
        }
        // The pass overwrites every pixel, so the swapchain image starts from UNDEFINED whatever its last use.
        // The acquire semaphore waits at every stage, so this barrier only has to come after it.
        barriers[3] = core.makeImageBarrier2(
            output_image,
            .undefined,
            .color_attachment_optimal,
            .{ .color_attachment_output = true },
            .{},
            .{ .color_attachment_output = true },
            .{ .color_attachment_write = true, .color_attachment_read = true },
            color_aspect,
        );
        core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, &barriers);

        const swapchain_attachment = core.renderingAttachmentColor(output_view, .dont_care, .{ 0.0, 0.0, 0.0, 0.0 });
        self.dev.cmdBeginRendering(cmd, &core.renderingInfo(self.vk_ctx.swapchain_extent, &.{swapchain_attachment}, null));
    }

    /// Ends the composition and moves `output_image` to the present layout.
    pub fn endComposition(self: *OitCompositor, cmd: vk.CommandBuffer, output_image: vk.Image) void {
        self.dev.cmdEndRendering(cmd);
        core.pipelineBarrier(cmd, self.dev, vk.ImageMemoryBarrier2, (&core.makeImageBarrier2(output_image, .color_attachment_optimal, .present_src_khr, .{ .color_attachment_output = true }, .{ .color_attachment_write = true }, .{ .color_attachment_output = true }, .{}, color_aspect))[0..1]);
    }
};

test {
    std.testing.refAllDecls(@This());
}
