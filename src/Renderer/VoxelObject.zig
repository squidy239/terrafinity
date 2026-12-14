//! One triangle model posed in the world for one frame. The renderer voxelizes it on the GPU into voxels
//! 2^-voxel_shift blocks wide, in as many 32^3 bricks as its posed bounds cover.

const std = @import("std");

const Block = @import("../world/Block.zig").Block;
const Item = @import("../entity/Item.zig");
const utils = @import("../libs/utils.zig");

const VoxelObject = @This();

pub const Rotation = [3]@Vector(3, f32);

pub const identity: Rotation = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

/// The finest voxel the face packing (`scaleShift` in meshlet.glsl) represents: 1/1024 block.
pub const max_voxel_shift: i5 = 10;
/// The coarsest voxel: 1024 blocks.
pub const min_voxel_shift: i5 = -10;

/// The models entities draw, each always loaded from its `.glb`.
pub const EntityModel = enum {
    rolling_cube,
    /// The player's third-person avatar. It faces +z.
    player,
};

/// A closed triangle model, loaded from `models/<name>.glb` in the selected pack. Voxelization fills between surface
/// crossings, so the mesh must be closed. Loading centers the rest pose and scales its largest extent to one model
/// unit, and each glTF material becomes a material, numbered by first use. An item without a `.glb` is its icon as a
/// flat slab, with no geometry where the icon is clear, that always voxelizes one voxel deep.
pub const Model = utils.joinEnums(u16, &.{ EntityModel, Item.ItemType });

pub fn fileName(model: Model) []const u8 {
    return switch (model) {
        inline else => |tag| @tagName(tag) ++ ".glb",
    };
}

/// The model of an item, which a pack may replace with `models/<item>.glb`.
pub fn itemModel(item_type: Item.ItemType) Model {
    return @fromBackingInt(@as(u16, @intCast(entity_model_count)) + @backingInt(item_type));
}

/// The item a model draws, or null for an entity model.
pub fn modelItem(model: Model) ?Item.ItemType {
    const index = @backingInt(model);
    if (index < entity_model_count) return null;
    return @fromBackingInt(index - @as(u16, @intCast(entity_model_count)));
}

/// The entity model a model is, or null for an item model.
pub fn entityModel(model: Model) ?EntityModel {
    const index = @backingInt(model);
    if (index >= entity_model_count) return null;
    return @fromBackingInt(@intCast(index));
}

const entity_model_count = @typeInfo(EntityModel).@"enum".field_names.len;

/// The looping animation clips a model may carry, matched by name to its glTF animations. A model without a clip
/// holds its rest pose for that clip's share of the blend.
pub const Clip = enum { idle, walk };

/// How a playback measures its time.
pub const ClipUnit = enum {
    /// The clip plays at its authored speed.
    seconds,
    /// Whole clips, so the caller can set a loop's pace without knowing its length.
    cycles,
};

/// One clip posing an object, blended by weight with the object's other playbacks. Clips loop.
pub const Playback = struct {
    clip: Clip,
    unit: ClipUnit,
    time: f32,
    weight: f32 = 1,
};

pub const max_playbacks = 4;

model: Model,
/// World position of the model origin, in blocks.
position: @Vector(3, f64),
/// Model-to-world rotation, one row per world axis.
rotation: Rotation = identity,
/// Blocks per model unit.
size: f32 = 1,
/// A voxel is 2^-voxel_shift blocks wide, so a negative shift makes voxels larger than a block. Those keep their
/// corners on the block grid and repeat block textures per block.
voxel_shift: i5 = 4,
/// Puts voxel corners on the block grid subdivided by 2^voxel_shift. Off, voxel corners sit on `position` instead, so
/// voxels move smoothly with the object and a model whose size fits the voxel keeps its texels on whole voxels, but
/// block textures no longer repeat on whole blocks.
snap_to_grid: bool = true,
/// Block per model material. A material past the end takes the last block, and empty paints the model with its own
/// glTF colors and textures instead. It need only stay valid for the draw, since the renderer copies it to reuse a pose.
palette: []const Block,
/// The clips posing the model. Weights below a total of 1 leave the rest to the rest pose, so none shows it.
playbacks: [max_playbacks]?Playback = @splat(null),

/// Rotation by `angle` radians about the unit `axis`, counterclockwise looking down the axis.
pub fn axisAngle(axis: @Vector(3, f32), angle: f32) Rotation {
    const c = @cos(angle);
    const s = @sin(angle);
    const t = 1 - c;
    const x, const y, const z = axis;
    return .{
        .{ c + x * x * t, x * y * t - z * s, x * z * t + y * s },
        .{ x * y * t + z * s, c + y * y * t, y * z * t - x * s },
        .{ x * z * t - y * s, y * z * t + x * s, c + z * z * t },
    };
}

/// `rotation` applied to `v`.
pub fn rotate(rotation: Rotation, v: @Vector(3, f32)) @Vector(3, f32) {
    return .{ @reduce(.Add, rotation[0] * v), @reduce(.Add, rotation[1] * v), @reduce(.Add, rotation[2] * v) };
}

/// The rotation `a` after `b`.
pub fn multiply(a: Rotation, b: Rotation) Rotation {
    var result: Rotation = undefined;
    inline for (&result, a) |*row, a_row| {
        row.* = @as(@Vector(3, f32), @splat(a_row[0])) * b[0] + @as(@Vector(3, f32), @splat(a_row[1])) * b[1] + @as(@Vector(3, f32), @splat(a_row[2])) * b[2];
    }
    return result;
}

/// The axis-aligned rotation (a signed permutation) nearest `rotation`: each step keeps the largest entry left
/// in an unused row and column.
pub fn nearestAxisAligned(rotation: Rotation) Rotation {
    const rows: [3][3]f32 = .{ rotation[0], rotation[1], rotation[2] };
    var result: [3][3]f32 = @splat(@splat(0));
    var free_rows: [3]bool = @splat(true);
    var free_columns: [3]bool = @splat(true);
    var last_row: usize = 0;
    for (0..3) |_| {
        var best_row: usize = 0;
        var best_column: usize = 0;
        var best: f32 = -1;
        for (rows, free_rows, 0..) |row, row_free, i| {
            if (!row_free) continue;
            for (row, free_columns, 0..) |value, column_free, j| {
                if (column_free and @abs(value) > best) {
                    best = @abs(value);
                    best_row = i;
                    best_column = j;
                }
            }
        }
        result[best_row][best_column] = if (rows[best_row][best_column] < 0) -1 else 1;
        free_rows[best_row] = false;
        free_columns[best_column] = false;
        last_row = best_row;
    }
    var snapped: Rotation = .{ result[0], result[1], result[2] };
    // Near a 45 degree tie the picks can form a reflection. Flipping the weakest pick makes it a rotation again.
    const determinant = @reduce(.Add, snapped[0] * cross(snapped[1], snapped[2]));
    if (determinant < 0) snapped[last_row] = -snapped[last_row];
    return snapped;
}

fn cross(a: @Vector(3, f32), b: @Vector(3, f32)) @Vector(3, f32) {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

test {
    std.testing.refAllDecls(@This());
}

test "nearestAxisAligned snaps to the nearest quarter turn" {
    const snapped = nearestAxisAligned(axisAngle(.{ 0, 1, 0 }, 1.3));
    const quarter = axisAngle(.{ 0, 1, 0 }, std.math.pi / 2.0);
    for (snapped, quarter) |got, want| {
        for (@as([3]f32, got), @as([3]f32, want)) |g, w| try std.testing.expectApproxEqAbs(w, g, 1e-6);
    }
}

test "axisAngle turns +y toward +x about -z" {
    const turned = rotate(axisAngle(.{ 0, 0, -1 }, std.math.pi / 2.0), .{ 0, 1, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), turned[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0), turned[1], 1e-6);
}
