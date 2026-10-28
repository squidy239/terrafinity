const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;

const dvui = @import("dvui");
const tracy = @import("tracy");
const wio = @import("wio");
const zm = @import("zm");

const Entity = @import("entity/Entity.zig");
const EntityRegistry = @import("entity/EntityRegistry.zig");
const EntityTypes = @import("entity/EntityTypes.zig");
const Item = @import("entity/Item.zig");
const Physics = @import("entity/Physics.zig");
const Key = @import("Key.zig");
const ChunkStreamer = @import("ChunkStreamer.zig");
const utils = @import("libs/utils.zig");
pub const Renderer = @import("Renderer.zig");
const VulkanContext = @import("VulkanContext.zig").VulkanContext;
const Chunk = @import("world/Chunk.zig");
const generator_loader = @import("world/generator_loader.zig");
const generator_api = @import("world/generators/generator_api.zig");
const World = @import("world/World.zig");

const Game = @This();

allocator: std.mem.Allocator,
/// Path to this world's directory, retained so the world can be recreated in place.
world_path: []const u8,
world: World,
/// Holds the reference that keeps the player entity resident in the cache.
player_entity: *Entity,
vulkan_renderer: Renderer.Vulkan,
generator: generator_loader.GeneratorInstance,
world_storage: World.WorldStorage,
spawn: EntityRegistry.SpawnConfig,
/// Only `streamPass` touches it, except `completions`, which tasks push to.
streamer: ChunkStreamer = .{},

entity_registry: EntityRegistry,

/// The player's block, published by the frame thread for stream passes and load
/// tasks, the only readers off that thread.
player_block: World.BlockPos = @splat(0),
player_block_mutex: std.Io.Mutex = .init,

last_stream: std.Io.Timestamp = .zero,
stream_task: BackgroundTask(streamPass) = .{},

last_save: std.Io.Timestamp = .zero,
save_task: BackgroundTask(saveFuture) = .{},

/// Background entity-drain task, started when idle like the stream pass. The frame
/// joins the previous pass before it starts a new one. The new pass then runs
/// concurrently with draw. The player runs synchronously on the frame thread instead.
drain_task: BackgroundTask(updateEntities) = .{},

/// Set while an item use runs. A held use action fires every frame, so a frame skips
/// its use until the previous one finishes instead of piling up edits.
item_use_is_running: std.atomic.Value(bool) = .init(false),

/// Frame-thread scratch for `publishVoxelObjects`, kept so a frame does not allocate.
appearance_scratch: std.ArrayList(EntityTypes.Appearance) = .empty,
voxel_object_scratch: std.ArrayList(Renderer.VoxelObject) = .empty,

group: std.Io.Group = .init,
/// The next frame handles this error and closes the game.
deferred_error: std.atomic.Value(@Int(.unsigned, @bitSizeOf(anyerror))) = .init(@intFromError(error.NoError)),

options: *Options,
options_lock: *std.Io.RwLock,

last_frametime: std.Io.Timestamp,
/// The thread that runs `frame`. Group tasks lower the priority of every other thread they run on.
frame_thread: std.Thread.Id,

debug_menu: struct {
    fps: f32 = 0,
    meshes: std.atomic.Value(u64) = .init(0),
} = .{},

pub const Options = struct {
    mouse_sensitivity: f32 = 0.5,
    scroll_sensitivity: f32 = 0.1,

    lowest_level: i32 = 0,
    highest_level: i32 = 10,

    render_distance_x: u32 = 8,
    render_distance_y: u32 = 6,

    lod_overlap: i32 = 1,

    mesh_unload_frequency_ms: u64 = 500,
    save_frequency_ms: u64 = 5000,

    terrain_height_cache_bytes: u64 = 268435456,
    chunk_cache_bytes: u64 = 1073741824,
    grid_cache_bytes: u64 = 1073741824,
    entity_cache_bytes: u64 = 67108864,

    sphere_size: u32 = 100,
    sphere_block: World.Block = .air,

    save_mode: World.WorldStorage.SaveMode = .only_modified,

    /// Player body extent in blocks. Width spans X and Z. Height spans Y.
    player_width: f32 = 1.0,
    player_height: f32 = 4.0,
    /// Rise the body walks over automatically when a block stops a horizontal move.
    step_height: f32 = 1.0,
    /// Rate the body climbs a step, in blocks per second.
    step_climb_speed: f32 = 20.0,
    /// Peak jump height in blocks. The body converts it to a start speed against gravity.
    jump_height: f32 = 1.6,
    /// Ground movement speed in blocks per second.
    move_speed: f32 = 8.0,
    /// Speed while the player holds the sprint key, as a multiple of `move_speed`. Clamped
    /// to at least 1 so the key can never slow the player down.
    sprint_multiplier: f32 = 1.6,
    /// Every entity's voxels are 2^-entity_voxel_shift blocks wide.
    entity_voxel_shift: i5 = EntityTypes.Appearance.Style.default_voxel_shift,
    /// The block the third-person avatar paints with. Temporary until models carry their own materials.
    player_avatar_block: World.Block = .wood,
    /// The block every rolling cube material paints with. Temporary until models carry their own materials.
    voxel_cube_block: World.Block = .stone,
    /// Edge length in blocks of newly spawned rolling cubes, for their body, rolls, and look.
    voxel_cube_scale: f32 = 1,
    render_options: Renderer.RenderOptions = .{},

    pub const structui_options: dvui.struct_ui.StructOptions(@This()) = .initWithDefaults(.{
        .highest_level = .{ .number = .{ .display = .read_write, .min = 1, .max = 24, .widget_type = .slider } },
        .lowest_level = .{ .number = .{ .display = .none } },
        .render_distance_x = .{ .number = .{ .min = 6, .max = 32, .widget_type = .slider } },
        .mouse_sensitivity = .{ .number = .{ .min = 0, .max = 5, .widget_type = .slider } },
        .render_distance_y = .{ .number = .{ .min = 6, .max = 32, .widget_type = .slider } },
    }, null);

    /// The tunable body size, movement, step, and jump.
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

    fn streamSettings(self: Options) ChunkStreamer.Settings {
        return .{
            .lowest_level = self.lowest_level,
            .highest_level = self.highest_level,
            .render_distance = .{ self.render_distance_x, self.render_distance_y },
            .lod_overlap = self.lod_overlap,
        };
    }
};

/// Sizes of the player's grids in slots. The defaults size a new player's grids.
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
    spawn: EntityRegistry.SpawnConfig,

    pub fn fromWorldFolder(folder: []const u8, io: std.Io, allocator: std.mem.Allocator) !WorldOptions {
        var world_folder = try std.Io.Dir.cwd().createDirPathOpen(io, folder, .{});
        defer world_folder.close(io);

        try world_folder.setTimestamps(io, ".", .{ .access_timestamp = .now });

        const world_config_file = try world_folder.openFile(io, "config/World.zon", .{ .lock = .shared });
        defer world_config_file.close(io);

        const selection = try loadOptionalZon(GeneratorSelection, io, world_folder, "config/generator.zon", allocator);
        return .{
            .generator_name = selection.generator,
            .world_config = try utils.loadZon(World.WorldConfig, io, world_config_file, allocator, allocator),
            .spawn = try loadOptionalZon(EntityRegistry.SpawnConfig, io, world_folder, "config/Spawn.zon", allocator),
        };
    }

    /// Loads `sub_path`, or returns the type's defaults when the file does not exist.
    fn loadOptionalZon(comptime T: type, io: std.Io, dir: std.Io.Dir, sub_path: []const u8, allocator: std.mem.Allocator) !T {
        const file = dir.openFile(io, sub_path, .{ .lock = .shared }) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        defer file.close(io);
        return utils.loadZon(T, io, file, allocator, allocator);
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
        try utils.saveZon(io, world_folder, "config/Spawn.zon", self.spawn);
    }
};

const GeneratorSelection = struct { generator: []const u8 = "Terrain" };

fn TaskFuture(comptime function: anytype) type {
    return ?std.Io.Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?);
}

/// A background task the frame starts only after the previous run finishes.
/// `is_running` clears as soon as `function` returns, so the frame can poll it without awaiting.
fn BackgroundTask(comptime function: anytype) type {
    const Args = std.meta.ArgsTuple(@TypeOf(function));
    return struct {
        is_running: std.atomic.Value(bool) = .init(false),
        future: TaskFuture(function) = null,

        /// Reaps the finished previous run and starts the next one with `is_running` set.
        fn start(task: *@This(), io: std.Io, args: Args) !void {
            if (task.future) |*f| {
                // Clear it even on error, or the next start awaits the same future again.
                defer task.future = null;
                try f.await(io);
            }
            task.is_running.store(true, .seq_cst);
            task.future = io.concurrent(run, .{ task, args }) catch io.async(run, .{ task, args });
        }

        fn run(task: *@This(), args: Args) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
            defer task.is_running.store(false, .seq_cst);
            return @call(.auto, function, args);
        }

        /// Cancels the task and waits for it. A run that ended because of the cancel is not a fault.
        fn cancel(task: *@This(), io: std.Io) void {
            if (task.future) |*f| {
                _ = f.cancel(io) catch |err| {
                    if (@intFromError(err) != @intFromError(error.Canceled))
                        std.log.err("background task failed: {any}", .{err});
                };
                task.future = null;
            }
        }
    };
}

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
        .last_frametime = .now(io, .awake),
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
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const world_options = WorldOptions.fromWorldFolder(folder, io, arena) catch |err| switch (err) {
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

    game.world = .{
        .chunks = try .init(allocator, chunk_cache_capacity),
        .grids = try .init(allocator, chunk_grid_capacity),
        .config = world_options.world_config,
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
    const spawn_pos = try game.resolveSpawnPos(io, allocator);
    try game.spawnPlayer(io, allocator, spawn_pos);
}

/// Converts a byte budget into a power-of-two cache capacity of at least `min` values.
fn cacheCapacity(comptime V: type, min: u64, bytes: u64, name: []const u8) u64 {
    const capacity = @max(std.math.floorPowerOfTwo(u64, @max(1, bytes / @sizeOf(V))), min);
    std.log.info("Creating {s} cache with size {d} ({d} bytes)", .{ name, capacity, capacity * @sizeOf(V) });
    return capacity;
}

const spawn_scan_above: f64 = 512;
const spawn_scan_below: f64 = 1024;
const spawn_max_nudges: u32 = 8;
const spawn_rounds: u32 = 64;
// Attempt budgets double as search reach (rings advance per sample):
// phase 1 roams far for the canonical pick, phase 2 stays near home.
const spawn_phase1_attempts: u32 = 128;
const spawn_phase2_attempts: u32 = 64;

const SpawnResolution = union(enum) { ok: @Vector(3, f64), ocean, no_ground, blocked };

/// Resolves one generator-proposed column to feet. The hint Y ignores erosion and structures, so scan down for solid ground with clear air above it.
fn resolveSpawnColumn(game: *@This(), io: std.Io, allocator: std.mem.Allocator, x: f64, z: f64, y_hint: f64) !SpawnResolution {
    const height: f64 = @floatCast(game.options.player_height);
    const half_height = height / 2;
    // The clamp keeps the float-to-int cast defined for a config that names a negative height.
    const required_air: u32 = @max(1, @as(u32, @intFromFloat(@ceil(@max(game.options.player_height, 1.0)))));
    const mover = Physics.Mover{ .bounding_box = Physics.Mover.boxFor(@floatCast(game.options.player_width), height) };
    var reader = World.Reader{ .world = &game.world };
    defer reader.clear(io);
    const bx: i64 = @intFromFloat(@round(x));
    const bz: i64 = @intFromFloat(@round(z));
    // Erosion shifts analytic estimates by hundreds of blocks, so scan a wide window. The first solid block from the top is the surface.
    var y: i64 = @intFromFloat(@floor(y_hint + spawn_scan_above));
    const bottom: i64 = @intFromFloat(@floor(y_hint - spawn_scan_below));
    var air_run: u32 = 0;
    var air_wet: u32 = 0;
    var saw_liquid = false;
    while (y >= bottom) : (y -= 1) {
        const block = try reader.getBlock(io, allocator, .{ bx, y, bz }, World.standard_level);
        // Only buoyant fluids read as open water. A leaf canopy must not reject a spawn.
        const liquid = if (block.fluidProperties()) |props| props.buoyancy > 0 else false;
        if (liquid) saw_liquid = true;
        if (!block.isSolid()) {
            air_run += 1;
            air_wet = (air_wet << 1 | @intFromBool(liquid)) & 0xf;
            continue;
        }
        if (air_run >= required_air) {
            if (air_wet != 0) return .ocean;
            // The box overlaps neighbor columns, so nudge up on slopes instead of rejecting the spot.
            var feet = @Vector(3, f64){ x, @as(f64, @floatFromInt(y)) + 0.5 + half_height + 0.01, z };
            for (0..spawn_max_nudges + 1) |_| {
                if (!try mover.collides(io, allocator, feet, &reader)) break;
                feet[1] += 1.0;
            } else return .blocked;
            return .{ .ok = feet };
        }
        air_run = 0;
        air_wet = 0;
    }
    return if (saw_liquid) .ocean else .no_ground;
}

/// Runs one propose-plus-resolve batch for both spawn phases. Abstention fails hard because no fallback spawn exists without a radius bound.
fn trySpawnRounds(game: *@This(), io: std.Io, allocator: std.mem.Allocator, center: [3]f64, radius: f64, attempts: u32, phase: u8) !?@Vector(3, f64) {
    const generator = game.generator;
    for (0..spawn_rounds) |round| {
        // The round index is the nonce, so a world spawns at the same place every start while retries still sample new columns.
        const spot = generator.generator.api.propose_spawn(generator.instance, &center, radius, attempts, round);
        if (!spot.found) {
            std.log.err("spawn phase {d} round {d}: generator abstained", .{ phase, round });
            return error.GeneratorSpawnFailed;
        }
        const resolved = try game.resolveSpawnColumn(io, allocator, spot.pos[0], spot.pos[2], spot.pos[1]);
        switch (resolved) {
            .ok => |pos| return pos,
            .ocean, .no_ground, .blocked => std.log.warn("spawn phase {d} round {d}: {s} at candidate {d:.1}, {d:.1}, {d:.1}", .{ phase, round, @tagName(resolved), spot.pos[0], spot.pos[1], spot.pos[2] }),
        }
    }
    return null;
}

/// Forgets the found spawn so the next world load searches again, and persists that.
pub fn resetSpawn(self: *@This(), io: std.Io) !void {
    self.spawn.pos = .{ 0, 0, 0 };
    self.spawn.found = false;
    try self.saveSpawn(io);
}

/// The player's grid sizes. The player's grids are the only copy.
pub fn gridSizes(self: *const @This()) GridSizes {
    const inventories = &self.player().inventories;
    const hotbar = inventories.getPtrConst(.hotbar);
    const main = inventories.getPtrConst(.main);
    return .{ .hotbar_width = hotbar.width, .hotbar_height = hotbar.height(), .inventory_width = main.width, .inventory_height = main.height() };
}

/// Resizes the player's grids to `sizes`. Resizing deletes the items that no longer fit.
pub fn setGridSizes(self: *@This(), sizes: GridSizes) !void {
    const normalized = sizes.normalized();
    for (std.enums.values(EntityTypes.Player.Grid)) |grid| {
        const width, const rows = normalized.of(grid);
        try self.player().resizeGrid(self.allocator, grid, width, rows);
    }
}

/// `spawn` is the only copy after init, so this is its only save path.
fn saveSpawn(self: *@This(), io: std.Io) !void {
    var world_folder = try std.Io.Dir.cwd().openDir(io, self.world_path, .{});
    defer world_folder.close(io);
    try utils.saveZon(io, world_folder, "config/Spawn.zon", self.spawn);
}

/// Picks the canonical spawn once, then searches deterministically around it on later joins. The generator proposes columns and the host scan fixes feet Y.
fn resolveSpawnPos(game: *@This(), io: std.Io, allocator: std.mem.Allocator) !@Vector(3, f64) {
    if (game.spawn.found) {
        // Same radius on retry: growing it would abandon the island.
        if (try game.trySpawnRounds(io, allocator, game.spawn.pos, @floatFromInt(game.spawn.range), spawn_phase2_attempts, 2)) |pos| return pos;
        // No fallback spawn exists, so degrade to the canonical point itself.
        std.log.warn("spawn phase 2 exhausted, degrading to canonical spawn", .{});
        return game.spawn.pos;
    }
    if (try game.trySpawnRounds(io, allocator, game.spawn.center, @floatFromInt(game.spawn.range), spawn_phase1_attempts, 1)) |pos| {
        std.log.info("spawn phase 1 accepted {d:.1}, {d:.1}, {d:.1}", .{ pos[0], pos[1], pos[2] });
        game.spawn.pos = pos;
        game.spawn.found = true;
        try game.saveSpawn(io);
        return pos;
    }
    std.log.err("spawn phase 1 failed: all tested spawn locations blocked around {d:.1}, {d:.1}, {d:.1}", .{ game.spawn.center[0], game.spawn.center[1], game.spawn.center[2] });
    return error.GeneratorSpawnFailed;
}

fn stopBackgroundWork(self: *@This(), io: std.Io) void {
    self.save_task.cancel(io);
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
    self.appearance_scratch.deinit(self.allocator);
    self.voxel_object_scratch.deinit(self.allocator);
    self.allocator.free(self.world_path);
    self.* = undefined;
}

/// Discards chunks and reopens the world with the current generator configuration,
/// spawning the player at a freshly searched spawn because the old one may now be ocean.
/// The caller waits for the GPU first because the renderer is fully recreated.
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
}

/// `actions` is null while a menu takes gameplay input.
pub fn frame(self: *@This(), io: std.Io, allocator: std.mem.Allocator, frame_ctx: Renderer.FrameDrawContext, viewport: @Vector(2, u32), actions: ?*const Key.ActionSet) !void {
    const frame_zone: tracy.Zone = .begin(.{ .src = @src(), .name = "frame" });
    defer frame_zone.end();
    const now: std.Io.Timestamp = .now(io, .awake);
    const frame_ns = @max(self.last_frametime.durationTo(now).nanoseconds, 1);
    self.last_frametime = now;
    const current_fps: f32 = std.time.ns_per_s / @as(f32, @floatFromInt(frame_ns));
    self.debug_menu.fps = std.math.lerp(self.debug_menu.fps, current_fps, 0.01);

    // Apply any tuning edits before the body integrates this frame.
    const options = self.snapshotOptions(io);
    self.player().applyTuning(options.playerTuning());
    if (actions) |held| {
        try self.handleButtonActions(io, held, options, @intCast(frame_ns));
    } else {
        // No movement step replaced the velocity this frame, so zero the stale drift.
        // Survival keeps Y so gravity still pulls.
        const body = &self.player().body;
        body.velocity = if (self.player().game_mode == .Survival) .{ 0, body.velocity[1], 0 } else @splat(0);
    }

    const asyncs: tracy.Zone = .begin(.{ .src = @src(), .name = "asyncs" });

    try self.startSave(io, options.save_frequency_ms);
    try self.startStreamPass(io, allocator);
    // At most one drain runs. A slow drain skips frames instead of overlapping.
    if (!self.drain_task.is_running.load(.seq_cst))
        try self.drain_task.start(io, .{ self, io, allocator });
    // The frame updates the player synchronously so the camera never waits on the
    // background drain. Cancellation is teardown, not a fault. Every other update error is fatal.
    self.entity_registry.updateNow(io, allocator, &self.world, self.player_entity, EntityRegistry.nowNs(io)) catch |err| if (err != error.Canceled) return err;
    self.publishPlayerBlock(io);
    asyncs.end();

    try self.publishVoxelObjects(io);
    const view = try self.camera(io);
    try self.vulkan_renderer.interface.draw(io, .{ .width = viewport[0], .height = viewport[1] }, frame_ctx, view.eye, view.front);

    try self.handleErrors();
}

/// How often a pass runs without finished tasks, which bounds how late streaming notices the player moving.
const stream_poll_ms = 16;

/// Starts a pass when none runs and tasks finished or the poll interval passed.
/// A pass is short-lived, so it never holds a worker the chunk loads need.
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
    const host: StreamHost = .{ .game = self, .allocator = allocator };
    const unload_interval_ms = self.snapshotOptions(io).mesh_unload_frequency_ms;
    // A canceled pass would drop the completions it took, stranding their loads.
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    self.streamer.pass(io, self.allocator, self.snapshotView(io), .now(io, .awake), unload_interval_ms, host) catch |err| return self.deferError(err);
    self.debug_menu.meshes.store(self.streamer.meshCount(), .unordered);
}

/// What the streamer needs from the game: chunk tasks and mesh removal.
const StreamHost = struct {
    game: *Game,
    allocator: std.mem.Allocator,

    pub fn dispatch(host: StreamHost, io: std.Io, request: ChunkStreamer.Request) void {
        host.game.groupAsync(io, streamChunk, .{ host.game, io, host.allocator, request });
    }

    pub fn removeMesh(host: StreamHost, io: std.Io, pos: World.ChunkPos) !void {
        return host.game.vulkan_renderer.interface.removeChunk(io, pos);
    }
};

/// Starts a save when none runs and more than `frequency_ms` passed since the last one.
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

/// Nice value of the worker threads that run group tasks.
const worker_nice = 10;

/// Lowers the calling worker thread's priority once. Chunk loads keep every core busy while
/// streaming, and at equal priority the scheduler preempts the frame thread for milliseconds
/// at a time. Workers still use every idle core. Linux only: elsewhere this does nothing.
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

pub fn handleMouseMotion(self: *@This(), io: std.Io, mouse_motion: wio.Position) void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "handleMouseMotion" });
    defer z.end();
    const view_dir_diff = @Vector(2, f32){ mouse_motion.y, mouse_motion.x } * @as(@Vector(2, f32), @splat(self.snapshotOptions(io).mouse_sensitivity));

    const view_direction = &self.player().view_direction;
    view_direction.* -= .{ view_dir_diff[0], view_dir_diff[1], 0 };
    view_direction[0] = std.math.clamp(view_direction[0], -max_pitch_degrees, max_pitch_degrees);
    // Unbounded yaw loses f32 precision after many turns.
    view_direction[1] = @mod(view_direction[1], 360);
}

/// Short of vertical, so the camera's right axis (front × world up) never vanishes or flips sign.
const max_pitch_degrees: f32 = 89.9;

/// With `change_speed` held, scrolling changes the fly speed; otherwise it zooms a third-person camera.
pub fn handleScroll(self: *@This(), io: std.Io, scroll: f32, change_speed: bool) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "handleScroll" });
    defer z.end();
    const steps = scroll * self.snapshotOptions(io).scroll_sensitivity;
    const avatar = self.player();
    if (change_speed) {
        if (avatar.game_mode != .Survival) avatar.fly_speed_log2 -= steps;
        return;
    }
    if (avatar.camera_view != .first_person) avatar.zoomCamera(steps);
}

fn handleButtonActions(self: *Game, io: std.Io, actions: *const Key.ActionSet, options: Options, elapsed_ns: u64) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "handleButtonActions" });
    defer z.end();
    switch (self.player().game_mode) {
        .Creative, .Spectator => self.player().fly(wishDirection(self.getCameraFront(), actions)),
        .Survival => try self.player().walk(io, self.allocator, &self.world, .{
            .wish = wishDirectionHorizontal(self.player().view_direction, actions),
            .sprint = actions.contains(.sprint),
            .jump = actions.contains(.up),
            .elapsed_ns = elapsed_ns,
            .tuning = options.playerTuning(),
        }),
    }
    self.player().navigateHotbar(actions);
    if (actions.contains(.third_person_mode)) self.player().camera_view = self.player().camera_view.next();
    if (actions.contains(.spawn_explosive)) self.spawnExplosive(io) catch |err|
        std.log.err("error spawning explosive: {any}", .{err});
    if (actions.contains(.spawn_voxel_test)) self.spawnVoxelCube(io) catch |err|
        std.log.err("error spawning voxel cube: {any}", .{err});
    const item = self.player().selectedItem() orelse return;
    if (actions.intersectWith(Item.use_actions).count() == 0) return;
    if (self.item_use_is_running.swap(true, .acq_rel)) return;
    const use: Item.UseContext = .{
        .actions = actions.*,
        .player_pos = self.player().body.pos,
        .looking = self.getCameraFront(),
        .sphere_size = options.sphere_size,
        .sphere_block = options.sphere_block,
    };
    // An edit can take tens of milliseconds, too long to run inline on the frame thread.
    self.groupConcurrent(io, itemAction, .{ self, io, item, use });
}

fn spawnExplosive(self: *@This(), io: std.Io) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "spawnExplosive" });
    defer z.end();
    const looking = self.getCameraFront();
    const spawn_distance: f64 = 2;
    const pos = self.player().body.pos + @as(@Vector(3, f64), @floatCast(looking)) * @as(@Vector(3, f64), @splat(spawn_distance));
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

/// Poses every visible entity at the frame's time for the renderer.
fn publishVoxelObjects(self: *@This(), io: std.Io) !void {
    try self.entity_registry.appearances.snapshot(io, self.allocator, &self.appearance_scratch);
    const appearances = self.appearance_scratch.items;
    try self.voxel_object_scratch.resize(self.allocator, appearances.len);
    const now_ns = EntityRegistry.nowNs(io);
    const options = self.snapshotOptions(io);
    const style: EntityTypes.Appearance.Style = .{
        .voxel_shift = options.entity_voxel_shift,
        .voxel_cube_block = options.voxel_cube_block,
        .player_avatar_block = options.player_avatar_block,
    };
    for (appearances, self.voxel_object_scratch.items) |appearance, *object| object.* = appearance.voxelObject(now_ns, style);
    // The first-person camera sits inside the avatar, so only a third-person view draws it.
    if (self.player().camera_view != .first_person) try self.voxel_object_scratch.append(self.allocator, self.player().avatar(options.player_height, style));
    try self.vulkan_renderer.interface.setVoxelObjects(self.voxel_object_scratch.items);
}

/// Gap a wall leaves between itself and the pulled-in camera, so the near plane does not cut into the wall.
const camera_wall_gap: f64 = 0.3;
/// Distance between the points the camera's wall probe tests.
const camera_probe_step: f64 = 0.1;

const Camera = struct {
    eye: @Vector(3, f64),
    front: @Vector(3, f32),
};

/// The frame's camera for the player's camera view. A third-person camera moves in front of any solid block between
/// it and the player.
fn camera(self: *@This(), io: std.Io) !Camera {
    const player_pos = self.player().body.pos;
    const front = self.getCameraFront();
    const offset_direction: @Vector(3, f32) = switch (self.player().camera_view) {
        .first_person => return .{ .eye = player_pos, .front = front },
        .third_person_back => -front,
        .third_person_front => front,
    };
    const direction: @Vector(3, f64) = @floatCast(offset_direction);
    const distance = try self.clearDistance(io, player_pos, direction, self.player().camera_distance);
    // Both third-person views look at the player.
    return .{ .eye = player_pos + direction * @as(@Vector(3, f64), @splat(distance)), .front = -offset_direction };
}

/// How far from `origin` along the unit `direction` the camera can sit, up to `max_distance`, before it meets a
/// solid block.
fn clearDistance(self: *@This(), io: std.Io, origin: @Vector(3, f64), direction: @Vector(3, f64), max_distance: f64) !f64 {
    var reader: World.Reader = .{ .world = &self.world };
    defer reader.clear(io);
    var distance: f64 = camera_probe_step;
    while (distance <= max_distance) : (distance += camera_probe_step) {
        const point = origin + direction * @as(@Vector(3, f64), @splat(distance));
        // Blocks are centered on whole coordinates.
        const block = try reader.getBlock(io, self.allocator, @intFromFloat(@round(point)), World.standard_level);
        if (block.isSolid()) return @max(distance - camera_wall_gap, 0);
    }
    return max_distance;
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
fn wishDirection(camera_front: @Vector(3, f32), actions: *const Key.ActionSet) @Vector(3, f64) {
    const front: @Vector(3, f64) = @floatCast(camera_front);
    var vel: @Vector(3, f64) = .{ 0, 0, 0 };
    if (actions.contains(.forward)) vel += front;
    if (actions.contains(.backward)) vel -= front;
    if (actions.contains(.up)) vel += .{ 0, 1, 0 };
    if (actions.contains(.down)) vel -= .{ 0, 1, 0 };
    const cross = zm.Vec3f.crossRH(.{ .data = camera_front }, .{ .data = Renderer.cameraUp });
    // The cross product is zero exactly when front is parallel to up. Strafe then has no direction.
    if (cross.lenSq() > 0) {
        const r: @Vector(3, f64) = @floatCast(@as(@Vector(3, f32), cross.norm().data));
        if (actions.contains(.right)) vel += r;
        if (actions.contains(.left)) vel -= r;
    }
    return vel;
}

/// Unit horizontal wish from yaw only, so looking up or down never scales walking.
fn wishDirectionHorizontal(view_direction: @Vector(3, f32), actions: *const Key.ActionSet) @Vector(2, f64) {
    const yaw = std.math.degreesToRadians(view_direction[1]);
    const forward: @Vector(2, f64) = .{ @sin(yaw), @cos(yaw) };
    const right: @Vector(2, f64) = .{ -forward[1], forward[0] };
    var wish: @Vector(2, f64) = .{ 0, 0 };
    if (actions.contains(.forward)) wish += forward;
    if (actions.contains(.backward)) wish -= forward;
    if (actions.contains(.right)) wish += right;
    if (actions.contains(.left)) wish -= right;
    const length = @sqrt(@reduce(.Add, wish * wish));
    return if (length > 0) wish / @as(@Vector(2, f64), @splat(length)) else wish;
}

fn getCameraFront(self: *@This()) @Vector(3, f32) {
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
    return .{ .player_block = self.playerBlock(io), .settings = self.snapshotOptions(io).streamSettings() };
}

/// Copies the options under the shared options lock.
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

/// Generates a missing chunk and its neighbors, then adds or replaces its mesh.
fn meshChunk(self: *@This(), io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos, generate_structures: bool) !void {
    const gen_mesh_add = tracy.Zone.begin(.{ .src = @src(), .name = "GenMeshAndAdd" });
    defer gen_mesh_add.end();
    const chunk = try self.world.loadChunk(io, allocator, chunk_pos, generate_structures);
    defer chunk.release();

    // Uniform invisible chunks produce no faces, so skip extraction unless an old mesh needs clearing. A concurrent edit queues its own pass, so this read cannot strand a mesh.
    if (try isUniformInvisible(io, chunk) and !self.vulkan_renderer.interface.hasMesh(io, chunk_pos)) return;
    var neighbor_faces: [6]Chunk.Encoding.Face = undefined;
    {
        const zone_faces = tracy.Zone.begin(.{ .src = @src(), .name = "extract_faces" });
        defer zone_faces.end();
        inline for (&neighbor_faces, std.enums.values(Chunk.Encoding.FaceRotation)) |*face, rotation|
            face.* = try (try self.world.loadChunk(io, allocator, chunk_pos.offset(rotation), false)).extractFace(io, rotation.invert());
    }

    const chunk_add = tracy.Zone.begin(.{ .src = @src(), .name = "chunk_add" });
    defer chunk_add.end();
    try chunk.lockShared(io);
    defer chunk.unlockShared(io);
    try self.vulkan_renderer.interface.addChunk(io, chunk_pos, chunk.encoding, &neighbor_faces);
}

fn remesh(game: *@This(), io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos) !void {
    try game.streamer.completions.reserve(io, game.allocator, 1);
    try game.streamChunk(io, allocator, .{ .pos = chunk_pos, .kind = .remesh });
}

fn editorCallback(io: std.Io, allocator: std.mem.Allocator, chunk_pos: World.ChunkPos, args: *anyopaque) !void {
    const game: *@This() = @ptrCast(@alignCast(args));
    // Outside the keep set only an existing mesh needs the edit, or a lingering or detached mesh keeps showing pre-edit blocks.
    // Meshing anything else flashes a coarse chunk until the streamer drops it. `keeps` also rejects levels outside the streamed range.
    if (!game.snapshotView(io).keeps(chunk_pos) and !game.vulkan_renderer.interface.hasMesh(io, chunk_pos)) return;
    // A transient remesh failure leaves the edited chunk active but unmeshed until the
    // next edit, so log it and continue. A storage-level Unrecoverable still aborts.
    remesh(game, io, allocator, chunk_pos) catch |err| {
        if (err == error.Canceled) return error.Canceled;
        std.log.err("remesh after edit failed at {any}: {any}", .{ chunk_pos, err });
        if (err == error.Unrecoverable) return error.OnEditFailed;
    };
}

fn spawnPlayer(game: *@This(), io: std.Io, allocator: std.mem.Allocator, spawn_pos: @Vector(3, f64)) !void {
    const z: tracy.Zone = .begin(.{ .src = @src(), .name = "spawnPlayer" });
    defer z.end();
    const options = game.snapshotOptions(io);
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
    const player_entity = try game.entity_registry.spawn(io, allocator, &game.world, EntityTypes.Player{
        .body = .{
            .pos = spawn_pos,
            .mover = .{ .bounding_box = Physics.Mover.boxFor(@floatCast(options.player_width), @floatCast(options.player_height)) },
            .last_update = .now(io, .awake),
        },
        .game_mode = game.spawn.mode,
        .view_direction = .{ 0.0001, -0.4, 0.001 },
        .inventories = .init(.{ .hotbar = hotbar, .main = main }),
    }, .{});
    // The held reference keeps the player resident. The frame lane drives it.
    game.player_entity = player_entity;
    game.publishPlayerBlock(io);
}

/// The player implementation behind the held `player_entity` reference.
pub fn player(self: *const Game) *EntityTypes.Player {
    return @ptrCast(@alignCast(self.player_entity.ptr));
}

test {
    std.testing.refAllDecls(@This());
}
