const std = @import("std");

const tracy = @import("tracy");
const zm = @import("zm");

const VoxelObject = @import("../Renderer/VoxelObject.zig");
const Sphere = @import("../world/structures/Sphere.zig").Sphere;
const World = @import("../world/World.zig");
const Key = @import("../Key.zig");
const Entity = @import("Entity.zig");
const Item = @import("Item.zig");
const Physics = @import("Physics.zig");

/// A one-entry palette per block. The renderer keeps palettes across frames and compares them by identity, so they
/// must be static.
const single_block_palettes = palettes: {
    var table: std.EnumArray(World.Block, [1]World.Block) = undefined;
    for (std.enums.values(World.Block)) |block| table.set(block, .{block});
    break :palettes table;
};

/// A static palette that paints every material with `block`.
fn singleBlockPalette(block: World.Block) []const World.Block {
    return single_block_palettes.getPtrConst(block);
}

/// The pinned player. Only the frame thread touches it, so it needs no locks. Other
/// tasks get copies of what they need.
pub const Player = struct {
    game_mode: GameMode,
    /// Base-2 log of the fly speed, so scrolling scales it evenly.
    fly_speed_log2: f32 = 10,
    inventories: std.enums.EnumArray(Grid, Item.Inventory),
    /// The hotbar slot the player holds.
    selected: Item.Inventory.Slot = .{},
    view_direction: @Vector(3, f32),
    camera_view: CameraView = .first_person,
    /// Blocks between the player and a third-person camera, before a wall pulls it in.
    camera_distance: f64 = 6,

    jump_held: bool = false,
    jump_rising: bool = false,
    /// Remaining window to still jump after leaving the ground.
    coyote_ns: u64 = 0,
    /// Remaining window for a jump pressed just before landing.
    jump_buffer_ns: u64 = 0,

    body: Physics.Body,

    /// Where the camera sits. The camera view key steps through them in order.
    pub const CameraView = enum {
        first_person,
        /// Behind the player, looking where the player looks.
        third_person_back,
        /// In front of the player, looking back at it.
        third_person_front,

        pub fn next(self: CameraView) CameraView {
            const views = std.enums.values(CameraView);
            return views[(@backingInt(self) + 1) % views.len];
        }
    };

    /// Third-person camera distance range, in blocks.
    const min_camera_distance: f64 = 1;
    const max_camera_distance: f64 = 64;

    /// Moves a third-person camera closer for positive `steps`. One whole step halves the distance, so the zoom feels
    /// even near and far.
    pub fn zoomCamera(self: *@This(), steps: f32) void {
        const zoomed = self.camera_distance * @exp2(-@as(f64, steps));
        self.camera_distance = std.math.clamp(zoomed, min_camera_distance, max_camera_distance);
    }

    /// The avatar posed at the body, turned to the player's yaw. Its largest extent spans `height` blocks.
    pub fn avatar(self: *const @This(), height: f32, style: Appearance.Style) VoxelObject {
        const yaw = std.math.degreesToRadians(self.view_direction[1]);
        return .{
            .model = .player,
            .position = self.body.pos,
            .rotation = VoxelObject.axisAngle(.{ 0, 1, 0 }, yaw),
            .size = height,
            .voxel_shift = style.voxel_shift,
            .palette = singleBlockPalette(style.player_avatar_block),
        };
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

    // Locomotion feel, in blocks and seconds. Horizontal speed comes from the player.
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
    /// Keeps the fly speed inside the i32 range.
    const max_fly_speed_log2: f32 = 31;
    /// Step settle walks one block per resolve pass, so keep the step within reach.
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

    /// Resizes one grid and keeps the selection inside the hotbar. The resize deletes
    /// items outside the new size.
    pub fn resizeGrid(self: *@This(), allocator: std.mem.Allocator, grid: Grid, width: u32, rows: u32) !void {
        try self.inventories.getPtr(grid).resize(allocator, width, rows);
        self.selectSlot(self.selected.row, self.selected.col);
    }

    /// Moves the selection by this frame's hotbar keys, wrapping at the grid edges.
    pub fn navigateHotbar(self: *@This(), actions: *const Key.ActionSet) void {
        const hotbar = self.inventories.getPtrConst(.hotbar);
        const width = hotbar.width;
        // Keys past the row's width do nothing instead of clamping onto the last slot.
        for (0..Key.hotbar_slot_count) |slot| {
            if (slot < width and actions.contains(Key.hotbarSlot(slot))) self.selected.col = @intCast(slot);
        }
        const row = self.selected.row;
        const col = self.selected.col;
        const height = hotbar.height();
        if (actions.contains(.hotbar_left)) self.selectSlot(row, (col + width - 1) % width);
        if (actions.contains(.hotbar_right)) self.selectSlot(row, (col + 1) % width);
        if (actions.contains(.hotbar_up)) self.selectSlot((row + height - 1) % height, col);
        if (actions.contains(.hotbar_down)) self.selectSlot((row + 1) % height, col);
    }

    /// Sets the velocity straight from the wish, so fly input is frame-independent.
    pub fn fly(self: *@This(), wish: @Vector(3, f64)) void {
        const speed: f64 = @exp2(@min(self.fly_speed_log2, max_fly_speed_log2));
        self.body.velocity = wish * @as(@Vector(3, f64), @splat(speed));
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
        const fluid = medium.fluid_fraction;

        const base_speed: f64 = @max(input.tuning.walk_speed, 0);
        const sprint: f64 = if (input.sprint) @max(input.tuning.sprint_multiplier, 1.0) else 1.0;

        var velocity = self.body.velocity;
        const moving = input.wish[0] != 0 or input.wish[1] != 0;

        // A step in progress counts as ground, so the body can launch off it.
        const jumped = self.applyJump(&velocity, (on_ground or climbing) and !medium.blocksJump(), input);
        if (jumped) mover.climb_target_y = null;

        // Sprint scales the target, so it still has to fight the same fluid drag.
        const speed = sprint * base_speed / medium.walkSlowdown();
        const control = if (fluid > 0) walk_accel_water else if (on_ground) walk_accel_ground else walk_accel_air;
        const decel = base_speed * @as(f64, if (fluid > 0) walk_decel_water else walk_decel_ground);
        const steers = on_ground or fluid > 0;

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

    /// Jump feel: coyote time, an input buffer, and release-to-shorten. `can_jump` holds on ground or a step in
    /// progress, out of deep fluid; a jump abandons the step. Returns whether a jump fired, so the caller can cancel
    /// any pending climb.
    fn applyJump(self: *@This(), velocity: *@Vector(3, f64), can_jump: bool, input: WalkInput) bool {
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

        const height: f64 = tuning.height;
        const new_box = Physics.Mover.boxFor(tuning.width, height);
        if (std.meta.eql(mover.bounding_box, new_box)) return;

        // Keep the feet planted when the height changes.
        const old_height = mover.bounding_box.size().data[1];
        mover.bounding_box = new_box;
        self.body.pos[1] += (height - old_height) / 2;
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
    }

    /// The registry callbacks for the player.
    pub fn getInterface(_: *const @This()) Entity.Interface {
        return .{ .unload = unload, .update = update };
    }
};

pub const Explosive = struct {
    /// Blocks travelled per second along the unit direction.
    const travel_speed: f32 = 10;
    /// Blast sphere radius in blocks.
    const blast_radius: f32 = 8;
    /// Largest integration step, so a long drain gap must not skip past the blast radius.
    const max_step_s: f32 = 0.1;

    pos: @Vector(3, f64),
    /// Unit travel direction fixed at spawn. `update` integrates it into `pos` without renormalizing.
    dir: @Vector(3, f32),
    /// Last integration time on the `EntityRegistry.nowNs` clock.
    timestamp_ns: u64,

    /// Normalizes `dir`. A zero direction leaves the explosive in place.
    pub fn init(pos: @Vector(3, f64), dir: @Vector(3, f32), timestamp_ns: u64) @This() {
        const unit = if (std.meta.eql(dir, @Vector(3, f32){ 0, 0, 0 }))
            dir
        else
            zm.Vec3f.norm(.{ .data = dir }).data;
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
        try editor.placeSamplerShape(.air, Sphere(f32).init(@floatCast(self.pos), blast_radius), World.standard_level);

        // The drain supplies the watermark, because sampling the wall here would drift under late firing.
        // A watermark sampled before the spawn saturates to a zero step.
        const dt = @min(@as(f32, @floatFromInt(ctx.now_ns -| self.timestamp_ns)) / std.time.ns_per_s, max_step_s);
        self.timestamp_ns = ctx.now_ns;

        const move = self.dir * @as(@Vector(3, f32), @splat(travel_speed * dt));
        self.pos += @as(@Vector(3, f64), @floatCast(move));

        try editor.placeSamplerShape(.grass, Sphere(f32).init(@floatCast(self.pos), blast_radius), World.standard_level);
        editor.flush(ctx.io, ctx.allocator) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Unrecoverable,
        };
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

    /// User settings that change how entities look without changing what they do.
    pub const Style = struct {
        /// 1/16-block voxels.
        pub const default_voxel_shift: i5 = 4;

        /// Every entity's voxels are 2^-voxel_shift blocks wide.
        voxel_shift: i5 = default_voxel_shift,
        /// The blocks each entity type paints with. Temporary until models carry their own materials.
        voxel_cube_block: World.Block = .stone,
        player_avatar_block: World.Block = .wood,
    };

    /// Poses the entity at `now_ns`.
    pub fn voxelObject(self: Appearance, now_ns: u64, style: Style) VoxelObject {
        return switch (self) {
            .voxel_cube => |motion| motion.voxelObject(now_ns, style),
        };
    }
};

/// A voxelized cube that tumbles as it falls under the player's body physics, then rolls in random directions on the
/// ground, tipping over its leading bottom edge, and falls again off ledges. It tests the GPU-voxelized models: the
/// frame poses it from `Motion` at its own time, so both motions stay smooth between updates.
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
    const horizontal_directions: [4]@Vector(3, f64) = .{ .{ 1, 0, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 0, -1 } };
    const rules: Physics.Body.Rules = .{ .gravity = true, .collisions = true, .zero_velocity = false };

    /// The pose shared by both motions.
    fn cubeObject(position: @Vector(3, f64), rotation: VoxelObject.Rotation, size: f64, style: Appearance.Style) VoxelObject {
        return .{
            .model = .rolling_cube,
            .position = position,
            .rotation = rotation,
            .size = @floatCast(size),
            .voxel_shift = style.voxel_shift,
            .palette = singleBlockPalette(style.voxel_cube_block),
        };
    }

    body: Physics.Body,
    /// Edge length in blocks, fixed at spawn so the body never grows into a wall.
    size: f64,
    random: std.Random.DefaultPrng,
    /// The orientation while falling or resting.
    spin: Spin,
    /// The current roll, or null while the body physics moves the cube.
    roll: ?Roll = null,
    /// Why the current roll stops after its confirmed rolls.
    roll_end: RollEnd = .open,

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
        axis: @Vector(3, f32) = .{ 0, 1, 0 },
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
        position: @Vector(3, f64),
        velocity: @Vector(3, f64),
        /// Downward acceleration, 0 while resting.
        gravity: f64,
        at_ns: u64,
        spin: Spin,
        /// Edge length in blocks.
        size: f64,

        pub fn voxelObject(self: Falling, now_ns: u64, style: Appearance.Style) VoxelObject {
            const dt = @min(@as(f64, @floatFromInt(now_ns -| self.at_ns)) / std.time.ns_per_s, max_extrapolation_s);
            const fall: @Vector(3, f64) = .{ 0, -0.5 * self.gravity * dt * dt, 0 };
            return cubeObject(self.position + self.velocity * @as(@Vector(3, f64), @splat(dt)) + fall, self.spin.at(now_ns), self.size, style);
        }
    };

    /// Quarter turns along one horizontal direction, each tipping the cube over its leading bottom edge.
    pub const Roll = struct {
        /// Cube center at rest before the first roll.
        start: @Vector(3, f64),
        /// Unit roll direction along x or z.
        direction: @Vector(3, f64),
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
        fn restAfter(self: Roll, rolls: f64) @Vector(3, f64) {
            return self.start + self.direction * @as(@Vector(3, f64), @splat(rolls * self.size));
        }

        /// Rolling toward `direction` turns about up cross `direction`.
        fn axis(self: Roll) @Vector(3, f32) {
            return @floatCast(@Vector(3, f64){ self.direction[2], 0, -self.direction[0] });
        }

        fn orientationAfter(self: Roll, quarter_turns: f64) VoxelObject.Rotation {
            const angle: f32 = @floatCast(@mod(quarter_turns, 4) * quarter_turn);
            return VoxelObject.multiply(VoxelObject.axisAngle(self.axis(), angle), self.orientation);
        }

        pub fn voxelObject(self: Roll, now_ns: u64, style: Appearance.Style) VoxelObject {
            const progress_turns = self.progress(now_ns);
            const step = @floor(progress_turns);
            const rest = self.restAfter(step);
            const pivot = rest + (self.direction - @Vector(3, f64){ 0, 1, 0 }) * @as(@Vector(3, f64), @splat(0.5 * self.size));
            const arm: @Vector(3, f32) = @floatCast(rest - pivot);
            const turn = VoxelObject.axisAngle(self.axis(), @floatCast((progress_turns - step) * quarter_turn));
            return cubeObject(pivot + @as(@Vector(3, f64), VoxelObject.rotate(turn, arm)), self.orientationAfter(progress_turns), self.size, style);
        }
    };

    /// A cube `size` blocks wide centered on `position` with a random tumble. `spawn_ns` is on the
    /// `EntityRegistry.nowNs` clock.
    pub fn init(io: std.Io, position: @Vector(3, f64), size: f64, spawn_ns: u64) @This() {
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
        var axis: @Vector(3, f32) = .{ 0, 1, 0 };
        // Rejection sampling inside the unit ball gives a uniform direction.
        for (0..16) |_| {
            const candidate: @Vector(3, f32) = .{ random.float(f32) * 2 - 1, random.float(f32) * 2 - 1, random.float(f32) * 2 - 1 };
            const length_squared = @reduce(.Add, candidate * candidate);
            if (length_squared > 0.01 and length_squared <= 1) {
                axis = candidate / @as(@Vector(3, f32), @splat(@sqrt(length_squared)));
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
        if (self.roll == null) {
            self.body.update(ctx.io, ctx.allocator, &reader, rules) catch |err| return mapError(err);
            resting = self.body.velocity[1] == 0 and try self.isSupported(ctx, &reader, self.body.pos);
            if (resting) try self.startRoll(ctx, &reader, VoxelObject.nearestAxisAligned(self.spin.at(ctx.now_ns)));
        }
        if (self.roll != null) {
            try self.advanceRoll(ctx, &reader);
            // A roll that ended blocked with no free direction rests; one that ended over a ledge falls.
            if (self.roll == null) resting = self.roll_end == .blocked;
        }

        if (self.roll) |roll| {
            publish(ctx, .{ .voxel_cube = .{ .rolling = roll } });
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

    /// Starts rolling from the body's position in a random free direction, or stays put when every direction is blocked.
    /// The spin stops at `orientation`, which the roll starts from.
    fn startRoll(self: *@This(), ctx: Entity.UpdateContext, reader: *World.Reader, orientation: VoxelObject.Rotation) !void {
        self.spin = .{ .start_ns = ctx.now_ns, .initial = orientation };
        var directions = horizontal_directions;
        self.random.random().shuffle(@Vector(3, f64), &directions);
        for (directions) |direction| {
            if (try self.collides(ctx, reader, self.body.pos + direction * @as(@Vector(3, f64), @splat(self.size)))) continue;
            self.roll = .{ .start = self.body.pos, .direction = direction, .start_ns = ctx.now_ns, .orientation = orientation, .size = self.size };
            self.roll_end = .open;
            return;
        }
    }

    /// Confirms rolls ahead of the motion. Once the cube rests after the last one, it turns at a wall and falls at a ledge.
    fn advanceRoll(self: *@This(), ctx: Entity.UpdateContext, reader: *World.Reader) !void {
        const roll = &self.roll.?;
        const done: u32 = @intFromFloat(@floor(roll.progress(ctx.now_ns)));
        while (self.roll_end == .open and roll.rolls < done + rolls_ahead) {
            const next = roll.restAfter(@floatFromInt(roll.rolls + 1));
            if (try self.collides(ctx, reader, next)) {
                self.roll_end = .blocked;
                break;
            }
            roll.rolls += 1;
            if (!try self.isSupported(ctx, reader, next)) self.roll_end = .ledge;
        }
        if (done < roll.rolls or self.roll_end == .open) return;

        // At rest after the last roll: hand the cube back to the body physics.
        const finished = roll.*;
        const orientation = VoxelObject.nearestAxisAligned(finished.orientationAfter(@floatFromInt(finished.rolls)));
        self.roll = null;
        self.body.pos = finished.restAfter(@floatFromInt(finished.rolls));
        self.body.velocity = @splat(0);
        self.body.last_update = .now(ctx.io, .awake);
        self.spin = .{ .start_ns = ctx.now_ns, .initial = orientation };
        if (self.roll_end == .blocked) try self.startRoll(ctx, reader, orientation);
    }

    /// A lost appearance only hides the cube until its next update, so running out of memory here is not fatal.
    fn publish(ctx: Entity.UpdateContext, appearance: Appearance) void {
        ctx.registry.appearances.set(ctx.io, ctx.allocator, ctx.uuid, appearance) catch std.log.warn("VoxelCube: out of memory publishing its appearance", .{});
    }

    fn collides(self: *const @This(), ctx: Entity.UpdateContext, reader: *World.Reader, position: @Vector(3, f64)) !bool {
        return self.body.mover.collides(ctx.io, ctx.allocator, position, reader) catch |err| mapError(err);
    }

    fn isSupported(self: *const @This(), ctx: Entity.UpdateContext, reader: *World.Reader, position: @Vector(3, f64)) !bool {
        return self.body.mover.isSupported(ctx.io, ctx.allocator, position, reader) catch |err| mapError(err);
    }

    fn mapError(err: anyerror) error{ Canceled, Unrecoverable, OutOfMemory } {
        return switch (err) {
            error.Canceled => error.Canceled,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unrecoverable,
        };
    }

    pub const unload = Entity.DestroyUnload(@This()).unload;

    pub fn getInterface(_: *const @This()) Entity.Interface {
        return .{ .unload = unload, .update = update };
    }
};

test {
    std.testing.refAllDecls(@This());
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
