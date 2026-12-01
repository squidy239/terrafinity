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
    grass: GrassOptions = .{},
};

/// Grass blades on blocks whose material grows grass (materials.zon `grass_height`).
pub const GrassOptions = struct {
    enabled: bool = true,
    /// Blocks from the camera within which grass draws: the far end of the last level of detail. Chunks of every
    /// streaming level draw it, on their own larger blocks.
    radius: f32 = 48,
    /// How much grass grows out of each open top or side face of a grass block: the share of the face the blades'
    /// roots cover. It does not depend on the blades' height, and coarser cubes give fewer, thicker blades covering the
    /// same share. Up to 4^subdivisions blades stand apart on a face; more share sub-cells.
    density: f32 = 0.05,
    /// How far, in blocks, the wind leans a blade's tip at most.
    sway: f32 = 0.25,
    /// Blocks from the camera past which blades do not sway.
    sway_radius: f32 = 40,
    /// Blocks from the camera past which every blade of a block leans together, by the wind at the block's center.
    /// It changes only the look: blades read the wind from a per-frame grid either way.
    block_sway_radius: f32 = 24,
    /// The nearest level's grass cube size as subdivisions of a block: cubes are 2^-subdivisions blocks wide, so 0
    /// gives whole blocks, each step up halves them, and each step below 0 doubles them (-1 is 2 blocks). Smaller
    /// cubes cost more per blade.
    subdivisions: i32 = 3,
    /// Levels of detail, like the shadow cascades: each level farther out has one subdivision fewer, down to
    /// `end_subdivisions` (signed like `subdivisions`, and never above it), so there are
    /// `subdivisions - end_subdivisions + 1` levels, at most `max_levels`. The nearest level reaches `lod_near_radius`
    /// blocks, the last `radius`, and `lod_lambda` blends the splits between even (0) and logarithmic (1) spacing.
    end_subdivisions: i32 = 1,
    lod_near_radius: f32 = 12,
    lod_lambda: f32 = 0.5,
    /// The wind is smooth 2D noise over the ground that scrolls across it, read at each blade. These set the size in
    /// blocks of the regions that lean one way, and how fast that pattern travels (noise cells per second).
    direction_size: f32 = 40,
    direction_speed: f32 = 0.05,
    /// The size in blocks of gusts, where the lean strengthens and weakens, and how fast they come and go.
    gust_size: f32 = 12,
    gust_speed: f32 = 0.4,
    /// How much the gusts vary the lean: 0 keeps the full sway everywhere, 1 lets it drop to calm between gusts.
    gust_strength: f32 = 0.7,
    /// Layers of finer detail in the wind, each twice as fine and half as strong as the last.
    wind_octaves: u32 = 2,
    /// How strongly the wind moves the cubes of a blade that lie under water, as a share of the wind in air.
    underwater_wind: f32 = 0.1,
    /// Grows blades out of the open sides of grass blocks too, not only their tops.
    side_grass: bool = true,
    /// How far a side blade's tip sags under gravity, as a share of the blade's length: 0 sticks straight out, 1 hangs
    /// as far down as it is long.
    side_droop: f32 = 0.6,
    /// How long grass blades grow, in blocks. A grass block's materials.zon `grass_height` scales it: the default grass
    /// has 1, and a material with 0.5 grows half as long.
    height: f32 = 0.5,

    /// The finest and coarsest cube sizes the settings allow; `grassParams` caps the subdivisions to them.
    pub const max_subdivisions = 10;
    pub const min_subdivisions = -10;
    /// The most levels of detail: grass.task packs a level into 4 bits.
    pub const max_levels = 16;
    /// The most wind octaves the settings allow; `grassParams` caps the octaves here.
    pub const max_octaves = 6;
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
