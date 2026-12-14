const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;

const dvui = @import("dvui");
const tracy = @import("tracy");
const wio = @import("wio");
const zlg = @import("zlg");

const Entity = @import("entity/Entity.zig");
const EntityRegistry = @import("entity/EntityRegistry.zig");
const EntityTypes = @import("entity/EntityTypes.zig");
const Item = @import("entity/Item.zig");
const Physics = @import("entity/Physics.zig");
const Key = @import("Key.zig");
const ChunkStreamer = @import("ChunkStreamer.zig");
const utils = @import("libs/utils.zig");
const BackgroundTask = @import("libs/background_task.zig").BackgroundTask;
pub const Renderer = @import("Renderer.zig");
const VulkanContext = @import("VulkanContext.zig").VulkanContext;
const Chunk = @import("world/Chunk.zig");
const FluidSim = @import("world/FluidSim.zig");
const generator_loader = @import("world/generator_loader.zig");
const generator_api = @import("world/generators/generator_api.zig");
const World = @import("world/World.zig");
const WorldSpawn = @import("WorldSpawn.zig");

const Game = @This();

const Vec3d = @Vector(3, f64);
const Vec3f = @Vector(3, f32);

allocator: std.mem.Allocator,
/// Path to this world's directory, retained so the world can be recreated in place.
world_path: []const u8,
world: World,
/// Holds the reference that keeps the player entity resident in the cache.
player_entity: *Entity,
vulkan_renderer: Renderer.Vulkan,
generator: generator_loader.GeneratorInstance,
world_storage: World.WorldStorage,
spawn: WorldSpawn,
/// Only `streamPass` touches its cells, so they stay plain values. The frame thread and tasks share only `completions`.
streamer: ChunkStreamer = .{},

entity_registry: EntityRegistry,

/// The player's block, published by the frame thread. Tasks read it through `player_block_mutex`.
player_block: World.BlockPos = @splat(0),
player_block_mutex: std.Io.Mutex = .init,

last_stream: std.Io.Timestamp = .zero,
stream_task: BackgroundTask(streamPass) = .{},

last_save: std.Io.Timestamp = .zero,
save_task: BackgroundTask(saveFuture) = .{},

/// Moves flowing fluid. The edit callback fills its active list; `fluid_task` runs one update at a time.
fluid_sim: FluidSim = .{},
last_fluid_update: std.Io.Timestamp = .zero,
fluid_task: BackgroundTask(fluidUpdate) = .{},

/// Background entity-drain task. The frame starts another pass only when the previous one finished, so passes never overlap.
drain_task: BackgroundTask(updateEntities) = .{},

/// Set while an item use runs. A held use action fires every frame, so a frame skips
/// its use until the previous one finishes instead of piling up edits.
item_use_is_running: std.atomic.Value(bool) = .init(false),

/// Frame-thread scratch for `poseVoxelObjects`, kept so a frame does not allocate.
voxel_object_scratch: std.ArrayList(Renderer.VoxelObject) = .empty,

group: std.Io.Group = .init,
/// The next frame handles this error and closes the game.
deferred_error: std.atomic.Value(@Int(.unsigned, @bitSizeOf(anyerror))) = .init(@intFromError(error.NoError)),

options: *Options,
options_lock: *std.Io.RwLock,

last_frame: std.Io.Timestamp,
/// The thread that runs `frame`. Group tasks otherwise lower their thread's priority.
frame_thread: std.Thread.Id,

debug_menu: struct {
    fps: f32 = 0,
    meshes: std.atomic.Value(u64) = .init(0),
    /// Chunks waiting for a fluid update (`FluidSim.queuedChunks`), sampled each frame on the frame thread.
    fluid_chunks: usize = 0,
} = .{},
/// Session-only, never saved. Frame-thread only.
debug_overlay: Renderer.DebugOverlay = .{},

pub const Options = struct {
    mouse_sensitivity: f32 = 0.5,
    scroll_sensitivity: f32 = 0.29,

    lowest_level: i32 = 0,
    highest_level: i32 = 12,

    render_distance_x: u32 = 12,
    render_distance_y: u32 = 12,

    lod_overlap: i32 = 0,

    mesh_unload_frequency_ms: u64 = 500,
    save_frequency_ms: u64 = 5000,
    /// Fluid updates per second (`FluidSim`). Zero pauses flowing water.
    water_update_hz: u64 = 32,
    /// The most levels of water one block moves into each direct neighbor per update (`FluidSim`): how far water
    /// levels out and falls. The maximum, a whole block, moves water as fast as it can.
    water_max_levels_moved: u32 = World.Block.max_fluid_level,
    /// Refills a water block whose two sides stand exactly one level higher, without draining them (`FluidSim.Rules`).
    infinite_fluid: bool = false,

    terrain_height_cache_bytes: u64 = 268435456,
    chunk_cache_bytes: u64 = 1073741824,
    grid_cache_bytes: u64 = 1073741824,
    entity_cache_bytes: u64 = 67108864,

    sphere_size: u32 = 128,
    sphere_block: World.Block = .snow,

    save_mode: World.WorldStorage.SaveMode = .only_modified,

    /// Player body extent in blocks. Width spans X and Z. Height spans Y.
    player_width: f32 = 1.0,
    player_height: f32 = 2.0,
    /// Rise the body walks over automatically when a block stops a horizontal move.
    step_height: f32 = 4.0,
    /// Rate the body climbs a step, in blocks per second.
    step_climb_speed: f32 = 40.0,
    /// Peak jump height in blocks. The body converts it to a start speed against gravity.
    jump_height: f32 = 8.0,
    /// Ground movement speed in blocks per second.
    move_speed: f32 = 10.0,
    /// Sprint multiple of `move_speed`. The body clamps it to at least 1, so the key never slows the player.
    sprint_multiplier: f32 = 2.0,
    /// Every entity's resolution and each model's paint.
    entity_style: EntityTypes.Appearance.Style = .{},
    /// Edge length in blocks of newly spawned rolling cubes, for their body, rolls, and look.
    voxel_cube_scale: f32 = 5,
    render_options: Renderer.RenderOptions = .{},

    /// The range of `water_max_levels_moved` that the config clamp and the settings field share.
    pub const water_levels_moved_range = .{ .min = 1, .max = World.Block.max_fluid_level };

    pub const structui_options: dvui.struct_ui.StructOptions(@This()) = .initWithDefaults(.{
        .highest_level = .{ .number = .{ .display = .read_write, .min = 1, .max = 24, .widget_type = .slider } },
        .lowest_level = .{ .number = .{ .display = .none } },
        .render_distance_x = .{ .number = .{ .min = 6, .max = 32, .widget_type = .slider } },
        .mouse_sensitivity = .{ .number = .{ .min = 0, .max = 5, .widget_type = .slider } },
        .render_distance_y = .{ .number = .{ .min = 6, .max = 32, .widget_type = .slider } },
    }, null);

    fn playerTuning(self: Options) EntityTypes.Player.Tuning {
        return .{
            .width = self.player_width,
            .height = self.player_height,
            .step_height = self.step_height,
            .step_climb_speed = self.step_climb_speed,
            .jump_height = self.jump_height,
            .walk_speed = self.move_speed,
            .sprint_multiplier = self.sprint_multiplier,
        };
    }

    /// The settings for a world whose cells are at `standard_level`: it is the finest regular level, so the window
    /// reaches at least down to it and up from it.
    fn streamSettings(self: Options, standard_level: i32) ChunkStreamer.Settings {
        return .{
            .standard_level = standard_level,
            .lowest_level = @min(self.lowest_level, standard_level),
            .highest_level = @max(self.highest_level, standard_level),
            .render_distance = .{ self.render_distance_x, self.render_distance_y },
            .lod_overlap = self.lod_overlap,
        };
    }
};

/// Sizes of the player's grids in slots.
pub const GridSizes = struct {
    hotbar_width: u32 = 9,
    hotbar_height: u32 = 1,
    inventory_width: u32 = 9,
    inventory_height: u32 = 3,

    /// Wider hotbars would have columns no number key selects.
    pub const hotbar_width_range = .{ .min = 1, .max = Key.hotbar_slot_count };
    pub const inventory_width_range = .{ .min = 1, .max = 16 };
    pub const height_range = .{ .min = 1, .max = 8 };

    /// Clamps every size into the range the settings page allows.
    pub fn normalized(self: GridSizes) GridSizes {
        return .{
            .hotbar_width = std.math.clamp(self.hotbar_width, hotbar_width_range.min, hotbar_width_range.max),
            .hotbar_height = std.math.clamp(self.hotbar_height, height_range.min, height_range.max),
            .inventory_width = std.math.clamp(self.inventory_width, inventory_width_range.min, inventory_width_range.max),
            .inventory_height = std.math.clamp(self.inventory_height, height_range.min, height_range.max),
        };
    }

    /// One grid's width and rows.
    fn of(self: GridSizes, grid: EntityTypes.Player.Grid) [2]u32 {
        return switch (grid) {
            .hotbar => .{ self.hotbar_width, self.hotbar_height },
            .main => .{ self.inventory_width, self.inventory_height },
        };
    }
};

pub const WorldOptions = struct {
    pub const default: @This() = .{ .generator_name = "Terrain", .world_config = .{}, .spawn = .{} };
    /// Name of the generator shared library this world uses.
    generator_name: []const u8,
    world_config: World.WorldConfig,
    spawn: WorldSpawn,

    /// The options' slices live in `arena`.
    pub fn fromWorldFolder(folder: []const u8, io: std.Io, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator) !WorldOptions {
        var world_folder = try std.Io.Dir.cwd().createDirPathOpen(io, folder, .{});
        defer world_folder.close(io);

        try world_folder.setTimestamps(io, ".", .{ .access_timestamp = .now });

        const world_config_file = try world_folder.openFile(io, "config/World.zon", .{ .lock = .shared });
        defer world_config_file.close(io);

        const selection = try loadOptionalZon(GeneratorSelection, io, world_folder, "config/generator.zon", gpa, arena);
        return .{
            .generator_name = selection.generator,
            .world_config = try utils.loadZon(World.WorldConfig, io, world_config_file, gpa, arena),
            .spawn = try loadOptionalZon(WorldSpawn, io, world_folder, WorldSpawn.file, gpa, arena),
        };
    }

    /// Loads `sub_path`, or returns the type's defaults when the file does not exist.
    fn loadOptionalZon(comptime T: type, io: std.Io, dir: std.Io.Dir, sub_path: []const u8, gpa: std.mem.Allocator, arena: *std.heap.ArenaAllocator) !T {
        const file = dir.openFile(io, sub_path, .{ .lock = .shared }) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer file.close(io);
        return utils.loadZon(T, io, file, gpa, arena);
    }

    /// Writes the world options into the config directory of the given folder, creating missing files.
    pub fn save(self: WorldOptions, io: std.Io, folder: []const u8) !void {
        var world_folder = try std.Io.Dir.cwd().openDir(io, folder, .{});
        defer world_folder.close(io);

        world_folder.createDirPath(io, "config") catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };

        try utils.saveZon(io, world_folder, "config/World.zon", self.world_config);
        try utils.saveZon(io, world_folder, "config/generator.zon", GeneratorSelection{ .generator = self.generator_name });
        try utils.saveZon(io, world_folder, WorldSpawn.file, self.spawn);
    }
};

const GeneratorSelection = struct { generator: []const u8 = "Terrain" };

pub fn init(
    game: *@This(),
    io: std.Io,
    allocator: std.mem.Allocator,
    game_options: *Options,
    game_options_lock: *std.Io.RwLock,
    folder: []const u8,
    vk_ctx: *VulkanContext,
    generators: *generator_loader.Registry,
) !void {
    game.* = .{
        .frame_thread = std.Thread.getCurrentId(),
        .last_frame = .now(io, .awake),
        .options = game_options,
        .world_path = try allocator.dupe(u8, folder),
        .options_lock = game_options_lock,
        .allocator = allocator,
        .vulkan_renderer = undefined,
        .generator = undefined,
        .world_storage = undefined,
        .spawn = undefined,
        .world = undefined,
        .player_entity = undefined,
        .entity_registry = undefined,
    };

    errdefer allocator.free(game.world_path);
    try Renderer.Vulkan.init(&game.vulkan_renderer, io, allocator, vk_ctx, &game.options.render_options, game.options_lock);
    errdefer game.vulkan_renderer.deinit(io);

    // Nothing the world options load outlives init: the spawn config holds no slices.
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();

    const world_options = WorldOptions.fromWorldFolder(folder, io, allocator, &arena) catch |err| switch (err) {
        error.FileNotFound => WorldOptions.default,
        else => return err,
    };
    try world_options.save(io, folder);

    const generator_plugin = generators.findByName(world_options.generator_name) orelse
        return error.GeneratorNotFound;

    const config_dir = try std.Io.Dir.path.join(allocator, &.{ folder, "config" });
    errdefer allocator.free(config_dir);

    const generator_config = try generator_plugin.loadConfig(allocator, io, config_dir);
    errdefer generator_api.free(allocator, generator_config);

    generator_plugin.api.config_set_seeds(&io, generator_config);

    const create_opts: generator_api.CreateOptions = .{ .allocator = allocator, .io = io, .max_cache_bytes = game.options.terrain_height_cache_bytes };
    const generator_instance = generator_plugin.api.create(&create_opts, generator_config) orelse return error.OutOfMemory;
    const generator_source = generator_plugin.api.get_source(generator_instance).*;

    var source_deinited = false;
    errdefer if (!source_deinited) if (generator_source.deinit) |de| de(generator_source, io, allocator, undefined);

    game.generator = .{
        .generator = generator_plugin,
        .instance = generator_instance,
        .config = generator_config,
        .allocator = allocator,
        .source = generator_source,
        .config_dir = config_dir,
    };
    try game.generator.saveConfig(io);

    const storage_path = try std.Io.Dir.path.joinZ(game.allocator, &.{ folder, "storage" });
    {
        defer game.allocator.free(storage_path);
        game.world_storage = try .init(storage_path, game.allocator, &game.options.save_mode, game_options_lock);
    }

    const options = game.snapshotOptions(io);
    const chunk_cache_capacity = cacheCapacity(World.ChunkValue, @TypeOf(game.world.chunks).value_count_min, options.chunk_cache_bytes, "chunk");
    const chunk_grid_capacity = cacheCapacity(World.GridValue, @TypeOf(game.world.grids).value_count_min, options.grid_cache_bytes, "grid");
    const entity_cache_capacity = cacheCapacity(EntityRegistry.Entity, @TypeOf(game.entity_registry.map).value_count_min, options.entity_cache_bytes, "entity");

    // A hand-edited file may name a level the settings page does not allow.
    var world_config = world_options.world_config;
    world_config.standard_level = std.math.clamp(world_config.standard_level, World.WorldConfig.standard_level_range.min, World.WorldConfig.standard_level_range.max);
    game.fluid_sim.level = world_config.standard_level;
    game.world = .{
        .chunks = try .init(allocator, chunk_cache_capacity),
        .grids = try .init(allocator, chunk_grid_capacity),
        .config = world_config,
        .chunk_sources = .{ null, null, game.world_storage.getSource(), game.generator.source },
        .edit_callback = .{
            .function = editorCallback,
            .context = @ptrCast(game),
            .on_neighbor_face_change = true,
        },
    };
    errdefer game.world.deinit(io, allocator);
    source_deinited = true;

    game.entity_registry = try .init(game.allocator, entity_cache_capacity);
    errdefer game.entity_registry.deinit(io, game.allocator, &game.world);

    game.spawn = world_options.spawn;
    const spawn_pos = try game.spawn.resolve(.{
        .io = io,
        .allocator = allocator,
        .world = &game.world,
        .generator = game.generator,
        .player_width = game.options.player_width,
        .player_height = game.options.player_height,
    }, game.world_path);
    try game.spawnPlayer(io, allocator, spawn_pos);
}

/// Converts a byte budget into a power-of-two cache capacity of at least `min` values.
fn cacheCapacity(comptime V: type, min: u64, bytes: u64, name: []const u8) u64 {
    const capacity = @max(std.math.floorPowerOfTwo(u64, @max(1, bytes / @sizeOf(V))), min);
    std.log.info("Creating {s} cache with size {d} ({d} bytes)", .{ name, capacity, capacity * @sizeOf(V) });
    return capacity;
}

/// Forgets the found spawn so the next world load searches again, and persists that.
pub fn resetSpawn(self: *@This(), io: std.Io) !void {
    try self.spawn.reset(io, self.world_path);
}

pub fn gridSizes(self: *const @This()) GridSizes {
    const inventories = &self.player().inventories;
    const hotbar = inventories.getPtrConst(.hotbar);
    const main = inventories.getPtrConst(.main);
    return .{ .hotbar_width = hotbar.width, .hotbar_height = hotbar.height(), .inventory_width = main.width, .inventory_height = main.height() };
}

/// Resizes the player's grids to `sizes`, deleting the items that no longer fit.
pub fn setGridSizes(self: *@This(), sizes: GridSizes) !void {
    const normalized = sizes.normalized();
    for (std.enums.values(EntityTypes.Player.Grid)) |grid| {
        const width, const rows = normalized.of(grid);
        try self.player().resizeGrid(self.allocator, grid, width, rows);
    }
}

fn stopBackgroundWork(self: *@This(), io: std.Io) void {
    self.save_task.cancel(io);
    self.fluid_task.cancel(io);
    self.stream_task.cancel(io);
    self.drain_task.cancel(io);
    self.group.cancel(io);
    self.group.await(io) catch {};
}

pub fn deinit(self: *@This(), io: std.Io) void {
    self.stopBackgroundWork(io);

    self.vulkan_renderer.deinit(io);
    self.player_entity.release();
    self.entity_registry.deinit(io, self.allocator, &self.world);
    self.world.deinit(io, self.allocator);
    self.generator.deinit();
    self.streamer.deinit(self.allocator);
    self.fluid_sim.deinit(self.allocator);
    self.voxel_object_scratch.deinit(self.allocator);
    self.allocator.free(self.world_path);
    self.* = undefined;
}

/// Discards chunks and reopens the world with the current generator configuration,
/// respawning because the old spawn may now be ocean. The caller waits for the GPU
/// first because the renderer is fully recreated.
pub fn recreateWorld(
    self: *@This(),
    io: std.Io,
    allocator: std.mem.Allocator,
    vk_ctx: *VulkanContext,
    generators: *generator_loader.Registry,
) !void {
    const game_options = self.options;
    const options_lock = self.options_lock;
    const view_direction = self.player().view_direction;
    const facing_yaw = self.player().facing_yaw;
    const world_path = allocator.dupe(u8, self.world_path) catch return error.RecreatePathAllocationFailed;
    defer allocator.free(world_path);

    self.generator.generator.api.config_set_seeds(&io, self.generator.config);
    self.generator.saveConfig(io) catch return error.RecreateConfigSaveFailed;
    self.resetSpawn(io) catch return error.RecreateConfigSaveFailed;

    self.stopBackgroundWork(io);
    // clear() needs a full save first, or it destroys a skipped shard unsaved.
    self.world.saveAll(io) catch return error.RecreateChunkSaveFailed;
    self.world_storage.clear() catch return error.RecreateStorageClearFailed;

    self.deinit(io);
    try self.init(io, allocator, game_options, options_lock, world_path, vk_ctx, generators);

    self.player().view_direction = view_direction;
    self.player().facing_yaw = facing_yaw;
}

/// Runs one frame: actions, background tasks, the posed scene, and the draw. `actions` is null while a menu takes input.
pub fn frame(self: *@This(), io: std.Io, allocator: std.mem.Allocator, frame_ctx: Renderer.FrameDrawContext, actions: ?*const Key.ActionSet) !void {
    const frame_zone: tracy.Zone = .begin(.{ .src = @src(), .name = "frame" });
    defer frame_zone.end();
    const now: std.Io.Timestamp = .now(io, .awake);
    const frame_ns = @max(self.last_frame.durationTo(now).nanoseconds, 1);
    self.last_frame = now;
    const current_fps: f32 = std.time.ns_per_s / @as(f32, @floatFromInt(frame_ns));
    self.debug_menu.fps = std.math.lerp(self.debug_menu.fps, current_fps, 0.01);

    // Apply any tuning edits before the body integrates this frame.
    const options = self.snapshotOptions(io);
    const avatar = self.player();
    avatar.applyTuning(options.playerTuning());
    if (actions) |held| {
        try self.handleButtonActions(io, held, options, @intCast(frame_ns));
    } else {
        // No movement step replaced the velocity this frame, so zero the stale drift.
        const body = &avatar.body;
        body.velocity = if (avatar.game_mode == .Survival) .{ 0, body.velocity[1], 0 } else @splat(0);
    }

    const asyncs: tracy.Zone = .begin(.{ .src = @src(), .name = "asyncs" });

    try self.startSave(io, options.save_frequency_ms);
    try self.startFluidUpdate(io, allocator, &options);
    try self.startStreamPass(io, allocator);
    // At most one drain runs. A slow drain skips frames instead of overlapping.
    if (!self.drain_task.is_running.load(.seq_cst))
        try self.drain_task.start(io, .{ self, io, allocator });
    // The frame updates the player synchronously so the camera never waits on the
    // background drain. Cancellation is teardown, not a fault.
    self.entity_registry.updateNow(io, allocator, &self.world, self.player_entity, EntityRegistry.nowNs(io)) catch |err| if (err != error.Canceled) return err;
    self.publishPlayerBlock(io);
    asyncs.end();

    const view = try self.camera(io, options.entity_style);
    const scene: Renderer.DrawScene = .{
        .voxel_objects = try self.poseVoxelObjects(io, options.entity_style),
        .debug_overlay = self.debug_overlay,
        .camera_column = try self.cameraColumn(io, allocator, view.eye),
        .standard_level = self.world.standardLevel(),
    };
    try self.vulkan_renderer.interface.draw(io, frame_ctx, scene, view.eye, view.front);

    try self.handleErrors();
}

/// How often a pass runs without finished tasks, which bounds how late streaming notices the player moving.
const stream_poll_ms = 16;

/// A pass is short-lived, so it takes a chunk-load worker only briefly.
fn startStreamPass(self: *@This(), io: std.Io, allocator: std.mem.Allocator) !void {
    if (self.stream_task.is_running.load(.seq_cst)) return;
    const now: std.Io.Timestamp = .now(io, .awake);
    const due = self.last_stream.durationTo(now).toMilliseconds() >= stream_poll_ms;
    if (!due and !self.streamer.completions.pending.load(.acquire)) return;
    self.last_stream = now;
    try self.stream_task.start(io, .{ self, io, allocator });
}

/// The only caller of `streamer.pass`. `stream_task.is_running` keeps passes from overlapping.
fn streamPass(self: *@This(), io: std.Io, allocator: std.mem.Allocator) Io.Cancelable!void {
    const unload_interval_ms = self.snapshotOptions(io).mesh_unload_frequency_ms;
    // A canceled pass would drop the completions it took, stranding their loads.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const host: StreamHost = .{ .game = self, .allocator = allocator };
    self.streamer.pass(io, self.allocator, self.snapshotView(io), .now(io, .awake), unload_interval_ms, host) catch |err| return self.deferError(err);
    self.debug_menu.meshes.store(self.streamer.meshCount(), .unordered);
}

const StreamHost = struct {
    game: *Game,
    allocator: std.mem.Allocator,

    pub fn dispatch(host: StreamHost, io: std.Io, request: ChunkStreamer.Request) void {
        host.game.groupAsync(io, streamChunk, .{ host.game, io, host.allocator, request });
    }

    pub fn removeMesh(host: StreamHost, io: std.Io, pos: World.ChunkPos) !void {
        return host.game.vulkan_renderer.interface.removeChunk(io, pos);
    }

    /// A chunk back in the keep set without a load: the fluid it held stopped while it was out of the set, so it
    /// restarts as if freshly loaded. An evicted chunk restarts when it loads again.
    pub fn keepAgain(host: StreamHost, io: std.Io, pos: World.ChunkPos) !void {
        const chunk = try host.game.world.fetchChunk(io, pos) orelse return;
        defer chunk.release();
        try host.game.markLoadedFluid(io, host.allocator, pos, chunk);
    }
};

fn startSave(self: *@This(), io: std.Io, frequency_ms: u64) !void {
    if (self.save_task.is_running.load(.seq_cst)) return;
    const now: std.Io.Timestamp = .now(io, .awake);
    if (self.last_save.durationTo(now).toMilliseconds() <= frequency_ms) return;
    self.last_save = now;
    try self.save_task.start(io, .{ self, io });
}

fn saveFuture(self: *@This(), io: std.Io) !void {
    try self.world.trySaveAll(io);
}

/// Starts a fluid update at most `water_update_hz` times a second, when chunks wait for it. The game has no fixed tick,
/// so this rate is the fluid's.
fn startFluidUpdate(self: *@This(), io: std.Io, allocator: std.mem.Allocator, options: *const Options) !void {
    self.debug_menu.fluid_chunks = self.fluid_sim.queuedChunks(io);
    if (options.water_update_hz == 0 or self.fluid_task.is_running.load(.seq_cst)) return;
    const now: std.Io.Timestamp = .now(io, .awake);
    const elapsed_ns: u64 = @intCast(@max(self.last_fluid_update.durationTo(now).nanoseconds, 0));
    if (elapsed_ns * options.water_update_hz < std.time.ns_per_s) return;
    if (self.debug_menu.fluid_chunks == 0) return;
    self.last_fluid_update = now;
    try self.fluid_task.start(io, .{ self, io, allocator, .{ .max_levels_moved = options.water_max_levels_moved, .infinite = options.infinite_fluid } });
}

/// The only caller of `fluid_sim.update`. `fluid_task.is_running` keeps updates from overlapping.
fn fluidUpdate(self: *@This(), io: std.Io, allocator: std.mem.Allocator, rules: FluidSim.Rules) Io.Cancelable!void {
    self.fluid_sim.update(io, allocator, &self.world, self.snapshotView(io), rules) catch |err| return self.deferError(err);
}

/// Background entity-drain body: runs every due timer once.
fn updateEntities(self: *@This(), io: std.Io, allocator: std.mem.Allocator) !void {
    const zone = tracy.Zone.begin(.{ .src = @src() });
    defer zone.end();

    // Cancellation is teardown, not a fault. Every other update error is fatal.
    self.entity_registry.drain(io, allocator, &self.world, EntityRegistry.nowNs(io)) catch |err| if (err != error.Canceled) return err;
}

fn handleErrors(self: *@This()) !void {
    const err = @errorFromInt(self.deferred_error.swap(@intFromError(error.NoError), .seq_cst));
    std.debug.assert(err != error.Canceled);
    if (err != error.NoError) return err;
}

fn groupAsync(self: *Game, io: std.Io, function: anytype, args: anytype) void {
    self.group.async(io, GroupTask(function, @TypeOf(args)).run, .{ self, args });
}

/// Like `groupAsync`, but a full pool spawns a thread instead of running the task inline,
/// so a long task started by the frame never stalls it.
fn groupConcurrent(self: *Game, io: std.Io, function: anytype, args: anytype) void {
    const run = GroupTask(function, @TypeOf(args)).run;
    self.group.concurrent(io, run, .{ self, args }) catch self.group.async(io, run, .{ self, args });
}

fn GroupTask(comptime function: anytype, comptime Args: type) type {
    return struct {
        fn run(game: *Game, fn_args: Args) Io.Cancelable!void {
            if (std.Thread.getCurrentId() != game.frame_thread) lowerWorkerPriority();
            @call(.always_inline, function, fn_args) catch |err| return game.deferError(err);
        }
    };
}

const worker_nice = 10;

/// Lowers the calling worker thread's priority once: at equal priority a saturated chunk-load pool deschedules the
/// frame thread for milliseconds at a time, while workers still use every idle core. Linux only.
fn lowerWorkerPriority() void {
    if (builtin.os.tag != .linux) return;
    const thread = struct {
        threadlocal var lowered = false;
    };
    if (thread.lowered) return;
    thread.lowered = true;
    // With PRIO_PROCESS, `who = 0` names the calling thread, not the whole process. Failure only keeps the default priority.
    const prio_process = 0;
    _ = std.os.linux.syscall3(.setpriority, prio_process, 0, worker_nice);
}

/// Hands a background task's error to the next frame. Cancellation passes through.
fn deferError(self: *Game, err: anyerror) Io.Cancelable!void {
    if (err == error.Canceled) return error.Canceled;
    const existing_error = self.deferred_error.cmpxchgStrong(@intFromError(error.NoError), @intFromError(err), .seq_cst, .seq_cst);
    if (existing_error) |er| std.log.err("{s}", .{@errorName(@errorFromInt(er))});
}

pub fn handleMouseMotion(self: *@This(), io: std.Io, mouse_motion: wio.Position, orbit_only: bool) void {
    const avatar = self.player();
    // Fully zoomed in there is no orbit: a right-drag leaves the first-person camera alone.
    if (orbit_only and avatar.firstPerson()) return;
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "handleMouseMotion" });
    defer z.end();
    const view_dir_diff = @Vector(2, f32){ mouse_motion.y, mouse_motion.x } * @as(@Vector(2, f32), @splat(self.snapshotOptions(io).mouse_sensitivity));

    const view_direction = &avatar.view_direction;
    view_direction.* -= view_dir_diff;
    view_direction[0] = std.math.clamp(view_direction[0], -max_pitch_degrees, max_pitch_degrees);
    // Unbounded yaw loses f32 precision after many turns.
    view_direction[1] = @mod(view_direction[1], 360);
    // A right-drag orbits the camera alone. A plain mouse move also turns the player, unless `walk` faces it at the move.
    if (!orbit_only) avatar.facing_yaw = view_direction[1];
}

/// Short of vertical, so the camera's right axis (front × world up) never vanishes or flips sign.
const max_pitch_degrees: f32 = 89.9;

/// With `change_speed` held, scrolling changes the fly speed. Otherwise it zooms the camera, fully in for first person.
pub fn handleScroll(self: *@This(), io: std.Io, scroll: f32, change_speed: bool) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "handleScroll" });
    defer z.end();
    const steps = scroll * self.snapshotOptions(io).scroll_sensitivity;
    const avatar = self.player();
    if (change_speed) {
        if (avatar.game_mode != .Survival) avatar.changeFlySpeed(-steps);
        return;
    }
    avatar.zoomCamera(steps);
}

fn handleButtonActions(self: *Game, io: std.Io, actions: *const Key.ActionSet, options: Options, elapsed_ns: u64) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "handleButtonActions" });
    defer z.end();
    const avatar = self.player();
    switch (avatar.game_mode) {
        .Creative, .Spectator => avatar.fly(wishDirection(self.cameraFront(), actions)),
        .Survival => try avatar.walk(io, self.allocator, &self.world, .{
            .wish = wishDirectionHorizontal(avatar.view_direction, actions),
            .sprint = actions.contains(.sprint),
            .jump = actions.contains(.up),
            .elapsed_ns = elapsed_ns,
            .tuning = options.playerTuning(),
        }),
    }
    avatar.navigateHotbar(actions);
    if (actions.contains(.toggle_meshlet_colors)) self.debug_overlay.meshlet_colors = !self.debug_overlay.meshlet_colors;
    if (actions.contains(.spawn_explosive)) self.spawnExplosive(io) catch |err|
        std.log.err("error spawning explosive: {any}", .{err});
    if (actions.contains(.spawn_voxel_test)) self.spawnVoxelCube(io) catch |err|
        std.log.err("error spawning voxel cube: {any}", .{err});
    if (actions.contains(.drop_item)) self.dropSelectedItem(io);
    const item = avatar.selectedItem() orelse return;
    if (actions.intersectWith(Item.use_actions).count() == 0) return;
    if (self.item_use_is_running.swap(true, .acq_rel)) return;
    const use: Item.UseContext = .{
        .actions = actions.*,
        .player_pos = avatar.body.pos,
        .eye = avatar.eye(),
        .looking = self.cameraFront(),
        .sphere_size = options.sphere_size,
        .sphere_block = options.sphere_block,
    };
    // An edit can take tens of milliseconds, too long to run inline on the frame thread.
    self.groupConcurrent(io, itemAction, .{ self, io, item, use });
}

fn spawnExplosive(self: *@This(), io: std.Io) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "spawnExplosive" });
    defer z.end();
    const looking = self.cameraFront();
    const spawn_distance: f64 = 2;
    const pos = self.player().body.pos + @as(Vec3d, @floatCast(looking)) * @as(Vec3d, @splat(spawn_distance));
    const entity = try self.entity_registry.spawn(io, self.allocator, &self.world, EntityTypes.Explosive.init(
        pos,
        looking,
        EntityRegistry.nowNs(io),
    ), .{ .initial_delay_ms = 0 });
    entity.release();
}

/// Spawns a voxel cube at the player, which then falls under gravity.
fn spawnVoxelCube(self: *@This(), io: std.Io) !void {
    const cube: EntityTypes.VoxelCube = .init(io, self.player().body.pos, self.snapshotOptions(io).voxel_cube_scale, EntityRegistry.nowNs(io));
    const entity = try self.entity_registry.spawn(io, self.allocator, &self.world, cube, .{ .initial_delay_ms = 0 });
    entity.release();
}

/// Drops one of the held items. A failed spawn puts it back.
fn dropSelectedItem(self: *@This(), io: std.Io) void {
    const avatar = self.player();
    const slot = avatar.inventories.getPtr(.hotbar).at(avatar.selected);
    const item = Item.takeOne(slot) orelse return;
    self.dropItem(io, item) catch |err| {
        std.log.err("error dropping {t}: {any}", .{ item.item_type, err });
        var returned: ?Item.Item = item;
        Item.moveStack(&returned, slot);
    };
}

/// Throws `item` from the player's eye along the camera's look, as an item entity.
pub fn dropItem(self: *@This(), io: std.Io, item: Item.Item) !void {
    const avatar = self.player();
    const throw: Vec3d = @as(Vec3d, @floatCast(self.cameraFront())) * @as(Vec3d, @splat(EntityTypes.ItemDrop.throw_speed));
    const drop: EntityTypes.ItemDrop = .init(io, item, avatar.eye(), avatar.body.velocity + throw, EntityRegistry.nowNs(io));
    const entity = try self.entity_registry.spawn(io, self.allocator, &self.world, drop, .{ .initial_delay_ms = 0 });
    entity.release();
}

/// Every visible entity posed at the frame's time, valid until the next call.
fn poseVoxelObjects(self: *@This(), io: std.Io, style: EntityTypes.Appearance.Style) ![]const Renderer.VoxelObject {
    const now_ns = EntityRegistry.nowNs(io);
    try self.entity_registry.appearances.pose(io, self.allocator, now_ns, style, &self.voxel_object_scratch);
    // The camera sits a voxel in front of the face, so even the first-person camera can draw the avatar it looks out of.
    try self.voxel_object_scratch.append(self.allocator, self.player().avatar(style, now_ns));
    return self.voxel_object_scratch.items;
}

/// Gap a wall leaves between itself and the pulled-in camera, so the near plane does not cut into the wall.
const camera_wall_gap: f64 = 0.3;
/// Distance between the points the camera's wall probe tests.
const camera_probe_step: f64 = 0.1;
/// The first-person gap: one probe step, so a hit may lie a step past the wall, plus room for the 0.01 near plane.
/// Smaller than `camera_wall_gap`, so the camera leaves the face only right at a wall.
const eye_wall_gap: f64 = camera_probe_step + 0.05;

const Camera = struct {
    eye: Vec3d,
    front: Vec3f,
};

/// The frame's camera: zoomed out it orbits behind the eye, and a wall between pulls it in. Fully zoomed in it sits
/// at the eye in first person.
fn camera(self: *@This(), io: std.Io, style: EntityTypes.Appearance.Style) !Camera {
    // The third-person camera orbits the eye, so the player stays framed on its head. The eye sits ahead of the body's
    // box, so a wall the body touches pulls it back toward the head's center.
    const avatar = self.player();
    const head = avatar.headCenter();
    const ahead = avatar.cameraEye(style) - head;
    const reach = @sqrt(@reduce(.Add, ahead * ahead));
    const ahead_unit = ahead / @as(Vec3d, @splat(reach));
    const eye = try self.clearPoint(io, head, ahead_unit, reach, eye_wall_gap);
    const front = self.cameraFront();
    if (avatar.firstPerson()) return .{ .eye = eye, .front = front };
    return .{ .eye = try self.clearPoint(io, eye, @floatCast(-front), avatar.camera_distance, camera_wall_gap), .front = front };
}

/// The blocks of the column holding `eye`, from one below its block upward, which tell the renderer what medium the
/// camera sits in. It loads them like the player's physics step, never reading only the cache: a spectator's step
/// reads no blocks, so its chunks could leave the cache while their meshes still drew, and the water read as air.
fn cameraColumn(self: *@This(), io: std.Io, allocator: std.mem.Allocator, eye: Vec3d) !Renderer.CameraColumn {
    var reader: World.Reader = .{ .world = &self.world };
    defer reader.clear(io);
    // Block centers sit on whole coordinates. The renderer reads the column as whole blocks, so each entry samples the
    // standard-level cell at its block's center.
    const level = self.world.standardLevel();
    const base: @Vector(3, f64) = @round(eye);
    var column: Renderer.CameraColumn = undefined;
    for (&column, 0..) |*block, index| {
        const position = World.cellAt(level, base + @Vector(3, f64){ 0, @as(f64, @floatFromInt(index)) - 1, 0 });
        // A drawn chunk that left the cache must still read as its blocks, or its water reads as air, so it loads. A
        // chunk nothing draws reads as air instead: loading it here generated terrain on the frame thread every frame
        // a fast camera outran streaming, freezing the game.
        block.* = try reader.getCachedBlock(io, position, level) orelse
            if (self.vulkan_renderer.interface.hasMesh(io, .fromLocalBlockPos(position, level)))
                try reader.getBlock(io, allocator, position, level)
            else
                .air;
    }
    return column;
}

/// The farthest point from `origin` along the unit `direction` where the camera can sit, up to `max_distance`,
/// keeping `gap` from the first solid block. The probe runs `gap` past `max_distance`, so a wall just beyond it still
/// pulls the camera in.
fn clearPoint(self: *@This(), io: std.Io, origin: Vec3d, direction: Vec3d, max_distance: f64, gap: f64) !Vec3d {
    var reader: World.Reader = .{ .world = &self.world };
    defer reader.clear(io);
    var distance: f64 = camera_probe_step;
    const level = self.world.standardLevel();
    // A probe step is much shorter than a cell, so most steps land in the cell the last one checked.
    var last_cell: ?World.BlockPos = null;
    const clear_distance = while (distance <= max_distance + gap) : (distance += camera_probe_step) {
        const point = origin + direction * @as(Vec3d, @splat(distance));
        // Block centers sit on whole coordinates. An unloaded chunk counts as air, so the frame never loads one.
        const cell = World.cellAt(level, point);
        if (last_cell) |last| if (@reduce(.And, last == cell)) continue;
        last_cell = cell;
        const block = try reader.getCachedBlock(io, cell, level) orelse continue;
        if (block.isSolid()) break std.math.clamp(distance - gap, 0, max_distance);
    } else max_distance;
    return origin + direction * @as(Vec3d, @splat(clear_distance));
}

/// Runs the selected hotbar item for one frame's inputs. Item behavior lives in
/// `Item.use`, so a raw click does nothing unless the player selects the matching tool.
fn itemAction(self: *@This(), io: std.Io, item: Item.Item, use: Item.UseContext) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "itemAction" });
    defer z.end();
    defer self.item_use_is_running.store(false, .release);
    var editor: World.Editor = .{ .world = &self.world, .temp_allocator = self.allocator };
    defer editor.clear();
    try item.use(&editor, use);
    try editor.flush(io, self.allocator);
}

/// Fly wish direction from held keys, one unit per held axis key.
fn wishDirection(camera_front: Vec3f, actions: *const Key.ActionSet) Vec3d {
    const front: Vec3d = @floatCast(camera_front);
    var vel: Vec3d = @splat(0);
    if (actions.contains(.forward)) vel += front;
    if (actions.contains(.backward)) vel -= front;
    if (actions.contains(.up)) vel += .{ 0, 1, 0 };
    if (actions.contains(.down)) vel -= .{ 0, 1, 0 };
    const cross = zlg.Vec3f.cross(.{ .data = camera_front }, .{ .data = Renderer.cameraUp });
    // The cross product is zero exactly when front is parallel to up. Strafe then has no direction.
    if (cross.lenSq() > 0) {
        const r: Vec3d = @floatCast(@as(Vec3f, cross.normalize().data));
        if (actions.contains(.right)) vel += r;
        if (actions.contains(.left)) vel -= r;
    }
    return vel;
}

/// Unit horizontal wish from yaw only, so looking up or down never scales walking.
fn wishDirectionHorizontal(view_direction: @Vector(2, f32), actions: *const Key.ActionSet) @Vector(2, f64) {
    const yaw = std.math.degreesToRadians(view_direction[1]);
    const forward: @Vector(2, f64) = .{ @sin(yaw), @cos(yaw) };
    const right: @Vector(2, f64) = .{ -forward[1], forward[0] };
    var wish: @Vector(2, f64) = @splat(0);
    if (actions.contains(.forward)) wish += forward;
    if (actions.contains(.backward)) wish -= forward;
    if (actions.contains(.right)) wish += right;
    if (actions.contains(.left)) wish -= right;
    const length = @sqrt(@reduce(.Add, wish * wish));
    return if (length > 0) wish / @as(@Vector(2, f64), @splat(length)) else wish;
}

fn cameraFront(self: *@This()) Vec3f {
    return Renderer.cameraFrontFromViewDirection(self.player().view_direction);
}

/// Publishes the block holding the player, the integer origin every chunk-window computation shares.
fn publishPlayerBlock(self: *@This(), io: std.Io) void {
    self.player_block_mutex.lockUncancelable(io);
    defer self.player_block_mutex.unlock(io);
    self.player_block = @intFromFloat(@floor(self.player().body.pos));
}

/// The last published player block. Any task can call this.
fn playerBlock(self: *@This(), io: std.Io) World.BlockPos {
    self.player_block_mutex.lockUncancelable(io);
    defer self.player_block_mutex.unlock(io);
    return self.player_block;
}

fn snapshotView(self: *@This(), io: std.Io) ChunkStreamer.View {
    return .{ .player_block = self.playerBlock(io), .settings = self.snapshotOptions(io).streamSettings(self.world.standardLevel()) };
}

fn snapshotOptions(self: *@This(), io: std.Io) Options {
    self.options_lock.lockSharedUncancelable(io);
    defer self.options_lock.unlockShared(io);
    return self.options.*;
}

fn isUniformInvisible(io: std.Io, chunk: *Chunk) !bool {
    try chunk.lockShared(io);
    defer chunk.unlockShared(io);
    return switch (chunk.encoding) {
        .uniform => |block| !block.isVisible(),
        .grid => false,
    };
}

/// Runs one streamer request and always reports it back, so a canceled or failed
/// task never strands the chunk as loading.
fn streamChunk(self: *@This(), io: std.Io, allocator: std.mem.Allocator, request: ChunkStreamer.Request) !void {
    const zone = tracy.Zone.begin(.{ .src = @src(), .name = "streamChunk" });
    defer zone.end();
    zone.value(@intCast(request.pos.level + 64));
    var meshed = false;
    defer self.streamer.completions.push(io, .{ .pos = request.pos, .kind = request.kind, .meshed = meshed });
    // The task may start long after the streamer queued it, so skip a chunk the player has left.
    if (request.kind == .load) {
        const view: ChunkStreamer.View = .{ .settings = request.kind.load, .player_block = self.playerBlock(io) };
        if (!view.keeps(request.pos)) return;
    }
    try self.meshChunk(io, allocator, request.pos, request.kind == .load);
    meshed = true;
}

/// Marks the fluid of `chunk_pos` and of the chunks touching it that the view keeps: a chunk that loads or changes
/// beside fluid gives it room, even in chunks that loaded before it. Chunks outside the view never simulate.
fn markFluid(self: *@This(), io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos, view: ChunkStreamer.View) !void {
    if (!view.keeps(chunk_pos)) return;
    try self.fluid_sim.markChunk(io, allocator, chunk_pos);
    for (std.enums.values(Chunk.Encoding.FaceRotation)) |rotation| {
        const neighbor = chunk_pos.offset(rotation);
        if (view.keeps(neighbor)) try self.fluid_sim.markChunk(io, allocator, neighbor);
    }
}

/// Marks what a freshly loaded chunk lets flow: itself if it holds fluid, and every cached neighbor whose face toward
/// it holds fluid, since that fluid may now move across the border. A neighbor that loads later marks itself.
fn markLoadedFluid(self: *@This(), io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos, chunk: *Chunk) !void {
    // Only the finest level simulates (`FluidSim.markChunk`), and most streamed chunks are coarser, so skip their
    // scans and neighbor reads.
    if (chunk_pos.level != self.world.standardLevel()) return;
    try chunk.lockShared(io);
    const has_fluid = chunk.encoding.containsFluid();
    // Fluid only moves into air or its own kind (`FluidSim.room`), so a solid uniform chunk gives its neighbors no room.
    const solid_uniform = switch (chunk.encoding) {
        .uniform => |block| block != .air and block != .null and !block.isFluid(),
        .grid => false,
    };
    chunk.unlockShared(io);
    if (solid_uniform) return;
    const view = self.snapshotView(io);
    if (!view.keeps(chunk_pos)) return;
    if (has_fluid) try self.fluid_sim.markChunk(io, allocator, chunk_pos);
    inline for (comptime std.enums.values(Chunk.Encoding.FaceRotation)) |rotation| {
        const neighbor_pos = chunk_pos.offset(rotation);
        if (view.keeps(neighbor_pos)) if (try self.world.fetchChunk(io, neighbor_pos)) |neighbor| {
            const face = try neighbor.extractFace(io, rotation.invert());
            const face_fluid = switch (face) {
                .uniform => |block| block.isFluid(),
                .grid => |*blocks| Chunk.Encoding.anyFluid(blocks),
            };
            if (face_fluid) try self.fluid_sim.markChunk(io, allocator, neighbor_pos);
        };
    }
}

fn meshChunk(self: *@This(), io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos, generate_structures: bool) !void {
    const gen_mesh_add = tracy.Zone.begin(.{ .src = @src(), .name = "GenMeshAndAdd" });
    defer gen_mesh_add.end();
    const chunk = try self.world.loadChunk(io, allocator, chunk_pos, generate_structures);
    defer chunk.release();
    if (generate_structures) {
        const zone_fluid = tracy.Zone.begin(.{ .src = @src(), .name = "markLoadedFluid" });
        defer zone_fluid.end();
        try self.markLoadedFluid(io, allocator, chunk_pos, chunk);
    }

    // Uniform invisible chunks produce no faces, so skip extraction unless an old mesh needs clearing. A concurrent edit queues its own pass, so this read cannot strand a mesh.
    if (try isUniformInvisible(io, chunk) and !self.vulkan_renderer.interface.hasMesh(io, chunk_pos)) return;
    var neighbor_faces: [6]Chunk.Encoding.Face = undefined;
    {
        const zone_faces = tracy.Zone.begin(.{ .src = @src(), .name = "extract_faces" });
        defer zone_faces.end();
        inline for (&neighbor_faces, std.enums.values(Chunk.Encoding.FaceRotation)) |*face, rotation| {
            const neighbor = try self.world.loadChunk(io, allocator, chunk_pos.offset(rotation), false);
            const zone_face = tracy.Zone.begin(.{ .src = @src(), .name = "extractFace" });
            defer zone_face.end();
            face.* = try neighbor.extractFace(io, rotation.invert());
        }
    }

    const chunk_add = tracy.Zone.begin(.{ .src = @src(), .name = "chunk_add" });
    defer chunk_add.end();
    try chunk.lockShared(io);
    defer chunk.unlockShared(io);
    try self.vulkan_renderer.interface.addChunk(io, chunk_pos, chunk.encoding, &neighbor_faces);
}

fn remesh(self: *@This(), io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos) !void {
    try self.streamer.completions.reserve(io, self.allocator, 1);
    try self.streamChunk(io, allocator, .{ .pos = chunk_pos, .kind = .remesh });
}

fn editorCallback(io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos, source: World.EditSource, args: *anyopaque) !void {
    const game: *@This() = @ptrCast(@alignCast(args));
    const view = game.snapshotView(io);
    // Every edited chunk the view keeps, and every neighbor whose touching face changed, may now let fluid move. The
    // fluid update's own flush already seeded the blocks it moved.
    if (source == .external) game.markFluid(io, game.allocator, chunk_pos, view) catch return error.OnEditFailed;
    // Outside the keep set only an existing mesh needs the edit, or a lingering or detached mesh keeps showing pre-edit blocks.
    // Meshing anything else flashes a coarse chunk until the streamer drops it. `keeps` also rejects levels outside the streamed range.
    if (!view.keeps(chunk_pos) and !game.vulkan_renderer.interface.hasMesh(io, chunk_pos)) return;
    // A transient remesh failure leaves the edited chunk active but unmeshed until the
    // next edit, so log it and continue. A storage-level Unrecoverable still aborts.
    remesh(game, io, allocator, chunk_pos) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        std.log.err("remesh after edit failed at {any}: {any}", .{ chunk_pos, err });
        if (err == error.Unrecoverable) return error.OnEditFailed;
    };
}

fn spawnPlayer(self: *@This(), io: std.Io, allocator: std.mem.Allocator, spawn_pos: Vec3d) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "spawnPlayer" });
    defer z.end();
    const options = self.snapshotOptions(io);
    const sizes: GridSizes = .{};
    const hotbar_width, const hotbar_rows = sizes.of(.hotbar);
    var hotbar: Item.Inventory = try .init(allocator, hotbar_width, hotbar_rows);
    errdefer hotbar.deinit(allocator);
    const main_width, const main_rows = sizes.of(.main);
    var main: Item.Inventory = try .init(allocator, main_width, main_rows);
    errdefer main.deinit(allocator);
    const starter_items: [2]Item.ItemType = .{ .PlaceRod, .PlaceSphere };
    for (starter_items[0..@min(starter_items.len, hotbar.width)], 0..) |item_type, col| {
        hotbar.at(.{ .col = @intCast(col) }).* = .{ .item_type = item_type, .amount = 1 };
    }
    const player_entity = try self.entity_registry.spawn(io, allocator, &self.world, EntityTypes.Player{
        .body = .{
            .pos = spawn_pos,
            .mover = .{ .bounding_box = Physics.Mover.boxFor(@floatCast(options.player_width), @floatCast(options.player_height)) },
            .last_update = .now(io, .awake),
        },
        .game_mode = self.spawn.mode,
        .view_direction = .{ 0.0001, -0.4 },
        .facing_yaw = -0.4,
        .inventories = .init(.{ .hotbar = hotbar, .main = main }),
    }, .{});
    // The held reference keeps the player resident. The frame lane drives it.
    self.player_entity = player_entity;
    self.publishPlayerBlock(io);
}

/// The player implementation behind the held `player_entity` reference.
pub fn player(self: *const Game) *EntityTypes.Player {
    return @ptrCast(@alignCast(self.player_entity.ptr));
}

test {
    std.testing.refAllDecls(@This());
}
