const std = @import("std");
const Mesher = @import("Renderer/Mesher.zig");
const Chunk = @import("world/Chunk.zig");
const Block = @import("world/Block.zig").Block;
const S = Chunk.ChunkSize;

var grid: [S][S][S]Block align(64) = undefined;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    for (&grid, 0..) |*plane, x| {
        for (0..S) |z| {
            const fx: f32 = @floatFromInt(x);
            const fz: f32 = @floatFromInt(z);
            const h: usize = @intFromFloat(14.0 + 5.0 * @sin(fx * 0.31) + 4.0 * @cos(fz * 0.23 + fx * 0.07) + 2.0 * @sin(fz * 0.9));
            for (plane, 0..) |*row, y| row[z] = if (y + 4 < h) .stone else if (y < h) .dirt else if (y == h) .grass else if (y <= 12) .water else .air;
        }
    }
    const enc: Chunk.Encoding = .{ .grid = &grid };
    const all = enc.extractAllFaces();
    var faces: [6]Chunk.Encoding.Face = undefined;
    for (&faces, 0..) |*f, d| f.* = all[d ^ 1];
    for ([_]u8{ 0, 1, 2 }) |stage| {
        var best: i96 = std.math.maxInt(i96);
        for (0..5) |_| {
            const start = std.Io.Timestamp.now(io, .awake);
            for (0..4000) |_| Mesher.benchPrepare(@ptrCast(&grid), &faces, stage);
            best = @min(best, @divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds, 4000));
        }
        std.debug.print("stage {d}: {d} ns\n", .{ stage, @as(i64, @intCast(best)) });
    }
}
