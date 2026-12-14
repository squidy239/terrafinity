const std = @import("std");

const dvui = @import("dvui");
const dvui_vulkan_renderer = @import("dvui_vulkan_renderer");
const options = @import("options");
pub const tracy = @import("tracy");
pub const tracy_options = @import("tracy_options");
const vk = @import("vulkan");
const wio = @import("wio");

pub const Entity = @import("entity/Entity.zig");
const Game = @import("Game.zig");
const Key = @import("Key.zig");
pub const SpatialHash = @import("libs/spatial_hash.zig").SpatialHash;
const utils = @import("libs/utils.zig");
const Renderer = @import("Renderer.zig");
const Ui = @import("Ui.zig");
const VoxelObject = @import("Renderer/VoxelObject.zig");
const VulkanContext = @import("VulkanContext.zig").VulkanContext;
pub const generator_loader = @import("world/generator_loader.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const config_path = "Config.zon";
    const keymap_path = "Keymap.zon";
    const worlds_path = "worlds";

    var config_lock: std.Io.RwLock = .init;
    var config: Config = try .load(gpa, io, config_path);
    defer config.deinit(gpa);
    try config.save(io, config_path, &config_lock);
    defer config.save(io, config_path, &config_lock) catch |err| std.log.err("Saving config on exit failed: {any}", .{err});
    var keymap: Key.Keymap = try .load(io, gpa, keymap_path);

    try writeEmbeddedGenerators(io);
    var generators = try generator_loader.Registry.init(gpa, io, "generators");
    defer generators.deinit();

    try wio.init(.{ .allocator = gpa, .io = io, .eventFn = wio.EventQueue.eventFn });
    defer wio.deinit();

    var events: wio.EventQueue = .empty;
    defer events.deinit();

    var window = try wio.Window.create(.{ .title = "terrafinity", .event_fn_data = &events });
    defer window.destroy();
    // The fullscreen action swaps the two modes.
    var window_modes: [2]wio.WindowMode = .{ .maximized, .fullscreen };
    window.setMode(window_modes[0]);

    var input: Input = .{ .window_size = pollInitialSize(&events) };
    var vk_ctx = try VulkanContext.init(gpa, &window);
    defer vk_ctx.deinit(io);

    vk_ctx.setExtentFromWindow(input.window_size);
    try vk_ctx.createSwapchainLocked(io, config.game_config.render_options.present_mode);

    var backend = try dvui.backend.init(.{
        .io = io,
        .window = window,
        .size = input.window_size,
        .framebuffer = input.window_size,
        .gpa = gpa,
        .dev = vk_ctx.dev,
        .memory = dvui_vulkan_renderer.VkMemory.init(vk_ctx.mem_props, vk_ctx.props.limits.non_coherent_atom_size) orelse return error.NoSuitableMemory,
        .max_frames = VulkanContext.max_frames_in_flight,
        .swapchain_format = vk_ctx.swapchain_format,
        .queue_family_index = vk_ctx.queue_family_index,
    });
    defer backend.deinit();

    var ui_window = try dvui.Window.init(@src(), gpa, dvui.Backend.init(&backend), .{});
    defer ui_window.deinit();

    var game: Game = undefined;
    var test_play_error: ?anyerror = null;
    if (options.test_play != null) {
        const test_play_folder = try std.Io.Dir.path.join(gpa, &.{ worlds_path, "test_play" });
        defer gpa.free(test_play_folder);
        // Fall back to the main menu with an error dialog instead of crashing.
        game.init(io, gpa, &config.game_config, &config_lock, test_play_folder, vk_ctx, &generators) catch |err| {
            std.log.err("test play world failed to load: {s}", .{@errorName(err)});
            test_play_error = err;
        };
    }
    const test_play_loaded = options.test_play != null and test_play_error == null;
    var ui: Ui = .{
        .vk_ctx = vk_ctx,
        .config = &config,
        .config_lock = &config_lock,
        .game = &game,
        .generators = &generators,
        .menu_state = .{ .page = if (test_play_loaded) .game else .main },
        .world_error = test_play_error,
        .config_path = config_path,
        .keymap = &keymap,
        .keymap_path = keymap_path,
        .worlds_path = worlds_path,
        .config_section_states = .init(gpa),
        .ui_window = &ui_window,
        .textures = try loadTextures(io, gpa, ui_window.backend, &config.game_config.render_options.selected_pack),
    };
    defer ui.deinit(gpa);
    // The normal exit below tears the game down before the final device idle. This remains the error-path fallback.
    var game_deinitialized = false;
    defer if (!game_deinitialized and ui.menu_state.inGame()) game.deinit(io);

    const start_time: std.Io.Timestamp = .now(io, .awake);
    var swapchain_recreate_failures: u32 = 0;

    var ui_cmd_buffers: [VulkanContext.max_frames_in_flight]vk.CommandBuffer = undefined;
    try vk_ctx.dev.allocateCommandBuffers(&.{
        .command_pool = vk_ctx.ui_command_pool,
        .level = .primary,
        .command_buffer_count = VulkanContext.max_frames_in_flight,
    }, &ui_cmd_buffers);
    defer {
        vk_ctx.deviceWaitIdleLocked(io) catch |err| std.log.err("failed to wait for device idle during shutdown: {any}", .{err});
        vk_ctx.dev.freeCommandBuffers(vk_ctx.ui_command_pool, &ui_cmd_buffers);
    }

    // Null after the loop requests the automatic screenshot.
    var screenshot_after = options.screenshot_after;
    var exit_on_screenshot = false;

    while (ui.running) {
        wio.update();
        // Captured before the escape toggle, so gameplay input follows the page the events arrived on.
        const playing = ui.menu_state.playing();
        try handleEvents(io, &input, &backend, &window, &events, &ui);
        // The previous frame's text focus still holds here, since dvui resets it in `begin`.
        var action_set = input.buttons.takeActions(&keymap, ui_window.textInputRequested() != null);
        // A right-drag turns the camera, so the secondary button uses the item only on a click without a drag.
        if (input.buttons.holds(&keymap, .use_item_secondary)) action_set.remove(.use_item_secondary);
        if (input.secondary == .clicked) {
            action_set.insert(.use_item_secondary);
            input.secondary = .idle;
        }
        applyActions(action_set, &ui, &window, &window_modes);
        const frame_time: std.Io.Timestamp = .now(io, .awake);
        const elapsed_s = start_time.untilNow(io, .awake).toSeconds();

        if (options.test_play) |timeout| if (elapsed_s >= timeout) {
            std.log.info("Test play timeout reached", .{});
            break;
        };

        if (screenshot_after) |screenshot_timeout| if (elapsed_s >= screenshot_timeout) {
            std.log.info("Screenshot after timeout reached ({d}s), requesting screenshot", .{screenshot_timeout});
            vk_ctx.requestScreenshot(config.game_config.render_options.screenshot_resolution);
            screenshot_after = null;
            // Exit after the save completes when no play session owns the loop.
            exit_on_screenshot = options.test_play == null;
        };

        // A pending recreation takes the same path as an out-of-date swapchain.
        const begun = if (vk_ctx.swapchain_needs_recreate) error.OutOfDate else vk_ctx.beginFrame();
        const frame_ctx = begun catch |err| switch (err) {
            error.OutOfDate => {
                try recreateSwapchainOrFail(io, &ui, config.game_config.render_options, &swapchain_recreate_failures);
                continue;
            },
            error.SurfaceLost => return surfaceLost(err),
            error.DrawFailed => {
                std.log.err("beginFrame failed: draw error", .{});
                continue;
            },
            else => return err,
        };

        const was_in_game = ui.menu_state.inGame();
        if (was_in_game) {
            try game.frame(io, gpa, .{
                .frame_index = frame_ctx.frame_index,
                .cmd_buffer = frame_ctx.cmd_buffer,
                .output_image = vk_ctx.swapchain_images[frame_ctx.image_index].image,
                .output_view = vk_ctx.swapchain_images[frame_ctx.image_index].view,
                .swapchain_image_layout = &vk_ctx.swapchain_images[frame_ctx.image_index].layout,
            }, if (playing) &action_set else null);
        }

        try ui.recordCommandBuffer(io, gpa, &backend, ui_cmd_buffers[frame_ctx.frame_index], frame_ctx, frame_time);

        try vk_ctx.submitFrameWithExtra(io, frame_ctx, backend.takePrepass(), ui_cmd_buffers[frame_ctx.frame_index], if (was_in_game) frame_ctx.cmd_buffer else null);

        vk_ctx.present(io, frame_ctx) catch |err| switch (err) {
            // `present` already requested the recreation.
            error.OutOfDate => {},
            error.SurfaceLost => return surfaceLost(err),
            else => std.log.err("present failed: {}", .{err}),
        };

        vk_ctx.startPendingScreenshotSave(io, gpa);
        if (vk_ctx.pollScreenshotSave(io) and exit_on_screenshot) {
            std.log.info("Auto screenshot completed, exiting", .{});
            break;
        }

        switch (ui.menu_state.request) {
            .none => {},
            .game_deinit => {
                vk_ctx.deviceWaitIdleLocked(io) catch |err| std.log.err("failed to wait for device idle before game deinit: {any}", .{err});
                game.deinit(io);
                // The renderer's targets go with the game, so the next frame needs a new swapchain.
                vk_ctx.requestSwapchainRecreate();
            },
            .world_recreate => recreateWorld(io, gpa, &ui),
        }
        ui.menu_state.request = .none;

        tracy.frameMark(null);
    }
    window.disableRelativeMouse();
    // Stop every producer before waiting for idle, so no worker can submit while teardown frees GPU memory.
    if (ui.menu_state.inGame()) {
        game.deinit(io);
        game_deinitialized = true;
    }
    try vk_ctx.deviceWaitIdleLocked(io);
}

pub const Config = struct {
    game_config: Game.Options = .{},

    pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !Config {
        const file = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_only, .lock = .shared }) catch |err| switch (err) {
            error.FileNotFound => {
                std.log.info("Config file not found, creating default", .{});
                var default_config: Config = .{};
                default_config.game_config.render_options.selected_pack = try allocator.dupe(u8, "default");
                return default_config;
            },
            else => return err,
        };
        defer file.close(io);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var config = try utils.loadZon(Config, io, file, allocator, &arena);
        // `selected_pack` is the config's only slice, which `deinit` frees.
        const pack = &config.game_config.render_options.selected_pack;
        pack.* = try allocator.dupe(u8, pack.*);
        config.normalize();
        return config;
    }

    /// Clamps values that would crash or exhaust memory into the ranges the settings page allows.
    /// The config load and the settings page run it.
    pub fn normalize(self: *Config) void {
        const game_config = &self.game_config;
        const render_options = &game_config.render_options;
        game_config.lowest_level = clampTo(game_config.lowest_level, lowest_level_range);
        game_config.highest_level = @max(clampTo(game_config.highest_level, highest_level_range), game_config.lowest_level);
        game_config.lod_overlap = clampTo(game_config.lod_overlap, lod_overlap_range);
        render_options.shadow = render_options.shadow.sanitized();
        render_options.sky.star_brightness_min = clampTo(render_options.sky.star_brightness_min, star_brightness_range);
        render_options.sky.star_brightness_max = @max(clampTo(render_options.sky.star_brightness_max, star_brightness_range), render_options.sky.star_brightness_min);
        game_config.entity_style.voxel_shift = clampTo(game_config.entity_style.voxel_shift, voxel_shift_range);
        game_config.water_max_levels_moved = clampTo(game_config.water_max_levels_moved, Game.Options.water_levels_moved_range);
        game_config.voxel_cube_scale = @max(game_config.voxel_cube_scale, min_entity_size);
        game_config.player_width = @max(game_config.player_width, min_entity_size);
        game_config.player_height = @max(game_config.player_height, min_entity_size);
    }

    /// Ranges shared by `normalize` and the settings sliders.
    pub const lowest_level_range = .{ .min = -8, .max = 24 };
    pub const highest_level_range = .{ .min = 0, .max = 24 };
    pub const lod_overlap_range = .{ .min = -4, .max = 8 };
    pub const star_brightness_range = .{ .min = 0, .max = 1 };
    pub const voxel_shift_range = .{ .min = VoxelObject.min_voxel_shift, .max = VoxelObject.max_voxel_shift };
    /// Smallest player size or cube scale, in blocks.
    pub const min_entity_size: f32 = 0.01;

    fn clampTo(value: anytype, comptime range: anytype) @TypeOf(value) {
        return std.math.clamp(value, range.min, range.max);
    }

    pub fn save(self: *const Config, io: std.Io, path: []const u8, config_lock: *std.Io.RwLock) !void {
        const config_file = try std.Io.Dir.cwd().createFile(io, path, .{ .lock = .exclusive });
        defer config_file.close(io);
        var buffer: [512]u8 = undefined;
        var file_writer = config_file.writer(io, &buffer);
        {
            config_lock.lockSharedUncancelable(io);
            defer config_lock.unlockShared(io);
            // The serializer's comptime recursion check walks every option field.
            @setEvalBranchQuota(10000);
            try std.zon.stringify.serialize(self, .{}, &file_writer.interface);
        }
        try file_writer.end();
    }

    pub fn deinit(self: *const Config, allocator: std.mem.Allocator) void {
        allocator.free(self.game_config.render_options.selected_pack);
    }
};

const embedded_generators: [5]struct { file_name: []const u8, bytes: []const u8 } = .{
    .{ .file_name = "terrain.generator", .bytes = @embedFile("terrain_generator_bin") },
    .{ .file_name = "voxelgame.generator", .bytes = @embedFile("voxelgame_generator_bin") },
    .{ .file_name = "planet.generator", .bytes = @embedFile("planet_generator_bin") },
    .{ .file_name = "fractal.generator", .bytes = @embedFile("fractal_generator_bin") },
    .{ .file_name = "sponge.generator", .bytes = @embedFile("sponge_generator_bin") },
};

/// Writes every embedded generator library into `generators/`. Another running instance keeps these files mapped,
/// and truncating a mapped file kills it with a bus error, so each library goes to a uniquely named temp file that a
/// rename then swaps in: the running instance keeps the old inode.
fn writeEmbeddedGenerators(io: std.Io) !void {
    var generators_dir = try std.Io.Dir.cwd().createDirPathOpen(io, "generators", .{});
    defer generators_dir.close(io);

    for (embedded_generators) |embedded| {
        var unique: u64 = undefined;
        io.random(std.mem.asBytes(&unique));
        var tmp_buffer: [128]u8 = undefined;
        const tmp_name = std.mem.print(&tmp_buffer, "{s}.{x}.tmp", .{ embedded.file_name, unique }) catch unreachable;
        {
            const file = try generators_dir.createFile(io, tmp_name, .{});
            defer file.close(io);
            errdefer generators_dir.deleteFile(io, tmp_name) catch {};
            var buffer: [512]u8 = undefined;
            var writer = file.writer(io, &buffer);
            try writer.interface.writeAll(embedded.bytes);
            try writer.end();
        }
        errdefer generators_dir.deleteFile(io, tmp_name) catch {};
        try generators_dir.rename(tmp_name, generators_dir, embedded.file_name, io);
    }
}

/// The number of event polls to wait for the first window size before keeping the default.
const max_initial_size_polls = 100;

fn pollInitialSize(events: *wio.EventQueue) wio.Size {
    for (0..max_initial_size_polls) |_| {
        wio.update();
        while (events.pop()) |event| if (event == .size_physical) return event.size_physical;
    }
    return Input.default_size;
}

/// Loads the selected pack's menu textures. A pack that fails to load switches `selected_pack`
/// to the default pack, so a bad name cannot keep the game from starting.
fn loadTextures(io: std.Io, gpa: std.mem.Allocator, backend: dvui.Backend, selected_pack: *[]const u8) !Ui.Textures {
    const default_pack = "default";
    return Ui.Textures.load(io, gpa, backend, selected_pack.*) catch |err| {
        if (std.mem.eql(u8, selected_pack.*, default_pack)) return err;
        std.log.err("texture pack \"{s}\" failed to load ({any}), using \"{s}\"", .{ selected_pack.*, err, default_pack });
        const pack_name = try gpa.dupe(u8, default_pack);
        errdefer gpa.free(pack_name);
        const textures: Ui.Textures = try .load(io, gpa, backend, default_pack);
        gpa.free(selected_pack.*);
        selected_pack.* = pack_name;
        return textures;
    };
}

fn surfaceLost(err: anyerror) anyerror {
    std.log.err("Vulkan surface lost; windowing-layer surface recreation is not implemented", .{});
    return err;
}

/// Applies the menu, window, screenshot, and debug actions of one frame.
fn applyActions(action_set: Key.ActionSet, ui: *Ui, window: *wio.Window, window_modes: *[2]wio.WindowMode) void {
    if (action_set.contains(.escape_menu)) ui.menu_state.handleEsc();
    if (action_set.contains(.inventory)) ui.menu_state.toggleInventory();
    if (action_set.contains(.fullscreen)) {
        std.mem.swap(wio.WindowMode, &window_modes[0], &window_modes[1]);
        window.setMode(window_modes[0]);
        ui.vk_ctx.requestSwapchainRecreate();
    }
    if (action_set.contains(.screenshot)) {
        const resolution = ui.config.game_config.render_options.screenshot_resolution;
        ui.vk_ctx.requestScreenshot(resolution);
        std.log.info("Screenshot requested with resolution {s}", .{resolution.label()});
    }
    if (action_set.contains(.debug_menu)) {
        ui.menu_state.debug_info = !ui.menu_state.debug_info;
        std.log.info("Debug menu toggled: {any}", .{ui.menu_state.debug_info});
    }
}

const max_swapchain_recreate_failures: u32 = 120;

/// Recreates the swapchain. Returns an error only after `max_swapchain_recreate_failures` failures in a row.
fn recreateSwapchainOrFail(io: std.Io, ui: *Ui, render_options: Renderer.RenderOptions, consecutive_failures: *u32) !void {
    recreateSwapchain(io, ui, render_options) catch |err| {
        consecutive_failures.* += 1;
        if (consecutive_failures.* >= max_swapchain_recreate_failures) {
            std.log.err("swapchain recreation failed {d} consecutive times; last error: {}", .{ consecutive_failures.*, err });
            return err;
        }
        std.log.warn("swapchain recreation failed (attempt {d} of {d}): {}", .{ consecutive_failures.*, max_swapchain_recreate_failures, err });
        return;
    };
    consecutive_failures.* = 0;
}

/// Recreates the swapchain through the game renderer while in game, else directly for the menu.
fn recreateSwapchain(io: std.Io, ui: *Ui, render_options: Renderer.RenderOptions) !void {
    // Both paths wait for submitted frames themselves. An unlocked queueWaitIdle would race worker submits.
    const vk_ctx = ui.vk_ctx;
    if (ui.menu_state.inGame()) {
        try ui.game.vulkan_renderer.interface.recreateSwapchain(io);
    } else {
        try vk_ctx.createSwapchainLocked(io, render_options.present_mode);
    }
    vk_ctx.swapchain_needs_recreate = false;
}

/// Rebuilds the terrain world. A failure that closes the game also leaves it in the menu.
fn recreateWorld(io: std.Io, gpa: std.mem.Allocator, ui: *Ui) void {
    ui.vk_ctx.deviceWaitIdleLocked(io) catch |err| {
        std.log.err("could not wait for the GPU before terrain recreation: {any}", .{err});
        ui.terrain_recreate_error = @errorName(err);
        return;
    };
    ui.game.recreateWorld(io, gpa, ui.vk_ctx, ui.generators) catch |err| {
        std.log.err("terrain world recreation failed: {any}", .{err});
        ui.terrain_recreate_error = @errorName(err);
        switch (err) {
            error.RecreatePathAllocationFailed,
            error.RecreateConfigSaveFailed,
            error.RecreateChunkSaveFailed,
            error.RecreateStorageClearFailed,
            => {},
            else => ui.menu_state.leaveGame(),
        }
    };
}

/// Loop-thread input state carried between frames.
const Input = struct {
    buttons: Key.Buttons = .{},
    /// The secondary button's gesture: held with the pixels it traveled since it went down, or a click released
    /// without a drag, which uses the item for one frame.
    secondary: union(enum) { idle, held: f32, clicked } = .idle,
    logical_size: wio.Size = default_size,
    window_size: wio.Size = default_size,

    /// Total travel, in pixels, below which a secondary press counts as a click instead of a camera drag.
    const secondary_drag_threshold: f32 = 4;

    /// The size until the window reports its real size.
    const default_size: wio.Size = .{ .height = 480, .width = 640 };

    /// Applies a physical size, requesting the swapchain recreation only when it changed.
    fn resize(self: *Input, vk_ctx: *VulkanContext, size: wio.Size) void {
        if (std.meta.eql(self.window_size, size)) return;
        self.window_size = size;
        vk_ctx.setExtentFromWindow(size);
    }

    /// Records a press and starts a possible secondary click.
    fn pressButton(self: *Input, keymap: *const Key.Keymap, button: Key.Button) void {
        self.buttons.press(button);
        if (bindingMatches(keymap.get(.use_item_secondary), button)) self.secondary = .{ .held = 0 };
    }

    /// Records a release. A secondary release with no drag leaves one item use for this frame.
    fn releaseButton(self: *Input, keymap: *const Key.Keymap, button: Key.Button) void {
        self.buttons.release(button);
        if (!bindingMatches(keymap.get(.use_item_secondary), button)) return;
        if (self.buttons.holds(keymap, .use_item_secondary)) return;
        self.secondary = switch (self.secondary) {
            .held => |drag| if (drag <= secondary_drag_threshold) .clicked else .idle,
            else => .idle,
        };
    }
};

/// Reports whether `button` is one of `binding`'s two slots.
fn bindingMatches(binding: Key.Binding, button: Key.Button) bool {
    for (binding.buttons()) |bound| if (bound) |value| if (value == button) return true;
    return false;
}

/// The button a press or release event concerns, null for other events and unnamed keys.
fn buttonOf(event: wio.Event, comptime kind: enum { press, release }) ?Key.Button {
    return switch (event) {
        .key_press => |keys| if (kind == .press) Key.buttonFromKey(keys.physical) else null,
        .key_release => |keys| if (kind == .release) Key.buttonFromKey(keys.physical) else null,
        .mouse_press => |mouse| if (kind == .press) Key.buttonFromMouse(mouse) else null,
        .mouse_release => |mouse| if (kind == .release) Key.buttonFromMouse(mouse) else null,
        else => null,
    };
}

fn handleEvents(io: std.Io, input: *Input, backend: *dvui.backend, window: *wio.Window, events: *wio.EventQueue, ui: *Ui) !void {
    const playing = ui.menu_state.playing();
    if (playing) window.enableRelativeMouse(.{ .unaccelerated = true }) else window.disableRelativeMouse();
    if (!playing and input.secondary == .clicked) input.secondary = .idle;

    while (events.pop()) |event| {
        const pressed = buttonOf(event, .press);
        // A press bound in the editor reaches neither dvui nor gameplay, so it cannot click or open a menu.
        if (pressed) |button| if (ui.captureButton(io, button)) continue;
        _ = try backend.addEvent(ui.ui_window, event);
        if (pressed) |button| input.pressButton(ui.keymap, button);
        if (buttonOf(event, .release)) |button| input.releaseButton(ui.keymap, button);
        switch (event) {
            .unfocused => {
                input.buttons.releaseAll();
                input.secondary = .idle;
                if (ui.keyCapture()) |capture| capture.* = null;
            },
            .close => ui.running = false,
            .scroll_vertical => |scroll| if (playing) try ui.game.handleScroll(io, scroll, input.buttons.holds(ui.keymap, .change_speed)),
            .mouse_relative => |mouse| if (playing and (mouse.x != 0 or mouse.y != 0)) {
                if (input.secondary == .held) input.secondary.held += @as(f32, @floatFromInt(@abs(mouse.x))) + @as(f32, @floatFromInt(@abs(mouse.y)));
                ui.game.handleMouseMotion(io, mouse, input.buttons.holds(ui.keymap, .use_item_secondary));
            },
            .size_logical => |size| input.logical_size = size,
            .size_physical => |size| input.resize(ui.vk_ctx, size),
            .scale => |scale| {
                input.resize(ui.vk_ctx, input.logical_size.multiply(scale));
                ui.vk_ctx.requestSwapchainRecreate();
            },
            else => {},
        }
    }
}

test {
    std.testing.refAllDecls(@This());
}
