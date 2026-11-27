const std = @import("std");
const vk = @import("vulkan");

const Block = @import("world/Block.zig").Block;
const Chunk = @import("world/Chunk.zig");
pub const Vulkan = @import("Renderer/vulkan/VulkanRenderer.zig");
const VulkanContext = @import("VulkanContext.zig").VulkanContext;
const ChunkPos = @import("world/World.zig").ChunkPos;
const SkyConfig = @import("Renderer/vulkan/sky/SkyRenderer.zig").SkyConfig;
pub const Csm = @import("Renderer/vulkan/shadow/Csm.zig");
pub const VoxelObject = @import("Renderer/VoxelObject.zig");

pub const cameraUp = @Vector(3, f64){ 0, 1, 0 };

/// Shared camera math: converts view direction (pitch in [0], yaw in [1]) to a unit front vector.
pub fn cameraFrontFromViewDirection(view_dir: @Vector(2, f32)) @Vector(3, f32) {
    const pitch = std.math.degreesToRadians(view_dir[0]);
    const yaw = std.math.degreesToRadians(view_dir[1]);
    return .{ @sin(yaw) * @cos(pitch), @sin(pitch), @cos(yaw) * @cos(pitch) };
}

pub const Implementation = opaque {};
vtable: *const VTable,
userdata: *Implementation,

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
    draw: *const fn (*Implementation, io: std.Io, frame_ctx: FrameDrawContext, DrawScene, @Vector(3, f64), @Vector(3, f32)) (std.Io.Cancelable || error{DrawFailed})!void,
    recreateSwapchain: *const fn (*Implementation, io: std.Io) anyerror!void,
};

/// May be called on any thread. The encoding and neighbor faces stay valid for the call.
pub fn addChunk(self: *@This(), io: std.Io, chunk_pos: ChunkPos, encoding: Chunk.Encoding, neighbor_faces: *const [6]Chunk.Encoding.Face) (std.Io.Cancelable || error{AddChunkFailed})!void {
    return self.vtable.addChunk(self.userdata, io, chunk_pos, encoding, neighbor_faces);
}

/// May be called on any thread.
pub fn removeChunk(self: *@This(), io: std.Io, chunk_pos: ChunkPos) (std.Io.Cancelable || error{RemoveChunkFailed})!void {
    return self.vtable.removeChunk(self.userdata, io, chunk_pos);
}

/// May be called on any thread. True when any mesh currently exists for the position.
pub fn hasMesh(self: *@This(), io: std.Io, chunk_pos: ChunkPos) bool {
    return self.vtable.hasMesh(self.userdata, io, chunk_pos);
}

/// Draws all loaded chunk meshes and `scene` from `eye` along the unit vector `front`, at the size of the renderer's own targets. Main thread only.
pub fn draw(self: *@This(), io: std.Io, frame_ctx: FrameDrawContext, scene: DrawScene, eye: @Vector(3, f64), front: @Vector(3, f32)) (std.Io.Cancelable || error{DrawFailed})!void {
    return self.vtable.draw(self.userdata, io, frame_ctx, scene, eye, front);
}

/// What one draw shows besides the chunk meshes. It need only stay valid for the duration of `draw`.
pub const DrawScene = struct {
    /// Posed at this frame's time.
    voxel_objects: []const VoxelObject,
    debug_overlay: DebugOverlay,
    /// The camera's column, which tells the renderer what medium the camera sits in.
    camera_column: CameraColumn,
};

/// Blocks a `CameraColumn` holds.
pub const camera_column_len = 64;

/// The blocks of the camera's column, starting one block below the camera's block.
pub const CameraColumn = [camera_column_len]Block;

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

/// Session-only debug views, passed to every draw and never saved.
pub const DebugOverlay = struct {
    /// Paints every meshlet a hashed color in place of its texture, keeping the lighting.
    meshlet_colors: bool = false,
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
    wind: WindOptions = .{},
};

/// The wind over open water. Water surfaces stay flat; these set the waves their shading draws (chunk_renderer
/// water.zig). They run every way, so the wind has no direction.
pub const WindOptions = struct {
    /// Blocks (meters) per second: about 3 gives a calm lake, 7 a fresh breeze, 12 a strong one, and 20 a gale. It
    /// sets how steep the waves are and which wave layers it can raise: a light wind raises only the short ripples,
    /// a strong one the full swell.
    speed: f32 = 7,
    /// The length in blocks of the longest wave layer; each next layer is shorter by a fixed ratio.
    wave_size: f32 = 4,
    /// How steep each finer octave of a layer is next to the last one: low gives smooth rolling waves, high a choppy,
    /// detailed surface.
    choppiness: f32 = 0.6,
    /// Scales how fast the waves travel and the pattern churns; 1 is a deep-water wave's speed for its length.
    wave_speed: f32 = 1,
    /// How far, in blocks, the waves bend and churn as they travel; 0 slides the pattern rigidly.
    turbulence: f32 = 1.5,
};

test {
    std.testing.refAllDecls(@This());
}
