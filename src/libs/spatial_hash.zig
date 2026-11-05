const std = @import("std");
const ConcurrentHashMap = @import("ConcurrentHashMap.zig").ConcurrentHashMap;

/// Exact hierarchical spatial hash over AABBs (a hash-mapped linear octree): each box sits at its
/// home level in the cell holding its minimum corner, with one replica per coarser ancestor cell.
/// A query scans its own level and each occupied coarser level, so empty space costs hash lookups.
/// It visits at most 64 cells per level, and clustering inside one cell degrades linearly.
///
/// Updates hold one bucket lock at a time: linearizable per cell, not atomic across cells, so a query may observe a
/// move mid-update. Concurrent mutations of the same id are unsound, so partition mutations by id. A failed `upsert`
/// leaves the id absent (retry heals the map), and `move` shares that contract.
pub fn SpatialHash(comptime bucket_amount: u32) type {
    return struct {
        const Map = @This();
        pub const Id = u64;
        pub const Vec = @Vector(3, f64);
        pub const Aabb = struct { min: Vec, max: Vec };
        /// A copy of the stored box, so hits stay valid without holding locks.
        pub const Hit = struct { id: Id, box: Aabb };
        pub const Stats = struct { cells_visited: usize = 0, entries_tested: usize = 0 };

        const max_levels = 48;
        const max_coord: f64 = 4e18;
        const CellKey = struct { level: u8, x: i64, y: i64, z: i64 };
        const Entry = struct { id: Id, box: Aabb, home: u8 };
        const CellData = struct { entries: std.ArrayList(Entry) = .empty };
        const Cells = ConcurrentHashMap(CellKey, CellData, std.hash_map.AutoContext(CellKey), bucket_amount);
        const Index = ConcurrentHashMap(Id, CellKey, std.hash_map.AutoContext(Id), bucket_amount);

        cells: Cells = .init,
        index: Index = .init,
        /// Live box count per home level, so a query skips empty levels.
        home_count: [max_levels]std.atomic.Value(usize) = @splat(.init(0)),

        /// Inserts or replaces the box for `id`. On allocation failure the id
        /// ends absent (never stale). Retrying heals the map.
        pub fn upsert(self: *Map, io: std.Io, allocator: std.mem.Allocator, id: Id, box: Aabb) !void {
            assertValid(box);
            const home = keyFor(box);
            const entry: Entry = .{ .id = id, .box = box, .home = home.level };
            if (self.index.get(io, id)) |old| {
                // The same chain refreshes the boxes in place. Counts and index stand.
                if (std.meta.eql(old, home)) return self.attachChain(io, allocator, home, entry);
                self.detach(io, allocator, id, old);
            }
            _ = self.home_count[home.level].fetchAdd(1, .monotonic);
            errdefer {
                self.detach(io, allocator, id, home);
                _ = self.index.fetchRemove(io, id);
            }
            try self.attachChain(io, allocator, home, entry);
            try self.index.put(io, allocator, id, home);
        }

        pub fn remove(self: *Map, io: std.Io, allocator: std.mem.Allocator, id: Id) bool {
            const home = self.index.fetchRemove(io, id) orelse return false;
            self.detach(io, allocator, id, home);
            return true;
        }

        /// Shares `upsert`'s failure contract: if the write half fails, the id is absent.
        pub fn move(self: *Map, io: std.Io, allocator: std.mem.Allocator, id: Id, box: Aabb) !bool {
            const existed = self.index.get(io, id) != null;
            try self.upsert(io, allocator, id, box);
            return existed;
        }

        /// Appends every stored box strictly overlapping `box` (touching faces miss).
        /// On allocation failure `out` may hold partial results. Discard it.
        pub fn query(self: *Map, io: std.Io, allocator: std.mem.Allocator, box: Aabb, out: *std.ArrayList(Hit), stats: ?*Stats) !void {
            assertValid(box);
            const own = levelFor(extentOf(box));
            try self.scanLevel(io, allocator, box, own, false, out, stats);
            var level: u8 = own + 1;
            while (level < max_levels) : (level += 1) {
                // Zero means no completed update left entries here. Races with
                // in-flight updates follow the per-cell contract above.
                if (self.home_count[level].load(.monotonic) == 0) continue;
                try self.scanLevel(io, allocator, box, level, true, out, stats);
            }
        }

        /// Number of live boxes. Advisory under concurrent mutation.
        pub fn count(self: *Map, io: std.Io) usize {
            _ = io;
            var total: usize = 0;
            for (&self.home_count) |*level_count| total += level_count.load(.monotonic);
            return total;
        }

        pub fn deinit(self: *Map, io: std.Io, allocator: std.mem.Allocator) void {
            for (&self.cells.buckets) |*bucket| {
                bucket.lock.lockUncancelable(io);
                var it = bucket.hash_map.iterator();
                while (it.next()) |kv| kv.value_ptr.entries.deinit(allocator);
                bucket.hash_map.clearAndFree(allocator);
                bucket.lock.unlock(io);
            }
            for (&self.index.buckets) |*bucket| {
                bucket.lock.lockUncancelable(io);
                bucket.hash_map.clearAndFree(allocator);
                bucket.lock.unlock(io);
            }
        }

        fn attachChain(self: *Map, io: std.Io, allocator: std.mem.Allocator, home: CellKey, entry: Entry) !void {
            var key = home;
            while (true) {
                try self.attach(io, allocator, key, entry);
                key = parentKey(key) orelse break;
            }
        }

        fn attach(self: *Map, io: std.Io, allocator: std.mem.Allocator, key: CellKey, entry: Entry) !void {
            const bucket = self.cells.getBucket(key);
            bucket.lock.lockUncancelable(io);
            defer bucket.lock.unlock(io);
            const slot = try bucket.hash_map.getOrPut(allocator, key);
            if (!slot.found_existing) slot.value_ptr.* = .{};
            // Idempotent by id: replaces on refresh or retry, appends
            // otherwise. `upsert` detaches the old chain first, so no duplicates.
            for (slot.value_ptr.entries.items) |*old| {
                if (old.id == entry.id) {
                    old.* = entry;
                    return;
                }
            }
            try slot.value_ptr.entries.append(allocator, entry);
        }

        fn detach(self: *Map, io: std.Io, allocator: std.mem.Allocator, id: Id, home: CellKey) void {
            var key = home;
            while (true) {
                self.detachCell(io, allocator, id, key);
                key = parentKey(key) orelse break;
            }
            const prev = self.home_count[home.level].fetchSub(1, .monotonic);
            std.debug.assert(prev > 0);
        }

        fn detachCell(self: *Map, io: std.Io, allocator: std.mem.Allocator, id: Id, key: CellKey) void {
            const bucket = self.cells.getBucket(key);
            bucket.lock.lockUncancelable(io);
            defer bucket.lock.unlock(io);
            const cell = bucket.hash_map.getPtr(key) orelse return;
            for (cell.entries.items, 0..) |*candidate, i| {
                if (candidate.id == id) {
                    _ = cell.entries.swapRemove(i);
                    break;
                }
            }
            if (cell.entries.items.len == 0) {
                cell.entries.deinit(allocator);
                _ = bucket.hash_map.remove(key);
            }
        }

        fn scanLevel(self: *Map, io: std.Io, allocator: std.mem.Allocator, box: Aabb, level: u8, homes_only: bool, out: *std.ArrayList(Hit), stats: ?*Stats) !void {
            // Min-anchored boxes can spill one cell past their anchor in +xyz,
            // so scan the overlapped cells plus a one-cell shell (at most 4 per axis).
            const pad: Vec = @splat(sizeFor(level));
            const lo = cellOf(box.min - pad, level);
            const hi = cellOf(box.max + pad, level);
            var x = lo[0];
            while (x <= hi[0]) : (x += 1) {
                var y = lo[1];
                while (y <= hi[1]) : (y += 1) {
                    var z = lo[2];
                    while (z <= hi[2]) : (z += 1) {
                        try self.scanCell(io, allocator, box, .{ .level = level, .x = x, .y = y, .z = z }, homes_only, out, stats);
                    }
                }
            }
        }

        fn scanCell(self: *Map, io: std.Io, allocator: std.mem.Allocator, box: Aabb, key: CellKey, homes_only: bool, out: *std.ArrayList(Hit), stats: ?*Stats) !void {
            if (stats) |s| s.cells_visited += 1;
            const bucket = self.cells.getBucket(key);
            bucket.lock.lockSharedUncancelable(io);
            defer bucket.lock.unlockShared(io);
            const cell = bucket.hash_map.get(key) orelse return;
            for (cell.entries.items) |*entry| {
                if (homes_only and entry.home != key.level) continue;
                if (stats) |s| s.entries_tested += 1;
                if (overlaps(box, entry.box)) try out.append(allocator, .{ .id = entry.id, .box = entry.box });
            }
        }

        fn sizeFor(level: u8) f64 {
            return @floatFromInt(@as(u64, 1) << @intCast(level));
        }

        fn levelFor(extent: f64) u8 {
            var size: f64 = 1.0;
            var level: u8 = 0;
            while (size < extent and level + 1 < max_levels) {
                size *= 2.0;
                level += 1;
            }
            return level;
        }

        fn extentOf(box: Aabb) f64 {
            return @reduce(.Max, box.max - box.min);
        }

        fn cellOf(coord: Vec, level: u8) @Vector(3, i64) {
            return @intFromFloat(@floor(coord / @as(Vec, @splat(sizeFor(level)))));
        }

        fn keyFor(box: Aabb) CellKey {
            const level = levelFor(extentOf(box));
            const cell = cellOf(box.min, level);
            return .{ .level = level, .x = cell[0], .y = cell[1], .z = cell[2] };
        }

        fn parentKey(key: CellKey) ?CellKey {
            if (key.level + 1 >= max_levels) return null;
            return .{ .level = key.level + 1, .x = @divFloor(key.x, 2), .y = @divFloor(key.y, 2), .z = @divFloor(key.z, 2) };
        }

        fn overlaps(a: Aabb, b: Aabb) bool {
            return @reduce(.And, @max(a.min, b.min) < @min(a.max, b.max));
        }

        fn assertValid(box: Aabb) void {
            std.debug.assert(@reduce(.And, box.min <= box.max));
            // cellOf divides by a size of at least 1 and must fit i64. The bound also
            // rejects NaN and infinity.
            std.debug.assert(@reduce(.And, @abs(box.min) < @as(Vec, @splat(max_coord))));
            std.debug.assert(@reduce(.And, @abs(box.max) < @as(Vec, @splat(max_coord))));
        }
    };
}

const TestMap = SpatialHash(32);

fn fillHits(map: *TestMap, io: std.Io, allocator: std.mem.Allocator, box: TestMap.Aabb) !std.ArrayList(TestMap.Hit) {
    var out: std.ArrayList(TestMap.Hit) = .empty;
    errdefer out.deinit(allocator);
    try map.query(io, allocator, box, &out, null);
    return out;
}

fn expectHitIds(hits: []const TestMap.Hit, expected: []const TestMap.Id) !void {
    var ids: [16]TestMap.Id = undefined;
    // Test-only: fail loudly instead of overflowing the stack buffer.
    std.debug.assert(hits.len <= ids.len);
    for (ids[0..hits.len], hits) |*id, *hit| id.* = hit.id;
    std.mem.sort(TestMap.Id, ids[0..hits.len], {}, std.sort.asc(TestMap.Id));
    try std.testing.expectEqualSlices(TestMap.Id, expected, ids[0..hits.len]);
}

test "SpatialHash crud and touching faces" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var map: TestMap = .{};
    defer map.deinit(io, allocator);

    const a: TestMap.Aabb = .{ .min = .{ 0, 0, 0 }, .max = .{ 2, 2, 2 } };
    const touching: TestMap.Aabb = .{ .min = .{ 2, 0, 0 }, .max = .{ 4, 2, 2 } };
    const overlap: TestMap.Aabb = .{ .min = .{ 1, 1, 1 }, .max = .{ 3, 3, 3 } };
    try map.upsert(io, allocator, 1, a);
    try map.upsert(io, allocator, 2, touching);
    try std.testing.expectEqual(@as(usize, 2), map.count(io));

    var probe = try fillHits(&map, io, allocator, overlap);
    defer probe.deinit(allocator);
    // Overlaps both a and touching. Touching-vs-a contact alone is not a hit.
    try expectHitIds(probe.items, &.{ 1, 2 });

    var face_probe = try fillHits(&map, io, allocator, a);
    defer face_probe.deinit(allocator);
    // a vs touching share only a face: miss. a vs itself: hit.
    try expectHitIds(face_probe.items, &.{1});

    try std.testing.expect(map.remove(io, allocator, 1));
    try std.testing.expect(!map.remove(io, allocator, 1));
    try std.testing.expectEqual(@as(usize, 1), map.count(io));

    try std.testing.expect(!try map.move(io, allocator, 3, a));
    try std.testing.expect(try map.move(io, allocator, 2, .{ .min = .{ 100, 100, 100 }, .max = .{ 101, 101, 101 } }));
    var moved_probe = try fillHits(&map, io, allocator, overlap);
    defer moved_probe.deinit(allocator);
    try expectHitIds(moved_probe.items, &.{3});
}

test "SpatialHash cross-scale differential" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var map: TestMap = .{};
    defer map.deinit(io, allocator);

    var rng: u64 = 0x243f6a8885a308d3;
    const nextRandom = struct {
        fn run(state: *u64) u64 {
            state.* = state.* *% 6364136223846793005 +% 1442695040888963407;
            return state.* >> 11;
        }
    }.run;
    const randomUnit = struct {
        fn run(state: *u64) f64 {
            return @as(f64, @floatFromInt(nextRandom(state) % 1_000_000)) / 1_000_000.0;
        }
    }.run;
    const randomBox = struct {
        fn run(state: *u64, box: *TestMap.Aabb) void {
            const extent = std.math.pow(f64, 10.0, -3.0 + 15.0 * randomUnit(state));
            const half: TestMap.Vec = @splat(extent / 2);
            const center: TestMap.Vec = .{ (randomUnit(state) - 0.5) * 2e6, (randomUnit(state) - 0.5) * 2e6, (randomUnit(state) - 0.5) * 2e6 };
            box.* = .{ .min = center - half, .max = center + half };
        }
    }.run;

    const box_count = 200;
    var boxes: [box_count]TestMap.Aabb = undefined;
    for (&boxes, 0..) |*box, id| {
        randomBox(&rng, box);
        try map.upsert(io, allocator, @intCast(id), box.*);
    }
    try std.testing.expectEqual(@as(usize, box_count), map.count(io));

    var queries: [60]TestMap.Aabb = undefined;
    for (&queries, 0..) |*q, i| {
        if (i < 20) {
            // Stored boxes perturbed across cell/level boundaries.
            const stored = boxes[nextRandom(&rng) % box_count];
            const shift: TestMap.Vec = @splat((randomUnit(&rng) - 0.5) * 4.0);
            q.* = .{ .min = stored.min + shift, .max = stored.max + shift };
        } else if (i < 40) {
            randomBox(&rng, q);
        } else {
            // Degenerate point queries.
            const at: TestMap.Vec = .{ (randomUnit(&rng) - 0.5) * 2e6, (randomUnit(&rng) - 0.5) * 2e6, (randomUnit(&rng) - 0.5) * 2e6 };
            q.* = .{ .min = at, .max = at };
        }
    }

    var got: std.ArrayList(TestMap.Id) = .empty;
    defer got.deinit(allocator);
    var want: std.ArrayList(TestMap.Id) = .empty;
    defer want.deinit(allocator);
    for (queries) |q| {
        var hits = try fillHits(&map, io, allocator, q);
        defer hits.deinit(allocator);
        got.clearRetainingCapacity();
        for (hits.items) |*hit| {
            try got.append(allocator, hit.id);
            // Payload must match the stored box exactly.
            try std.testing.expectEqual(boxes[hit.id], hit.box);
        }
        want.clearRetainingCapacity();
        for (&boxes, 0..) |*stored, id| {
            const lo = @max(q.min, stored.min);
            const hi = @min(q.max, stored.max);
            if (lo[0] < hi[0] and lo[1] < hi[1] and lo[2] < hi[2]) try want.append(allocator, @intCast(id));
        }
        std.mem.sort(TestMap.Id, got.items, {}, std.sort.asc(TestMap.Id));
        std.mem.sort(TestMap.Id, want.items, {}, std.sort.asc(TestMap.Id));
        try std.testing.expectEqualSlices(TestMap.Id, want.items, got.items);
    }
}

test "SpatialHash sparse bound and level growth" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var map: TestMap = .{};
    defer map.deinit(io, allocator);

    try map.upsert(io, allocator, 1, .{ .min = .{ 0.1, 0.1, 0.1 }, .max = .{ 0.2, 0.2, 0.2 } });
    try map.upsert(io, allocator, 2, .{ .min = .{ -1e12, -1e12, -1e12 }, .max = .{ 1e12, 1e12, 1e12 } });
    // Grow id 1 across levels: tiny to building-sized.
    try std.testing.expect(try map.move(io, allocator, 1, .{ .min = .{ 0, 0, 0 }, .max = .{ 300, 10, 10 } }));
    try std.testing.expectEqual(@as(usize, 2), map.count(io));

    var out: std.ArrayList(TestMap.Hit) = .empty;
    defer out.deinit(allocator);
    var stats: TestMap.Stats = .{};
    // Far-away point: misses everything, and must not enumerate fine cells.
    try map.query(io, allocator, .{ .min = .{ 5e5, 5e5, 5e5 }, .max = .{ 5e5, 5e5, 5e5 } }, &out, &stats);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
    var occupied_levels: usize = 0;
    for (&map.home_count) |*level_count| occupied_levels += @intFromBool(level_count.load(.monotonic) > 0);
    try std.testing.expect(stats.cells_visited <= 64 * (1 + occupied_levels));
    try std.testing.expect(stats.entries_tested <= out.items.len + 64 * (1 + occupied_levels));
}

test "SpatialHash concurrent disjoint smoke" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var map: TestMap = .{};
    defer map.deinit(io, allocator);
    var failed = std.atomic.Value(bool).init(false);
    const Worker = struct {
        fn run(m: *TestMap, _io: std.Io, alloc: std.mem.Allocator, base: TestMap.Id, failed_flag: *std.atomic.Value(bool)) void {
            var i: TestMap.Id = 0;
            while (i < 50) : (i += 1) {
                const id = base + i;
                const f: f64 = @floatFromInt(id);
                m.upsert(_io, alloc, id, .{ .min = .{ f, f, f }, .max = .{ f + 1, f + 1, f + 1 } }) catch {
                    failed_flag.store(true, .seq_cst);
                    return;
                };
                var out: std.ArrayList(TestMap.Hit) = .empty;
                defer out.deinit(alloc);
                m.query(_io, alloc, .{ .min = .{ f, f, f }, .max = .{ f + 1, f + 1, f + 1 } }, &out, null) catch {
                    failed_flag.store(true, .seq_cst);
                    return;
                };
                if (out.items.len == 0 or !m.remove(_io, alloc, id)) failed_flag.store(true, .seq_cst);
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    var thread_count: usize = 0;
    for (&threads, 0..) |*thread, k| {
        thread.* = std.Thread.spawn(.{}, Worker.run, .{ &map, io, allocator, @as(TestMap.Id, k * 1000), &failed }) catch {
            failed.store(true, .seq_cst);
            break;
        };
        thread_count += 1;
    }
    for (threads[0..thread_count]) |*thread| thread.join();
    try std.testing.expect(!failed.load(.seq_cst));
    try std.testing.expectEqual(@as(usize, 0), map.count(io));
}

test "SpatialHash allocation failure" {
    // A failed replace must leave the id absent with balanced counts: no
    // stale index entry pointing at a detached chain (which would underflow
    // home_count on the next remove and corrupt count()).
    const test_fn = struct {
        fn run(allocator: std.mem.Allocator, io: std.Io) !void {
            var map: TestMap = .{};
            defer map.deinit(io, allocator);
            const tiny: TestMap.Aabb = .{ .min = .{ 0, 0, 0 }, .max = .{ 0.5, 0.5, 0.5 } };
            const huge: TestMap.Aabb = .{ .min = .{ -1000, -1000, -1000 }, .max = .{ 1000, 1000, 1000 } };
            try map.upsert(io, allocator, 1, tiny);
            map.upsert(io, allocator, 1, huge) catch |err| {
                if (err != error.OutOfMemory) return err;
                try std.testing.expectEqual(@as(usize, 0), map.count(io));
                try std.testing.expect(!map.remove(io, allocator, 1));
                var out: std.ArrayList(TestMap.Hit) = .empty;
                defer out.deinit(allocator);
                try map.query(io, allocator, huge, &out, null);
                try std.testing.expectEqual(@as(usize, 0), out.items.len);
                return error.OutOfMemory;
            };
            try std.testing.expectEqual(@as(usize, 1), map.count(io));
            var out: std.ArrayList(TestMap.Hit) = .empty;
            defer out.deinit(allocator);
            try map.query(io, allocator, tiny, &out, null);
            try std.testing.expectEqual(@as(usize, 1), out.items.len);
            try std.testing.expectEqual(huge, out.items[0].box);
            // The other fallible operations share the same path.
            try map.upsert(io, allocator, 2, .{ .min = .{ -100, -100, -100 }, .max = .{ 100, 100, 100 } });
            try map.query(io, allocator, .{ .min = .{ 1, 1, 1 }, .max = .{ 3, 3, 3 } }, &out, null);
            _ = map.remove(io, allocator, 1);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, test_fn, .{std.testing.io});
}

test {
    std.testing.refAllDecls(@This());
}
