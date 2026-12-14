const std = @import("std");

const tracy = @import("tracy");
const zlg = @import("zlg");

const VoxelObject = @import("../Renderer/VoxelObject.zig");
const Sphere = @import("../world/structures/Sphere.zig").Sphere;
const World = @import("../world/World.zig");
const Key = @import("../Key.zig");
const AnimationLayer = @import("AnimationLayer.zig");
const Entity = @import("Entity.zig");
const Item = @import("Item.zig");
const Physics = @import("Physics.zig");

const Vec3d = @Vector(3, f64);
const Vec3f = @Vector(3, f32);

/// A one-entry palette per block. `Paint.palette` returns a slice of it, so it must outlive the posed objects.
const single_block_palettes = palettes: {
    var table: std.EnumArray(World.Block, [1]World.Block) = undefined;
    for (std.enums.values(World.Block)) |block| table.set(block, .{block});
    break :palettes table;
};

/// The pinned player. Only the frame thread touches it, so it needs no locks. Other
/// tasks get copies of what they need.
pub const Player = struct {
    game_mode: GameMode,
    /// Base-2 log of the fly speed, so scrolling scales it evenly.
    fly_speed_log2: f32 = 10,
    inventories: std.enums.EnumArray(Grid, Item.Inventory),
    /// The hotbar slot the player holds.
    selected: Item.Inventory.Slot = .{},
    /// Pitch, then yaw, in degrees.
    view_direction: @Vector(2, f32),
    /// Avatar yaw in degrees: a movement key or a plain mouse look turns it, never a right-drag orbit.
    facing_yaw: f32 = 0,
    /// Blocks between the eye and the camera. Fully in is first person. Zooming out orbits behind the player.
    camera_distance: f64 = 6,

    jump_held: bool = false,
    jump_rising: bool = false,
    /// Remaining window to still jump after leaving the ground.
    coyote_ns: u64 = 0,
    /// Remaining window for a jump pressed just before landing.
    jump_buffer_ns: u64 = 0,

    body: Physics.Body,
    /// Idle or walk, paced by the body's speed.
    locomotion: AnimationLayer = .{ .current = .{ .clip = .idle, .anchor_ns = 0 } },

    /// The farthest the camera sits from the eye, in blocks.
    const max_camera_distance: f64 = 64;
    /// The nearest the camera sits, in blocks: effectively at the eye, but above zero, since the zoom multiplies and
    /// could never leave zero.
    const min_camera_distance: f64 = 1.0 / 64.0;

    /// Whether the zoom is fully in, which puts the camera at the eye in first person.
    pub fn firstPerson(self: *const @This()) bool {
        return self.camera_distance <= min_camera_distance;
    }

    /// Moves the camera closer for positive `steps`. One whole step halves the distance, so the zoom feels even near
    /// and far. Scrolling fully in reaches first person.
    pub fn zoomCamera(self: *@This(), steps: f32) void {
        const zoomed = self.camera_distance * @exp2(-@as(f64, steps));
        self.camera_distance = std.math.clamp(zoomed, min_camera_distance, max_camera_distance);
    }

    /// The body's height, which the avatar's largest extent spans.
    fn height(self: *const @This()) f64 {
        return self.body.mover.bounding_box.size().data[1];
    }

    /// The avatar posed at the body at `now_ns`, turned to `facing_yaw`. Its largest extent spans the body's height.
    pub fn avatar(self: *const @This(), style: Appearance.Style, now_ns: u64) VoxelObject {
        const facing = VoxelObject.axisAngle(.{ 0, 1, 0 }, std.math.degreesToRadians(self.facing_yaw));
        var object = style.object(.player, self.body.pos, facing, self.height());
        object.playbacks[0..2].* = self.locomotion.playbacks(now_ns);
        return object;
    }

    /// Horizontal speed, in blocks per second, at or below which the avatar stands idle.
    const walk_animation_min_speed: f64 = 0.05;
    /// Skin pixels in a Minecraft-proportioned model's height. The fractions below count in these pixels.
    const skin_pixels_per_height: f64 = 32;
    /// The avatar's leg length as a fraction of its height, in the proportions of a Minecraft model.
    const leg_height_fraction: f64 = 12.0 / skin_pixels_per_height;
    /// The avatar's eye line above its feet as a fraction of its height: four skin pixels below the top of a
    /// Minecraft-proportioned model.
    const eye_height_fraction: f64 = 28.0 / skin_pixels_per_height;
    /// How far the face sits in front of the head's center as a fraction of the avatar's height: half of an
    /// eight-pixel head.
    const face_forward_fraction: f64 = 4.0 / skin_pixels_per_height;

    /// Where the player acts from: the avatar's face on a centered body, at its eye line and turned where the camera
    /// looks. It ignores how entities are drawn, so edits do not move with the voxel size.
    pub fn eye(self: *const @This()) Vec3d {
        return self.headCenter() + self.forward() * @as(Vec3d, @splat(self.height() * face_forward_fraction));
    }

    /// The body's center raised to the eye line. It lies inside the body's box, so no solid block holds it.
    pub fn headCenter(self: *const @This()) Vec3d {
        return self.body.pos + Vec3d{ 0, self.height() * (eye_height_fraction - 0.5), 0 };
    }

    /// Where an open-air camera sees from: one `style` voxel past `eye`, capped at a skin pixel so coarse voxels never push it ahead.
    pub fn cameraEye(self: *const @This(), style: Appearance.Style) Vec3d {
        const voxel = @min(std.math.ldexp(@as(f64, 1), -@as(i32, style.voxel_shift)), self.height() / skin_pixels_per_height);
        return self.eye() + self.forward() * @as(Vec3d, @splat(voxel));
    }

    /// The unit horizontal direction the camera looks along. Orbiting it turns this, not the avatar.
    fn forward(self: *const @This()) Vec3d {
        const yaw = std.math.degreesToRadians(@as(f64, self.view_direction[1]));
        return .{ @sin(yaw), 0, @cos(yaw) };
    }

    /// Turns the avatar toward `direction`, which a held movement key sets instead of the camera.
    fn faceDirection(self: *@This(), direction: @Vector(2, f64)) void {
        if (direction[0] == 0 and direction[1] == 0) return;
        self.facing_yaw = @floatCast(std.math.radiansToDegrees(std.math.atan2(direction[0], direction[1])));
    }

    /// Leg lengths one walk cycle carries the body, which is two steps.
    const walk_cycle_leg_lengths: f64 = 3;

    /// Walks while the body moves horizontally, one cycle per `walk_cycle_leg_lengths` legs covered, else idles.
    fn animateLocomotion(self: *@This(), now_ns: u64) void {
        const horizontal: @Vector(2, f64) = .{ self.body.velocity[0], self.body.velocity[2] };
        const speed = @sqrt(@reduce(.Add, horizontal * horizontal));
        if (speed <= walk_animation_min_speed) return self.locomotion.play(.idle, .seconds, 1, now_ns);
        const leg_length = self.height() * leg_height_fraction;
        self.locomotion.play(.walk, .cycles, speed / (walk_cycle_leg_lengths * leg_length), now_ns);
    }

    /// The player's item grids. The selected item always comes from the hotbar.
    pub const Grid = enum { hotbar, main };

    pub const GameMode = enum(u8) {
        Survival = 0,
        Creative = 1,
        Spectator = 3,
    };

    /// Frees the player and its inventories when the registry drops it.
    pub fn unload(ptr: *Entity.Implementation, _: std.Io, _: *World, _: Entity.Handle, allocator: std.mem.Allocator) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        for (&self.inventories.values) |*inventory| inventory.deinit(allocator);
        allocator.destroy(self);
    }

    fn rules(game_mode: GameMode) Physics.Body.Rules {
        return .{
            .gravity = game_mode == .Survival,
            .collisions = game_mode != .Spectator,
            .zero_velocity = game_mode == .Spectator,
        };
    }

    // Locomotion feel, in blocks and seconds.
    const walk_accel_ground: f64 = 60.0;
    /// Deceleration per unit of walk speed, so stopping time stays constant as speed changes.
    const walk_decel_ground: f64 = 90.0;
    const walk_accel_air: f64 = 20.0;
    const walk_accel_water: f64 = 40.0;
    const walk_decel_water: f64 = 40.0;
    const coyote_window_ns: u64 = 100 * std.time.ns_per_ms;
    const jump_buffer_window_ns: u64 = 150 * std.time.ns_per_ms;
    /// Fraction of upward speed that stays when the player releases the jump key early.
    const jump_cut_factor: f64 = 0.5;
    /// Caps the fly speed at 2^31 blocks per second.
    const max_fly_speed_log2: f32 = 31;
    /// Keeps the fly speed above 1/256 block per second.
    const min_fly_speed_log2: f32 = -8;
    /// Caps the rise one step climbs, so a tall wall does not read as a step.
    const max_step_height: f64 = 4.0;

    /// One frame of walking input.
    pub const WalkInput = struct {
        /// Unit horizontal direction, or zero when the player holds no movement key.
        wish: @Vector(2, f64),
        sprint: bool,
        jump: bool,
        elapsed_ns: u64,
        tuning: Tuning,
    };

    /// User-tunable body and movement settings, before clamping.
    pub const Tuning = struct {
        width: f32,
        height: f32,
        step_height: f32,
        step_climb_speed: f32,
        jump_height: f32,
        walk_speed: f32,
        sprint_multiplier: f32,
    };

    /// The item in the selected slot, or null when it is empty.
    pub fn selectedItem(self: *const @This()) ?Item.Item {
        return self.inventories.getPtrConst(.hotbar).get(self.selected);
    }

    /// Moves the selection, clamping to the hotbar grid.
    fn selectSlot(self: *@This(), row: u32, col: u32) void {
        const hotbar = self.inventories.getPtrConst(.hotbar);
        self.selected = .{ .row = @min(row, hotbar.height() - 1), .col = @min(col, hotbar.width - 1) };
    }

    /// Resizes one grid and keeps the selection inside the hotbar, deleting items outside the new size.
    pub fn resizeGrid(self: *@This(), allocator: std.mem.Allocator, grid: Grid, width: u32, rows: u32) !void {
        try self.inventories.getPtr(grid).resize(allocator, width, rows);
        self.selectSlot(self.selected.row, self.selected.col);
    }

    /// Moves the selection by this frame's hotbar keys, wrapping at the grid edges.
    pub fn navigateHotbar(self: *@This(), actions: *const Key.ActionSet) void {
        const hotbar = self.inventories.getPtrConst(.hotbar);
        const width = hotbar.width;
        // Keys past the row's width do nothing instead of clamping onto the last slot.
        for (0..@min(width, Key.hotbar_slot_count)) |slot| {
            if (actions.contains(Key.hotbarSlot(slot))) self.selected.col = @intCast(slot);
        }
        const row = self.selected.row;
        const col = self.selected.col;
        const hotbar_height = hotbar.height();
        if (actions.contains(.hotbar_left)) self.selectSlot(row, (col + width - 1) % width);
        if (actions.contains(.hotbar_right)) self.selectSlot(row, (col + 1) % width);
        if (actions.contains(.hotbar_up)) self.selectSlot((row + hotbar_height - 1) % hotbar_height, col);
        if (actions.contains(.hotbar_down)) self.selectSlot((row + 1) % hotbar_height, col);
    }

    /// Changes the fly speed by `steps` doublings, within its range. Clamping the stored value, not only its use, keeps
    /// scrolling back from the cap working at once instead of first undoing every step scrolled past it.
    pub fn changeFlySpeed(self: *@This(), steps: f32) void {
        self.fly_speed_log2 = std.math.clamp(self.fly_speed_log2 + steps, min_fly_speed_log2, max_fly_speed_log2);
    }

    /// Sets the velocity straight from the wish, so fly input is frame-independent.
    pub fn fly(self: *@This(), wish: Vec3d) void {
        // A player saved before the stored value was clamped can still hold one past the cap.
        const speed: f64 = @exp2(@min(self.fly_speed_log2, max_fly_speed_log2));
        self.body.velocity = wish * @as(Vec3d, @splat(speed));
        self.faceDirection(.{ wish[0], wish[2] });
    }

    /// Steers the velocity for one frame.
    pub fn walk(self: *@This(), io: std.Io, allocator: std.mem.Allocator, world: *World, input: WalkInput) !void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "walkMove" });
        defer zone.end();
        const dt_s = @min(@as(f64, @floatFromInt(input.elapsed_ns)) / std.time.ns_per_s, Physics.Body.max_step_s);

        var block_reader: World.Reader = .{ .world = world };
        defer block_reader.clear(io);

        const mover = &self.body.mover;
        const on_ground = try mover.isSupported(io, allocator, self.body.pos, &block_reader);
        const climbing = mover.climb_target_y != null;
        const medium = try mover.mediumAt(io, allocator, self.body.pos, &block_reader);
        const fluid_fraction = medium.fluid_fraction;

        const base_speed: f64 = @max(input.tuning.walk_speed, 0);
        const sprint: f64 = if (input.sprint) @max(input.tuning.sprint_multiplier, 1.0) else 1.0;

        var velocity = self.body.velocity;
        const moving = input.wish[0] != 0 or input.wish[1] != 0;
        self.faceDirection(input.wish);

        // A step in progress counts as ground, so the body can jump from it.
        const jumped = self.applyJump(&velocity, (on_ground or climbing) and !medium.blocksJump(), input);
        if (jumped) mover.climb_target_y = null;

        // Sprint scales the target, so it still has to fight the same fluid drag.
        const speed = sprint * base_speed / medium.walkSlowdown();
        const control = if (fluid_fraction > 0) walk_accel_water else if (on_ground) walk_accel_ground else walk_accel_air;
        const decel = base_speed * @as(f64, if (fluid_fraction > 0) walk_decel_water else walk_decel_ground);
        const steers = on_ground or fluid_fraction > 0;

        const current: @Vector(2, f64) = .{ velocity[0], velocity[2] };
        const target = input.wish * @as(@Vector(2, f64), @splat(speed));
        const horizontal = if (steers or moving)
            approachHorizontal(current, target, (if (moving) control else decel) * dt_s)
        else
            current;
        velocity[0] = horizontal[0];
        velocity[2] = horizontal[1];
        self.body.velocity = velocity;
    }

    /// Jump feel: coyote time, an input buffer, and release-to-shorten. Returns whether a jump fired, so the caller can
    /// cancel any pending climb.
    fn applyJump(self: *@This(), velocity: *Vec3d, can_jump: bool, input: WalkInput) bool {
        const jump_pressed = input.jump;
        const jump_edge = jump_pressed and !self.jump_held;
        self.jump_held = jump_pressed;
        self.coyote_ns = if (can_jump) coyote_window_ns else self.coyote_ns -| input.elapsed_ns;
        self.jump_buffer_ns = if (jump_edge) jump_buffer_window_ns else self.jump_buffer_ns -| input.elapsed_ns;
        if (self.jump_buffer_ns > 0 and self.coyote_ns > 0) {
            velocity[1] = @sqrt(2 * self.body.gravity * @max(input.tuning.jump_height, 0.0));
            self.jump_buffer_ns = 0;
            self.coyote_ns = 0;
            self.jump_rising = true;
            return true;
        }
        if (!self.jump_rising) return false;
        if (!jump_pressed and velocity[1] > 0) velocity[1] *= jump_cut_factor;
        if (!jump_pressed or velocity[1] <= 0) self.jump_rising = false;
        return false;
    }

    /// Moves a horizontal velocity toward a target by at most `max_delta`.
    fn approachHorizontal(current: @Vector(2, f64), target: @Vector(2, f64), max_delta: f64) @Vector(2, f64) {
        const delta = target - current;
        const length = @sqrt(@reduce(.Add, delta * delta));
        if (length == 0 or length <= max_delta) return target;
        return current + delta / @as(@Vector(2, f64), @splat(length)) * @as(@Vector(2, f64), @splat(max_delta));
    }

    /// Clamps and applies tuning to the live body.
    pub fn applyTuning(self: *@This(), tuning: Tuning) void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "applyTuning" });
        defer zone.end();
        const mover = &self.body.mover;
        mover.step_height = std.math.clamp(@as(f64, tuning.step_height), 0, max_step_height);
        mover.step_climb_speed = @max(@as(f64, tuning.step_climb_speed), 1.0);

        const body_height: f64 = tuning.height;
        const new_box = Physics.Mover.boxFor(tuning.width, body_height);
        if (std.meta.eql(mover.bounding_box, new_box)) return;

        // Keep the feet planted when the height changes.
        const old_height = mover.bounding_box.size().data[1];
        mover.bounding_box = new_box;
        self.body.pos[1] += (body_height - old_height) / 2;
    }

    /// Integrates the body under the current game mode's physics rules.
    pub fn update(ptr: *Entity.Implementation, ctx: Entity.UpdateContext) error{ Canceled, Unrecoverable }!void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "updatePlayer" });
        defer zone.end();

        const self: *@This() = @ptrCast(@alignCast(ptr));
        var reader: World.Reader = .{ .world = ctx.world };
        defer reader.clear(ctx.io);
        var step_rules = rules(self.game_mode);
        // `walk` records the jump key, which also swims up.
        step_rules.swim_up = self.jump_held;
        self.body.update(ctx.io, ctx.allocator, &reader, step_rules) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return error.Unrecoverable,
        };
        self.animateLocomotion(ctx.now_ns);
    }

    /// The registry callbacks for the player.
    pub fn getInterface(_: *const @This()) Entity.Interface {
        return .{ .unload = unload, .update = update };
    }
};

fn mapError(err: anyerror) error{ Canceled, Unrecoverable, OutOfMemory } {
    return switch (err) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => error.Unrecoverable,
    };
}

pub const Explosive = struct {
    /// Blocks travelled per second along the unit direction.
    const travel_speed: f32 = 10;
    /// Blast sphere radius in blocks.
    const blast_radius: f32 = 8;
    /// Largest integration step, so a long drain gap must not skip past the blast radius.
    const max_step_s: f32 = 0.1;

    pos: Vec3d,
    /// Unit travel direction fixed at spawn. `update` integrates it into `pos` without renormalizing.
    dir: Vec3f,
    /// Last integration time on the `EntityRegistry.nowNs` clock.
    timestamp_ns: u64,

    /// Normalizes `dir`. A zero direction leaves the explosive in place.
    pub fn init(pos: Vec3d, dir: Vec3f, timestamp_ns: u64) @This() {
        const unit = if (std.meta.eql(dir, Vec3f{ 0, 0, 0 }))
            dir
        else
            zlg.Vec3f.normalize(.{ .data = dir }).data;
        return .{ .pos = pos, .dir = unit, .timestamp_ns = timestamp_ns };
    }

    /// Carves the blast sphere, advances along `dir`, fills a grass sphere there, and re-arms.
    pub fn update(ptr: *Entity.Implementation, ctx: Entity.UpdateContext) error{ Canceled, Unrecoverable, OutOfMemory }!void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "updateExplosive" });
        defer zone.end();
        const self: *@This() = @ptrCast(@alignCast(ptr));
        const len_sq = @reduce(.Add, self.dir * self.dir);
        std.debug.assert(len_sq == 0 or std.math.approxEqAbs(f32, len_sq, 1, 1e-5));

        var editor = World.Editor{ .world = ctx.world, .temp_allocator = ctx.allocator };
        const level = ctx.world.standardLevel();
        try editor.placeSamplerShape(.air, Sphere(f32).init(@floatCast(World.cellSpace(level, self.pos)), blast_radius), level);

        // The drain supplies the watermark, because sampling the wall here would drift under late firing.
        // A watermark sampled before the spawn saturates to a zero step.
        const dt = @min(@as(f32, @floatFromInt(ctx.now_ns -| self.timestamp_ns)) / std.time.ns_per_s, max_step_s);
        self.timestamp_ns = ctx.now_ns;

        const move = self.dir * @as(Vec3f, @splat(travel_speed * dt));
        self.pos += @as(Vec3d, @floatCast(move));

        try editor.placeSamplerShape(.grass, Sphere(f32).init(@floatCast(World.cellSpace(level, self.pos)), blast_radius), level);
        editor.flush(ctx.io, ctx.allocator) catch |err| return mapError(err);
        ctx.reschedule(0);
    }

    pub const unload = Entity.DestroyUnload(@This()).unload;

    /// The registry callbacks for an explosive.
    pub fn getInterface(_: *const @This()) Entity.Interface {
        return .{ .unload = unload, .update = update };
    }
};

/// How a visible entity looks, stored in `EntityRegistry.appearances`. It is a function of time, so the frame poses it
/// at its own clock and the motion stays smooth however rarely the entity updates.
pub const Appearance = union(enum) {
    voxel_cube: VoxelCube.Motion,
    item_drop: ItemDrop.Motion,

    /// User settings that change how entities look without changing what they do.
    pub const Style = struct {
        /// Every entity's voxels are 2^-voxel_shift blocks wide. 4 is 1/16-block voxels.
        voxel_shift: i5 = 4,
        /// Entity voxels sit on the world's block grid. Off, they follow each entity's exact position, so they glide
        /// as it moves but block textures no longer line up with the world's.
        snap_to_grid: bool = false,
        paints: Paints = .{},

        /// `model` posed in the world, with this style's resolution and the model's paint. `size` is the blocks its
        /// largest extent spans. Item models always paint their own texture.
        pub fn object(self: Style, model: VoxelObject.Model, position: Vec3d, rotation: VoxelObject.Rotation, size: f64) VoxelObject {
            const paint: Paint = if (VoxelObject.entityModel(model)) |entity_model| self.paints.get(entity_model) else .{};
            return .{
                .model = model,
                .position = position,
                .rotation = rotation,
                .size = @floatCast(size),
                .voxel_shift = self.voxel_shift,
                .snap_to_grid = self.snap_to_grid,
                .palette = paint.palette(),
            };
        }
    };

    /// How an entity model paints its surface.
    pub const Paint = struct {
        /// Paints the model's own glTF colors and textures instead of `block`.
        textured: bool = true,
        /// The block every material paints with while `textured` is off.
        block: World.Block = .stone,

        fn palette(self: Paint) []const World.Block {
            // An empty palette paints the model's own materials.
            return if (self.textured) &.{} else single_block_palettes.getPtrConst(self.block);
        }
    };

    /// One paint per model, as named fields so the config reads clearly and configs saved before a model existed
    /// still parse. A test verifies there is one field per `VoxelObject.EntityModel`.
    pub const Paints = struct {
        rolling_cube: Paint = .{ .textured = false },
        player: Paint = .{ .block = .wood },

        pub fn get(self: Paints, model: VoxelObject.EntityModel) Paint {
            return switch (model) {
                inline else => |tag| @field(self, @tagName(tag)),
            };
        }
    };

    /// Poses the entity at `now_ns`.
    pub fn voxelObject(self: Appearance, now_ns: u64, style: Style) VoxelObject {
        return switch (self) {
            inline else => |motion| motion.voxelObject(now_ns, style),
        };
    }
};

/// A dropped item stack, entity type "item": it holds the stack, falls and slides to rest under body physics, and
/// spins about the vertical axis. It draws as its item's model, by default its icon one voxel deep, which the
/// voxelizer recasts every frame as it turns.
pub const ItemDrop = struct {
    /// Blocks the model's largest extent spans.
    pub const size: f64 = 0.5;
    /// Speed a drop leaves the player's eye at, in blocks per second.
    pub const throw_speed: f64 = 5;
    /// Radians per second.
    const spin_rate: f64 = 2;
    /// Horizontal speed lost per second on the ground, as a fraction of the speed.
    const ground_friction: f64 = 8;
    /// Horizontal speed below which a supported drop stops.
    const rest_speed: f64 = 0.01;
    const resting_poll_ms: u64 = 100;
    /// The body box is narrower than the icon, so a drop fits through gaps, and as tall, so it stands on the ground.
    const body_width: f64 = size / 2;
    const rules: Physics.Body.Rules = .{ .gravity = true, .collisions = true, .zero_velocity = false };

    item: Item.Item,
    body: Physics.Body,
    /// When the spin started, on the `EntityRegistry.nowNs` clock.
    spin_start_ns: u64,

    /// How the frame poses a drop: its body at the last update, extrapolated, and its spin.
    pub const Motion = struct {
        /// The frame poses the drop at most this far past the last update, so a late update cannot fling it.
        const max_extrapolation_s: f64 = 0.1;

        item_type: Item.ItemType,
        /// Center at `at_ns`.
        position: Vec3d,
        velocity: Vec3d,
        /// Downward acceleration, 0 while resting.
        gravity: f64,
        at_ns: u64,
        spin_start_ns: u64,

        pub fn voxelObject(self: Motion, now_ns: u64, style: Appearance.Style) VoxelObject {
            const dt = @min(@as(f64, @floatFromInt(now_ns -| self.at_ns)) / std.time.ns_per_s, max_extrapolation_s);
            const fall: Vec3d = .{ 0, -0.5 * self.gravity * dt * dt, 0 };
            const spin_s = @as(f64, @floatFromInt(now_ns -| self.spin_start_ns)) / std.time.ns_per_s;
            const angle: f32 = @floatCast(@mod(spin_s * spin_rate, std.math.tau));
            return style.object(VoxelObject.itemModel(self.item_type), self.position + self.velocity * @as(Vec3d, @splat(dt)) + fall, VoxelObject.axisAngle(.{ 0, 1, 0 }, angle), size);
        }
    };

    /// `item` leaving `position` at `velocity`. `spawn_ns` is on the `EntityRegistry.nowNs` clock.
    pub fn init(io: std.Io, item: Item.Item, position: Vec3d, velocity: Vec3d, spawn_ns: u64) @This() {
        var mover: Physics.Mover = .{ .bounding_box = Physics.Mover.boxFor(body_width, size) };
        mover.step_height = 0;
        return .{
            .item = item,
            .body = .{ .pos = position, .velocity = velocity, .mover = mover, .last_update = .now(io, .awake) },
            .spin_start_ns = spawn_ns,
        };
    }

    /// Moves the drop by body physics, slows it on the ground, then publishes how it looks.
    pub fn update(ptr: *Entity.Implementation, ctx: Entity.UpdateContext) error{ Canceled, Unrecoverable, OutOfMemory }!void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "updateItemDrop" });
        defer zone.end();
        const self: *@This() = @ptrCast(@alignCast(ptr));
        var reader: World.Reader = .{ .world = ctx.world };
        defer reader.clear(ctx.io);

        const before = self.body.last_update;
        self.body.update(ctx.io, ctx.allocator, &reader, rules) catch |err| return mapError(err);
        const supported = self.body.velocity[1] <= 0 and
            (self.body.mover.isSupported(ctx.io, ctx.allocator, self.body.pos, &reader) catch |err| return mapError(err));
        if (supported) self.slide(@as(f64, @floatFromInt(before.durationTo(self.body.last_update).nanoseconds)) / std.time.ns_per_s);
        const resting = supported and @reduce(.And, self.body.velocity == @as(Vec3d, @splat(0)));

        ctx.registry.appearances.set(ctx.io, ctx.allocator, ctx.uuid, .{
            .item_drop = .{
                .item_type = self.item.item_type,
                .position = self.body.pos,
                .velocity = self.body.velocity,
                .gravity = if (resting) 0 else self.body.gravity,
                // Body time and `EntityRegistry.nowNs` share the awake clock.
                .at_ns = @intCast(@max(self.body.last_update.toNanoseconds(), 0)),
                .spin_start_ns = self.spin_start_ns,
            },
        }) catch std.log.warn("ItemDrop: out of memory publishing its appearance", .{});
        ctx.reschedule(if (resting) resting_poll_ms else 0);
    }

    /// Ground friction over `dt_s` seconds. A slow drop stops, so it can rest.
    fn slide(self: *@This(), dt_s: f64) void {
        const velocity = &self.body.velocity;
        velocity[1] = 0;
        const kept = @max(0, 1 - ground_friction * @min(dt_s, Physics.Body.max_step_s));
        velocity[0] *= kept;
        velocity[2] *= kept;
        if (@abs(velocity[0]) + @abs(velocity[2]) < rest_speed) velocity.* = @splat(0);
    }

    pub const unload = Entity.DestroyUnload(@This()).unload;

    pub fn getInterface(_: *const @This()) Entity.Interface {
        return .{ .unload = unload, .update = update };
    }
};

/// A voxelized cube that tumbles as it falls under the player's body physics, then rolls in random directions on the
/// ground, tipping over its leading bottom edge, and falls again off ledges. It tests the GPU-voxelized models.
pub const VoxelCube = struct {
    /// Update delay while resting, which only has to notice the ground vanishing or a path opening.
    const resting_poll_ms: u64 = 100;
    /// Duration of one quarter turn.
    const roll_ms: u64 = 500;
    const roll_ns: u64 = roll_ms * std.time.ns_per_ms;
    /// Rolls confirmed past the current one, so the cube never waits on an update between rolls.
    const rolls_ahead: u32 = 2;
    /// Tumble speed range while falling, in radians per second.
    const min_spin: f32 = 2;
    const max_spin: f32 = 6;
    const quarter_turn = std.math.pi / 2.0;
    const horizontal_directions: [4]Vec3d = .{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 } };
    const rules: Physics.Body.Rules = .{ .gravity = true, .collisions = true, .zero_velocity = false };

    body: Physics.Body,
    /// Edge length in blocks, fixed at spawn so the body never grows into a wall.
    size: f64,
    random: std.Random.DefaultPrng,
    /// The tumble while the cube falls, or the orientation it holds while rolling and resting.
    spin: Spin,
    /// The current roll, or null while the body physics moves the cube.
    rolling: ?struct { motion: Roll, end: RollEnd = .open } = null,

    const RollEnd = enum {
        /// More rolls may still be confirmed.
        open,
        /// The next cell is solid, so the cube turns to another direction.
        blocked,
        /// The last confirmed roll ends over air, so the cube falls.
        ledge,
    };

    /// How the frame poses the cube.
    pub const Motion = union(enum) {
        falling: Falling,
        rolling: Roll,

        pub fn voxelObject(self: Motion, now_ns: u64, style: Appearance.Style) VoxelObject {
            return switch (self) {
                inline else => |motion| motion.voxelObject(now_ns, style),
            };
        }
    };

    /// A constant turn about one axis from `start_ns`. A zero rate holds `initial`.
    pub const Spin = struct {
        start_ns: u64,
        axis: Vec3f = .{ 0, 1, 0 },
        /// Radians per second.
        rate: f32 = 0,
        initial: VoxelObject.Rotation,

        fn at(self: Spin, now_ns: u64) VoxelObject.Rotation {
            const elapsed_s = @as(f64, @floatFromInt(now_ns -| self.start_ns)) / std.time.ns_per_s;
            const angle: f32 = @floatCast(@mod(elapsed_s * self.rate, std.math.tau));
            return VoxelObject.multiply(VoxelObject.axisAngle(self.axis, angle), self.initial);
        }
    };

    /// The body's state at its last update, which the frame extrapolates to its own time.
    pub const Falling = struct {
        /// The frame poses the cube at most this far past the last update, so a late update cannot fling it.
        const max_extrapolation_s: f64 = 0.1;

        /// Cube center at `at_ns`.
        position: Vec3d,
        velocity: Vec3d,
        /// Downward acceleration, 0 while resting.
        gravity: f64,
        at_ns: u64,
        spin: Spin,
        /// Edge length in blocks.
        size: f64,

        pub fn voxelObject(self: Falling, now_ns: u64, style: Appearance.Style) VoxelObject {
            const dt = @min(@as(f64, @floatFromInt(now_ns -| self.at_ns)) / std.time.ns_per_s, max_extrapolation_s);
            const fall: Vec3d = .{ 0, -0.5 * self.gravity * dt * dt, 0 };
            return style.object(.rolling_cube, self.position + self.velocity * @as(Vec3d, @splat(dt)) + fall, self.spin.at(now_ns), self.size);
        }
    };

    /// Quarter turns along one horizontal direction, each tipping the cube over its leading bottom edge.
    pub const Roll = struct {
        /// Cube center at rest before the first roll.
        start: Vec3d,
        /// Unit roll direction along x or z.
        direction: Vec3d,
        start_ns: u64,
        /// Quarter turns confirmed so far. The cube rests after the last.
        rolls: u32 = 0,
        /// Axis-aligned orientation at `start`.
        orientation: VoxelObject.Rotation,
        /// Edge length in blocks, which each quarter turn advances.
        size: f64,

        /// Quarter turns done at `now_ns`, fractional mid-roll.
        fn progress(self: Roll, now_ns: u64) f64 {
            const elapsed: f64 = @floatFromInt(now_ns -| self.start_ns);
            return @min(elapsed / @as(f64, @floatFromInt(roll_ns)), @as(f64, @floatFromInt(self.rolls)));
        }

        /// Cube center at rest after `rolls` quarter turns.
        fn restAfter(self: Roll, rolls: f64) Vec3d {
            return self.start + self.direction * @as(Vec3d, @splat(rolls * self.size));
        }

        /// Rolling toward `direction` turns about up cross `direction`.
        fn axis(self: Roll) Vec3f {
            return @floatCast(Vec3d{ self.direction[2], 0, -self.direction[0] });
        }

        fn orientationAfter(self: Roll, quarter_turns: f64) VoxelObject.Rotation {
            const angle: f32 = @floatCast(@mod(quarter_turns, 4) * quarter_turn);
            return VoxelObject.multiply(VoxelObject.axisAngle(self.axis(), angle), self.orientation);
        }

        pub fn voxelObject(self: Roll, now_ns: u64, style: Appearance.Style) VoxelObject {
            const progress_turns = self.progress(now_ns);
            const step = @floor(progress_turns);
            const rest = self.restAfter(step);
            const pivot = rest + (self.direction - Vec3d{ 0, 1, 0 }) * @as(Vec3d, @splat(0.5 * self.size));
            const arm: Vec3f = @floatCast(rest - pivot);
            const turn = VoxelObject.axisAngle(self.axis(), @floatCast((progress_turns - step) * quarter_turn));
            return style.object(.rolling_cube, pivot + @as(Vec3d, VoxelObject.rotate(turn, arm)), self.orientationAfter(progress_turns), self.size);
        }
    };

    /// A cube `size` blocks wide centered on `position` with a random tumble. `spawn_ns` is on the
    /// `EntityRegistry.nowNs` clock.
    pub fn init(io: std.Io, position: Vec3d, size: f64, spawn_ns: u64) @This() {
        var seed: u64 = undefined;
        io.random(std.mem.asBytes(&seed));
        var random: std.Random.DefaultPrng = .init(seed);
        return .{
            .body = .{ .pos = position, .mover = .{ .bounding_box = Physics.Mover.boxFor(size, size) }, .last_update = .now(io, .awake) },
            .size = size,
            .spin = randomSpin(random.random(), spawn_ns),
            .random = random,
        };
    }

    fn randomSpin(random: std.Random, start_ns: u64) Spin {
        var axis: Vec3f = .{ 0, 1, 0 };
        // Rejection sampling inside the unit ball gives a uniform direction.
        for (0..16) |_| {
            const candidate: Vec3f = .{ random.float(f32) * 2 - 1, random.float(f32) * 2 - 1, random.float(f32) * 2 - 1 };
            const length_squared = @reduce(.Add, candidate * candidate);
            if (length_squared > 0.01 and length_squared <= 1) {
                axis = candidate / @as(Vec3f, @splat(@sqrt(length_squared)));
                break;
            }
        }
        return .{ .start_ns = start_ns, .axis = axis, .rate = min_spin + random.float(f32) * (max_spin - min_spin), .initial = VoxelObject.identity };
    }

    /// Moves the cube by body physics or by its roll, then publishes how it looks.
    pub fn update(ptr: *Entity.Implementation, ctx: Entity.UpdateContext) error{ Canceled, Unrecoverable, OutOfMemory }!void {
        const zone = tracy.Zone.begin(.{ .src = @src(), .name = "updateVoxelCube" });
        defer zone.end();
        const self: *@This() = @ptrCast(@alignCast(ptr));
        var reader: World.Reader = .{ .world = ctx.world };
        defer reader.clear(ctx.io);

        var resting = false;
        if (self.rolling == null) {
            self.body.update(ctx.io, ctx.allocator, &reader, rules) catch |err| return mapError(err);
            resting = self.body.velocity[1] == 0 and try self.isSupported(ctx, &reader, self.body.pos);
            if (resting) try self.startRoll(ctx, &reader, VoxelObject.nearestAxisAligned(self.spin.at(ctx.now_ns)));
        }
        if (self.rolling != null) resting = try self.advanceRoll(ctx, &reader);

        if (self.rolling) |rolling| {
            publish(ctx, .{ .voxel_cube = .{ .rolling = rolling.motion } });
            ctx.reschedule(roll_ms / 2);
            return;
        }
        publish(ctx, .{
            .voxel_cube = .{
                .falling = .{
                    .position = self.body.pos,
                    .velocity = self.body.velocity,
                    .gravity = if (resting) 0 else self.body.gravity,
                    // Body time and `EntityRegistry.nowNs` share the awake clock.
                    .at_ns = @intCast(@max(self.body.last_update.toNanoseconds(), 0)),
                    .spin = self.spin,
                    .size = self.size,
                },
            },
        });
        ctx.reschedule(if (resting) resting_poll_ms else 0);
    }

    /// Starts rolling from the body's position in a random free direction, or stays put when every direction blocks it.
    /// The spin stops at `orientation`, which the roll starts from.
    fn startRoll(self: *@This(), ctx: Entity.UpdateContext, reader: *World.Reader, orientation: VoxelObject.Rotation) !void {
        self.spin = .{ .start_ns = ctx.now_ns, .initial = orientation };
        var directions = horizontal_directions;
        self.random.random().shuffle(Vec3d, &directions);
        for (directions) |direction| {
            if (try self.collides(ctx, reader, self.body.pos + direction * @as(Vec3d, @splat(self.size)))) continue;
            self.rolling = .{ .motion = .{ .start = self.body.pos, .direction = direction, .start_ns = ctx.now_ns, .orientation = orientation, .size = self.size } };
            return;
        }
    }

    /// Confirms rolls ahead of the motion. Once the cube rests after the last one, it turns at a wall and falls at a ledge.
    /// Returns whether the roll ended blocked, so a cube with no free direction rests.
    fn advanceRoll(self: *@This(), ctx: Entity.UpdateContext, reader: *World.Reader) !bool {
        const rolling = &self.rolling.?;
        const roll = &rolling.motion;
        const done: u32 = @intFromFloat(@floor(roll.progress(ctx.now_ns)));
        while (rolling.end == .open and roll.rolls < done + rolls_ahead) {
            const next = roll.restAfter(@floatFromInt(roll.rolls + 1));
            if (try self.collides(ctx, reader, next)) {
                rolling.end = .blocked;
                break;
            }
            roll.rolls += 1;
            if (!try self.isSupported(ctx, reader, next)) rolling.end = .ledge;
        }
        if (done < roll.rolls or rolling.end == .open) return false;

        // At rest after the last roll: hand the cube back to the body physics.
        const blocked = rolling.end == .blocked;
        const finished = roll.*;
        const orientation = VoxelObject.nearestAxisAligned(finished.orientationAfter(@floatFromInt(finished.rolls)));
        self.rolling = null;
        self.body.pos = finished.restAfter(@floatFromInt(finished.rolls));
        self.body.velocity = @splat(0);
        self.body.last_update = .now(ctx.io, .awake);
        self.spin = .{ .start_ns = ctx.now_ns, .initial = orientation };
        if (blocked) try self.startRoll(ctx, reader, orientation);
        return blocked;
    }

    /// A lost appearance only hides the cube until its next update, so running out of memory here is not fatal.
    fn publish(ctx: Entity.UpdateContext, appearance: Appearance) void {
        ctx.registry.appearances.set(ctx.io, ctx.allocator, ctx.uuid, appearance) catch std.log.warn("VoxelCube: out of memory publishing its appearance", .{});
    }

    fn collides(self: *const @This(), ctx: Entity.UpdateContext, reader: *World.Reader, position: Vec3d) !bool {
        return self.body.mover.collides(ctx.io, ctx.allocator, position, reader) catch |err| mapError(err);
    }

    fn isSupported(self: *const @This(), ctx: Entity.UpdateContext, reader: *World.Reader, position: Vec3d) !bool {
        return self.body.mover.isSupported(ctx.io, ctx.allocator, position, reader) catch |err| mapError(err);
    }

    pub const unload = Entity.DestroyUnload(@This()).unload;

    pub fn getInterface(_: *const @This()) Entity.Interface {
        return .{ .unload = unload, .update = update };
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "Appearance.Paints has one field per model" {
    const fields = @typeInfo(Appearance.Paints).@"struct".field_names;
    const models = @typeInfo(VoxelObject.EntityModel).@"enum".field_names;
    try std.testing.expectEqual(models.len, fields.len);
    inline for (models) |model| try std.testing.expect(@hasField(Appearance.Paints, model));
}

test "VoxelCube roll lands one block ahead per quarter turn and lifts over the pivot mid-roll" {
    const roll: VoxelCube.Roll = .{ .start = .{ 4, 10, -2 }, .direction = .{ 1, 0, 0 }, .start_ns = 0, .rolls = 3, .orientation = VoxelObject.identity, .size = 1 };
    for ([_]u64{ 0, 1, 2, 3, 5 }) |turns| {
        const object = roll.voxelObject(turns * VoxelCube.roll_ns, .{});
        const landed: f64 = @floatFromInt(@min(turns, roll.rolls));
        try std.testing.expectApproxEqAbs(4 + landed, object.position[0], 1e-5);
        try std.testing.expectApproxEqAbs(@as(f64, 10), object.position[1], 1e-5);
    }
    const halfway = roll.voxelObject(VoxelCube.roll_ns / 2, .{});
    try std.testing.expectApproxEqAbs(@as(f64, 4.5), halfway.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f64, 9.5 + std.math.sqrt1_2), halfway.position[1], 1e-5);
}
