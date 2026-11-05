//! One layer of an entity's animation: one clip playing, plus the clip it is fading out of. Clips that exclude each
//! other share a layer, and each playback holds a start time, so posing at any time needs no per-frame update.

const std = @import("std");

const VoxelObject = @import("../Renderer/VoxelObject.zig");

const AnimationLayer = @This();

/// A clip whose time is `time` at `anchor_ns` and advances `rate` units per second.
pub const Playback = struct {
    clip: VoxelObject.Clip,
    unit: VoxelObject.ClipUnit = .seconds,
    anchor_ns: u64,
    time: f64 = 0,
    rate: f64 = 1,

    pub fn timeAt(self: Playback, now_ns: u64) f64 {
        return self.time + seconds(now_ns -| self.anchor_ns) * self.rate;
    }
};

/// How long a new clip takes to replace the last one.
pub const fade_ns: u64 = 150 * std.time.ns_per_ms;

current: Playback,
/// The crossfade from the clip `current` replaced, set from the switch on.
fade: ?struct { from: Playback, start_ns: u64 } = null,

/// Plays `clip` at `rate` units per second from `now_ns`. The playing clip keeps its time, so a pace change never
/// jumps. Returning to the clip that still fades out reverses the fade from its current blend, and another clip
/// crossfades in from its beginning.
pub fn play(self: *AnimationLayer, clip: VoxelObject.Clip, unit: VoxelObject.ClipUnit, rate: f64, now_ns: u64) void {
    const progress = self.progressAt(now_ns);
    const fading = if (progress < 1) self.fade else null;
    if (fading) |fade| if (fade.from.clip == clip and fade.from.unit == unit) {
        const back_ns: u64 = @intFromFloat((1 - progress) * @as(f64, @floatFromInt(fade_ns)));
        self.fade = .{ .from = self.current, .start_ns = now_ns -| back_ns };
        self.current = fade.from;
    };
    if (clip == self.current.clip and unit == self.current.unit) {
        // Read before assigning: the literal writes `self.current` in place, so it would see the new anchor.
        const time = self.current.timeAt(now_ns);
        self.current = .{ .clip = clip, .unit = unit, .anchor_ns = now_ns, .time = time, .rate = rate };
        return;
    }
    // The outgoing clip shows more while the incoming one is below half weight.
    const outgoing = if (progress < 0.5) fading.?.from else self.current;
    self.fade = .{ .from = outgoing, .start_ns = now_ns };
    self.current = .{ .clip = clip, .unit = unit, .anchor_ns = now_ns, .rate = rate };
}

/// How far `current` faded in, 1 without a fade.
fn progressAt(self: AnimationLayer, now_ns: u64) f64 {
    const fade = self.fade orelse return 1;
    return @min(seconds(now_ns -| fade.start_ns) / seconds(fade_ns), 1);
}

/// The layer's playbacks at `now_ns`, the outgoing clip while it still shows.
pub fn playbacks(self: AnimationLayer, now_ns: u64) [2]?VoxelObject.Playback {
    const progress = self.progressAt(now_ns);
    return .{
        objectPlayback(self.current, now_ns, progress),
        if (progress < 1) objectPlayback(self.fade.?.from, now_ns, 1 - progress) else null,
    };
}

/// Clips loop, so a cycles time keeps only its phase before narrowing to f32, which past 2^20 would round it coarser
/// than the 30 Hz sampling. A seconds time stays raw, since the clip's length is not known here.
fn objectPlayback(playback: Playback, now_ns: u64, weight: f64) VoxelObject.Playback {
    const time = playback.timeAt(now_ns);
    const looped = if (playback.unit == .cycles) @mod(time, 1) else time;
    return .{ .clip = playback.clip, .unit = playback.unit, .time = @floatCast(looped), .weight = @floatCast(weight) };
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

test {
    std.testing.refAllDecls(@This());
}

test "play keeps the clip's time across a pace change and crossfades into another clip" {
    const second = std.time.ns_per_s;
    var layer: AnimationLayer = .{ .current = .{ .clip = .walk, .unit = .cycles, .anchor_ns = 0 } };
    layer.play(.walk, .cycles, 2, second);
    try std.testing.expectEqual(@as(f64, 1), layer.current.timeAt(second));
    try std.testing.expectEqual(@as(f64, 3), layer.current.timeAt(2 * second));

    layer.play(.idle, .seconds, 1, 2 * second);
    const halfway = layer.playbacks(2 * second + fade_ns / 2);
    try std.testing.expectEqual(VoxelObject.Clip.idle, halfway[0].?.clip);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), halfway[0].?.weight, 1e-6);
    try std.testing.expectEqual(VoxelObject.Clip.walk, halfway[1].?.clip);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), halfway[1].?.weight, 1e-6);
    // The outgoing walk keeps its pace while it fades, at 3.15 cycles, which poses only as its phase.
    try std.testing.expectApproxEqAbs(@as(f32, 0.15), halfway[1].?.time, 1e-5);

    // Re-pacing the clip that is fading in keeps the fade's progress.
    layer.play(.idle, .seconds, 2, 2 * second + fade_ns / 2);
    const repaced = layer.playbacks(2 * second + fade_ns / 2);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), repaced[0].?.weight, 1e-6);
    try std.testing.expectEqual(@as(f64, 2), layer.current.rate);
    try std.testing.expectEqual(VoxelObject.Clip.walk, repaced[1].?.clip);

    const done = layer.playbacks(2 * second + fade_ns);
    try std.testing.expectEqual(@as(f32, 1), done[0].?.weight);
    try std.testing.expectEqual(null, done[1]);
}

test "play mid-fade back to the outgoing clip reverses the fade from its current blend" {
    const second = std.time.ns_per_s;
    var layer: AnimationLayer = .{ .current = .{ .clip = .walk, .unit = .cycles, .anchor_ns = 0, .rate = 2 } };
    layer.play(.idle, .seconds, 1, second);
    // A quarter into the fade, idle shows at 0.25. Walking again keeps that blend and the walk's time.
    const quarter = second + fade_ns / 4;
    layer.play(.walk, .cycles, 2, quarter);
    const reversed = layer.playbacks(quarter);
    try std.testing.expectEqual(VoxelObject.Clip.walk, reversed[0].?.clip);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), reversed[0].?.weight, 1e-6);
    // 2.075 cycles, as its phase.
    try std.testing.expectApproxEqAbs(@as(f32, 0.075), reversed[0].?.time, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), reversed[1].?.weight, 1e-6);

    layer.play(.idle, .seconds, 1, quarter);
    try std.testing.expectEqual(VoxelObject.Clip.walk, layer.fade.?.from.clip);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), layer.playbacks(quarter)[0].?.weight, 1e-6);
}

test "play mid-fade into a third playback fades out whichever of the two shows more" {
    const second = std.time.ns_per_s;
    for ([_]u64{ fade_ns / 4, 3 * fade_ns / 4 }, [_]VoxelObject.Clip{ .walk, .idle }) |into_fade, shown_more| {
        var layer: AnimationLayer = .{ .current = .{ .clip = .walk, .unit = .cycles, .anchor_ns = 0 } };
        layer.play(.idle, .seconds, 1, second);
        // A walk in seconds is neither the incoming idle nor the outgoing walk in cycles.
        layer.play(.walk, .seconds, 1, second + into_fade);
        const blend = layer.playbacks(second + into_fade);
        try std.testing.expectEqual(VoxelObject.ClipUnit.seconds, blend[0].?.unit);
        try std.testing.expectApproxEqAbs(@as(f32, 0), blend[0].?.weight, 1e-6);
        try std.testing.expectEqual(shown_more, blend[1].?.clip);
    }
}
