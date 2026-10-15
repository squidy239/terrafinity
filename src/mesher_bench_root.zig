//! Benchmark comparing the current mesher against the benchmark-only references in
//! `mesher_bench/`. Build with ReleaseFast. Optional arguments: `quick` runs a twentieth of
//! the iterations (anything else, such as `full`, runs them all), the second keeps only the
//! cases whose name contains it, and the third only the named mesher (new, greedy, old).
//! The old mesher emits unmerged-along-y u64 faces and no meshlets, so only time and
//! face counts compare across meshers.

const std = @import("std");

const Block = @import("world/Block.zig").Block;
const Chunk = @import("world/Chunk.zig");
const Mesher = @import("Renderer/Mesher.zig");
const GreedyMesher = @import("mesher_bench/greedy_mesher.zig");
const OldMesher = @import("mesher_bench/old_mesher.zig");
const ChunkSize = Chunk.ChunkSize;
const Grid = [ChunkSize][ChunkSize][ChunkSize]Block;

const Case = struct {
    name: []const u8,
    encoding: Chunk.Encoding,
    neighbor_faces: [6]Chunk.Encoding.Face,
    iterations: usize,
};

const Counts = struct { faces: [2]usize, meshlets: ?[2]usize };

const Variant = enum { new, greedy, old };

var grids: [3]Grid align(Chunk.Encoding.GridAlignment) = undefined;
var scratch: [8 << 20]u8 = undefined;

/// Heightfield surface: stone, four dirt layers, grass, then water up to sea level or air.
fn fillTerrain(grid: *Grid) void {
    const sea_level = 12;
    for (grid, 0..) |*plane, x| {
        for (0..ChunkSize) |z| {
            const fx: f32 = @floatFromInt(x);
            const fz: f32 = @floatFromInt(z);
            const height: usize = @intFromFloat(14.0 + 5.0 * @sin(fx * 0.31) + 4.0 * @cos(fz * 0.23 + fx * 0.07) + 2.0 * @sin(fz * 0.9));
            for (plane, 0..) |*row, y| {
                row[z] = if (y + 4 < height) .stone else if (y < height) .dirt else if (y == height) .grass else if (y <= sea_level) .water else .air;
            }
        }
    }
}

/// Solid stone with spherical air pockets and scattered dirt.
fn fillCave(grid: *Grid, random: std.Random) void {
    grid.* = @splat(@splat(@splat(.stone)));
    for (0..40) |_| {
        var center: [3]i32 = undefined;
        for (&center) |*c| c.* = random.intRangeLessThan(i32, 0, ChunkSize);
        const radius = random.intRangeLessThan(i32, 1, 4);
        for (grid, 0..) |*plane, x| for (plane, 0..) |*row, y| for (row, 0..) |*cell, z| {
            const dx = @as(i32, @intCast(x)) - center[0];
            const dy = @as(i32, @intCast(y)) - center[1];
            const dz = @as(i32, @intCast(z)) - center[2];
            if (dx * dx + dy * dy + dz * dz <= radius * radius) cell.* = .air;
        };
    }
    for (grid) |*plane| for (plane) |*row| for (row) |*cell| {
        if (cell.* == .stone and random.uintLessThan(u32, 20) == 0) cell.* = .dirt;
    };
}

fn fillNoise(grid: *Grid, random: std.Random) void {
    const palette = [_]Block{ .air, .stone, .dirt, .grass, .water, .leaves, .sand };
    for (grid) |*plane| for (plane) |*row| for (row) |*cell| {
        cell.* = palette[random.uintLessThan(usize, palette.len)];
    };
}

/// Tiles the chunk periodically: the neighbor across each side is its own opposite side.
fn periodicFaces(encoding: Chunk.Encoding) [6]Chunk.Encoding.Face {
    const faces = encoding.extractAllFaces();
    var result: [6]Chunk.Encoding.Face = undefined;
    for (&result, 0..) |*face, side| face.* = faces[side ^ 1];
    return result;
}

fn meshOnce(comptime variant: Variant, allocator: std.mem.Allocator, case: *const Case) !Counts {
    switch (variant) {
        .new, .greedy => {
            const M = if (variant == .new) Mesher else GreedyMesher;
            var output: M.Output = .{};
            try M.mesh(allocator, case.encoding, &case.neighbor_faces, &output);
            var counts: Counts = .{ .faces = .{ 0, 0 }, .meshlets = .{ 0, 0 } };
            for (std.enums.values(M.Pass), &counts.faces, &counts.meshlets.?) |pass, *faces, *meshlets| {
                const mesh_value = output.get(pass);
                meshlets.* = mesh_value.meshlet_count;
                for (0..mesh_value.meshlet_count) |index| faces.* += mesh_value.faces(mesh_value.header(index)).len;
            }
            return counts;
        },
        .old => {
            var opaque_faces: std.ArrayList(OldMesher.Face) = .empty;
            var transparent_faces: std.ArrayList(OldMesher.Face) = .empty;
            try OldMesher.mesh(allocator, case.encoding, &case.neighbor_faces, &opaque_faces, &transparent_faces);
            return .{ .faces = .{ opaque_faces.items.len, transparent_faces.items.len }, .meshlets = null };
        },
    }
}

/// Best-of-five mean ns per mesh call. Scratch memory resets per call, like the
/// renderer's buffer-first allocator.
fn timeVariant(comptime variant: Variant, io: std.Io, case: *const Case, iterations: usize) !struct { ns: i96, counts: Counts } {
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    const counts = try meshOnce(variant, fba.allocator(), case);
    var best: i96 = std.math.maxInt(i96);
    for (0..5) |_| {
        const start = std.Io.Timestamp.now(io, .awake);
        for (0..iterations) |_| {
            fba.reset();
            const result = try meshOnce(variant, fba.allocator(), case);
            std.mem.doNotOptimizeAway(&result);
        }
        const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).nanoseconds;
        best = @min(best, @divTrunc(elapsed, iterations));
    }
    return .{ .ns = best, .counts = counts };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const divisor: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "quick")) 20 else 1;
    const case_filter: []const u8 = if (args.len > 2) args[2] else "";
    const mesher_filter: ?Variant = if (args.len > 3) std.meta.stringToEnum(Variant, args[3]) orelse return error.UnknownMesher else null;

    var prng: std.Random.DefaultPrng = .init(1234);
    fillTerrain(&grids[0]);
    fillCave(&grids[1], prng.random());
    fillNoise(&grids[2], prng.random());

    const cases = [_]Case{
        .{ .name = "terrain", .encoding = .{ .grid = &grids[0] }, .neighbor_faces = periodicFaces(.{ .grid = &grids[0] }), .iterations = 4000 },
        .{ .name = "cave", .encoding = .{ .grid = &grids[1] }, .neighbor_faces = periodicFaces(.{ .grid = &grids[1] }), .iterations = 4000 },
        .{ .name = "noise", .encoding = .{ .grid = &grids[2] }, .neighbor_faces = periodicFaces(.{ .grid = &grids[2] }), .iterations = 400 },
        .{ .name = "uniform exposed", .encoding = .{ .uniform = .stone }, .neighbor_faces = @splat(.{ .uniform = .air }), .iterations = 40000 },
        .{ .name = "uniform covered", .encoding = .{ .uniform = .stone }, .neighbor_faces = @splat(.{ .uniform = .stone }), .iterations = 400000 },
    };

    std.debug.print("{s:<16} {s:<7} {s:>10}  {s:>15}  {s:>15}\n", .{ "case", "mesher", "ns/chunk", "opaque f/m", "transparent f/m" });
    for (&cases) |*case| {
        if (std.mem.find(u8, case.name, case_filter) == null) continue;
        inline for (comptime std.enums.values(Variant)) |variant| if (mesher_filter == null or mesher_filter == variant) {
            const result = try timeVariant(variant, io, case, @max(1, case.iterations / divisor));
            var columns: [2][32]u8 = undefined;
            var texts: [2][]const u8 = undefined;
            for (&columns, &texts, 0..) |*column, *text, pass| {
                const faces = result.counts.faces[pass];
                text.* = if (result.counts.meshlets) |meshlets|
                    std.mem.print(column, "{d}/{d}", .{ faces, meshlets[pass] }) catch unreachable
                else
                    std.mem.print(column, "{d}/-", .{faces}) catch unreachable;
            }
            std.debug.print("{s:<16} {s:<7} {d:>10}  {s:>15}  {s:>15}\n", .{ case.name, @tagName(variant), @as(u64, @intCast(result.ns)), texts[0], texts[1] });
        };
    }
}
