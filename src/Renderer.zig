const std = @import("std");
const vk = @import("vulkan");

const Chunk = @import("world/Chunk.zig");
pub const Vulkan = @import("Renderer/vulkan/VulkanRenderer.zig");
const VulkanContext = @import("VulkanContext.zig").VulkanContext;
const ChunkPos = @import("world/World.zig").ChunkPos;
const SkyConfig = @import("Renderer/vulkan/sky/SkyRenderer.zig").SkyConfig;
pub const Csm = @import("Renderer/vulkan/shadow/Csm.zig");
pub const VoxelObject = @import("Renderer/VoxelObject.zig");

pub const cameraUp = @Vector(3, f64){ 0, 1, 0 };

/// Shared camera math: converts view direction (pitch in [0], yaw in [1]) to a unit front vector.
pub fn cameraFrontFromViewDirection(view_dir: @Vector(3, f32)) @Vector(3, f32) {
    return @Vector(3, f32){
        @sin(std.math.degreesToRadians(view_dir[1])) * @cos(std.math.degreesToRadians(view_dir[0])),
        @sin(std.math.degreesToRadians(view_dir[0])),
        @cos(std.math.degreesToRadians(view_dir[1])) * @cos(std.math.degreesToRadians(view_dir[0])),
    };
}

pub const Implementation = opaque {};
vtable: *const VTable,
userdata: *Implementation,

pub const DrawTarget = struct {
    width: u32,
    height: u32,
};

pub const FrameDrawContext = struct {
    frame_index: u32,
    cmd_buffer: vk.CommandBuffer,
    output_image: vk.Image,
    output_view: vk.ImageView,
    swapchain_image_layout: *vk.ImageLayout,
};

pub const VTable = struct {
    /// Adds or replaces a chunk mesh, meshing the given chunk encoding against the provided neighbor faces.
    /// May be called from any thread. The encoding and neighbor faces must remain valid for the duration of the call.
    addChunk: *const fn (*Implementation, std.Io, ChunkPos, Chunk.Encoding, *const [6]Chunk.Encoding.Face) (std.Io.Cancelable || error{AddChunkFailed})!void,
    /// Removes the chunk mesh for the given position.
    /// May be called from any thread.
    removeChunk: *const fn (*Implementation, std.Io, ChunkPos) (std.Io.Cancelable || error{RemoveChunkFailed})!void,
    /// Returns true when any mesh currently exists for the given position.
    /// May be called from any thread.
    hasMesh: *const fn (*Implementation, std.Io, ChunkPos) bool,
    /// Sets the voxelized objects the next draw shows. Only call on the main thread.
    setVoxelObjects: *const fn (*Implementation, []const VoxelObject) anyerror!void,
    draw: *const fn (*Implementation, io: std.Io, target: DrawTarget, frame_ctx: FrameDrawContext, @Vector(3, f64), @Vector(3, f32)) (std.Io.Cancelable || error{DrawFailed})!void,
    recreateSwapchain: *const fn (*Implementation, io: std.Io) anyerror!void,
};

/// Adds a chunk mesh to the renderer, this function may be called on any thread.
/// The chunk encoding and neighbor faces must remain valid for the duration of the call.
pub fn addChunk(self: *@This(), io: std.Io, chunk_pos: ChunkPos, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) (std.Io.Cancelable || error{AddChunkFailed})!void {
    return self.vtable.addChunk(self.userdata, io, chunk_pos, encoding, neighbor_faces);
}

/// Removes the chunk mesh for the given position, this function may be called on any thread.
pub fn removeChunk(self: *@This(), io: std.Io, chunk_pos: ChunkPos) (std.Io.Cancelable || error{RemoveChunkFailed})!void {
    return self.vtable.removeChunk(self.userdata, io, chunk_pos);
}

/// Returns true when any mesh currently exists for the given position.
pub fn hasMesh(self: *@This(), io: std.Io, chunk_pos: ChunkPos) bool {
    return self.vtable.hasMesh(self.userdata, io, chunk_pos);
}

/// Sets the voxelized objects the next draw shows, copying them. The renderer's buffers grow to fit, which frees
/// buffers only submitted frames used, so call it on the main thread before `draw`, never while a frame is recorded.
pub fn setVoxelObjects(self: *@This(), objects: []const VoxelObject) anyerror!void {
    try self.vtable.setVoxelObjects(self.userdata, objects);
}

/// Draws all loaded chunk meshes to the screen from `viewpos`, looking along the unit
/// vector `view_front`. Only call on the main thread.
pub fn draw(self: *@This(), io: std.Io, target: DrawTarget, frame_ctx: FrameDrawContext, viewpos: @Vector(3, f64), view_front: @Vector(3, f32)) (std.Io.Cancelable || error{DrawFailed})!void {
    return self.vtable.draw(self.userdata, io, target, frame_ctx, viewpos, view_front);
}

/// Notifies the renderer that the swapchain size or configuration changed and resources must be recreated.
pub fn recreateSwapchain(self: *@This(), io: std.Io) !void {
    return self.vtable.recreateSwapchain(self.userdata, io);
}

pub const AntiAliasing = enum {
    none,
    msaa2x,
    msaa4x,
    msaa8x,
};

pub const RenderOptions = struct {
    fov: f32 = 90.0,
    day_length_sec: f32 = 60 * 5,
    present_mode: VulkanContext.PresentMode = .mailbox,
    selected_pack: []const u8 = "default",
    inside_transparent: bool = false,
    occlusion_culling: bool = true,
    sky: SkyConfig = .default(),
    shadow: Csm.ShadowConfig = .{},
    screenshot_resolution: VulkanContext.ScreenshotResolution = .native,
    anti_aliasing: AntiAliasing = .msaa4x,
};
