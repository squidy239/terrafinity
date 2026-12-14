const std = @import("std");

const dvui = @import("dvui");
const tracy = @import("tracy");
const vk = @import("vulkan");
const wio = @import("wio");
const zignal = @import("zignal");

const Config = @import("main.zig").Config;
const EntityTypes = @import("entity/EntityTypes.zig");
const Item = @import("entity/Item.zig");
const Game = @import("Game.zig");
const Key = @import("Key.zig");
const utils = @import("libs/utils.zig");
const Csm = @import("Renderer/vulkan/shadow/Csm.zig");
const RenderOptions = @import("Renderer.zig").RenderOptions;
const WindOptions = @import("Renderer.zig").WindOptions;
const GrassOptions = @import("Renderer.zig").GrassOptions;
const CloudOptions = @import("Renderer.zig").CloudOptions;
const VoxelObject = @import("Renderer/VoxelObject.zig");
const VulkanContext = @import("VulkanContext.zig").VulkanContext;
const World = @import("world/World.zig");
const WorldSpawn = @import("WorldSpawn.zig");
const generator_loader = @import("world/generator_loader.zig");
const generator_api = @import("world/generators/generator_api.zig");

const press_start_2p: []const u8 = @embedFile("assets/press-start-2p/PressStart2P.ttf");
const menu_background_image: []const u8 = @embedFile("assets/terrain.png");
const pixel_font = dvui.Font.array("Press Start 2P");
const Ui = @This();

const NewGameState = struct {
    spawn_config: WorldSpawn = .{},
    world_config: World.WorldConfig = .{},
    /// Chosen when the page first opens.
    generator: ?struct {
        /// Index into the generator registry.
        index: usize,
        config: *generator_api.ConfigTree,
        preset_index: usize,
    } = null,
};

const main_theme: dvui.Theme = blk: {
    const text = rgba(216, 240, 216, 255);
    const fill = rgba(16, 24, 16, 255);
    const border = rgba(77, 129, 77, 255);
    const accent = rgba(156, 204, 0, 255);
    const control_fill = rgba(44, 77, 44, 255);
    const control_hover = rgba(61, 107, 61, 255);
    const highlight_fill = rgba(0, 128, 128, 255);
    const highlight_hover = rgba(0, 160, 160, 255);
    break :blk .{
        .name = "Terrafinity",
        .dark = true,
        .embedded_fonts = &.{
            .{ .family = dvui.Font.array("Press Start 2P"), .bytes = press_start_2p },
        },
        .font_body = .find(.{ .family = "Press Start 2P", .size = 14 }),
        .font_heading = .find(.{ .family = "Press Start 2P", .size = 14 }),
        .font_title = .find(.{ .family = "Press Start 2P", .size = 24 }),
        .font_mono = .find(.{ .family = "Press Start 2P", .size = 14 }),
        .focus = accent,
        .text_select = accent,
        .fill = fill,
        .text = text,
        .border = border,
        .corner = .round(5),
        .control = .{
            .fill = control_fill,
            .fill_hover = control_hover,
            .fill_press = accent,
            .text = text,
            .text_press = .black,
            .border = accent,
        },
        .window = .{ .fill = fill },
        .highlight = .{
            .fill = highlight_fill,
            .fill_hover = highlight_hover,
            .fill_press = accent,
            .text = .white,
        },
    };
};

vk_ctx: *VulkanContext,
config: *Config,
config_lock: *std.Io.RwLock,
game: *Game,
generators: *generator_loader.Registry,
config_path: []const u8,
/// Owned by the loop thread, which reads it for input and edits it here.
keymap: *Key.Keymap,
keymap_path: []const u8,
worlds_path: []const u8,
textures: Textures,
ui_window: *dvui.Window,
/// Quit and the window close event clear it.
running: bool = true,
config_section_states: std.AutoHashMap(usize, bool),
new_game: NewGameState = .{},

/// The `world_list` entry awaiting deletion confirmation.
delete_world: ?usize = null,
terrain_recreate_error: ?[]const u8 = null,
/// A world load that failed outside the menu (test play), shown on the next frame.
world_error: ?anyerror = null,
world_list: std.ArrayList(FolderData) = .empty,
world_list_dirty: bool = true,
/// The frame saves settings edits when the menu closes, not on every edited frame.
config_dirty: bool = false,
/// Recent in-game frame times for the debug overlay's graph.
frame_times: FrameTimes = .{},

menu_state: struct {
    /// The full-screen page over the game view. `.inventory` carries the picked-up slot.
    page: union(enum) { game, main, settings: SettingsPage, newgame, esc, inventory: ?GridSlot } = .main,
    /// Preferences live beside the page so navigation never resets them. The F3 menu starts off.
    debug_info: bool = false,

    /// Work main runs after it submits the frame. Buttons on different pages set it.
    request: enum { none, game_deinit, world_recreate } = .none,
    terrain_developer_settings: bool = false,

    /// Reports whether gameplay takes input and the mouse. Only the `.game` page does, and
    /// only while the terrain developer window does not need the cursor.
    pub fn playing(self: @This()) bool {
        return self.page == .game and !self.terrain_developer_settings;
    }

    /// Reports whether a game is open, behind a page or not.
    pub fn inGame(self: @This()) bool {
        return switch (self.page) {
            .main, .newgame => false,
            .settings => |settings| settings.in_game,
            else => true,
        };
    }

    /// Leaves an open settings group for the group list. Otherwise opens the escape menu in a
    /// game, or closes it or the inventory when one is open.
    pub fn handleEsc(self: *@This()) void {
        if (self.page == .settings and self.page.settings.group != null) {
            self.page.settings.group = null;
            return;
        }
        if (!self.inGame()) return;
        self.page = switch (self.page) {
            .esc, .inventory => .game,
            else => .esc,
        };
    }

    /// Opens the inventory during play, or closes it when it is open. Other pages ignore it.
    pub fn toggleInventory(self: *@This()) void {
        self.page = switch (self.page) {
            .game => .{ .inventory = null },
            .inventory => .game,
            else => return,
        };
    }

    /// Goes back to the main menu and closes the terrain developer window.
    pub fn leaveGame(self: *@This()) void {
        self.page = .main;
        self.terrain_developer_settings = false;
    }
},

/// The menu background and item icons, uploaded once before the Ui exists.
pub const Textures = struct {
    menu_background: dvui.Texture,
    /// One icon per item type, null when the pack has no file (draw `missing_item`).
    items: std.enums.EnumArray(Item.ItemType, ?dvui.Texture) = .initFill(null),
    missing_item: dvui.Texture,

    /// Loads `packs/<pack>/items/<ItemType>.png`. A missing or undecodable file falls
    /// back to the 1x1 magenta missing texture, so a new icon file needs no code change.
    pub fn load(io: std.Io, allocator: std.mem.Allocator, backend: dvui.Backend, pack_name: []const u8) !Textures {
        var image = try zignal.Image(zignal.Rgba(u8)).loadFromBytes(io, allocator, menu_background_image);
        defer image.deinit(allocator);
        const menu_background = try createTexture(backend, image, .linear);

        const pack = try utils.openPackDir(io, allocator, pack_name, "items");
        defer allocator.free(pack.path);
        defer pack.dir.close(io);

        const missing_pixels: [4]u8 = .{ 255, 0, 255, 255 };
        const missing_item = backend.textureCreate(&missing_pixels, .{ .width = 1, .height = 1, .format = .rgba_32, .interpolation = .nearest }) catch |err| {
            backend.textureDestroy(menu_background);
            return err;
        };
        var textures: Textures = .{ .menu_background = menu_background, .missing_item = missing_item };
        errdefer textures.deinit(backend);
        for (std.enums.values(Item.ItemType)) |item_type| {
            const filename = try allocator.print("{s}.png", .{@tagName(item_type)});
            defer allocator.free(filename);
            textures.items.set(item_type, try loadItemTexture(io, allocator, backend, pack.dir, filename));
        }
        return textures;
    }

    fn deinit(self: Textures, backend: dvui.Backend) void {
        backend.textureDestroy(self.menu_background);
        for (self.items.values) |texture| {
            if (texture) |t| backend.textureDestroy(t);
        }
        backend.textureDestroy(self.missing_item);
    }

    fn createTexture(backend: dvui.Backend, image: zignal.Image(zignal.Rgba(u8)), interpolation: dvui.enums.TextureInterpolation) !dvui.Texture {
        return backend.textureCreate(image.asBytes().ptr, .{
            .width = @intCast(image.cols),
            .height = @intCast(image.rows),
            .format = .rgba_32,
            .interpolation = interpolation,
        });
    }

    fn loadItemTexture(io: std.Io, allocator: std.mem.Allocator, backend: dvui.Backend, dir: std.Io.Dir, filename: []const u8) !?dvui.Texture {
        const bytes = dir.readFileAlloc(io, filename, allocator, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => |e| return e,
        };
        defer allocator.free(bytes);

        var image = zignal.Image(zignal.Rgba(u8)).loadFromBytes(io, allocator, bytes) catch |err| {
            std.log.warn("could not decode item icon items/{s}: {any}", .{ filename, err });
            return null;
        };
        defer image.deinit(allocator);

        return try createTexture(backend, image, .nearest);
    }
};

/// Destroys the textures and frees the memory that the Ui owns.
pub fn deinit(self: *Ui, allocator: std.mem.Allocator) void {
    self.textures.deinit(self.ui_window.backend);
    if (self.new_game.generator) |selected| generator_api.free(allocator, selected.config);
    self.config_section_states.deinit();
    for (self.world_list.items) |entry| allocator.free(entry.name);
    self.world_list.deinit(allocator);
    self.* = undefined;
}

fn showWorldError(frame_time: std.Io.Timestamp, err: anyerror) void {
    var error_buffer: [65536]u8 = undefined;
    const message: []const u8 = switch (err) {
        error.RocksDBOpen => "World is already open in another instance.",
        error.OutOfMemory => "Out of memory.",
        error.ParseZon => "A ZON file in this world has an invalid format.",
        error.WorldNameMissing => "World needs a name.",
        error.WorldNameExists => "A world with this name already exists.",
        error.InvalidName => "World names can't contain '/'.",
        error.GeneratorSpawnFailed => "The generator could not find a safe spawn point.",
        else => std.mem.print(&error_buffer, "{any}", .{err}) catch unreachable,
    };
    dvui.dialog(@src(), frame_time, .{ .message = message, .title = "                There was a problem                " });
}

fn drawFrame(self: *Ui, io: std.Io, gpa: std.mem.Allocator, frame_time: std.Io.Timestamp) !void {
    const dw = tracy.Zone.begin(.{ .src = @src(), .name = "draw ui" });
    defer dw.end();

    try self.ui_window.begin(std.Io.Timestamp.now(io, .awake).toNanoseconds());
    dvui.themeSet(main_theme);
    {
        const ov = dvui.overlay(@src(), .{ .expand = .both });
        defer ov.deinit();

        if (self.terrain_recreate_error) |message| {
            dvui.dialog(@src(), frame_time, .{
                .message = message,
                .title = "Terrain recreation failed",
            });
            self.terrain_recreate_error = null;
        }

        if (self.world_error) |err| {
            showWorldError(frame_time, err);
            self.world_error = null;
        }

        const menu = &self.menu_state;
        // Recorded even while the HUD is hidden, so opening it shows recent history.
        if (menu.inGame()) self.frame_times.record(dvui.secondsSinceLastFrame());
        switch (menu.page) {
            // The HUD belongs to play. Under a page its widgets would still take that page's
            // clicks and wheel, because dvui hands an event to the first widget that matches.
            .game => {
                if (menu.debug_info) self.debugInfo();
                _ = dvui.label(@src(), "+", .{}, .{ .gravity_x = 0.5, .gravity_y = 0.5, .font = .{ .size = 32 } });
                // Play has no cursor, so the hotbar takes no clicks. The inventory page has its own.
                const column = bottomColumn();
                defer column.deinit();
                self.gridPanel(.hotbar, null);
            },
            .inventory => |*held| self.inventoryMenu(io, held),
            .esc => self.escMenu(),
            .main => self.mainPage(io, gpa) catch |err| showWorldError(frame_time, err),
            .settings => |*settings| self.settingsMenu(io, gpa, settings) catch |err| std.log.err("settingsMenu failed: {}", .{err}),
            .newgame => self.newGameMenu(io, gpa) catch |err| showWorldError(frame_time, err),
        }
        // Only an open game sets the flag, and leaving the game clears it.
        if (menu.terrain_developer_settings) self.drawTerrainDeveloperSettings(io, gpa);
    }
    _ = try self.ui_window.end(.{});
    if (self.menu_state.page == .settings or !self.config_dirty) return;
    self.config_dirty = false;
    try self.config.save(io, self.config_path, self.config_lock);
}

/// Records the UI pass over the swapchain image and moves the image to present layout.
pub fn recordCommandBuffer(
    self: *Ui,
    io: std.Io,
    gpa: std.mem.Allocator,
    backend: *dvui.backend,
    cmd: vk.CommandBuffer,
    frame_ctx: VulkanContext.FrameContext,
    frame_time: std.Io.Timestamp,
) !void {
    const vk_ctx = self.vk_ctx;
    const extent = vk_ctx.swapchain_extent;
    const target = &vk_ctx.swapchain_images[frame_ctx.image_index];
    try vk_ctx.dev.resetCommandBuffer(cmd, .{});
    try vk_ctx.dev.beginCommandBuffer(cmd, &.{ .flags = .{ .one_time_submit = true } });

    VulkanContext.transitionImageLayout(vk_ctx.dev, cmd, target.image, target.layout, .color_attachment_optimal);
    target.layout = .color_attachment_optimal;

    const color_attachment: vk.RenderingAttachmentInfo = .{
        .image_view = target.view,
        .image_layout = .color_attachment_optimal,
        .resolve_mode = .{},
        .resolve_image_layout = .undefined,
        .load_op = .load,
        .store_op = .store,
        .clear_value = .{ .color = .{ .float_32 = .{ 0, 0, 0, 0 } } },
    };
    vk_ctx.dev.cmdBeginRendering(cmd, &.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = 1,
        .p_color_attachments = (&color_attachment)[0..1],
    });

    backend.beginFrame(.{ .cmd_buffer = cmd, .extent = extent });
    defer backend.target = null;
    try self.drawFrame(io, gpa, frame_time);
    vk_ctx.dev.cmdEndRendering(cmd);

    // Opening a game in drawFrame can recreate the swapchain and free `target`, so look the image up again.
    const output = &vk_ctx.swapchain_images[frame_ctx.image_index];
    // The screenshot copy runs before the move to present layout and does that move itself.
    const copied = vk_ctx.recordRequestedScreenshot(cmd, output.image) catch |err| copied: {
        std.log.err("Screenshot copy recording failed: {any}", .{err});
        break :copied false;
    };
    if (!copied) VulkanContext.transitionImageLayout(vk_ctx.dev, cmd, output.image, .color_attachment_optimal, .present_src_khr);
    output.layout = .present_src_khr;
    try vk_ctx.dev.endCommandBuffer(cmd);
}

fn rgba(r: u8, g: u8, b: u8, a: u8) dvui.Color {
    return .{ .r = r, .g = g, .b = b, .a = a };
}

/// A flat color for the `dvui.Options` color fields.
fn solid(r: u8, g: u8, b: u8, a: u8) dvui.ColorOrGradient {
    return .{ .color = rgba(r, g, b, a) };
}

fn menuCard(src: std.lang.SourceLocation, opts: dvui.Options) *dvui.BoxWidget {
    const options: dvui.Options = .{
        .min_size_content = .all(256),
        .color_fill = solid(48, 48, 48, 255),
        .background = true,
        .corners = .all(0),
        .border = .all(8),
        .margin = .all(16),
        .gravity_y = 0.5,
        .color_border = solid(48, 77, 48, 225),
    };
    var card = dvui.widgetAlloc(dvui.BoxWidget);
    card.init(src, .{}, options.override(opts));
    if (hovered(card.data())) {
        card.data().options.margin = .all(0);
        calculateWidget(card);
    }
    card.drawBackground();
    return card;
}

/// Centered, fixed-width column shared by the settings and new-game pages.
fn pageContent(id_extra: usize) *dvui.BoxWidget {
    return dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .id_extra = id_extra,
        .max_size_content = .width(960),
        .gravity_x = 0.5,
        .padding = .{ .x = 24, .w = 24, .y = 16, .h = 16 },
    });
}

const page_fill = solid(48, 77, 84, 225);
const config_fill = solid(24, 40, 28, 255);

fn escMenu(self: *Ui) void {
    const button_options: dvui.Options = .{ .min_size_content = .width(640 * 0.75), .gravity_x = 0.5 };
    const menu = dvui.box(@src(), .{}, .{ .background = true, .color_fill = solid(0, 200, 200, 150), .expand = .both });
    defer menu.deinit();
    if (dvui.button(@src(), "Back To Game", .{}, button_options)) {
        self.menu_state.page = .game;
        return;
    }

    if (dvui.button(@src(), "Settings", .{}, button_options)) {
        self.menu_state.page = .{ .settings = .{ .in_game = true } };
        return;
    }

    if (dvui.button(@src(), "Quit", .{}, button_options)) {
        self.menu_state.leaveGame();
        self.menu_state.request = .game_deinit;
        // External changes may add or remove worlds, so refresh the list on entry.
        self.world_list_dirty = true;
    }
}

/// A ring of the last `capacity` frame times in milliseconds. `next` is the oldest entry.
const FrameTimes = struct {
    const capacity = 240;
    /// The graph's lowest y-axis top, one 60 Hz frame, so a smooth run does not magnify jitter.
    const min_graph_ms = 1000.0 / 60.0;

    ms: [capacity]f64 = @splat(0),
    next: usize = 0,

    fn record(self: *FrameTimes, seconds: f32) void {
        self.ms[self.next] = seconds * std.time.ms_per_s;
        self.next = (self.next + 1) % capacity;
    }

    /// Plots the recorded times, oldest on the left, so stalls show as spikes.
    fn draw(self: *const FrameTimes) void {
        var xs: [capacity]f64 = undefined;
        var ys: [capacity]f64 = undefined;
        // The axes are rebuilt every frame, so dvui cannot keep an auto range: set both ends.
        var max_ms: f64 = min_graph_ms;
        for (&xs, &ys, 0..) |*x, *y, age| {
            x.* = @floatFromInt(age);
            y.* = self.ms[(self.next + age) % capacity];
            max_ms = @max(max_ms, y.*);
        }
        var x_axis: dvui.PlotWidget.Axis = .{ .min = 0, .max = capacity - 1, .ticks = .{ .locations = .none } };
        var y_axis: dvui.PlotWidget.Axis = .{ .name = "ms", .min = 0, .max = max_ms };
        // The plot fills this box. A plot sized directly gets no data area.
        const frame = dvui.box(@src(), .{}, debug_panel_style.override(.{
            .expand = .horizontal,
            .min_size_content = .{ .h = 200 },
            .margin = .{ .y = 16 },
            .padding = .all(16),
        }));
        defer frame.deinit();
        dvui.plotXY(@src(), .{
            .plot_opts = .{ .title = "frame time", .x_axis = &x_axis, .y_axis = &y_axis },
            .xs = &xs,
            .ys = &ys,
            .thick = 2,
            .color = .green,
        }, .{ .expand = .both, .background = false });
    }
};

/// Background and border shared by the debug overlay's stats text and frame-time graph.
const debug_panel_style: dvui.Options = .{
    .background = true,
    .color_fill = solid(32, 32, 32, 128),
    .border = .all(8),
    .color_border = .green,
};

fn debugInfo(self: *Ui) void {
    var fmt_buffer: [16000]u8 = undefined;
    const box = dvui.box(@src(), .{}, .{});
    defer box.deinit();
    const text = dvui.textLayout(@src(), .{}, debug_panel_style.override(.{
        .padding = .{ .w = 32, .h = 32 },
    }));

    const chunk_hits = self.game.world.chunks.hits();
    const total = chunk_hits + self.game.world.chunks.misses();
    const chunk_hit_ratio: f32 = if (total == 0) 0 else @as(f32, @floatFromInt(chunk_hits)) / @as(f32, @floatFromInt(total));
    const pos: @Vector(3, i64) = @intFromFloat(@round(self.game.player().body.pos));
    const spawn: @Vector(3, i64) = @intFromFloat(@round(self.game.spawn.pos));
    const stats = self.game.vulkan_renderer.frame_stats;
    // The stats text is under 1 KB, so the 16000-byte buffer cannot overflow.
    const str = std.mem.print(
        &fmt_buffer,
        \\FPS: {d}
        \\meshes loaded: {d}
        \\meshlets drawn: {d} opaque ({d} late), {d} transparent
        \\occluded: {d} instances, {d} meshlets
        \\frustum culled: {d}
        \\faces: {d} opaque, {d} transparent, {d} shadow
        \\shadow tiles: {d} drawn, {d} valid
        \\pos: {d}, {d}, {d}
        \\spawn: {d}, {d}, {d}
        \\chunks cached: {d}
        \\grids cached: {d}
        \\entities cached: {d}
        \\chunk hit ratio: {d:.2}
        \\fluid chunks queued: {d}
        \\meshlet colors: {s}
    ,
        .{
            @trunc(self.game.debug_menu.fps),
            self.game.debug_menu.meshes.load(.unordered),
            stats.opaque_meshlets,
            stats.opaque_late_meshlets,
            stats.transparent_meshlets,
            stats.occluded_instances,
            stats.occluded_meshlets,
            stats.frustum_culled,
            stats.opaque_faces,
            stats.transparent_faces,
            stats.shadow_faces,
            stats.shadow_tiles,
            stats.shadow_valid_tiles,
            pos[0],
            pos[1],
            pos[2],
            spawn[0],
            spawn[1],
            spawn[2],
            self.game.world.chunks.count(),
            self.game.world.grids.count(),
            self.game.entity_registry.count(),
            chunk_hit_ratio,
            self.game.debug_menu.fluid_chunks,
            if (self.game.debug_overlay.meshlet_colors) "on" else "off",
        },
    ) catch unreachable;
    text.addText(str, .{ .background = false });
    text.deinit();
    self.frame_times.draw();
}

/// The settings page: a list of group buttons, or the open group's settings. Leaving the page
/// drops its edit state.
const SettingsPage = struct {
    in_game: bool,
    group: ?SettingsGroup = null,
    /// The binding slot that waits for the next button press.
    key_capture: ?Key.Slot = null,
    /// The Texture Pack row's text, kept between frames.
    pack_entry: ?[256]u8 = null,
};

const SettingsGroup = enum {
    controls,
    key_bindings,
    player,
    entities,
    rendering,
    sky,
    clouds,
    wind,
    grass,
    shadows,
    world_streaming,
    admin,

    fn title(group: SettingsGroup) []const u8 {
        return switch (group) {
            .wind => "Air and Water",
            .rendering => "Display and Camera",
            .world_streaming => "World",
            inline else => |tag| comptime itemName(@tagName(tag)),
        };
    }
};

/// The group list's headings and their buttons, in page order.
const settings_categories = [_]struct { title: []const u8, groups: []const SettingsGroup }{
    .{ .title = "Gameplay", .groups = &.{ .controls, .key_bindings, .player, .entities } },
    .{ .title = "Graphics", .groups = &.{ .rendering, .sky, .clouds, .wind, .grass, .shadows } },
    .{ .title = "World", .groups = &.{ .world_streaming, .admin } },
};

fn settingsMenu(self: *Ui, io: std.Io, allocator: std.mem.Allocator, settings: *SettingsPage) !void {
    const page = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    defer page.deinit();

    if (!settings.in_game) {
        self.sidebar();
        // A sidebar click replaces the page that `settings` points into.
        if (self.menu_state.page != .settings) return;
    }
    // A scroll area per group, so every group opens scrolled to its top.
    const scroll = dvui.scrollArea(@src(), .{ .vertical_bar = .auto }, .{
        .expand = .both,
        .background = true,
        .color_fill = page_fill,
        .id_extra = if (settings.group) |group| @backingInt(group) + 1 else 0,
    });
    defer scroll.deinit();

    const content = pageContent(0);
    defer content.deinit();

    if (settings.in_game and settings.group == null) {
        const game_mode_row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5, .padding = .{ .y = 4, .h = 4 } });
        defer game_mode_row.deinit();
        dvui.labelNoFmt(@src(), "Game Mode", .{}, .{ .gravity_y = 0.5, .padding = .{ .x = 8, .w = 8 } });
        _ = dvui.dropdownEnum(
            @src(),
            EntityTypes.Player.GameMode,
            .{ .choice = &self.game.player().game_mode },
            .{ .null_selectable = false },
            .{},
        );
    }

    try self.config_lock.lock(io);
    const first_config = self.config.*;
    self.config_lock.unlock(io);

    var working_config = first_config;
    const options = &working_config.game_config;
    options.render_options.selected_pack = try allocator.dupe(u8, first_config.game_config.render_options.selected_pack);

    if (settings.group != null) self.settingsGroupPage(io, allocator, options, settings) else {
        dvui.labelNoFmt(@src(), "Settings", .{}, .{ .font = .{ .size = 28 }, .gravity_x = 0.5 });
        settingsGroupList(settings);
    }
    try self.commitSettings(io, allocator, first_config, &working_config);
}

/// Draws the open group under its Back button and title. A Back click clears the group after it draws.
fn settingsGroupPage(self: *Ui, io: std.Io, allocator: std.mem.Allocator, options: *Game.Options, settings: *SettingsPage) void {
    const group = settings.group orelse return;
    const back = dvui.button(@src(), "< Back", .{}, .{ .margin = .{ .y = 8 } });
    defer if (back) {
        settings.group = null;
    };
    dvui.labelNoFmt(@src(), group.title(), .{}, .{ .font = .{ .size = 28 }, .gravity_x = 0.5 });
    const box = configBox(@src(), @backingInt(group), config_fill, .{ .x = 16, .w = 16, .y = 8, .h = 8 });
    defer box.deinit();
    self.drawSettingsGroup(io, allocator, options, settings);
}

/// Stores the edited copy of `first_config` and takes ownership of its pack name.
fn commitSettings(self: *Ui, io: std.Io, allocator: std.mem.Allocator, first_config: Config, working_config: *Config) !void {
    working_config.normalize();
    const first_render = &first_config.game_config.render_options;
    const render = &working_config.game_config.render_options;

    // eql matches slices by pointer, so share the pack slice and compare its content separately.
    var working_no_pack = working_config.*;
    working_no_pack.game_config.render_options.selected_pack = first_render.selected_pack;
    const config_changed = !std.meta.eql(first_config, working_no_pack) or !std.mem.eql(u8, first_render.selected_pack, render.selected_pack);
    if (config_changed) {
        // The working pack moves into config below. Free it if the lock path exits early.
        errdefer allocator.free(render.selected_pack);
        try self.config_lock.lock(io);
        allocator.free(self.config.game_config.render_options.selected_pack);
        self.config.* = working_config.*;
        self.config_lock.unlock(io);
    } else allocator.free(render.selected_pack);

    if (first_render.present_mode != render.present_mode or first_render.anti_aliasing != render.anti_aliasing) {
        self.vk_ctx.requestSwapchainRecreate();
    }
    self.config_dirty = self.config_dirty or config_changed;
}

const settings_root_id: usize = 0x73657474696e6773;

fn settingsId(path: []const u8) usize {
    return configId(settings_root_id, path);
}

const section_header_style: dvui.Options = .{
    .expand = .horizontal,
    .color_fill = solid(44, 77, 44, 255),
    .margin = .{ .y = 8 },
    .padding = .{ .y = 8, .h = 8 },
};

/// Draws a toggle header and returns whether its section draws open on this frame.
fn sectionHeader(self: *Ui, id: usize, default_open: bool, style: dvui.Options, comptime fmt: []const u8, args: anytype) bool {
    const expanded = self.config_section_states.get(id) orelse default_open;
    var title_buffer: [300]u8 = undefined;
    const marker: []const u8 = if (expanded) "[-] " else "[+] ";
    const title = std.mem.print(&title_buffer, "{s}" ++ fmt, .{marker} ++ args) catch unreachable;
    if (!dvui.button(@src(), title, .{}, style.override(.{ .expand = .horizontal, .id_extra = id }))) return expanded;
    self.config_section_states.put(id, !expanded) catch |err| std.log.warn("Ui: config section state store failed: {any}", .{err});
    return false;
}

/// Indented, framed container for a config section or array item.
fn configBox(src: std.lang.SourceLocation, id: usize, color_fill: dvui.ColorOrGradient, padding: dvui.Rect) *dvui.BoxWidget {
    return dvui.box(src, .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .id_extra = id,
        .background = true,
        .color_fill = color_fill,
        .margin = .{ .x = 12, .w = 12 },
        .padding = padding,
    });
}

/// Draws a button per settings group under its category heading. A click opens that group.
/// Admin edits the open world, so it lists only in a game.
fn settingsGroupList(settings: *SettingsPage) void {
    for (&settings_categories) |*category| {
        settingsSubheading(category.title, settingsId(category.title));
        for (category.groups) |candidate| {
            if (candidate == .admin and !settings.in_game) continue;
            const style = section_header_style.override(.{ .id_extra = @backingInt(candidate) });
            if (dvui.button(@src(), candidate.title(), .{}, style)) settings.group = candidate;
        }
    }
}

/// Draws a toggle header and returns the open section's box, or null when collapsed.
fn collapsibleSection(self: *Ui, src: std.lang.SourceLocation, label: []const u8, id: usize, default_open: bool, padding_y: f32) ?*dvui.BoxWidget {
    if (!self.sectionHeader(id, default_open, section_header_style, "{s}", .{label})) return null;
    return configBox(src, id, config_fill, .{ .x = 16, .w = 16, .y = padding_y, .h = padding_y });
}

/// A slider where the spec bounds the value on both sides, otherwise a text entry that honors whichever bound it has.
fn configNumber(comptime T: type, name: []const u8, value: *T, spec: generator_api.Spec, id: usize) void {
    const min: ?T = if (spec.min) |bound| std.math.lossyCast(T, bound) else null;
    const max: ?T = if (spec.max) |bound| std.math.lossyCast(T, bound) else null;
    if (min == null or max == null) return settingsNumber(T, name, value, min, max, id);
    if (T == f32) {
        _ = configSlider(name, value, spec, 0, 1, id);
    } else configSliderInt(name, value, spec, 0, 1, id);
}

fn configSliderInt(name: []const u8, value: anytype, spec: generator_api.Spec, min: f64, max: f64, id: usize) void {
    var float_value: f32 = @floatFromInt(value.*);
    if (!configSlider(name, &float_value, spec, min, max, id)) return;
    if (@typeInfo(@TypeOf(value.*)).int.signedness == .unsigned and float_value < 0) return;
    value.* = @intFromFloat(float_value);
}

fn settingsEnum(label: []const u8, comptime T: type, value: *T, id: usize) void {
    const row = configRow(label, id);
    defer row.deinit();
    _ = dvui.dropdownEnum(@src(), T, .{ .choice = value }, .{ .null_selectable = false }, .{ .id_extra = configId(id, "value"), .expand = .horizontal });
}

fn settingsSubheading(label: []const u8, id: usize) void {
    dvui.labelNoFmt(@src(), label, .{}, .{
        .id_extra = id,
        .font = .{ .size = 16 },
        .padding = .{ .y = 8, .h = 2 },
    });
}

/// Slider rows `.{ label, field, min, max }`, for continuous amounts the user judges by
/// dragging: sensitivities, strengths, and 0..1 blends.
fn settingsSliders(target: anytype, parent_id: usize, comptime prefix: []const u8, comptime rows: anytype) void {
    inline for (rows) |row| {
        _ = configSlider(row[0], &@field(target, row[1]), .{}, row[2], row[3], configId(parent_id, prefix ++ row[1]));
    }
}

/// Typed number rows `.{ label, field, min, max }` with a null bound left open. Text entry
/// beats a slider for counts, sizes, and wide or large-magnitude ranges, where an exact value
/// matters and a slider cannot reach it.
fn settingsNumbers(target: anytype, parent_id: usize, comptime prefix: []const u8, comptime rows: anytype) void {
    inline for (rows) |row| {
        const value = &@field(target, row[1]);
        settingsNumber(@TypeOf(value.*), row[0], value, row[2], row[3], configId(parent_id, prefix ++ row[1]));
    }
}

/// Numeric text field that writes `value` only while the text parses within the bounds.
fn settingsNumber(comptime T: type, name: []const u8, value: *T, min: ?T, max: ?T, id: usize) void {
    const row = configRow(name, id);
    defer row.deinit();
    // Finite float bounds reject overflowing input such as "1e99".
    const bounded_min: ?T = min orelse if (@typeInfo(T) == .float) -std.math.floatMax(T) else null;
    const bounded_max: ?T = max orelse if (@typeInfo(T) == .float) std.math.floatMax(T) else null;
    _ = dvui.textEntryNumber(@src(), T, .{
        .value = value,
        .placeholder = name,
        .min = bounded_min,
        .max = bounded_max,
    }, .{ .id_extra = id, .expand = .horizontal });
}

/// Checkbox rows `.{ label, field }`.
fn settingsToggles(target: anytype, parent_id: usize, comptime prefix: []const u8, comptime rows: anytype) void {
    inline for (rows) |row| {
        const id = configId(parent_id, prefix ++ row[1]);
        const checkbox_row = configRow(row[0], id);
        defer checkbox_row.deinit();
        _ = dvui.checkbox(@src(), &@field(target, row[1]), "", .{ .id_extra = configId(id, "value") });
    }
}

/// Dropdown rows `.{ label, field }`.
fn settingsEnums(target: anytype, parent_id: usize, comptime prefix: []const u8, comptime rows: anytype) void {
    inline for (rows) |row| {
        const value = &@field(target, row[1]);
        settingsEnum(row[0], @TypeOf(value.*), value, configId(parent_id, prefix ++ row[1]));
    }
}

/// Hex color rows `.{ label, field }` over `[4]f32` colors.
fn settingsColors(target: anytype, parent_id: usize, comptime prefix: []const u8, comptime rows: anytype) void {
    inline for (rows) |row| settingsColor(row[0], &@field(target, row[1]), configId(parent_id, prefix ++ row[1]));
}

/// Edits a color as one hex code. The sky writes these colors straight to a UNORM target, so a
/// byte per channel is all that reaches the screen. Alpha stays untouched: the shaders read `.xyz`.
fn settingsColor(name: []const u8, color: *[4]f32, id: usize) void {
    const row = configRow(name, id);
    defer row.deinit();
    var hex_value: dvui.Color = .{ .r = colorByte(color[0]), .g = colorByte(color[1]), .b = colorByte(color[2]) };
    const result = dvui.textEntryColor(@src(), .{ .value = &hex_value, .allow_alpha = false }, .{
        .id_extra = id,
        .expand = .horizontal,
    });
    if (!result.changed) return;
    const bytes: [3]u8 = .{ hex_value.r, hex_value.g, hex_value.b };
    for (color[0..3], bytes) |*channel, byte| channel.* = @as(f32, @floatFromInt(byte)) / 255;
}

/// One 0..1 color channel as the byte the hex field shows.
fn colorByte(channel: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(channel, 0, 1) * 255));
}

fn drawTerrainDeveloperSettings(self: *Ui, io: std.Io, allocator: std.mem.Allocator) void {
    var open = true;
    const window = dvui.floatingWindow(
        @src(),
        .{ .modal = false, .resize = .none, .open_flag = &open },
        .{ .max_size_content = .{ .w = 760, .h = 720 } },
    );
    defer window.deinit();

    window.dragAreaSet(dvui.windowHeader(.{ .title = "Terrain Developer Settings", .open_flag = &open }));
    if (!open) {
        self.menu_state.terrain_developer_settings = false;
        return;
    }

    const contents = dvui.scrollArea(@src(), .{ .vertical_bar = .auto }, .{ .expand = .both });
    defer contents.deinit();

    terrainDeleteWarning();

    const generator = &self.game.generator;
    dvui.labelNoFmt(@src(), generator.generator.info.name, .{}, .{ .font = .{ .size = 20 }, .gravity_x = 0.5 });
    if (generator.generator.info.description.len > 0) {
        dvui.labelNoFmt(@src(), generator.generator.info.description, .{}, .{ .gravity_x = 0.5, .padding = .{ .y = 4, .h = 8 } });
    }
    drawConfigTree(self, allocator, generator.config);

    if (self.game.spawn.found) {
        dvui.labelNoFmt(@src(), "World spawn is set. Clearing it re-picks on the next world load.", .{}, .{ .gravity_x = 0.5, .padding = .{ .y = 4, .h = 4 } });
    }
    if (dvui.button(@src(), "Reset World Spawn", .{}, .{
        .expand = .horizontal,
        .margin = .{ .y = 4 },
        .padding = .{ .y = 12, .h = 12 },
    })) {
        self.game.resetSpawn(io) catch |err| std.log.err("reset world spawn failed to save: {any}", .{err});
    }
    if (dvui.button(@src(), "Recreate World", .{}, .{
        .expand = .horizontal,
        .color_fill = .red,
        .margin = .{ .y = 12 },
        .padding = .{ .y = 12, .h = 12 },
    })) {
        self.menu_state.request = .world_recreate;
    }
    if (dvui.button(@src(), "Close", .{}, .{ .gravity_x = 0.5, .margin = .{ .y = 8 } })) {
        self.menu_state.terrain_developer_settings = false;
    }
}

fn terrainDeleteWarning() void {
    const warning = dvui.box(@src(), .{ .dir = .vertical }, .{
        .expand = .horizontal,
        .background = true,
        .color_fill = solid(96, 24, 24, 255),
        .border = .all(4),
        .color_border = .red,
        .padding = .{ .x = 16, .w = 16, .y = 12, .h = 12 },
        .margin = .{ .y = 8 },
    });
    defer warning.deinit();

    dvui.labelNoFmt(@src(), "WARNING: THIS WILL DELETE THE WORLD", .{}, .{
        .font = .{ .size = 18 },
        .color_fill = .white,
        .gravity_x = 0.5,
    });
    dvui.labelNoFmt(@src(), "Recreating the terrain permanently deletes this world's saved chunks and regenerates them from the settings below.", .{}, .{
        .color_fill = .white,
        .gravity_x = 0.5,
        .padding = .{ .y = 8, .h = 8 },
    });
}

/// Binds `button` to the slot waiting for a press, or cancels the wait on Escape.
/// Returns true when the editor uses the press.
pub fn captureButton(self: *Ui, io: std.Io, button: Key.Button) bool {
    const capture = self.keyCapture() orelse return false;
    const slot = capture.* orelse return false;
    capture.* = null;
    if (button == .escape) return true;
    self.keymap.binding(slot.action).slot(slot.which).* = button;
    self.saveKeymap(io);
    return true;
}

/// The settings page's binding slot that waits for a press, or null on other pages.
pub fn keyCapture(self: *Ui) ?*?Key.Slot {
    return if (self.menu_state.page == .settings) &self.menu_state.page.settings.key_capture else null;
}

fn saveKeymap(self: *Ui, io: std.Io) void {
    self.keymap.save(io, self.keymap_path) catch |err| std.log.err("saving keymap failed: {any}", .{err});
}

const ButtonUses = std.enums.EnumArray(Key.Button, u8);

/// Counts the slots each button fills, so the editor can mark buttons that trigger several actions.
fn buttonUses(keymap: *const Key.Keymap) ButtonUses {
    var uses: ButtonUses = .initFill(0);
    for (std.enums.values(Key.Action)) |action| {
        for (keymap.get(action).buttons()) |maybe_button| {
            if (maybe_button) |button| uses.getPtr(button).* += 1;
        }
    }
    return uses;
}

/// Width of one binding column, so the header lines up with the key buttons below it.
const binding_column_width = 240;

fn drawKeyBindings(self: *Ui, io: std.Io) void {
    keyBindingsHelp();
    keyBindingsHeader();
    const uses = buttonUses(self.keymap);
    var changed = false;
    for (std.enums.values(Key.Action)) |action| changed = self.bindingRow(action, &uses) or changed;
    if (dvui.button(@src(), "Reset All", .{}, .{ .gravity_x = 0.5, .margin = .{ .y = 8 } })) {
        self.keymap.* = .{};
        changed = true;
    }
    if (changed) self.saveKeymap(io);
}

fn keyBindingsHelp() void {
    const help = dvui.textLayout(@src(), .{}, .{ .expand = .horizontal, .background = false, .padding = .{ .y = 4, .h = 8 } });
    defer help.deinit();
    help.addText("Each action has a primary key and an alternate key. Either key triggers the action. " ++
        "Click a key, then press the new key or mouse button. Press Escape to cancel. " ++
        "A red key triggers more than one action.", .{});
}

fn keyBindingsHeader() void {
    const header = configRow("Action", settingsId("keymap.header"));
    defer header.deinit();
    for (std.enums.values(Key.Binding.Which)) |which| {
        const column = dvui.box(@src(), .{}, .{ .id_extra = @backingInt(which), .min_size_content = .width(binding_column_width) });
        defer column.deinit();
        var title_buffer: [16]u8 = undefined;
        dvui.labelNoFmt(@src(), titleCase(@tagName(which), &title_buffer), .{}, .{ .gravity_x = 0.5 });
    }
}

/// Draws one action's label, both slots, and its reset button. Returns whether the binding changed.
fn bindingRow(self: *Ui, action: Key.Action, uses: *const ButtonUses) bool {
    const id = configId(settingsId("keymap"), @tagName(action));
    var label_buffer: [64]u8 = undefined;
    const row = configRow(titleCase(@tagName(action), &label_buffer), id);
    defer row.deinit();

    const binding = self.keymap.binding(action);
    var changed = false;
    for (std.enums.values(Key.Binding.Which)) |which| {
        changed = self.bindingSlot(.{ .action = action, .which = which }, binding.slot(which), uses, configId(id, @tagName(which))) or changed;
    }
    if (dvui.button(@src(), "Reset", .{}, .{ .id_extra = configId(id, "reset"), .gravity_y = 0.5 })) {
        binding.* = Key.Keymap.get(.{}, action);
        changed = true;
    }
    return changed;
}

/// Draws a slot button that waits for a press when clicked, plus its clear button. Returns true when the user clears the slot.
fn bindingSlot(self: *Ui, slot: Key.Slot, button: *?Key.Button, uses: *const ButtonUses, id: usize) bool {
    const column = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = id, .min_size_content = .width(binding_column_width), .gravity_y = 0.5 });
    defer column.deinit();
    var name_buffer: [64]u8 = undefined;
    // Binding slots only draw on the settings page.
    const capture = self.keyCapture().?;
    const text = if (std.meta.eql(capture.*, slot)) "Press a key..." else if (button.*) |bound| titleCase(@tagName(bound), &name_buffer) else "Unbound";
    const conflict = if (button.*) |bound| uses.get(bound) > 1 else false;
    if (dvui.button(@src(), text, .{}, .{
        .id_extra = id,
        .expand = .horizontal,
        .gravity_y = 0.5,
        .color_fill = if (conflict) .red else null,
    })) capture.* = slot;
    if (!dvui.button(@src(), "x", .{}, .{ .id_extra = configId(id, "clear"), .gravity_y = 0.5 })) return false;
    button.* = null;
    return true;
}

fn drawSettingsGroup(self: *Ui, io: std.Io, allocator: std.mem.Allocator, options: *Game.Options, settings: *SettingsPage) void {
    const render_options = &options.render_options;
    switch (settings.group.?) {
        .controls => settingsNumbers(options, settings_root_id, "controls.", .{
            .{ "Mouse Sensitivity", "mouse_sensitivity", 0, null },
            .{ "Scroll Sensitivity", "scroll_sensitivity", 0, null },
        }),
        .key_bindings => self.drawKeyBindings(io),
        .player => self.drawPlayerSettings(options),
        .entities => self.drawEntitySettings(options),
        .rendering => self.drawRenderingSettings(io, allocator, render_options, &settings.pack_entry),
        .sky => self.drawSkySettings(render_options),
        .clouds => self.drawCloudSettings(&render_options.clouds),
        .wind => self.drawWindSettings(&render_options.wind),
        .grass => self.drawGrassSettings(&render_options.grass),
        .shadows => self.drawShadowSettings(&render_options.shadow),
        .world_streaming => self.drawStreamingSettings(options),
        .admin => self.drawAdminSettings(),
    }
}

/// Draws the page's collapsed-by-default section for settings most players never touch.
fn advancedSection(self: *Ui, src: std.lang.SourceLocation, page: []const u8) ?*dvui.BoxWidget {
    var id_buffer: [64]u8 = undefined;
    return self.collapsibleSection(src, "Advanced", settingsId(std.mem.print(&id_buffer, "{s}.advanced", .{page}) catch unreachable), false, 8);
}

/// The open world's own settings. The group list shows Admin only while a game is open.
fn drawAdminSettings(self: *Ui) void {
    if (dvui.button(@src(), "Terrain Developer Settings", .{}, .{ .margin = .{ .y = 8 } })) {
        self.menu_state.terrain_developer_settings = true;
    }
    dvui.labelNoFmt(@src(), "Shrinking a grid deletes the items that no longer fit.", .{}, .{ .font = .{ .size = 16 }, .color_text = .red, .padding = .{ .x = 8, .w = 8 } });
    const Sizes = Game.GridSizes;
    const current = self.game.gridSizes();
    var sizes = current;
    settingsNumbers(&sizes, settings_root_id, "admin.", .{
        .{ "Hotbar Width", "hotbar_width", Sizes.hotbar_width_range.min, Sizes.hotbar_width_range.max },
        .{ "Hotbar Height", "hotbar_height", Sizes.height_range.min, Sizes.height_range.max },
        .{ "Inventory Width", "inventory_width", Sizes.inventory_width_range.min, Sizes.inventory_width_range.max },
        .{ "Inventory Height", "inventory_height", Sizes.height_range.min, Sizes.height_range.max },
    });
    if (std.meta.eql(sizes, current)) return;
    self.game.setGridSizes(sizes) catch |err| std.log.err("resizing the player's grids failed: {any}", .{err});
}

fn drawPlayerSettings(self: *Ui, options: *Game.Options) void {
    settingsSubheading("Body", settingsId("player.body"));
    settingsNumbers(options, settings_root_id, "player.", .{
        // Only a positive size is a box. A zero or negative one would collide with nothing.
        .{ "Width (blocks)", "player_width", Config.min_entity_size, null },
        .{ "Height (blocks)", "player_height", Config.min_entity_size, null },
    });

    settingsSubheading("Movement", settingsId("player.movement"));
    settingsNumbers(options, settings_root_id, "player.", .{
        .{ "Movement Speed (blocks/s)", "move_speed", 0, null },
        .{ "Sprint Multiplier", "sprint_multiplier", 1, null },
        .{ "Jump Height (blocks)", "jump_height", 0, null },
    });

    settingsSubheading("Sphere Tool", settingsId("player.tools"));
    settingsNumbers(options, settings_root_id, "player.", .{.{ "Size (cells)", "sphere_size", 1, null }});
    settingsEnums(options, settings_root_id, "player.", .{.{ "Block", "sphere_block" }});

    if (self.advancedSection(@src(), "player")) |advanced| {
        defer advanced.deinit();
        settingsNumbers(options, settings_root_id, "player.", .{
            .{ "Step Height (blocks)", "step_height", 0, null },
            .{ "Step Climb Speed (blocks/s)", "step_climb_speed", 0.1, null },
        });
    }
}

/// One paint per model, and the resolution every entity shares.
fn drawEntitySettings(self: *Ui, options: *Game.Options) void {
    const style = &options.entity_style;
    // One section per model, so a new model gets its paint settings without UI changes.
    inline for (comptime std.enums.values(VoxelObject.EntityModel)) |model| {
        const id = settingsId("entities." ++ @tagName(model));
        settingsSubheading(comptime itemName(@tagName(model)), id);
        const paint = &@field(style.paints, @tagName(model));
        settingsToggles(paint, id, "", .{.{ "Use Model Texture", "textured" }});
        settingsEnums(paint, id, "", .{.{ "Block", "block" }});
        if (model == .rolling_cube) settingsNumbers(options, id, "", .{.{ "Scale", "voxel_cube_scale", Config.min_entity_size, null }});
    }

    if (self.advancedSection(@src(), "entities")) |advanced| {
        defer advanced.deinit();
        settingsNumbers(style, settings_root_id, "entities.", .{
            .{ "Resolution (log2 voxels per block)", "voxel_shift", Config.voxel_shift_range.min, Config.voxel_shift_range.max },
        });
        settingsToggles(style, settings_root_id, "entities.", .{.{ "Snap Voxels To World Grid", "snap_to_grid" }});
    }
}

fn drawStreamingSettings(self: *Ui, options: *Game.Options) void {
    settingsSubheading("Render Distance", settingsId("streaming.distance"));
    settingsNumbers(options, settings_root_id, "streaming.", .{
        .{ "Horizontal (chunks)", "render_distance_x", 6, null },
        .{ "Vertical (chunks)", "render_distance_y", 6, null },
    });

    settingsSubheading("Water Flow", settingsId("streaming.water_flow"));
    settingsNumbers(options, settings_root_id, "streaming.", .{.{ "Updates Per Second (0 pauses)", "water_update_hz", 0, null }});
    settingsToggles(options, settings_root_id, "streaming.", .{.{ "Infinite Fluid", "infinite_fluid" }});

    settingsSubheading("Saving", settingsId("streaming.saving"));
    settingsEnums(options, settings_root_id, "streaming.", .{.{ "Save Mode", "save_mode" }});

    if (self.advancedSection(@src(), "streaming")) |advanced| {
        defer advanced.deinit();
        settingsSubheading("Detail Levels", settingsId("streaming.detail"));
        settingsNumbers(options, settings_root_id, "streaming.", .{
            .{ "Minimum Detail Level", "lowest_level", Config.lowest_level_range.min, Config.lowest_level_range.max },
            .{ "Maximum Detail Level", "highest_level", Config.highest_level_range.min, Config.highest_level_range.max },
            .{ "LOD Overlap (chunks)", "lod_overlap", Config.lod_overlap_range.min, Config.lod_overlap_range.max },
        });
        settingsSubheading("Timing", settingsId("streaming.timing"));
        settingsNumbers(options, settings_root_id, "streaming.", .{
            .{ "Mesh Unload Interval (ms)", "mesh_unload_frequency_ms", 1, null },
            .{ "Autosave Interval (ms)", "save_frequency_ms", 1, null },
            .{ "Water Levels Moved Per Update", "water_max_levels_moved", Game.Options.water_levels_moved_range.min, Game.Options.water_levels_moved_range.max },
        });
        settingsSubheading("Cache Budgets (bytes)", settingsId("streaming.caches"));
        settingsNumbers(options, settings_root_id, "streaming.", .{
            .{ "Terrain Height Cache", "terrain_height_cache_bytes", 1, null },
            .{ "Chunk Cache", "chunk_cache_bytes", 1, null },
            .{ "Grid Cache", "grid_cache_bytes", 1, null },
            .{ "Entity Cache", "entity_cache_bytes", 1, null },
        });
    }
}

fn drawRenderingSettings(self: *Ui, io: std.Io, allocator: std.mem.Allocator, render_options: *RenderOptions, pack_entry: *?[256]u8) void {
    settingsSubheading("Camera", settingsId("rendering.camera"));
    // A field of view of 180 degrees or more has no projection.
    settingsNumbers(render_options, settings_root_id, "rendering.", .{.{ "Field of View (degrees)", "fov", 1, 179 }});

    settingsSubheading("Display", settingsId("rendering.display"));
    settingsEnums(render_options, settings_root_id, "rendering.", .{
        .{ "Presentation Mode", "present_mode" },
        .{ "Anti Aliasing", "anti_aliasing" },
    });
    texturePackField(io, allocator, pack_entry, &render_options.selected_pack);

    settingsSubheading("Screenshots", settingsId("rendering.screenshots"));
    settingsEnums(render_options, settings_root_id, "rendering.", .{.{ "Resolution", "screenshot_resolution" }});
    dvui.labelNoFmt(@src(), "Press F2 to take a screenshot. It is saved as a PNG in the screenshots folder.", .{}, .{ .padding = .{ .y = 4, .h = 4 } });

    if (self.advancedSection(@src(), "rendering")) |advanced| {
        defer advanced.deinit();
        settingsToggles(render_options, settings_root_id, "rendering.", .{
            .{ "See Through Transparent Blocks", "inside_transparent" },
            .{ "Occlusion Culling", "occlusion_culling" },
        });
    }
}

fn skySection(self: *Ui, comptime name: []const u8, default_open: bool) ?*dvui.BoxWidget {
    return self.collapsibleSection(@src(), comptime itemName(name), settingsId("sky." ++ name), default_open, 8);
}

fn drawSkySettings(self: *Ui, render_options: *RenderOptions) void {
    const sky = &render_options.sky;
    if (self.skySection("light", true)) |box| {
        defer box.deinit();
        settingsNumbers(render_options, settings_root_id, "sky.", .{.{ "Day/Night Cycle Length (seconds)", "day_length_sec", 0.001, null }});
        settingsNumbers(sky, settings_root_id, "sky.", .{
            .{ "Ambient (light in shadow)", "ambient", 0, null },
            .{ "Sun Brightness", "sun_brightness", 0, null },
            .{ "Moon Brightness", "moon_brightness", 0, null },
        });
    }

    if (self.skySection("sun", false)) |box| {
        defer box.deinit();
        settingsNumbers(sky, settings_root_id, "sky.", .{.{ "Size (radians)", "sun_angular_radius", 0, null }});
        settingsColors(sky, settings_root_id, "sky.", .{.{ "Color", "sun_color" }});
    }

    if (self.skySection("moon", false)) |box| {
        defer box.deinit();
        settingsNumbers(sky, settings_root_id, "sky.", .{.{ "Size (radians)", "moon_angular_radius", 0, null }});
        settingsSliders(sky, settings_root_id, "sky.", .{.{ "Phase (lit fraction)", "moon_phase", 0, 1 }});
        settingsColors(sky, settings_root_id, "sky.", .{.{ "Color", "moon_color" }});
    }

    if (self.skySection("atmosphere", false)) |box| {
        defer box.deinit();
        settingsColors(sky, settings_root_id, "sky.", .{
            .{ "Zenith", "zenith_color" },
            .{ "Horizon", "horizon_color" },
            .{ "Ground", "ground_color" },
        });
    }

    if (self.skySection("stars", false)) |box| {
        defer box.deinit();
        settingsNumbers(sky, settings_root_id, "sky.", .{.{ "Density", "star_density", 0, null }});
    }

    if (self.advancedSection(@src(), "sky")) |advanced| {
        defer advanced.deinit();
        const star_range = Config.star_brightness_range;
        settingsNumbers(sky, settings_root_id, "sky.", .{
            .{ "Sun Disc Brightness (sky only)", "sun_intensity", 0, null },
            .{ "Sun Glow Strength", "sun_glow_power", 0, null },
            .{ "Sun Resolution (pixels across)", "sun_pixels", 1, null },
            .{ "Horizon Transition", "transition_power", 0, null },
            .{ "Star Brightness Minimum", "star_brightness_min", star_range.min, star_range.max },
            .{ "Star Brightness Maximum", "star_brightness_max", star_range.min, star_range.max },
            .{ "Star Pattern Seed", "star_seed", 0, null },
        });
        settingsColors(sky, settings_root_id, "sky.", .{ .{ "Sun Glow", "sun_glow_color" }, .{ "Sun Scattering", "sun_scatter" } });
    }
}

fn drawWindSettings(self: *Ui, wind: *WindOptions) void {
    settingsNumbers(wind, settings_root_id, "wind.", .{
        .{ "Wind Speed (m/s: 3 calm, 7 breeze, 12 strong, 20 gale)", "speed", 0, null },
        .{ "Wave Size (blocks, longest waves)", "wave_size", 0.5, null },
    });
    if (self.advancedSection(@src(), "wind")) |advanced| {
        defer advanced.deinit();
        // Above this gain every octave adds more than the one before and the waves diverge.
        settingsSliders(wind, settings_root_id, "wind.", .{.{ "Choppiness (smooth swell to fine chop)", "choppiness", 0.2, 0.9 }});
        settingsNumbers(wind, settings_root_id, "wind.", .{
            .{ "Wave Speed", "wave_speed", 0, null },
            .{ "Turbulence (blocks the waves bend)", "turbulence", 0, null },
        });
    }
}

fn drawCloudSettings(self: *Ui, clouds: *CloudOptions) void {
    settingsToggles(clouds, settings_root_id, "clouds.", .{ .{ "Enabled", "enabled" }, .{ "Shadows (clouds dim the sunlight below)", "shadows" } });
    settingsSliders(clouds, settings_root_id, "clouds.", .{.{ "Coverage", "coverage", 0, 1 }});
    settingsNumbers(clouds, settings_root_id, "clouds.", .{
        .{ "Base Altitude (blocks)", "base_altitude", null, null },
        .{ "Top Altitude (blocks)", "top_altitude", null, null },
        .{ "Density (how thick the cloud volume is)", "density", 0, null },
        .{ "Cloud Distance (blocks)", "radius", 0, null },
        .{ "Shadow Strength (0 none, higher is darker)", "shadow_strength", 0, null },
    });
    settingsSliders(clouds, settings_root_id, "clouds.", .{.{ "Light Through Clouds (0 none gets through, 1 all)", "light_transmission", 0, 1 }});

    const advanced = self.advancedSection(@src(), "clouds") orelse return;
    defer advanced.deinit();
    settingsSubheading("Shape", settingsId("clouds.shape"));
    settingsNumbers(clouds, settings_root_id, "clouds.", .{
        .{ "Feature Size (blocks)", "feature_size", 1, null },
        .{ "Noise Octaves (finer detail)", "octaves", 1, CloudOptions.max_octaves },
        .{ "Bottom Extension (multiple of each column's noise height)", "bottom_extension", 0, null },
        .{ "Morph Time (seconds per noise time step; higher changes shape slower)", "morph_seconds", 0.1, null },
    });
    settingsSubheading("Flow", settingsId("clouds.flow"));
    settingsNumbers(clouds, settings_root_id, "clouds.", .{
        .{ "Flow Speed (blocks per second)", "flow_speed", 0, null },
        .{ "Flow Eddy Size (voxels of each level)", "flow_size", 1, null },
        .{ "Flow Octaves (finer eddies)", "flow_octaves", 1, CloudOptions.max_octaves },
        .{ "Flow Change Time (seconds per flow time step)", "flow_seconds", 0.1, null },
        .{ "Flow Trace Cycle (seconds clouds follow the flow before blending into a fresh trace)", "flow_cycle_seconds", 0.1, null },
    });
    settingsSubheading("Detail Levels (one fewer subdivision each, down to the end level)", settingsId("clouds.lod"));
    settingsNumbers(clouds, settings_root_id, "clouds.", .{
        .{ "Voxel Subdivisions (0 = 1 block, +1 halves the size, -1 = 2 blocks)", "subdivisions", CloudOptions.min_subdivisions, CloudOptions.max_subdivisions },
        .{ "End Level (subdivisions of the farthest level)", "end_subdivisions", CloudOptions.min_subdivisions, CloudOptions.max_subdivisions },
        .{ "Nearest Level Radius (blocks)", "lod_near_radius", 0, null },
        .{ "Lattice Spacing (cubes of each level between interpolated noise points)", "lattice_spacing", 0.001, null },
    });
    settingsSliders(clouds, settings_root_id, "clouds.", .{.{ "Split Lambda (0 even, 1 logarithmic)", "lod_lambda", 0, 1 }});
}

fn drawGrassSettings(self: *Ui, grass: *GrassOptions) void {
    settingsToggles(grass, settings_root_id, "grass.", .{ .{ "Enabled", "enabled" }, .{ "Side Grass (blades out of block sides)", "side_grass" } });
    settingsNumbers(grass, settings_root_id, "grass.", .{
        .{ "Density (share of a face the blade roots cover)", "density", 0, null },
        .{ "Height (blocks)", "height", null, null },
        .{ "Sway (blocks)", "sway", null, null },
        .{ "Grass Distance (blocks)", "radius", 0, null },
    });

    const advanced = self.advancedSection(@src(), "grass") orelse return;
    defer advanced.deinit();
    settingsSliders(grass, settings_root_id, "grass.", .{.{ "Side Droop (share of a side blade's length its tip sags)", "side_droop", 0, 1 }});

    settingsSubheading("Detail Levels (one fewer subdivision each, down to the end level)", settingsId("grass.lod"));
    settingsNumbers(grass, settings_root_id, "grass.", .{
        .{ "Voxel Subdivisions (0 = 1 block, +1 halves the size, -1 = 2 blocks)", "subdivisions", GrassOptions.min_subdivisions, GrassOptions.max_subdivisions },
        .{ "End Level (subdivisions of the farthest level)", "end_subdivisions", GrassOptions.min_subdivisions, GrassOptions.max_subdivisions },
        .{ "Nearest Level Radius (blocks)", "lod_near_radius", 0, null },
    });
    settingsSliders(grass, settings_root_id, "grass.", .{.{ "Split Lambda (0 even, 1 logarithmic)", "lod_lambda", 0, 1 }});

    settingsSubheading("Wind", settingsId("grass.wind"));
    settingsNumbers(grass, settings_root_id, "grass.", .{
        .{ "Direction Size (blocks leaning one way)", "direction_size", 1, null },
        .{ "Direction Change Speed", "direction_speed", 0, null },
        .{ "Gust Size (blocks)", "gust_size", 1, null },
        .{ "Gust Speed", "gust_speed", 0, null },
        .{ "Noise Octaves (finer detail)", "wind_octaves", 1, GrassOptions.max_octaves },
        .{ "Sway Distance (blocks; past it blades do not sway)", "sway_radius", 0, null },
        .{ "Per-Block Sway Distance (blocks; past it a block's blades lean together)", "block_sway_radius", 0, null },
    });
    settingsSliders(grass, settings_root_id, "grass.", .{
        .{ "Gust Strength (0 steady, 1 calm between gusts)", "gust_strength", 0, 1 },
        .{ "Underwater Wind (share of the wind under water)", "underwater_wind", 0, 1 },
    });
}

fn drawShadowSettings(self: *Ui, shadow: *Csm.ShadowConfig) void {
    settingsToggles(shadow, settings_root_id, "shadows.", .{.{ "Enabled", "enabled" }});
    settingsSliders(shadow, settings_root_id, "shadows.", .{.{ "Shadow Opacity", "shadow_strength", 0, 1 }});
    settingsNumbers(shadow, settings_root_id, "shadows.", .{
        .{ "Shadow Distance (blocks)", "max_shadow_distance", 1, null },
        .{ "Blur Radius (blocks)", "blur_radius", 0, null },
        .{ "Pixelation (blocks)", "shadow_pixel_size", 0, null },
    });

    const advanced = self.advancedSection(@src(), "shadows") orelse return;
    defer advanced.deinit();
    const root_id = settingsId("shadows.advanced");
    settingsSubheading("Cascades", configId(root_id, "cascades"));
    settingsNumbers(shadow, settings_root_id, "shadows.", .{
        .{ "Cascade Count", "cascade_count", 1, Csm.max_cascades },
        .{ "Lowest Shadow Level", "lowest_shadow_level", -4, 24 },
        .{ "Shadow Map Resolution (texels)", "shadow_map_size", Csm.min_map_size, Csm.max_map_size },
        .{ "Redraw Budget (ms)", "shadow_budget_ms", Csm.min_budget_ms, null },
    });
    settingsSliders(shadow, settings_root_id, "shadows.", .{
        .{ "Cascade Blend", "cascade_blend", 0, 1 },
        .{ "Outer Fade", "last_cascade_fade", 0, 1 },
    });
    settingsEnums(shadow, root_id, "", .{.{ "Depth Format", "depth_format" }});
    settingsSliders(shadow, root_id, "", .{.{ "Distribution Balance", "pssm_lambda", 0, 1 }});
    settingsNumbers(shadow, root_id, "", .{
        .{ "Nearest Cascade Radius (blocks)", "min_split_radius", 1, null },
        .{ "Tile Size (texels)", "shadow_tile_size", Csm.min_tile_size, null },
    });

    settingsSubheading("Sun Tracking", configId(root_id, "relatch"));
    settingsSliders(shadow, root_id, "", .{.{ "Relatch Distribution", "relatch_lambda", 0, 1 }});
    settingsNumbers(shadow, root_id, "", .{
        .{ "Nearest Relatch (frames)", "relatch_min_frames", 1, null },
        .{ "Farthest Relatch (frames)", "relatch_max_frames", 1, null },
        .{ "Min Sun Movement (texels)", "light_step_texels", 0, null },
    });

    settingsSubheading("Shadow Bias", configId(root_id, "bias"));
    settingsNumbers(shadow, root_id, "", .{
        .{ "Constant Bias", "depth_bias_constant", null, null },
        .{ "Slope Bias", "depth_bias_slope", null, null },
        .{ "Bias Clamp", "depth_bias_clamp", 0, null },
        .{ "Normal Bias", "normal_bias_scale", 0, null },
    });

    settingsSubheading("Limits", configId(root_id, "limits"));
    settingsNumbers(shadow, root_id, "", .{
        .{ "Minimum Sun Elevation (degrees)", "min_sun_elevation_deg", 0, null },
        .{ "Maximum Depth Range (blocks)", "max_depth_range", 1, null },
        .{ "Minimum Chunk Size (texels)", "min_chunk_texels", 0, null },
    });
    settingsToggles(shadow, root_id, "", .{.{ "Debug Cascade Colors", "debug_cascade_colors" }});
}

/// Edits the pack name in `pack_entry` and commits it to `selected_pack` only once it names a
/// pack that opens, since the game loads the pack at startup and on every world load.
fn texturePackField(io: std.Io, allocator: std.mem.Allocator, pack_entry: *?[256]u8, selected_pack: *[]const u8) void {
    if (pack_entry.* == null) {
        pack_entry.* = @splat(0);
        const len = @min(selected_pack.len, pack_entry.*.?.len - 1);
        @memcpy(pack_entry.*.?[0..len], selected_pack.*[0..len]);
    }
    const entry = &pack_entry.*.?;
    const id = settingsId("rendering.selected_pack");
    const text = configTextRow("Texture Pack", entry, id);
    if (std.mem.eql(u8, text, selected_pack.*)) return;
    if (!packOpens(io, allocator, text)) {
        dvui.labelNoFmt(@src(), "No texture pack with this name. The previous pack stays selected.", .{}, .{ .id_extra = id, .color_text = .red, .padding = .{ .x = 8, .w = 8 } });
        return;
    }
    const pack_name = allocator.dupe(u8, text) catch |err| {
        std.log.err("selecting texture pack failed: {any}", .{err});
        return;
    };
    allocator.free(selected_pack.*);
    selected_pack.* = pack_name;
}

/// Reports whether `name` opens as a texture pack with both folders the game loads from.
fn packOpens(io: std.Io, allocator: std.mem.Allocator, name: []const u8) bool {
    inline for (.{ "items", "blocks" }) |subdir| {
        const pack = utils.openPackDir(io, allocator, name, subdir) catch return false;
        allocator.free(pack.path);
        pack.dir.close(io);
    }
    return true;
}

const selected_slot_color = solid(90, 140, 220, 255);
const slot_border_color = solid(150, 150, 150, 160);
const item_icon_size: f32 = 36;
const hotbar_gap: f32 = 12;

/// The column the hotbar sits in, so the inventory page can draw the hotbar in the same place.
fn bottomColumn() *dvui.BoxWidget {
    return dvui.box(@src(), .{ .dir = .vertical }, .{ .gravity_x = 0.5, .gravity_y = 1.0, .margin = .{ .y = 12 } });
}

/// The main grid above the hotbar, over a dimmed game view. Clicking moves a stack
/// between grids (`Item.moveStack`). `held` names a slot, so closing loses nothing. A stack dragged out of the grids,
/// or carried and clicked outside them, drops into the world.
fn inventoryMenu(self: *Ui, io: std.Io, held: *?GridSlot) void {
    var picking: Picking = .{ .held = held, .area = undefined };
    {
        const backdrop = dvui.overlay(@src(), .{ .expand = .both, .background = true, .color_fill = solid(0, 0, 0, 120) });
        defer backdrop.deinit();
        {
            const column = bottomColumn();
            defer column.deinit();
            picking.area = column.data().borderRectScale().r;
            self.gridPanel(.main, &picking);
            _ = dvui.spacer(@src(), .{ .min_size_content = .height(hotbar_gap) });
            self.gridPanel(.hotbar, &picking);
        }
        // Slots take their own clicks first, so this sees only clicks between or outside the grids.
        if (held.*) |slot| if (dvui.clickedEx(backdrop.data(), .{})) |event| {
            if (event == .mouse and !picking.area.contains(event.mouse.p)) picking.dropped = slot;
        };
    }
    if (picking.dropped) |slot| self.dropStack(io, held, slot);
    if (held.* orelse picking.dragging) |slot| self.cursorIcon(self.gridSlot(slot).*.?);
}

const GridSlot = struct {
    grid: EntityTypes.Player.Grid,
    slot: Item.Inventory.Slot,
};

/// The inventory page's pointer state while it draws one frame.
const Picking = struct {
    /// The slot whose stack the cursor carries.
    held: *?GridSlot,
    /// The grids' area. A stack released or clicked outside it drops.
    area: dvui.Rect.Physical,
    /// The slot pressed and dragged off, whose stack draws at the cursor.
    dragging: ?GridSlot = null,
    /// The slot whose stack drops this frame.
    dropped: ?GridSlot = null,
};

/// How a pointer press on a slot ended: released on the slot, or elsewhere at a point.
const SlotRelease = union(enum) { here, away: dvui.Point.Physical };

/// Captures the pointer on a press over the slot and reports the release that ends it, like `dvui.clicked` but
/// also reporting a release away from the slot.
fn slotRelease(wd: *const dvui.WidgetData) ?SlotRelease {
    const rect = wd.borderRectScale().r;
    var release: ?SlotRelease = null;
    for (dvui.events()) |*e| {
        if (!dvui.eventMatch(e, .{ .id = wd.id, .r = rect })) continue;
        const mouse = switch (e.evt) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (!mouse.button.pointer()) continue;
        switch (mouse.action) {
            .press => {
                e.handle(@src(), wd);
                dvui.captureMouse(wd, e.num);
            },
            .release => if (dvui.captured(wd.id)) {
                e.handle(@src(), wd);
                dvui.captureMouse(null, e.num);
                release = if (rect.contains(mouse.p)) .here else .{ .away = mouse.p };
            },
            else => {},
        }
    }
    return release;
}

/// Drops the whole stack in `slot` into the world. A carried stack leaves the cursor.
fn dropStack(self: *Ui, io: std.Io, held: *?GridSlot, slot: GridSlot) void {
    if (std.meta.eql(held.*, slot)) held.* = null;
    const stack = self.gridSlot(slot);
    const item = stack.* orelse return;
    self.game.dropItem(io, item) catch |err| return std.log.err("inventory: dropping {t} failed: {any}", .{ item.item_type, err });
    stack.* = null;
}

/// Draws one grid. With `picking`, slots take clicks and drags. Without it, the grid only shows the items.
fn gridPanel(self: *Ui, grid: EntityTypes.Player.Grid, picking: ?*Picking) void {
    const player = self.game.player();
    const inventory = player.inventories.getPtr(grid);
    const panel = dvui.box(@src(), .{}, .{
        .id_extra = @backingInt(grid),
        .gravity_x = 0.5,
        .background = true,
        .color_fill = solid(40, 40, 40, 160),
        .padding = .all(2),
        .border = .all(2),
        .color_border = slot_border_color,
    });
    defer panel.deinit();

    for (0..inventory.height()) |row| {
        const bar = dvui.box(@src(), .{ .dir = .horizontal }, .{ .id_extra = row });
        defer bar.deinit();
        for (0..inventory.width) |col| {
            const here: GridSlot = .{ .grid = grid, .slot = .{ .row = @intCast(row), .col = @intCast(col) } };
            const selected = grid == .hotbar and std.meta.eql(here.slot, player.selected);
            const slot = itemSlot(col, selected);
            defer slot.deinit();
            if (picking) |pick| {
                if (slotRelease(slot.data())) |release| switch (release) {
                    .here => self.clickSlot(pick.held, here),
                    // Only a drag of an uncarried stack drops here. A carried stack drops by a click outside.
                    .away => |point| if (pick.held.* == null and !pick.area.contains(point)) {
                        pick.dropped = here;
                    },
                };
                const dragged = pick.held.* == null and dvui.captured(slot.data().id) and
                    !slot.data().borderRectScale().r.contains(dvui.currentWindow().mouse_pt);
                if (dragged and self.gridSlot(here).* != null) pick.dragging = here;
                // The held or dragged item follows the cursor instead of drawing in its slot.
                if (std.meta.eql(pick.held.*, here) or std.meta.eql(pick.dragging, here)) continue;
            }
            const item = self.gridSlot(here).* orelse continue;
            self.itemIcon(item);
            // Like Minecraft, names only appear on the open page while the cursor is empty.
            if (picking) |pick| if (pick.held.* == null and pick.dragging == null) itemTooltip(slot.data(), item.item_type);
        }
    }
}

fn gridSlot(self: *Ui, slot: GridSlot) *?Item.Item {
    return self.game.player().inventories.getPtr(slot.grid).at(slot.slot);
}

fn itemTooltip(slot: *const dvui.WidgetData, item_type: Item.ItemType) void {
    const name = switch (item_type) {
        inline else => |tag| comptime itemName(@tagName(tag)),
    };
    dvui.tooltip(@src(), .{ .active_rect = slot.borderRectScale().r, .delay = 0 }, "{s}", .{name}, .{});
}

/// Name shown for an item or settings group tag. Each snake_case or PascalCase word starts
/// uppercase, and a space goes between words ("water_source" -> "Water Source", "PlaceRod" -> "Place Rod").
fn itemName(comptime tag: []const u8) []const u8 {
    var name: []const u8 = "";
    for (tag, 0..) |character, i| {
        if (character == '_') continue;
        const word_start = i == 0 or tag[i - 1] == '_' or std.ascii.isUpper(character);
        const separator = if (word_start and name.len > 0) " " else "";
        name = name ++ separator ++ .{if (word_start) std.ascii.toUpper(character) else character};
    }
    return name;
}

test itemName {
    try std.testing.expectEqualStrings("Place Rod", comptime itemName("PlaceRod"));
    try std.testing.expectEqualStrings("Water Source", comptime itemName("water_source"));
}

/// Picks up `slot` when the cursor holds nothing, otherwise moves the held item onto it.
fn clickSlot(self: *Ui, held: *?GridSlot, slot: GridSlot) void {
    if (held.*) |from| {
        Item.moveStack(self.gridSlot(from), self.gridSlot(slot));
        held.* = null;
    } else if (self.gridSlot(slot).* != null) {
        held.* = slot;
    }
}

/// One slot frame. Its children stack on top of each other, so the amount overlays the icon.
fn itemSlot(id_extra: usize, selected: bool) *dvui.OverlayWidget {
    return dvui.overlay(@src(), .{
        .id_extra = id_extra,
        .min_size_content = .all(item_icon_size + 4),
        .padding = .all(2),
        .margin = .all(2),
        .border = .all(2),
        .color_border = slot_border_color,
        .color_fill = if (selected) selected_slot_color else .transparent,
        .background = true,
    });
}

/// The item's icon, with its amount in the corner when the stack holds more than one.
fn itemIcon(self: *Ui, item: Item.Item) void {
    const texture = self.itemTexture(item.item_type);
    _ = dvui.image(@src(), .{ .source = .{ .texture = texture } }, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .min_size_content = .all(item_icon_size),
    });
    if (item.amount <= 1) return;
    dvui.label(@src(), "{d}", .{item.amount}, .{
        .gravity_x = 1.0,
        .gravity_y = 1.0,
        .padding = .all(0),
        .font = .{ .size = 10 },
    });
}

/// Draws the held item centered on the mouse, above the page drawn before it.
fn cursorIcon(self: *Ui, item: Item.Item) void {
    const texture = self.itemTexture(item.item_type);
    const scale = dvui.windowRectScale().s;
    const size = item_icon_size * scale;
    const mouse = dvui.currentWindow().mouse_pt;
    const rect: dvui.Rect.Physical = .{ .x = mouse.x - size / 2, .y = mouse.y - size / 2, .w = size, .h = size };
    dvui.renderTexture(texture, .{ .r = rect, .s = scale }, .{}) catch |err| std.log.warn("inventory: drawing the held item failed: {any}", .{err});
}

/// The pack's icon for an item, or the missing texture when the pack has none.
fn itemTexture(self: *const Ui, item_type: Item.ItemType) dvui.Texture {
    return self.textures.items.get(item_type) orelse self.textures.missing_item;
}

fn newGameGenerator(self: *Ui) ?*generator_loader.Generator {
    const selected = self.new_game.generator orelse return null;
    return &self.generators.generators.items[selected.index];
}

fn selectNewGameGenerator(self: *Ui, allocator: std.mem.Allocator, index: usize) !void {
    const generator = &self.generators.generators.items[index];
    try self.setNewGameConfig(allocator, index, generator.defaultPresetIndex(), generator.defaultConfig(allocator));
}

fn selectNewGamePreset(self: *Ui, allocator: std.mem.Allocator, index: usize) !void {
    const selected = self.new_game.generator orelse return;
    try self.setNewGameConfig(allocator, selected.index, index, self.newGameGenerator().?.presetConfig(allocator, index));
}

/// Replaces the selection, taking ownership of `config` (null means it failed to allocate).
fn setNewGameConfig(self: *Ui, allocator: std.mem.Allocator, index: usize, preset_index: usize, config: ?*generator_api.ConfigTree) !void {
    const new_config = config orelse return error.OutOfMemory;
    if (self.new_game.generator) |old| generator_api.free(allocator, old.config);
    self.new_game.generator = .{ .index = index, .config = new_config, .preset_index = preset_index };
}

const max_generator_dropdown_entries: usize = 16;

fn newGameMenu(self: *Ui, io: std.Io, allocator: std.mem.Allocator) !void {
    const page = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    defer page.deinit();

    self.sidebar();

    const options = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .both, .background = true, .color_fill = page_fill });
    defer options.deinit();

    const content = pageContent(1);
    defer content.deinit();

    try self.ensureNewGameGenerator(allocator);

    const create = dvui.button(@src(), "Create World", .{}, .{ .gravity_x = 0.5, .color_fill = .blue, .margin = .all(16), .expand = .horizontal, .padding = .{ .y = 16, .h = 16 } });

    // The name entry closes here so the rest of the page draws under the content box.
    {
        const world_name_widget = dvui.textEntry(@src(), .{ .placeholder = "World Name" }, .{ .gravity_x = 0.5 });
        defer world_name_widget.deinit();
        if (create) return self.createWorld(io, allocator, world_name_widget.textGet());
    }

    drawSpawnConfig(&self.new_game.spawn_config);
    drawWorldConfig(&self.new_game.world_config);

    try self.generatorDropdown(allocator);
    try self.presetDropdown(allocator);

    const scroll = dvui.scrollArea(@src(), .{ .vertical = .auto }, .{ .expand = .both });
    defer scroll.deinit();
    if (self.new_game.generator) |selected| drawConfigTree(self, allocator, selected.config);
}

fn ensureNewGameGenerator(self: *Ui, allocator: std.mem.Allocator) !void {
    const generators = self.generators.generators.items;
    if (self.new_game.generator != null or generators.len == 0) return;
    const initial = for (generators, 0..) |*generator, i| {
        if (std.mem.eql(u8, generator.info.name, Game.WorldOptions.default.generator_name)) break i;
    } else 0;
    try self.selectNewGameGenerator(allocator, initial);
}

fn createWorld(self: *Ui, io: std.Io, allocator: std.mem.Allocator, world_name: []const u8) !void {
    if (world_name.len == 0) return error.WorldNameMissing;
    if (!std.unicode.utf8ValidateSlice(world_name)) return error.InvalidName;
    if (std.mem.findScalar(u8, world_name, '/') != null) return error.InvalidName;

    std.log.info("Creating world: {s}", .{world_name});
    const worlds_dir = try std.Io.Dir.cwd().createDirPathOpen(io, self.worlds_path, .{});
    defer worlds_dir.close(io);
    if (try worldExists(io, worlds_dir, world_name)) return error.WorldNameExists;
    const world_folder = try worlds_dir.createDirPathOpen(io, world_name, .{});
    defer world_folder.close(io);
    const game_path = try std.Io.Dir.path.join(allocator, &.{ self.worlds_path, world_name });
    defer allocator.free(game_path);
    const world_options: Game.WorldOptions = .{
        .generator_name = if (self.newGameGenerator()) |generator| generator.info.name else Game.WorldOptions.default.generator_name,
        .world_config = self.new_game.world_config,
        .spawn = self.new_game.spawn_config,
    };
    try world_options.save(io, game_path);
    try self.saveGeneratorConfig(io, allocator, game_path);
    // Mark the list stale before the fallible open so a failed open still refreshes.
    self.world_list_dirty = true;
    try self.openGame(io, allocator, game_path);
}

fn worldExists(io: std.Io, dir: std.Io.Dir, name: []const u8) !bool {
    dir.access(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn saveGeneratorConfig(self: *Ui, io: std.Io, allocator: std.mem.Allocator, game_path: []const u8) !void {
    const generator = self.newGameGenerator() orelse return;
    const config = self.new_game.generator.?.config;
    generator.api.config_set_seeds(&io, config);
    const config_dir = try std.Io.Dir.path.join(allocator, &.{ game_path, "config" });
    defer allocator.free(config_dir);
    try generator.saveConfig(allocator, io, config_dir, config);
}

const newgame_spawn_id: usize = 0x7370776e6366673f;

/// Draws only the editable spawn settings. The resolved `pos` and `found` stay hidden.
fn drawSpawnConfig(spawn: *WorldSpawn) void {
    dvui.labelNoFmt(@src(), "Spawn", .{}, .{ .font = .{ .size = 24 } });
    const axis_labels: [3][]const u8 = .{ "Center X", "Center Y", "Center Z" };
    inline for (axis_labels, 0..) |label, axis| {
        var coordinate: f32 = @floatCast(spawn.center[axis]);
        settingsNumber(f32, label, &coordinate, null, null, configId(newgame_spawn_id, label));
        spawn.center[axis] = coordinate;
    }
    settingsNumbers(spawn, newgame_spawn_id, "", .{.{ "Range", "range", null, null }});
    settingsEnums(spawn, newgame_spawn_id, "", .{.{ "Game Mode", "mode" }});
}

const newgame_world_id: usize = 0x776f726c64636667;

/// Draws the settings a world keeps for good, which only creation sets.
fn drawWorldConfig(config: *World.WorldConfig) void {
    dvui.labelNoFmt(@src(), "World", .{}, .{ .font = .{ .size = 24 } });
    const range = World.WorldConfig.standard_level_range;
    settingsNumbers(config, newgame_world_id, "", .{.{ "Standard Detail Level (0: one block per cell, -4: 1/16 block)", "standard_level", range.min, range.max }});
}

fn generatorDropdown(self: *Ui, allocator: std.mem.Allocator) !void {
    const generators = self.generators.generators.items;
    if (generators.len == 0) return;
    const count = @min(generators.len, max_generator_dropdown_entries);
    var names_buffer: [max_generator_dropdown_entries][]const u8 = undefined;
    for (names_buffer[0..count], generators[0..count]) |*name, *generator| name.* = generator.info.name;
    const selected = if (self.new_game.generator) |current| current.index else 0;
    if (headedDropdown("Generator", names_buffer[0..count], selected, 0)) |choice| try self.selectNewGameGenerator(allocator, choice);
}

/// Draws a titled dropdown and returns the new index when the user picks another entry.
fn headedDropdown(title: []const u8, names: []const []const u8, current: usize, id_extra: usize) ?usize {
    const previous = if (current < names.len) current else 0;
    var choice = previous;
    dvui.labelNoFmt(@src(), title, .{}, .{ .id_extra = id_extra, .font = .{ .size = 24 } });
    _ = dvui.dropdown(@src(), names, .{ .choice = &choice }, .{}, .{ .id_extra = id_extra });
    return if (choice != previous) choice else null;
}

fn presetDropdown(self: *Ui, allocator: std.mem.Allocator) !void {
    const generator = self.newGameGenerator() orelse return;
    const count = @min(generator.presetCount(), max_generator_dropdown_entries);
    if (count == 0) return;
    var names_buffer: [max_generator_dropdown_entries][]const u8 = undefined;
    for (names_buffer[0..count], 0..) |*dest, i| dest.* = generator.presetName(i);
    if (headedDropdown("Preset", names_buffer[0..count], self.new_game.generator.?.preset_index, 1)) |choice| try self.selectNewGamePreset(allocator, choice);
}

fn mainPage(self: *Ui, io: std.Io, allocator: std.mem.Allocator) !void {
    const menuarea = dvui.overlay(@src(), .{ .expand = .both });
    defer menuarea.deinit();
    _ = dvui.image(@src(), .{ .source = .{ .texture = self.textures.menu_background }, .shrink = .vertical }, .{ .expand = .both });

    const page = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .both });
    defer page.deinit();

    self.sidebar();

    const menu = dvui.box(@src(), .{}, .{ .expand = .both });
    defer menu.deinit();

    const top = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
    const terrafinity = dvui.textLayout(@src(), .{ .break_lines = false }, .{ .gravity_x = 0.5, .color_fill = .transparent });
    terrafinity.addText("terrafinity", .{ .font = .{ .size = 64, .family = pixel_font } });
    terrafinity.deinit();
    top.deinit();
    try self.continueMenu(io, allocator);
}

fn sidebar(self: *Ui) void {
    const bar = dvui.box(@src(), .{ .dir = .vertical }, .{ .background = true, .color_fill = solid(48, 77, 48, 225), .expand = .vertical, .min_size_content = .width(128) });
    defer bar.deinit();
    const button_options: dvui.Options = .{ .gravity_x = 0.5, .color_fill = .blue, .margin = .all(16), .expand = .horizontal, .padding = .{ .y = 16, .h = 16 } };

    if (dvui.button(@src(), "Home", .{}, button_options)) {
        self.menu_state.page = .main;
        self.world_list_dirty = true;
        return;
    }
    if (dvui.button(@src(), "Settings", .{}, button_options)) {
        self.menu_state.page = .{ .settings = .{ .in_game = false } };
        return;
    }
    if (dvui.button(@src(), "Quit", .{}, button_options.override(.{ .color_fill = .olive }))) self.running = false;
}

const FolderData = struct {
    changed_time: std.Io.Timestamp,
    name: []const u8,
};

fn continueMenu(self: *Ui, io: std.Io, allocator: std.mem.Allocator) !void {
    const continue_games = dvui.scrollArea(@src(), .{
        .horizontal_bar = .show,
        .vertical = .none,
        .horizontal = .auto,
    }, .{
        .expand = .horizontal,
        .margin = .{ .w = 16, .x = 16 },
        .color_fill = .transparent,
        .min_size_content = .height(384),
    });
    defer continue_games.deinit();

    const container = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .vertical });
    defer container.deinit();

    {
        const new_game = menuCard(@src(), .{ .expand = .vertical });
        defer new_game.deinit();
        if (dvui.button(@src(), "+", .{}, .{ .expand = .both, .color_fill = .blue, .font = .{ .size = 96, .weight = .bold, .family = comptime dvui.Font.array("Vera Sans") } })) {
            self.menu_state.page = .newgame;
            return;
        }
    }

    if (self.world_list_dirty) try self.refreshWorldList(io, allocator);
    for (self.world_list.items, 0..) |*item, i| {
        const game = menuCard(@src(), .{ .id_extra = i, .expand = .vertical });
        defer game.deinit();

        const text = dvui.textLayout(@src(), .{}, .{ .gravity_x = 0.5 });
        text.addText(item.name, .{ .font = .{ .family = pixel_font } });
        text.deinit();

        const bottom = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_y = 1.0, .expand = .horizontal });
        defer bottom.deinit();

        if (dvui.button(@src(), "Play", .{}, .{ .gravity_x = 0.0, .expand = .horizontal, .margin = .{ .x = 8, .w = 8, .h = 4 }, .font = .{ .family = pixel_font }, .color_fill = .blue, .corners = .all(2) })) {
            std.log.info("Joining game: {s}", .{item.name});
            const world_path = try std.Io.Dir.path.join(allocator, &.{ self.worlds_path, item.name });
            defer allocator.free(world_path);
            return self.openGame(io, allocator, world_path);
        }

        if (dvui.button(@src(), "Delete", .{}, .{ .gravity_x = 0.0, .expand = .none, .margin = .{ .w = 8, .h = 4 }, .font = .{ .family = pixel_font }, .color_fill = .red, .corners = .all(2) })) {
            self.delete_world = i;
        }
    }

    if (self.delete_world) |index| try self.deleteWorldDialog(io, self.world_list.items[index].name);
}

fn refreshWorldList(self: *Ui, io: std.Io, allocator: std.mem.Allocator) !void {
    const worlds_folder = try std.Io.Dir.cwd().createDirPathOpen(io, self.worlds_path, .{ .open_options = .{ .iterate = true } });
    defer worlds_folder.close(io);
    // The pending deletion indexes the old list, so a refresh dismisses it.
    self.delete_world = null;
    while (self.world_list.pop()) |world| allocator.free(world.name);
    var it = worlds_folder.iterate();
    while (try it.next(io)) |item| {
        if (item.kind != .directory) continue;
        const stat = try worlds_folder.statFile(io, item.name, .{});
        const world: FolderData = .{ .changed_time = stat.ctime, .name = try allocator.dupe(u8, item.name) };
        errdefer allocator.free(world.name);
        try self.world_list.append(allocator, world);
    }
    std.sort.pdq(FolderData, self.world_list.items, {}, newerFirst);
    self.world_list_dirty = false;
}

/// Asks the user to confirm the deletion of `name`, the `delete_world` entry.
fn deleteWorldDialog(self: *Ui, io: std.Io, name: []const u8) !void {
    var open: bool = true;
    const confirm = dvui.floatingWindow(
        @src(),
        .{ .modal = true, .resize = .none, .open_flag = &open },
        .{ .max_size_content = .width(480) },
    );
    defer confirm.deinit();

    dvui.labelNoFmt(@src(), "Delete world", .{}, .{ .gravity_x = 0.5, .font = .{ .size = 24 } });

    var message_buffer: [512]u8 = undefined;
    const message = std.mem.print(&message_buffer, "Are you sure you want to delete \"{s}\"? This cannot be undone.", .{name}) catch unreachable;
    const message_text = dvui.textLayout(@src(), .{}, .{ .gravity_x = 0.5 });
    message_text.addText(message, .{});
    message_text.deinit();

    const buttons = dvui.box(@src(), .{ .dir = .horizontal }, .{ .gravity_x = 0.5 });
    defer buttons.deinit();

    const canceled = dvui.button(@src(), "Cancel", .{}, .{ .margin = .all(8) });
    if (!canceled and dvui.button(@src(), "Delete", .{}, .{ .margin = .all(8), .color_fill = .red })) {
        self.delete_world = null;
        // A failed removal can leave a stale entry, so refresh the list on every path.
        self.world_list_dirty = true;
        const worlds_folder = try std.Io.Dir.cwd().createDirPathOpen(io, self.worlds_path, .{});
        defer worlds_folder.close(io);
        return worlds_folder.deleteTree(io, name);
    }
    // Esc and a click outside the modal also dismiss the dialog.
    if (open and !canceled) return;
    self.delete_world = null;
}

fn newerFirst(_: void, a: FolderData, b: FolderData) bool {
    return a.changed_time.nanoseconds > b.changed_time.nanoseconds;
}

fn openGame(self: *Ui, io: std.Io, allocator: std.mem.Allocator, path: []const u8) !void {
    try self.game.init(io, allocator, &self.config.game_config, self.config_lock, path, self.vk_ctx, self.generators);
    std.log.info("opening game", .{});
    self.menu_state.page = .game;
}

fn calculateWidget(widget: *dvui.BoxWidget) void {
    widget.data().register();
    widget.child_rect = widget.data().contentRect().justSize();
    const data_prev = widget.data_prev orelse return;
    const child_size = switch (widget.init_opts.dir) {
        .horizontal => widget.child_rect.w,
        .vertical => widget.child_rect.h,
    };
    if (widget.init_opts.equal_space) {
        if (data_prev.packed_children == 0) return;
        widget.pixels_per_w = child_size / data_prev.packed_children;
        return;
    }

    const packed_weight: f32 = if (widget.init_opts.num_packed_expanded) |num| @floatFromInt(num) else data_prev.total_weight;
    if (packed_weight <= 0) return;
    widget.pixels_per_w = @max(0, child_size - data_prev.min_space_taken) / packed_weight;
}

/// Reports whether the mouse is over the widget, and shows the hand cursor when it is.
fn hovered(wd: *const dvui.WidgetData) bool {
    const hover_rect = wd.borderRectScale().r;
    for (dvui.events()) |*e| {
        if (!dvui.eventMatch(e, .{ .id = wd.id, .r = hover_rect })) continue;
        if (e.evt != .mouse or e.evt.mouse.action != .position) continue;
        dvui.cursorSet(.hand);
        return true;
    }
    return false;
}

fn drawConfigTree(self: *Ui, allocator: std.mem.Allocator, tree: *generator_api.ConfigTree) void {
    const box = dvui.box(@src(), .{ .dir = .vertical }, .{ .expand = .horizontal });
    defer box.deinit();
    drawParams(self, allocator, &tree.params, config_root_id);
}

const config_root_id: usize = 0x7465727261696e;

/// Hashes the config path under `parent_id`, so a widget id follows the path and not the draw order.
fn configId(parent_id: usize, name: []const u8) usize {
    return @intCast(std.hash.Wyhash.hash(parent_id, name));
}

fn configIndexId(parent_id: usize, index: usize) usize {
    return @intCast(std.hash.Wyhash.hash(parent_id, std.mem.asBytes(&index)));
}

fn drawParams(self: *Ui, allocator: std.mem.Allocator, params: *[]generator_api.Param, parent_id: usize) void {
    for (params.*) |*param| drawParam(self, allocator, param, configId(parent_id, param.name));
}

fn paramVisible(param: *const generator_api.Param) bool {
    return switch (param.value) {
        .group => |group| {
            for (group.params) |*child| if (paramVisible(child)) return true;
            return false;
        },
        else => true,
    };
}

fn drawParam(self: *Ui, allocator: std.mem.Allocator, param: *generator_api.Param, id: usize) void {
    if (!paramVisible(param)) return;

    var label_buffer: [256]u8 = undefined;
    const label = titleCase(if (param.spec.label.len > 0) param.spec.label else param.name, &label_buffer);
    switch (param.value) {
        .group => |*group| {
            const box = self.collapsibleSection(@src(), label, id, defaultSectionExpanded(param.name), 4) orelse return;
            defer box.deinit();
            drawParams(self, allocator, &group.params, id);
        },
        .array => |*array| drawArray(self, allocator, label, array, id),
        .f32 => configNumber(f32, label, &param.value.f32, param.spec, id),
        .i32 => configNumber(i32, label, &param.value.i32, param.spec, id),
        .u32 => configNumber(u32, label, &param.value.u32, param.spec, id),
        .u64 => configNumber(u64, label, &param.value.u64, param.spec, id),
        .bool => _ = dvui.checkbox(@src(), &param.value.bool, label, .{ .id_extra = id }),
        .string => configTextString(allocator, label, &param.value.string, id),
        .choice => configChoiceDropdown(label, param.spec, &param.value.choice, id),
    }
    if (param.spec.description.len == 0) return;
    dvui.labelNoFmt(@src(), param.spec.description, .{}, .{
        .id_extra = id,
        .color_fill = solid(160, 180, 160, 255),
        .font = .{ .size = 11 },
        .padding = .{ .x = 8, .w = 8 },
    });
}

fn drawArray(self: *Ui, allocator: std.mem.Allocator, name: []const u8, array: *generator_api.Array, id: usize) void {
    if (!self.sectionHeader(id, true, section_header_style, "{s} ({d})", .{ name, array.items.len })) return;

    const contents = configBox(@src(), configId(id, "contents"), solid(16, 24, 16, 255), .{ .x = 8, .w = 8, .y = 4, .h = 4 });
    defer contents.deinit();

    for (array.items, 0..) |*item, i| {
        const item_id = configIndexId(id, i);
        if (!self.sectionHeader(item_id, i == 0, .{
            .color_fill = solid(61, 107, 61, 255),
            .margin = .{ .y = 4 },
            .padding = .{ .y = 6, .h = 6 },
        }, "{s} {d}", .{ itemTitle(name), i + 1 })) continue;

        const item_box = configBox(@src(), configId(item_id, "contents"), config_fill, .{ .x = 12, .w = 12, .y = 4, .h = 4 });
        defer item_box.deinit();
        if (item.value == .group) drawParams(self, allocator, &item.value.group.params, item_id);
        if (dvui.button(@src(), "Remove", .{}, .{ .id_extra = configId(item_id, "remove") })) {
            generator_api.arrayRemove(allocator, array, i);
            break;
        }
    }

    if (dvui.button(@src(), "Add item", .{}, .{ .id_extra = configId(id, "add"), .margin = .{ .y = 6 } })) generator_api.arrayAdd(allocator, array) catch |err| std.log.warn("Ui: adding array item failed: {any}", .{err});
}

/// The singular of an array's label, which names its items: "Trees" gives "Tree".
fn itemTitle(array_label: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, array_label, "s")) array_label[0 .. array_label.len - 1] else array_label;
}

/// Writes `source` with underscores as spaces and each word capitalized, truncated to `buffer`.
fn titleCase(source: []const u8, buffer: []u8) []const u8 {
    const length = @min(source.len, buffer.len);
    for (buffer[0..length], source[0..length], 0..) |*dest, character, i| {
        const word_start = i == 0 or source[i - 1] == '_';
        dest.* = if (character == '_') ' ' else if (word_start) std.ascii.toUpper(character) else character;
    }
    return buffer[0..length];
}

fn defaultSectionExpanded(name: []const u8) bool {
    return !std.mem.endsWith(u8, name, "_noise") and !std.mem.eql(u8, name, "terrain_noise2");
}

/// Horizontal row with the fixed-width label every config widget shares.
fn configRow(name: []const u8, id: usize) *dvui.BoxWidget {
    const row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal, .id_extra = configId(id, "row"), .padding = .{ .y = 3, .h = 3 } });
    dvui.labelNoFmt(@src(), name, .{}, .{ .id_extra = id, .min_size_content = .width(240), .gravity_y = 0.5 });
    return row;
}

fn configSlider(name: []const u8, value: *f32, spec: generator_api.Spec, default_min: f64, default_max: f64, id: usize) bool {
    const row = configRow(name, id);
    defer row.deinit();
    const min: f32 = @floatCast(spec.min orelse default_min);
    const max: f32 = @floatCast(spec.max orelse default_max);
    const step: ?f32 = if (spec.step) |s| @floatCast(s) else null;
    return dvui.sliderEntry(@src(), null, .{ .value = value, .min = min, .max = max, .interval = step }, .{ .id_extra = id, .expand = .horizontal });
}

/// Draws a labeled text entry over `buffer` and returns the text the user typed.
fn configTextRow(name: []const u8, buffer: []u8, id: usize) []u8 {
    const row = configRow(name, id);
    defer row.deinit();
    var widget = dvui.textEntry(@src(), .{ .text = .{ .buffer = buffer }, .placeholder = name }, .{ .id_extra = id, .expand = .horizontal });
    defer widget.deinit();
    return widget.textGet();
}

fn configTextString(allocator: std.mem.Allocator, name: []const u8, value: *[]const u8, id: usize) void {
    var buffer: [256]u8 = undefined;
    const cur_len = @min(value.len, buffer.len - 1);
    @memcpy(buffer[0..cur_len], value.*[0..cur_len]);
    buffer[cur_len] = 0;
    const text = configTextRow(name, &buffer, id);
    if (std.mem.eql(u8, value.*, text)) return;
    const new_value = allocator.dupe(u8, text) catch return;
    if (value.len > 0) allocator.free(value.*);
    value.* = new_value;
}

fn configChoiceDropdown(name: []const u8, spec: generator_api.Spec, choice: *usize, id: usize) void {
    const row = configRow(name, id);
    defer row.deinit();
    // dvui reads `entries[choice.*]`, so an empty list has no entry to show.
    if (spec.entries.len == 0) return;
    if (choice.* >= spec.entries.len) choice.* = 0;
    _ = dvui.dropdown(@src(), spec.entries, .{ .choice = choice }, .{}, .{ .id_extra = id, .expand = .horizontal });
}

test {
    std.testing.refAllDecls(Ui);
}
