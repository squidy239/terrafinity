const std = @import("std");

const Key = @import("../Key.zig");
const Block = @import("../world/Block.zig").Block;
const Cone = @import("../world/structures/Cone.zig").Cone;
const Sphere = @import("../world/structures/Sphere.zig").Sphere;
const World = @import("../world/World.zig");
const Entity = @import("Entity.zig");
const utils = @import("../libs/utils.zig");

/// An item grid. Its owner drives it from one thread, so it needs no lock.
pub const Inventory = struct {
    width: u32,
    /// Row-major, `width * height()` slots.
    items: []?Item,

    /// Allocates an empty `width` by `rows` grid.
    pub fn init(allocator: std.mem.Allocator, width: u32, rows: u32) !Inventory {
        const items = try allocator.alloc(?Item, @as(usize, width) * rows);
        @memset(items, null);
        return .{ .width = width, .items = items };
    }

    /// Number of rows.
    pub fn height(self: *const Inventory) u32 {
        return @intCast(self.items.len / self.width);
    }

    /// Frees the slots.
    pub fn deinit(self: *Inventory, allocator: std.mem.Allocator) void {
        allocator.free(self.items);
    }

    /// The item in a slot, or null when it is empty.
    pub fn get(self: *const Inventory, slot: Slot) ?Item {
        return self.items[self.index(slot)];
    }

    /// The slot itself, for edits in place such as `moveStack`.
    pub fn at(self: *Inventory, slot: Slot) *?Item {
        return &self.items[self.index(slot)];
    }

    /// Changes the grid to `width` by `rows`, deleting items outside the new size while the others keep their row
    /// and column. On OutOfMemory the grid stays unchanged.
    /// TODO: release the `data` handle of each deleted item once items carry data.
    pub fn resize(self: *Inventory, allocator: std.mem.Allocator, width: u32, rows: u32) !void {
        if (width == self.width and rows == self.height()) return;
        var resized: Inventory = try .init(allocator, width, rows);
        const kept_width = @min(width, self.width);
        for (0..@min(rows, self.height())) |row| {
            @memcpy(resized.items[row * width ..][0..kept_width], self.items[row * self.width ..][0..kept_width]);
        }
        self.deinit(allocator);
        self.* = resized;
    }

    fn index(self: *const Inventory, slot: Slot) usize {
        std.debug.assert(slot.row < self.height() and slot.col < self.width);
        return @as(usize, slot.row) * self.width + slot.col;
    }

    /// One grid position.
    pub const Slot = struct {
        row: u32 = 0,
        col: u32 = 0,
    };
};

/// Moves the stack in `source` onto `dest`, merging plain stacks of the same type and swapping anything else so no
/// item is lost.
pub fn moveStack(source: *?Item, dest: *?Item) void {
    if (source == dest) return;
    if (source.*) |*src| if (dest.*) |*dst| if (src.stacksWith(dst.*)) {
        const moved = @min(src.amount, std.math.maxInt(u32) - dst.amount);
        dst.amount += moved;
        src.amount -= moved;
        if (src.amount == 0) source.* = null;
        return;
    };
    std.mem.swap(?Item, source, dest);
}

/// Takes one item off the stack in `slot`, emptying it at the last. An item with per-instance data leaves whole.
pub fn takeOne(slot: *?Item) ?Item {
    const stack = if (slot.*) |*stack| stack else return null;
    if (stack.amount > 1 and stack.data == null) {
        stack.amount -= 1;
        return .{ .item_type = stack.item_type, .amount = 1 };
    }
    defer slot.* = null;
    return stack.*;
}

/// Debug cone the place-rod item digs and builds with.
const rod_length: f32 = 100;
const rod_radius: f32 = 10;

pub const Item = struct {
    item_type: ItemType,
    amount: u32,
    /// Per-instance item data (durability, contents) held by an entity, or null
    /// for a plain stack. A weak handle: the owning container must hold the ref.
    data: ?Entity.Handle = null,

    /// Reports whether `other` can merge into this stack. Items with per-instance data never merge.
    pub fn stacksWith(self: Item, other: Item) bool {
        return self.item_type == other.item_type and self.data == null and other.data == null;
    }

    /// Edits `editor` for this frame's inputs. Block items do nothing. The caller flushes `editor`.
    pub fn use(self: Item, editor: *World.Editor, ctx: UseContext) !void {
        switch (self.item_type) {
            .PlaceRod => {
                // Tool sizes count cells of the standard level; only the positions convert from blocks.
                const level = editor.world.standardLevel();
                const rod: Cone(f32) = .init(@floatCast(World.cellSpace(level, ctx.eye)), ctx.looking, rod_length, rod_radius, rod_radius);
                if (ctx.actions.contains(.use_item_primary)) try editor.placeSamplerShape(.air, rod, level);
                if (ctx.actions.contains(.use_item_secondary)) try editor.placeSamplerShape(.stone, rod, level);
            },
            .PlaceSphere => {
                // Primary and secondary are the mouse use buttons. Tertiary gives the same use a key.
                if (ctx.actions.intersectWith(use_actions).count() > 0) {
                    const level = editor.world.standardLevel();
                    const sphere: Sphere(f32) = .init(@floatCast(World.cellSpace(level, ctx.player_pos)), @floatFromInt(ctx.sphere_size));
                    try editor.placeSamplerShape(ctx.sphere_block, sphere, level);
                }
            },
            else => {},
        }
    }
};

/// The actions `Item.use` reacts to. A frame without any of them has no use to run.
pub const use_actions: Key.ActionSet = .initMany(&.{ .use_item_primary, .use_item_secondary, .use_item_tertiary });

/// A copy of the inputs and player state for one `Item.use`, taken on the frame
/// thread so the use can run on another task.
pub const UseContext = struct {
    actions: Key.ActionSet,
    /// The center of the player's body.
    player_pos: @Vector(3, f64),
    /// The avatar's face. Aimed tools start here, even in third person.
    eye: @Vector(3, f64),
    looking: @Vector(3, f32),
    sphere_size: u32,
    sphere_block: Block,
};

/// Whether `block` has an item form: every textured block and fluid source, so full water (`water_16`) and
/// `water_source` but not the lower water levels, which exist only as the fluid simulation leaves them, nor the
/// render-only blocks.
fn isPlaceable(block: Block) bool {
    return (block.isTextured() and !block.isRenderOnly()) or block.isFluidSource();
}

/// Placeable blocks in declaration order. `BlockItemType` holds one variant per entry.
pub const block_types = blk: {
    var count: usize = 0;
    for (std.enums.values(Block)) |block| {
        if (isPlaceable(block)) count += 1;
    }
    var list: [count]Block = undefined;
    var index: usize = 0;
    for (std.enums.values(Block)) |block| {
        if (!isPlaceable(block)) continue;
        list[index] = block;
        index += 1;
    }
    break :blk list;
};

/// Item variants for placeable blocks, generated from `block_types` at comptime,
/// so adding a visible `Block` adds an item variant with no edits here.
pub const BlockItemType = blk: {
    var names: [block_types.len][]const u8 = undefined;
    var values: [block_types.len]u16 = undefined;
    for (block_types, &names, &values, 0..) |block, *name, *value, i| {
        name.* = @tagName(block);
        value.* = @intCast(i);
    }
    break :blk @Enum(u16, .exhaustive, &names, &values);
};

/// Items with no block form. `ItemType` picks up each variant added here.
pub const ExtraItemType = enum(u16) {
    Explosive,
    PlaceRod,
    PlaceSphere,
};

/// Every item, block-backed and extra, in one u16-backed enum.
pub const ItemType = utils.joinEnums(u16, &.{ BlockItemType, ExtraItemType });

/// Item form of every extra item, in declaration order.
pub const extra_item_types: [std.enums.values(ExtraItemType).len]ItemType = blk: {
    var list: [std.enums.values(ExtraItemType).len]ItemType = undefined;
    for (&list, 0..) |*slot, i| slot.* = @fromBackingInt(@intCast(block_types.len + i));
    break :blk list;
};

/// The item form of a placeable block, or null for invisible blocks.
pub fn fromBlock(block: Block) ?ItemType {
    const index = std.mem.findScalar(Block, &block_types, block) orelse return null;
    return @fromBackingInt(@intCast(index));
}

/// The block a block item places, or null for extra items.
pub fn toBlock(item_type: ItemType) ?Block {
    const index = @backingInt(item_type);
    if (index >= block_types.len) return null;
    return block_types[index];
}

test "ItemType covers every placeable block" {
    for (std.enums.values(Block)) |block| {
        if (!isPlaceable(block)) continue;
        const item_type = fromBlock(block) orelse return error.MissingItemType;
        try std.testing.expectEqual(block, toBlock(item_type).?);
    }
    for (extra_item_types) |item_type| try std.testing.expectEqual(@as(?Block, null), toBlock(item_type));
}

test "moveStack merges plain stacks and swaps the rest" {
    var a: ?Item = .{ .item_type = .PlaceRod, .amount = 2 };
    var b: ?Item = .{ .item_type = .PlaceRod, .amount = std.math.maxInt(u32) - 1 };
    var c: ?Item = .{ .item_type = .PlaceSphere, .amount = 1 };

    // A full destination keeps the remainder in the source.
    moveStack(&a, &b);
    try std.testing.expectEqual(std.math.maxInt(u32), b.?.amount);
    try std.testing.expectEqual(1, a.?.amount);

    moveStack(&c, &a);
    try std.testing.expectEqual(.PlaceSphere, a.?.item_type);
    try std.testing.expectEqual(.PlaceRod, c.?.item_type);

    b = .{ .item_type = .PlaceRod, .amount = 1 };
    moveStack(&b, &c);
    try std.testing.expectEqual(null, b);
    try std.testing.expectEqual(2, c.?.amount);

    moveStack(&a, &a);
    try std.testing.expectEqual(.PlaceSphere, a.?.item_type);
}

test "takeOne splits plain stacks and empties the slot at the last item" {
    var slot: ?Item = .{ .item_type = .PlaceRod, .amount = 2 };
    try std.testing.expectEqual(1, takeOne(&slot).?.amount);
    try std.testing.expectEqual(1, slot.?.amount);
    try std.testing.expectEqual(1, takeOne(&slot).?.amount);
    try std.testing.expectEqual(null, slot);
    try std.testing.expectEqual(null, takeOne(&slot));
}

test "Inventory.resize keeps the overlap and deletes the rest" {
    var inventory: Inventory = try .init(std.testing.allocator, 3, 2);
    defer inventory.deinit(std.testing.allocator);
    inventory.at(.{}).* = .{ .item_type = .PlaceRod, .amount = 1 };
    inventory.at(.{ .row = 1, .col = 2 }).* = .{ .item_type = .PlaceSphere, .amount = 1 };

    try inventory.resize(std.testing.allocator, 2, 3);
    try std.testing.expectEqual(.PlaceRod, inventory.get(.{}).?.item_type);
    for (inventory.items[1..]) |slot| try std.testing.expectEqual(null, slot);

    try inventory.resize(std.testing.allocator, 4, 1);
    try std.testing.expectEqual(.PlaceRod, inventory.get(.{}).?.item_type);
    try std.testing.expectEqual(4, inventory.items.len);
}

fn inventoryResizeDeinit(allocator: std.mem.Allocator) !void {
    var inventory: Inventory = try .init(allocator, 3, 2);
    defer inventory.deinit(allocator);
    try inventory.resize(allocator, 4, 4);
}

test "Inventory.resize checkAllAllocationFailures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, inventoryResizeDeinit, .{});
}

test "refAllDecls" {
    std.testing.refAllDecls(@This());
}
