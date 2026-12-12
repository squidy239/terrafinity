//! Every model's skeleton and looping clips, kept on the CPU to pose objects each frame. A bone is a skin joint or
//! an unskinned mesh node, so a rigid model moves its parts by their nodes. Each frame's bone matrices pose the
//! normalized mesh-space vertices into normalized model space. There the rest pose centers on the origin with its
//! largest extent one unit.

const std = @import("std");

const Gltf = @import("zgltf").Gltf;
const VoxelObject = @import("../../VoxelObject.zig");
const gltf_read = @import("gltf_read.zig");

const Rigs = @This();

const Vec3f = @Vector(3, f32);
const Vec4f = @Vector(4, f32);

/// Column-major, as glTF stores it: `m[column][row]`.
pub const Mat4 = [4][4]f32;
const identity: Mat4 = .{ .{ 1, 0, 0, 0 }, .{ 0, 1, 0, 0 }, .{ 0, 0, 1, 0 }, .{ 0, 0, 0, 1 } };

/// A skin's joint index is one byte per vertex.
pub const max_bones = 256;
const max_nodes = 256;
/// Clip times round down to this rate, so a pose repeats across frames and the voxelizer can reuse it.
const sample_hz: f32 = 30;

const Trs = struct {
    translation: Vec3f = @splat(0),
    /// x, y, z, w.
    rotation: Vec4f = .{ 0, 0, 0, 1 },
    scale: Vec3f = @splat(1),
};

/// A node that poses bones: a bone's own node or one of its ancestors. A model's nodes come parents first.
const Node = struct {
    /// Model-local, before this node.
    parent: ?u16,
    /// glTF animates only nodes given as translation, rotation, and scale.
    rest: union(enum) { matrix: Mat4, trs: Trs },
};

const Bone = struct {
    /// Model-local node.
    node: u16,
    inverse_bind: Mat4,
    /// Box of the normalized rest vertices this bone moves, none when it moves none.
    box: ?[2]Vec3f = null,
};

const Property = enum { translation, rotation, scale };

const Channel = struct {
    /// Model-local node.
    node: u16,
    property: Property,
    step: bool,
    first_key: u32,
    key_count: u32,
};

const Clip = struct {
    first_channel: u32,
    channel_count: u32,
    /// Seconds one loop lasts.
    duration: f32,
};

/// One model's slice of the tables, and the map from its rest pose to normalized model space.
pub const Rig = struct {
    first_node: u32 = 0,
    node_count: u32 = 0,
    first_bone: u32 = 0,
    bone_count: u32 = 0,
    /// Normalized position = (position - center) * scale.
    center: Vec3f = @splat(0),
    scale: f32 = 1,
    clips: std.EnumArray(VoxelObject.Clip, ?Clip) = .initFill(null),
};

nodes: std.ArrayList(Node) = .empty,
bones: std.ArrayList(Bone) = .empty,
channels: std.ArrayList(Channel) = .empty,
keys: std.ArrayList(Key) = .empty,

/// A keyframe: x, y, z, 0 for translation and scale, x, y, z, w for rotation.
const Key = struct { time: f32, value: Vec4f };

pub fn deinit(self: *Rigs, allocator: std.mem.Allocator) void {
    self.nodes.deinit(allocator);
    self.bones.deinit(allocator);
    self.channels.deinit(allocator);
    self.keys.deinit(allocator);
}

/// A model's skeleton as loading builds it, with the maps from glTF nodes the rest of loading needs.
pub const Skeleton = struct {
    rig: Rig,
    /// Per glTF node: its model-local node, when it poses a bone.
    rig_nodes: []?u16,
    /// Per glTF node with an unskinned mesh: its bone. A skin's joints are bones 0... in joint order.
    mesh_bones: []?u16,

    pub fn deinit(self: Skeleton, allocator: std.mem.Allocator) void {
        allocator.free(self.rig_nodes);
        allocator.free(self.mesh_bones);
    }
};

/// Appends `file`'s bones and the nodes that pose them. A model may use at most one skin.
pub fn appendSkeleton(self: *Rigs, file: gltf_read.File) !Skeleton {
    const allocator = file.allocator;
    const data = &file.gltf.data;
    const rig_nodes = try allocator.alloc(?u16, data.nodes.len);
    errdefer allocator.free(rig_nodes);
    const mesh_bones = try allocator.alloc(?u16, data.nodes.len);
    errdefer allocator.free(mesh_bones);
    @memset(rig_nodes, null);
    @memset(mesh_bones, null);

    var bone_nodes: std.ArrayList(usize) = .empty;
    defer bone_nodes.deinit(allocator);
    var inverse_binds: std.ArrayList(Mat4) = .empty;
    defer inverse_binds.deinit(allocator);
    if (try singleSkin(data)) |skin| {
        for (skin.joints, 0..) |joint, index| {
            if (joint >= data.nodes.len) return error.InvalidModel;
            try bone_nodes.append(allocator, joint);
            try inverse_binds.append(allocator, try inverseBind(file, skin, index));
        }
    }
    for (data.nodes, 0..) |node, index| {
        if (node.mesh == null or node.skin != null) continue;
        if (bone_nodes.items.len == max_bones) return error.TooManyBones;
        mesh_bones[index] = @intCast(bone_nodes.items.len);
        try bone_nodes.append(allocator, index);
        try inverse_binds.append(allocator, identity);
    }
    if (bone_nodes.items.len > max_bones) return error.TooManyBones;

    const order = try poseOrder(allocator, data, bone_nodes.items);
    defer allocator.free(order);
    for (order, 0..) |node, index| rig_nodes[node] = @intCast(index);

    const rig: Rig = .{
        .first_node = @intCast(self.nodes.items.len),
        .node_count = @intCast(order.len),
        .first_bone = @intCast(self.bones.items.len),
        .bone_count = @intCast(bone_nodes.items.len),
    };
    try self.nodes.ensureUnusedCapacity(allocator, order.len);
    try self.bones.ensureUnusedCapacity(allocator, bone_nodes.items.len);
    for (order) |index| {
        const node = data.nodes[index];
        const parent = if (node.parent) |parent| rig_nodes[parent] else null;
        self.nodes.appendAssumeCapacity(.{
            .parent = parent,
            .rest = if (node.matrix) |m| .{ .matrix = .{ m[0..4].*, m[4..8].*, m[8..12].*, m[12..16].* } } else .{ .trs = .{
                .translation = node.translation,
                .rotation = node.rotation,
                .scale = node.scale,
            } },
        });
    }
    for (bone_nodes.items, inverse_binds.items) |node, inverse_bind| self.bones.appendAssumeCapacity(.{ .node = rig_nodes[node].?, .inverse_bind = inverse_bind });
    return .{ .rig = rig, .rig_nodes = rig_nodes, .mesh_bones = mesh_bones };
}

/// Appends a rig of one bone at rest on an identity node, for a model built without glTF.
pub fn appendStill(self: *Rigs, allocator: std.mem.Allocator) !Rig {
    try self.nodes.ensureUnusedCapacity(allocator, 1);
    try self.bones.ensureUnusedCapacity(allocator, 1);
    const rig: Rig = .{
        .first_node = @intCast(self.nodes.items.len),
        .node_count = 1,
        .first_bone = @intCast(self.bones.items.len),
        .bone_count = 1,
    };
    self.nodes.appendAssumeCapacity(.{ .parent = null, .rest = .{ .trs = .{} } });
    self.bones.appendAssumeCapacity(.{ .node = 0, .inverse_bind = identity });
    return rig;
}

/// The one skin every skinned mesh node uses, or null when no node has a skin.
fn singleSkin(data: *const Gltf.Data) !?Gltf.Skin {
    var found: ?usize = null;
    for (data.nodes) |node| {
        if (node.mesh == null) continue;
        const skin = node.skin orelse continue;
        if (found != null and found != skin) return error.MultipleSkins;
        found = skin;
    }
    const skin = found orelse return null;
    if (skin >= data.skins.len) return error.InvalidModel;
    return data.skins[skin];
}

fn inverseBind(file: gltf_read.File, skin: Gltf.Skin, joint: usize) !Mat4 {
    const matrices = skin.inverse_bind_matrices orelse return identity;
    const m = try gltf_read.vectorElement(16, file, try gltf_read.accessor(file, matrices), joint);
    return .{ m[0..4].*, m[4..8].*, m[8..12].*, m[12..16].* };
}

/// Every bone node and its ancestors, parents first.
fn poseOrder(allocator: std.mem.Allocator, data: *const Gltf.Data, bone_nodes: []const usize) ![]usize {
    const depths = try allocator.alloc(?u32, data.nodes.len);
    defer allocator.free(depths);
    @memset(depths, null);
    var order: std.ArrayList(usize) = .empty;
    errdefer order.deinit(allocator);
    for (bone_nodes) |bone_node| {
        var node: ?usize = bone_node;
        while (node) |index| : (node = data.nodes[index].parent) {
            if (depths[index] != null) break;
            var depth: u32 = 0;
            var ancestor = data.nodes[index].parent;
            while (ancestor) |parent| : (ancestor = data.nodes[parent].parent) depth += 1;
            depths[index] = depth;
            try order.append(allocator, index);
        }
    }
    if (order.items.len > max_nodes) return error.TooManyNodes;
    std.sort.block(usize, order.items, depths, struct {
        fn lessThan(by_depth: []const ?u32, a: usize, b: usize) bool {
            return by_depth[a].? < by_depth[b].?;
        }
    }.lessThan);
    return order.toOwnedSlice(allocator);
}

/// Appends `file`'s animations whose names match a `VoxelObject.Clip`: the last `|`, `.`, or `/` separated part,
/// ignoring case, so exporter prefixes such as `Armature|Walk` match, and the first match per clip wins. It drops
/// channels on nodes that pose no bone, on matrix nodes, and on morph weights, and a cubic spline key keeps its value
/// and plays linearly.
pub fn appendClips(self: *Rigs, file: gltf_read.File, rig: *Rig, rig_nodes: []const ?u16) !void {
    const allocator = file.allocator;
    for (file.gltf.data.animations) |animation| {
        const clip = clipNamed(animation.name orelse continue) orelse continue;
        if (rig.clips.get(clip) != null) continue;
        const first_channel = self.channels.items.len;
        var duration: f32 = 0;
        for (animation.channels) |channel| {
            const target = channel.target.node;
            if (target >= rig_nodes.len) return error.InvalidModel;
            const node = rig_nodes[target] orelse continue;
            if (self.nodes.items[rig.first_node + node].rest == .matrix) continue;
            const property: Property = switch (channel.target.property) {
                .translation => .translation,
                .rotation => .rotation,
                .scale => .scale,
                .weights => continue,
            };
            if (channel.sampler >= animation.samplers.len) return error.InvalidModel;
            const sampler = animation.samplers[channel.sampler];
            const input = try gltf_read.accessor(file, sampler.input);
            const output = try gltf_read.accessor(file, sampler.output);
            if (input.count == 0) continue;
            const per_key: usize = if (sampler.interpolation == .cubicspline) 3 else 1;
            if (output.count != input.count * per_key) return error.InvalidModel;
            const first_key: u32 = @intCast(self.keys.items.len);
            try self.keys.ensureUnusedCapacity(allocator, input.count);
            try self.channels.ensureUnusedCapacity(allocator, 1);
            for (0..input.count) |key| {
                const time = (try gltf_read.vectorElement(1, file, input, key))[0];
                // A cubic spline key's value sits between its in and out tangents.
                const element = key * per_key + per_key / 2;
                const value: Vec4f = if (property == .rotation) try gltf_read.vectorElement(4, file, output, element) else value: {
                    const v = try gltf_read.vectorElement(3, file, output, element);
                    break :value .{ v[0], v[1], v[2], 0 };
                };
                // A NaN or infinite key would leave the posed bounds empty.
                if (!std.math.isFinite(time) or !@reduce(.And, @abs(value) <= @as(Vec4f, @splat(std.math.floatMax(f32))))) return error.InvalidModel;
                self.keys.appendAssumeCapacity(.{ .time = time, .value = value });
                duration = @max(duration, time);
            }
            self.channels.appendAssumeCapacity(.{ .node = node, .property = property, .step = sampler.interpolation == .step, .first_key = first_key, .key_count = @intCast(input.count) });
        }
        rig.clips.set(clip, .{ .first_channel = @intCast(first_channel), .channel_count = @intCast(self.channels.items.len - first_channel), .duration = duration });
    }
}

fn clipNamed(name: []const u8) ?VoxelObject.Clip {
    const start = if (std.mem.findLastAny(u8, name, "|./")) |separator| separator + 1 else 0;
    var buffer: [32]u8 = undefined;
    const suffix = name[start..];
    if (suffix.len > buffer.len) return null;
    return std.meta.stringToEnum(VoxelObject.Clip, std.ascii.lowerString(&buffer, suffix));
}

/// The rest pose's bone matrices in the file's own space, before normalization: what `rig.center` and `rig.scale`
/// are fit to.
pub fn restBones(self: *const Rigs, rig: Rig, out: *[max_bones]Mat4) []Mat4 {
    var locals: [max_nodes]Mat4 = undefined;
    for (self.modelNodes(rig), locals[0..rig.node_count]) |node, *local| local.* = restMatrix(node);
    return self.boneMatrices(rig, &locals, identity, identity, out);
}

/// The bone matrices posing `playbacks` in normalized model space. Playbacks of clips the model lacks hold the rest
/// pose for their share of the weight.
pub fn pose(self: *const Rigs, rig: Rig, playbacks: [VoxelObject.max_playbacks]?VoxelObject.Playback, out: *[max_bones]Mat4) []Mat4 {
    var locals: [max_nodes]Mat4 = undefined;
    self.blendLocals(rig, playbacks, locals[0..rig.node_count]);
    const normalize = scaleTranslate(@splat(rig.scale), -rig.center * @as(Vec3f, @splat(rig.scale)));
    const denormalize = scaleTranslate(@splat(1 / rig.scale), rig.center);
    return self.boneMatrices(rig, &locals, normalize, denormalize, out);
}

/// Each bone's `normalize * global * inverse_bind * denormalize`, globals composed parents first.
fn boneMatrices(self: *const Rigs, rig: Rig, locals: *const [max_nodes]Mat4, normalize: Mat4, denormalize: Mat4, out: *[max_bones]Mat4) []Mat4 {
    var globals: [max_nodes]Mat4 = undefined;
    for (self.modelNodes(rig), locals[0..rig.node_count], globals[0..rig.node_count]) |*node, *local, *global|
        global.* = if (node.parent) |parent| multiply(globals[parent], local.*) else local.*;
    const bones = out[0..rig.bone_count];
    for (bones, self.modelBones(rig)) |*matrix, *bone| matrix.* = multiply(normalize, multiply(globals[bone.node], multiply(bone.inverse_bind, denormalize)));
    return bones;
}

/// Each node's local transform: the weighted mean of every playback's sample and the rest pose for the weight left
/// below 1, where a playback of a missing clip samples the rest pose. Rotations blend as normalized sums, each flipped
/// to the hemisphere of the sum so far.
fn blendLocals(self: *const Rigs, rig: Rig, playbacks: [VoxelObject.max_playbacks]?VoxelObject.Playback, out: []Mat4) void {
    const nodes = self.modelNodes(rig);
    var sums: [max_nodes]Trs = undefined;
    var samples: [max_nodes]Trs = undefined;
    // Start empty, so the first sample flips toward the rest rotation.
    for (nodes, sums[0..nodes.len]) |node, *sum| sum.* = scaled(restTrs(node), 0, restTrs(node).rotation);
    var total: f32 = 0;
    for (playbacks) |maybe_playback| {
        const playback = maybe_playback orelse continue;
        const weight = @max(playback.weight, 0);
        if (weight == 0) continue;
        for (nodes, samples[0..nodes.len]) |node, *sample| sample.* = restTrs(node);
        if (clipTime(rig, playback)) |time| {
            const clip = rig.clips.get(playback.clip).?;
            for (self.channels.items[clip.first_channel..][0..clip.channel_count]) |channel| {
                const value = self.sampleChannel(channel, time);
                const sample = &samples[channel.node];
                switch (channel.property) {
                    .translation => sample.translation = .{ value[0], value[1], value[2] },
                    .rotation => sample.rotation = value,
                    .scale => sample.scale = .{ value[0], value[1], value[2] },
                }
            }
        }
        for (nodes, sums[0..nodes.len], samples[0..nodes.len]) |node, *sum, sample| sum.* = add(sum.*, scaled(sample, weight, blendHemisphere(sum.rotation, restTrs(node).rotation)));
        total += weight;
    }
    for (nodes, sums[0..nodes.len], out) |node, sum, *local| {
        if (node.rest == .matrix) {
            local.* = node.rest.matrix;
            continue;
        }
        const rest_share = @max(1 - total, 0);
        const blended = add(sum, scaled(node.rest.trs, rest_share, blendHemisphere(sum.rotation, node.rest.trs.rotation)));
        const inverse_total: f32 = 1 / (total + rest_share);
        local.* = trsMatrix(.{
            .translation = blended.translation * @as(Vec3f, @splat(inverse_total)),
            .rotation = normalized(blended.rotation),
            .scale = blended.scale * @as(Vec3f, @splat(inverse_total)),
        });
    }
}

/// `playback`'s time in its clip, looped and rounded down to `sample_hz`, or null when the model lacks the clip.
pub fn clipTime(rig: Rig, playback: VoxelObject.Playback) ?f32 {
    const clip = rig.clips.get(playback.clip) orelse return null;
    if (!(clip.duration > 0)) return 0;
    const time = switch (playback.unit) {
        .seconds => playback.time,
        .cycles => playback.time * clip.duration,
    };
    return @floor(@mod(time, clip.duration) * sample_hz) / sample_hz;
}

fn sampleChannel(self: *const Rigs, channel: Channel, time: f32) Vec4f {
    const keys = self.keys.items[channel.first_key..][0..channel.key_count];
    var next: usize = 0;
    while (next < keys.len and keys[next].time <= time) next += 1;
    if (next == 0) return keys[0].value;
    const from = keys[next - 1];
    if (next == keys.len or channel.step) return from.value;
    const to = keys[next];
    const span = to.time - from.time;
    const fraction: f32 = if (span > 0) (time - from.time) / span else 0;
    if (channel.property == .rotation) {
        const sign: f32 = if (@reduce(.Add, from.value * to.value) < 0) -1 else 1;
        return normalized(from.value * @as(Vec4f, @splat(1 - fraction)) + to.value * @as(Vec4f, @splat(sign * fraction)));
    }
    return from.value + (to.value - from.value) * @as(Vec4f, @splat(fraction));
}

/// The normalized box `bones` move the model's rest vertices into. A loaded model has a vertex, and every vertex a
/// weighted bone, so some bone has a box.
pub fn bounds(self: *const Rigs, rig: Rig, bones: []const Mat4) [2]Vec3f {
    var low: Vec3f = @splat(std.math.floatMax(f32));
    var high: Vec3f = @splat(-std.math.floatMax(f32));
    for (self.modelBones(rig), bones) |*bone, *matrix| {
        const box = bone.box orelse continue;
        for (0..8) |corner_index| {
            var corner: Vec3f = undefined;
            inline for (0..3) |axis| corner[axis] = box[(corner_index >> axis) & 1][axis];
            const posed = transformPoint(matrix.*, corner);
            low = @min(low, posed);
            high = @max(high, posed);
        }
    }
    std.debug.assert(@reduce(.And, low <= high));
    return .{ low, high };
}

/// Grows each bone's box to the normalized rest vertices it moves, `skins` holding their joints and weights.
pub fn fitBoneBounds(self: *Rigs, rig: Rig, vertices: []const [4]f32, skins: []const [2]u32) void {
    const bones = self.bones.items[rig.first_bone..][0..rig.bone_count];
    for (vertices, skins) |vertex, skin| {
        const position: Vec3f = vertex[0..3].*;
        for (0..4) |index| {
            if (skinWeight(skin, index) == 0) continue;
            const box = &bones[skinJoint(skin, index)].box;
            box.* = if (box.*) |grown| .{ @min(grown[0], position), @max(grown[1], position) } else .{ position, position };
        }
    }
}

/// `position` skinned by `bones`, as voxelize.comp's `posedVertex` does before the grid map.
pub fn skinPoint(bones: []const Mat4, skin: [2]u32, position: Vec3f) Vec3f {
    var result: Vec3f = @splat(0);
    for (0..4) |index| {
        const weight = skinWeight(skin, index);
        if (weight == 0) continue;
        result += @as(Vec3f, @splat(@as(f32, @floatFromInt(weight)) / 255)) * transformPoint(bones[skinJoint(skin, index)], position);
    }
    return result;
}

/// A vertex's skin word pair: four joints, then four weights rounded to bytes summing to 255, the rounding left on
/// the heaviest joint. Negative and non-finite weights count as 0. A vertex with no weight follows joint 0.
pub fn packSkin(joints: [4]u32, weights: [4]f32, bone_count: u32) ![2]u32 {
    var clean: [4]f32 = undefined;
    var total: f32 = 0;
    for (&clean, weights) |*weight, raw| {
        weight.* = if (std.math.isFinite(raw)) @max(raw, 0) else 0;
        total += weight.*;
    }
    if (!(total > 0 and std.math.isFinite(total))) return .{ 0, 255 };
    var bytes: [4]u32 = undefined;
    var sum: u32 = 0;
    var heaviest: usize = 0;
    // Pick the heaviest by byte, so the rounding lands on a byte large enough to absorb it.
    for (&bytes, clean, 0..) |*byte, weight, index| {
        byte.* = @intFromFloat(@round(weight / total * 255));
        sum += byte.*;
        if (byte.* > bytes[heaviest]) heaviest = index;
    }
    bytes[heaviest] = @intCast(@as(i64, bytes[heaviest]) + 255 - @as(i64, sum));
    var skin: [2]u32 = .{ 0, 0 };
    for (joints, bytes, 0..) |joint, byte, index| {
        if (byte == 0) continue;
        if (joint >= bone_count) return error.InvalidModel;
        skin[0] |= joint << @intCast(8 * index);
        skin[1] |= byte << @intCast(8 * index);
    }
    return skin;
}

fn skinJoint(skin: [2]u32, index: usize) u32 {
    return (skin[0] >> @intCast(8 * index)) & 0xFF;
}

fn skinWeight(skin: [2]u32, index: usize) u32 {
    return (skin[1] >> @intCast(8 * index)) & 0xFF;
}

fn modelNodes(self: *const Rigs, rig: Rig) []const Node {
    return self.nodes.items[rig.first_node..][0..rig.node_count];
}

fn modelBones(self: *const Rigs, rig: Rig) []const Bone {
    return self.bones.items[rig.first_bone..][0..rig.bone_count];
}

fn restTrs(node: Node) Trs {
    return switch (node.rest) {
        .trs => |trs| trs,
        .matrix => .{},
    };
}

fn restMatrix(node: Node) Mat4 {
    return switch (node.rest) {
        .trs => |trs| trsMatrix(trs),
        .matrix => |matrix| matrix,
    };
}

/// `trs` with every component times `weight`, its rotation first flipped toward `hemisphere`.
fn scaled(trs: Trs, weight: f32, hemisphere: Vec4f) Trs {
    const sign: f32 = if (@reduce(.Add, trs.rotation * hemisphere) < 0) -1 else 1;
    return .{
        .translation = trs.translation * @as(Vec3f, @splat(weight)),
        .rotation = trs.rotation * @as(Vec4f, @splat(sign * weight)),
        .scale = trs.scale * @as(Vec3f, @splat(weight)),
    };
}

/// The rotation a new sample flips toward: the weighted sum so far, so two nearly equal samples never cancel, or the
/// rest rotation while the sum is empty.
fn blendHemisphere(sum_rotation: Vec4f, rest_rotation: Vec4f) Vec4f {
    return if (@reduce(.Add, sum_rotation * sum_rotation) > 0) sum_rotation else rest_rotation;
}

fn add(a: Trs, b: Trs) Trs {
    return .{ .translation = a.translation + b.translation, .rotation = a.rotation + b.rotation, .scale = a.scale + b.scale };
}

fn normalized(q: Vec4f) Vec4f {
    const length = @sqrt(@reduce(.Add, q * q));
    return if (length > 0) q / @as(Vec4f, @splat(length)) else .{ 0, 0, 0, 1 };
}

/// T * R * S.
fn trsMatrix(trs: Trs) Mat4 {
    const x, const y, const z, const w = trs.rotation;
    const sx, const sy, const sz = trs.scale;
    const t = trs.translation;
    return .{
        .{ (1 - 2 * (y * y + z * z)) * sx, 2 * (x * y + w * z) * sx, 2 * (x * z - w * y) * sx, 0 },
        .{ 2 * (x * y - w * z) * sy, (1 - 2 * (x * x + z * z)) * sy, 2 * (y * z + w * x) * sy, 0 },
        .{ 2 * (x * z + w * y) * sz, 2 * (y * z - w * x) * sz, (1 - 2 * (x * x + y * y)) * sz, 0 },
        .{ t[0], t[1], t[2], 1 },
    };
}

fn scaleTranslate(scale: Vec3f, translation: Vec3f) Mat4 {
    return .{ .{ scale[0], 0, 0, 0 }, .{ 0, scale[1], 0, 0 }, .{ 0, 0, scale[2], 0 }, .{ translation[0], translation[1], translation[2], 1 } };
}

fn multiply(a: Mat4, b: Mat4) Mat4 {
    var result: Mat4 = undefined;
    for (&result, b) |*column, b_column| {
        var sum: Vec4f = @splat(0);
        inline for (0..4) |k| sum += @as(Vec4f, a[k]) * @as(Vec4f, @splat(b_column[k]));
        column.* = sum;
    }
    return result;
}

pub fn transformPoint(m: Mat4, p: Vec3f) Vec3f {
    var result: Vec3f = m[3][0..3].*;
    inline for (0..3) |column| result += @as(Vec3f, m[column][0..3].*) * @as(Vec3f, @splat(p[column]));
    return result;
}

test {
    std.testing.refAllDecls(@This());
}

test "packSkin rounds weights to bytes summing to 255, ignoring non-finite ones and rejecting joints past the bones" {
    const skin = try packSkin(.{ 2, 1, 0, 0 }, .{ 0.333, 0.667, 0, 0 }, 3);
    try std.testing.expectEqual(@as(u32, 2 | 1 << 8), skin[0]);
    try std.testing.expectEqual(@as(u32, 255), skinWeight(skin, 0) + skinWeight(skin, 1));
    try std.testing.expectEqual([2]u32{ 0, 255 }, try packSkin(.{ 0, 0, 0, 0 }, @splat(0), 1));
    try std.testing.expectError(error.InvalidModel, packSkin(.{ 5, 0, 0, 0 }, .{ 1, 0, 0, 0 }, 3));

    const nan_skin = try packSkin(.{ 0, 1, 2, 3 }, .{ std.math.nan(f32), 0.5, 0.25, 0.25 }, 4);
    try std.testing.expectEqual(@as(u32, 1 << 8 | 2 << 16 | 3 << 24), nan_skin[0]);
    try std.testing.expectEqual(@as(u32, 127 << 8 | 64 << 16 | 64 << 24), nan_skin[1]);
    try std.testing.expectEqual([2]u32{ 0, 255 }, try packSkin(.{ 0, 1, 0, 0 }, .{ std.math.inf(f32), std.math.nan(f32), 0, 0 }, 2));
}

test "clipNamed matches the last name part ignoring case" {
    try std.testing.expectEqual(VoxelObject.Clip.walk, clipNamed("Armature|Walk").?);
    try std.testing.expectEqual(VoxelObject.Clip.idle, clipNamed("animation.player.idle").?);
    try std.testing.expectEqual(null, clipNamed("run"));
}

test "pose blends a sampled clip with the rest pose by weight" {
    const allocator = std.testing.allocator;
    var rigs: Rigs = .{};
    defer rigs.deinit(allocator);
    // One node that a walk clip moves from x 0 to x 2 over one second.
    try rigs.nodes.append(allocator, .{ .parent = null, .rest = .{ .trs = .{} } });
    try rigs.bones.append(allocator, .{ .node = 0, .inverse_bind = identity });
    try rigs.keys.appendSlice(allocator, &.{ .{ .time = 0, .value = .{ 0, 0, 0, 0 } }, .{ .time = 1, .value = .{ 2, 0, 0, 0 } } });
    try rigs.channels.append(allocator, .{ .node = 0, .property = .translation, .step = false, .first_key = 0, .key_count = 2 });
    var rig: Rig = .{ .node_count = 1, .bone_count = 1 };
    rig.clips.set(.walk, .{ .first_channel = 0, .channel_count = 1, .duration = 1 });

    var out: [max_bones]Mat4 = undefined;
    var playbacks: [VoxelObject.max_playbacks]?VoxelObject.Playback = @splat(null);
    playbacks[0] = .{ .clip = .walk, .unit = .cycles, .time = 1.5, .weight = 0.5 };
    // Half a cycle into the loop is x 1. At half weight against the rest pose, x 0.5.
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), rigs.pose(rig, playbacks, &out)[0][3][0], 1e-6);
    // A clip the model lacks holds the rest pose.
    playbacks[0] = .{ .clip = .idle, .unit = .seconds, .time = 0.5 };
    try std.testing.expectEqual(@as(f32, 0), rigs.pose(rig, playbacks, &out)[0][3][0]);
    // It keeps its weight, so beside a full-weight walk at x 1 it halves the walk.
    playbacks[1] = .{ .clip = .walk, .unit = .cycles, .time = 1.5 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), rigs.pose(rig, playbacks, &out)[0][3][0], 1e-6);
}

test "sampleChannel holds step keys, clamps past the last key, and takes the short way between rotations" {
    var rigs: Rigs = .{};
    defer rigs.deinit(std.testing.allocator);
    const s = @sin(std.math.pi / 4.0);
    // Translation keys x 0 then 2. Rotation keys identity then a quarter turn about z, stored negated.
    try rigs.keys.appendSlice(std.testing.allocator, &.{
        .{ .time = 0, .value = .{ 0, 0, 0, 0 } },
        .{ .time = 1, .value = .{ 2, 0, 0, 0 } },
        .{ .time = 0, .value = .{ 0, 0, 0, 1 } },
        .{ .time = 1, .value = .{ 0, 0, -s, -s } },
    });
    const step: Channel = .{ .node = 0, .property = .translation, .step = true, .first_key = 0, .key_count = 2 };
    try std.testing.expectEqual(@as(f32, 0), rigs.sampleChannel(step, 0.9)[0]);
    try std.testing.expectEqual(@as(f32, 2), rigs.sampleChannel(step, 5)[0]);
    const rotation: Channel = .{ .node = 0, .property = .rotation, .step = false, .first_key = 2, .key_count = 2 };
    // Halfway is an eighth turn about z, not a blend through the far side.
    const eighth = rigs.sampleChannel(rotation, 0.5);
    try std.testing.expectApproxEqAbs(@sin(std.math.pi / 8.0), @abs(eighth[2]), 1e-5);
    try std.testing.expectApproxEqAbs(@cos(std.math.pi / 8.0), @abs(eighth[3]), 1e-5);
    try std.testing.expect(eighth[2] * eighth[3] > 0);
}

test "pose blends two near-opposite quaternions of one rotation into that rotation" {
    const allocator = std.testing.allocator;
    var rigs: Rigs = .{};
    defer rigs.deinit(allocator);
    // Walk and idle each hold a half turn about x, as q and nearly -q. Both lie at right angles to the rest rotation,
    // so flipping each toward the rest would let them cancel.
    try rigs.nodes.append(allocator, .{ .parent = null, .rest = .{ .trs = .{} } });
    try rigs.bones.append(allocator, .{ .node = 0, .inverse_bind = identity });
    try rigs.keys.appendSlice(allocator, &.{ .{ .time = 0, .value = .{ 1, 0, 0, 0.01 } }, .{ .time = 0, .value = .{ -1, 0, 0, 0.01 } } });
    try rigs.channels.appendSlice(allocator, &.{
        .{ .node = 0, .property = .rotation, .step = false, .first_key = 0, .key_count = 1 },
        .{ .node = 0, .property = .rotation, .step = false, .first_key = 1, .key_count = 1 },
    });
    var rig: Rig = .{ .node_count = 1, .bone_count = 1 };
    rig.clips.set(.walk, .{ .first_channel = 0, .channel_count = 1, .duration = 0 });
    rig.clips.set(.idle, .{ .first_channel = 1, .channel_count = 1, .duration = 0 });

    var out: [max_bones]Mat4 = undefined;
    var playbacks: [VoxelObject.max_playbacks]?VoxelObject.Playback = @splat(null);
    playbacks[0] = .{ .clip = .walk, .unit = .seconds, .time = 0, .weight = 0.5 };
    playbacks[1] = .{ .clip = .idle, .unit = .seconds, .time = 0, .weight = 0.5 };
    const turned = transformPoint(rigs.pose(rig, playbacks, &out)[0], .{ 0, 1, 0 });
    for ([3]f32{ 0, -1, 0 }, @as([3]f32, turned)) |want, got| try std.testing.expectApproxEqAbs(want, got, 1e-3);
}
